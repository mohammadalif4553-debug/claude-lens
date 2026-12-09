import AVFoundation
import Foundation
import Speech

/// Speech in and out through the glasses (they appear to iOS as a Bluetooth headset).
/// - Output: AVSpeechSynthesizer.
/// - Input: on-device SFSpeechRecognizer, with a short silence timeout to end each utterance.
@MainActor
final class SpeechIO {
  private let synthesizer = AVSpeechSynthesizer()
  private let synthDelegate = SynthDelegate()
  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private let engine = AVAudioEngine()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var silenceTimer: Timer?
  private var maxLengthTimer: Timer?
  private var latestTranscript = ""
  private var onUtterance: ((String) -> Void)?
  private(set) var isListening = false
  /// Called with partial text so the UI can show what's being heard.
  var onPartial: ((String) -> Void)?

  /// Seconds of silence that end an utterance.
  var silenceTimeout: TimeInterval = 1.3

  init() {
    synthesizer.delegate = synthDelegate
  }

  // MARK: - Audio session

  static func configureAudioSession() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: [.allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
      )
      try session.setActive(true)
    } catch {
      NSLog("[ClaudeLens] Audio session error: \(error)")
    }
  }

  static func requestPermissions() async -> Bool {
    let speechOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
      SFSpeechRecognizer.requestAuthorization { status in c.resume(returning: status == .authorized) }
    }
    let micOK = await AVAudioApplication.requestRecordPermission()
    return speechOK && micOK
  }

  // MARK: - Speaking

  func speak(_ text: String) async {
    let utterance = AVSpeechUtterance(string: text)
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
    utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      synthDelegate.setContinuation(c)
      synthesizer.speak(utterance)
    }
  }

  func stopSpeaking() {
    synthesizer.stopSpeaking(at: .immediate)
  }

  var isSpeaking: Bool { synthesizer.isSpeaking }

  // MARK: - Listening

  /// Starts listening; `handler` gets each finished utterance. Listening stops after each
  /// utterance, so call again to keep going.
  func listenOnce(_ handler: @escaping (String) -> Void) throws {
    stopListening()
    guard let recognizer, recognizer.isAvailable else {
      throw NSError(
        domain: "ClaudeLens", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Speech recognition isn't available right now."])
    }
    onUtterance = handler
    latestTranscript = ""

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    if recognizer.supportsOnDeviceRecognition {
      request.requiresOnDeviceRecognition = true
    }
    self.request = request

    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeTap(request))
    engine.prepare()
    try engine.start()
    isListening = true

    task = recognizer.recognitionTask(with: request, resultHandler: Self.makeResultHandler(self))

    // SFSpeechRecognizer stops around one minute; restart well before that.
    maxLengthTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.finishUtterance() }
    }
  }

  func stopListening() {
    silenceTimer?.invalidate()
    silenceTimer = nil
    maxLengthTimer?.invalidate()
    maxLengthTimer = nil
    if engine.isRunning {
      engine.stop()
    }
    engine.inputNode.removeTap(onBus: 0)
    request?.endAudio()
    task?.cancel()
    request = nil
    task = nil
    isListening = false
  }

  fileprivate func handle(text: String?, isFinal: Bool, failed: Bool) {
    guard isListening else { return }
    if let text, !text.isEmpty {
      latestTranscript = text
      onPartial?(text)
      silenceTimer?.invalidate()
      silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceTimeout, repeats: false) { [weak self] _ in
        Task { @MainActor in self?.finishUtterance() }
      }
    }
    if isFinal || failed {
      finishUtterance()
    }
  }

  private func finishUtterance() {
    guard isListening else { return }
    let text = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    let handler = onUtterance
    stopListening()
    handler?(text)
  }

  // Built outside the main actor: these closures run on audio / recognizer threads.
  nonisolated private static func makeTap(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
    nonisolated(unsafe) let request = request
    return { buffer, _ in request.append(buffer) }
  }

  nonisolated private static func makeResultHandler(_ owner: SpeechIO)
    -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void
  {
    return { [weak owner] result, error in
      let text = result?.bestTranscription.formattedString
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor in owner?.handle(text: text, isFinal: isFinal, failed: failed) }
    }
  }
}

private final class SynthDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Never>?

  func setContinuation(_ c: CheckedContinuation<Void, Never>) {
    lock.lock()
    let old = continuation
    continuation = c
    lock.unlock()
    old?.resume()
  }

  private func finish() {
    lock.lock()
    let c = continuation
    continuation = nil
    lock.unlock()
    c?.resume()
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finish() }
  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finish() }
}
