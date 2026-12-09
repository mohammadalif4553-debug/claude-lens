import AVFoundation
import AudioToolbox
import Foundation
import Observation

/// Ties glasses triggers to Claude: quick look and the live voice session.
@Observable
@MainActor
final class Assistant {
  enum Mode: Equatable {
    case idle
    case lookingQuick
    case solving
    case live(LivePhase)
  }

  enum LivePhase: Equatable {
    case listening
    case thinking
    case speaking
  }

  private(set) var mode: Mode = .idle
  private(set) var lastHeard = ""
  private(set) var lastAnswer = ""
  private(set) var lastError: String?
  private(set) var log: [String] = []

  var isLive: Bool {
    if case .live = mode { return true }
    return false
  }

  @ObservationIgnored private let glasses: GlassesController
  @ObservationIgnored private let claude = ClaudeClient()
  @ObservationIgnored private let speech = SpeechIO()
  @ObservationIgnored private var liveTask: Task<Void, Never>?
  let translator = LiveTranslator()

  private let quickLookPrompt = """
    You are Claude, speaking through the user's smart glasses. The image is what they are \
    looking at right now, from a camera beside their eyes, so their own hand may be in view \
    (they just made a hand gesture to call you; ignore the hand unless it's holding something). \
    Say what they're looking at and anything useful about it in one to three short sentences. \
    Your answer is read aloud: plain spoken English, no lists, no markdown, no emoji.
    """

  private let livePrompt = """
    You are Claude in a live voice conversation through the user's smart glasses. Each message \
    has the user's spoken words (transcribed, so expect small errors) and the most recent one or \
    two frames from their glasses camera, oldest first. They are often building or fixing \
    something and want you to check their progress, spot mistakes, and tell them the next step. \
    Look closely at the images before answering. Keep replies short, usually one to three \
    sentences, because they are read aloud: plain spoken English, no lists, no markdown, no \
    emoji. If the image is too blurry or doesn't show what they're asking about, say so and \
    tell them how to look at it.
    """

  init(glasses: GlassesController) {
    self.glasses = glasses
    glasses.onTrigger = { [weak self] trigger in
      self?.handle(trigger)
    }
    speech.onPartial = { [weak self] text in
      self?.lastHeard = text
    }
  }

  // MARK: - Triggers

  func handle(_ trigger: GlassesTrigger) {
    switch trigger {
    case .gesture(.spread), .captureButton(.shortPress), .touchpadTap:
      if translator.isOn { return }
      addLog("Quick look (\(Self.name(trigger)))")
      if isLive {
        liveLookNow()
      } else {
        quickLook()
      }
    case .gesture(.doubleTap), .captureButton(.hold), .captureButton(.doublePress):
      if translator.isOn {
        addLog("Translate mode off (\(Self.name(trigger)))")
        stopTranslate()
        return
      }
      addLog("Live session toggle (\(Self.name(trigger)))")
      toggleLive()
    case .gesture(.pointHold):
      if translator.isOn { return }
      addLog("Solve (pointing)")
      solve()
    case .gesture(.doubleGlide):
      addLog("Translate toggle (thumb glide)")
      if translator.isOn { stopTranslate() } else { startTranslate() }
    }
  }

  private static func name(_ t: GlassesTrigger) -> String {
    switch t {
    case .gesture(.spread): return "spread"
    case .gesture(.doubleTap): return "double tap"
    case .gesture(.doubleGlide): return "thumb glide"
    case .gesture(.pointHold): return "pointing"
    case .captureButton(let p): return "capture button \(p)"
    case .touchpadTap: return "touchpad"
    }
  }

  // MARK: - Quick look

  func quickLook() {
    guard mode == .idle else { return }
    mode = .lookingQuick
    lastError = nil
    Earcon.play(.start)
    Task {
      defer { if self.mode == .lookingQuick { self.mode = .idle } }
      guard let photo = await glasses.capturePhoto() else {
        await fail("I couldn't get a picture from the glasses.")
        return
      }
      do {
        let reply = try await claude.send(
          text: "What am I looking at?", jpegImages: [photo], system: quickLookPrompt, keepHistory: false)
        lastAnswer = reply.text
        await speech.speak(reply.text)
      } catch {
        await fail(error.localizedDescription)
      }
    }
  }

  // MARK: - Solve mode

  private let solvePrompt = """
    You are Claude, a study helper speaking through the user's smart glasses. The image is what \
    they are looking at: a page, screen, whiteboard, or worksheet. Find every question or problem \
    you can read in it, in any subject, and solve each one. For each: say which question it is in \
    a few words, give the answer, then the key steps or reasoning briefly so they learn how to do \
    it. If the user has written their own answer or working, check it instead: say whether it's \
    right, and if it's wrong, point to the exact step where it went wrong and give the correct \
    answer. Your reply is read aloud, so write plain spoken English: no markdown, no lists, no LaTeX; \
    say math the way you'd speak it ("x squared plus 3"). Keep it as short as the questions allow. \
    If text is too small, blurry, or cut off to read, say which part and ask them to move closer. \
    If there are no questions in view, say so in one sentence. If the user's index finger is \
    pointing at a particular question, handle only that question (the one just past the \
    fingertip) and ignore the rest of the page.
    """

  /// Finds and answers any questions in view, with brief working, no voice prompt needed.
  func solve() {
    guard mode == .idle else { return }
    mode = .solving
    lastError = nil
    Earcon.play(.start)
    Task {
      defer { if self.mode == .solving { self.mode = .idle } }
      guard let photo = await glasses.capturePhoto(maxSide: 2000) else {
        await fail("I couldn't get a picture from the glasses.")
        return
      }
      Earcon.play(.thinking)
      do {
        let reply = try await claude.send(
          text: "Answer any questions you can see.", jpegImages: [photo], system: solvePrompt,
          keepHistory: false, effort: "medium", maxTokens: 8000)
        lastAnswer = reply.text
        await speech.speak(reply.text)
      } catch {
        await fail(error.localizedDescription)
      }
    }
  }

  // MARK: - Live session

  func toggleLive() {
    if isLive { stopLive() } else { startLive() }
  }

  func startLive() {
    guard !isLive else { return }
    speech.stopSpeaking()
    mode = .live(.speaking)
    lastError = nil
    Earcon.play(.start)
    Task { await claude.resetConversation() }
    liveTask = Task { [weak self] in
      guard let self else { return }
      guard await SpeechIO.requestPermissions() else {
        await self.fail("Allow microphone and speech recognition in iPhone Settings for Claude Lens.")
        self.mode = .idle
        return
      }
      SpeechIO.configureAudioSession()
      await self.speech.speak("Live session on. Ask me anything.")
      self.listenNext()
    }
  }

  func stopLive() {
    guard isLive else { return }
    liveTask?.cancel()
    liveTask = nil
    speech.stopListening()
    speech.stopSpeaking()
    mode = .idle
    Earcon.play(.stop)
    Task { await self.speech.speak("Live session off.") }
  }

  private func listenNext() {
    guard isLive else { return }
    mode = .live(.listening)
    do {
      try speech.listenOnce { [weak self] text in
        self?.heard(text)
      }
    } catch {
      Task { await fail(error.localizedDescription) }
      stopLive()
    }
  }

  private func heard(_ text: String) {
    guard isLive else { return }
    let lowered = text.lowercased()
    if text.isEmpty {
      listenNext()
      return
    }
    if ["stop session", "end session", "stop live", "goodbye claude", "bye claude"].contains(where: { lowered.contains($0) }) {
      stopLive()
      return
    }
    lastHeard = text
    if ["translate mode", "translation mode", "start translating", "translate for me"].contains(where: { lowered.contains($0) }) {
      startTranslate()
      return
    }
    ask(text, frames: glasses.recentFrames(count: 2))
  }

  /// Spread gesture during a live session: answer about the current view right away.
  private func liveLookNow() {
    guard isLive else { return }
    speech.stopListening()
    speech.stopSpeaking()
    Task {
      let photo = await glasses.capturePhoto()
      ask("Look at this. What do you see, and how does it look?", frames: photo.map { [$0] } ?? [])
    }
  }

  private func ask(_ text: String, frames: [Data]) {
    mode = .live(.thinking)
    Earcon.play(.thinking)
    liveTask = Task { [weak self] in
      guard let self else { return }
      do {
        if await self.claude.turnCount >= 16 {
          // Keep requests small: start a fresh conversation every 16 turns.
          await self.claude.resetConversation()
        }
        let reply = try await self.claude.send(
          text: text, jpegImages: frames, system: self.livePrompt, keepHistory: true)
        guard !Task.isCancelled, self.isLive else { return }
        self.lastAnswer = reply.text
        self.mode = .live(.speaking)
        await self.speech.speak(reply.text)
      } catch {
        guard !Task.isCancelled else { return }
        await self.fail(error.localizedDescription)
      }
      self.listenNext()
    }
  }

  // MARK: - Translate mode

  func startTranslate() {
    if isLive {
      liveTask?.cancel()
      liveTask = nil
      speech.stopListening()
      speech.stopSpeaking()
      mode = .idle
    }
    guard !translator.isOn else { return }
    addLog("Translate mode on")
    Earcon.play(.start)
    Task {
      await speech.speak("Translate mode on.")
      translator.start()
    }
  }

  func stopTranslate() {
    guard translator.isOn else { return }
    translator.stop()
    Earcon.play(.stop)
    Task { await speech.speak("Translate mode off.") }
  }

  // MARK: - Helpers

  private func fail(_ message: String) async {
    lastError = message
    addLog("Error: \(message)")
    Earcon.play(.error)
    await speech.speak(message.count < 120 ? message : "Something went wrong. Check the app.")
  }

  private func addLog(_ line: String) {
    let stamp = Date().formatted(date: .omitted, time: .standard)
    log.insert("\(stamp)  \(line)", at: 0)
    if log.count > 40 { log.removeLast() }
  }
}

/// Short system sounds so you know a gesture registered.
enum Earcon {
  enum Kind { case start, stop, thinking, error }

  static func play(_ kind: Kind) {
    let id: SystemSoundID
    switch kind {
    case .start: id = 1113
    case .stop: id = 1114
    case .thinking: id = 1104
    case .error: id = 1073
    }
    AudioServicesPlaySystemSound(id)
  }
}

/// Plays silence so iOS keeps the app running (and reading glasses frames) while the phone
/// is locked or another app is open. Uses the "audio" background mode.
@MainActor
final class KeepAlive {
  static let shared = KeepAlive()
  private var player: AVAudioPlayer?

  func start() {
    guard player == nil else { return }
    SpeechIO.configureAudioSession()
    // One second of 8 kHz mono silence as a WAV in memory.
    let sampleRate: UInt32 = 8000
    let samples = Data(count: Int(sampleRate) * 2)
    var wav = Data()
    func append<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
    wav.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count))
    wav.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
    append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
    wav.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count))
    wav.append(samples)
    do {
      let p = try AVAudioPlayer(data: wav)
      p.numberOfLoops = -1
      p.volume = 0
      p.play()
      player = p
    } catch {
      NSLog("[ClaudeLens] keepalive failed: \(error)")
    }
  }

  func stop() {
    player?.stop()
    player = nil
  }
}
