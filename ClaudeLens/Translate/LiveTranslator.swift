@preconcurrency import AVFoundation
import Foundation
import NaturalLanguage
import Observation
@preconcurrency import Translation
@preconcurrency import WhisperKit

/// Live translation: listens through the glasses mic, transcribes any language on-device with
/// WhisperKit, and speaks an English translation of each phrase as soon as the speaker pauses.
///
/// Speed comes from: streaming on-device speech-to-text, translating per phrase (not per
/// sentence), Apple's offline translation when the language pack is installed, and a fast
/// Claude model for everything else. English speech is skipped.
@Observable
@MainActor
final class LiveTranslator {
  enum Status: Equatable {
    case off
    case loadingModel(String)
    case listening
    case failed(String)
  }

  struct Line: Identifiable, Equatable {
    let id = UUID()
    let language: String
    let original: String
    let english: String
    let engine: String
    let latency: TimeInterval
  }

  private(set) var status: Status = .off
  private(set) var heardText = ""
  private(set) var lines: [Line] = []

  var isOn: Bool { status != .off && !isFailed }
  private var isFailed: Bool { if case .failed = status { return true } else { return false } }

  @ObservationIgnored private var whisper: WhisperKit?
  @ObservationIgnored private var stream: AudioStreamTranscriber?
  @ObservationIgnored private var streamTask: Task<Void, Never>?
  @ObservationIgnored private var pauseTimer: Timer?
  @ObservationIgnored private var lastChangeTime = Date()
  /// Normalized texts already translated, so confirmed segments don't repeat.
  @ObservationIgnored private var handled: [String] = []
  @ObservationIgnored private let claude = ClaudeClient()
  @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
  @ObservationIgnored private var queue: [String] = []
  @ObservationIgnored private var translating = false
  /// Apple translation sessions per source language (iOS 26+), created on demand.

  /// Silence after which the current phrase is translated without waiting for confirmation.
  var pauseToTranslate: TimeInterval = 0.6

  // MARK: - Start / stop

  func start() {
    guard !isOn else { return }
    handled.removeAll()
    lines.removeAll()
    heardText = ""
    streamTask = Task { [weak self] in
      await self?.run()
    }
  }

  func stop() {
    streamTask?.cancel()
    streamTask = nil
    pauseTimer?.invalidate()
    pauseTimer = nil
    let stream = self.stream
    Task { await stream?.stopStreamTranscription() }
    self.stream = nil
    synthesizer.stopSpeaking(at: .immediate)
    queue.removeAll()
    status = .off
  }

  private func run() async {
    do {
      if whisper == nil {
        status = .loadingModel("Getting the speech model ready (first time downloads ~600 MB–1.5 GB)…")
        let config = WhisperKitConfig(
          model: AppSettings.shared.whisperModel.isEmpty ? nil : AppSettings.shared.whisperModel,
          verbose: false,
          prewarm: true,
          load: true,
          download: true
        )
        whisper = try await WhisperKit(config)
      }
      guard let whisper, let tokenizer = whisper.tokenizer else {
        status = .failed("The speech model didn't load.")
        return
      }
      // language: nil + detectLanguage lets Whisper handle any language it hears.
      let options = DecodingOptions(
        task: .transcribe,
        language: nil,
        temperature: 0,
        usePrefillPrompt: false,
        detectLanguage: true,
        skipSpecialTokens: true,
        withoutTimestamps: false
      )
      let transcriber = AudioStreamTranscriber(
        audioEncoder: whisper.audioEncoder,
        featureExtractor: whisper.featureExtractor,
        segmentSeeker: whisper.segmentSeeker,
        textDecoder: whisper.textDecoder,
        tokenizer: tokenizer,
        audioProcessor: whisper.audioProcessor,
        decodingOptions: options,
        requiredSegmentsForConfirmation: 1,
        silenceThreshold: 0.3,
        useVAD: true
      ) { [weak self] _, newState in
        let confirmed = newState.confirmedSegments.map(\.text)
        let unconfirmed = newState.unconfirmedSegments.map(\.text)
        Task { @MainActor in self?.update(confirmed: confirmed, unconfirmed: unconfirmed) }
      }
      stream = transcriber
      status = .listening
      startPauseTimer()
      try await transcriber.startStreamTranscription()
    } catch {
      if !Task.isCancelled { status = .failed(error.localizedDescription) }
    }
  }

  // MARK: - Phrase handling

  private func update(confirmed: [String], unconfirmed: [String]) {
    guard isOn else { return }
    let current = unconfirmed.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    if current != heardText {
      heardText = current
      lastChangeTime = Date()
    }
    // Confirmed segments are final: translate any we haven't already done.
    for text in confirmed { enqueue(text) }
  }

  private func startPauseTimer() {
    pauseTimer?.invalidate()
    pauseTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.checkPause() }
    }
  }

  /// When the speaker pauses, translate what's been heard so far instead of waiting for
  /// Whisper to confirm it.
  private func checkPause() {
    guard isOn, !heardText.isEmpty, Date().timeIntervalSince(lastChangeTime) >= pauseToTranslate else { return }
    enqueue(heardText)
    heardText = ""
  }

  private func enqueue(_ raw: String) {
    let text = Self.clean(raw)
    guard text.count >= 2 else { return }
    let key = Self.normalize(text)
    if handled.contains(where: { Self.similar($0, key) }) { return }
    handled.append(key)
    if handled.count > 60 { handled.removeFirst(handled.count - 60) }
    queue.append(text)
    pump()
  }

  private func pump() {
    guard !translating, !queue.isEmpty else { return }
    translating = true
    let text = queue.removeFirst()
    Task {
      defer {
        self.translating = false
        self.pump()
      }
      await self.translateAndSpeak(text)
    }
  }

  private func translateAndSpeak(_ text: String) async {
    let started = Date()
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    let lang = recognizer.dominantLanguage
    // Skip English (including our own translations picked up by the mic).
    if lang == .english || lang == nil { return }
    let code = lang!.rawValue

    var english: String?
    var engine = "Claude"
    if #available(iOS 26.0, *) {
      if let fast = await appleTranslate(text, from: code) {
        english = fast
        engine = "Apple (offline)"
      }
    }
    if english == nil {
      english = await claudeTranslate(text)
    }
    guard isOn, let english, !english.isEmpty else { return }

    let line = Line(
      language: Locale.current.localizedString(forLanguageCode: code) ?? code,
      original: text, english: english, engine: engine,
      latency: Date().timeIntervalSince(started))
    lines.insert(line, at: 0)
    if lines.count > 30 { lines.removeLast() }

    let utterance = AVSpeechUtterance(string: english)
    utterance.voice = Self.bestEnglishVoice
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.12
    utterance.preUtteranceDelay = 0
    synthesizer.speak(utterance)
  }

  @available(iOS 26.0, *)
  private func appleTranslate(_ text: String, from code: String) async -> String? {
    let source = Locale.Language(identifier: code)
    let target = Locale.Language(identifier: "en")
    let status = await LanguageAvailability().status(from: source, to: target)
    guard status == .installed else { return nil }
    return await Self.runAppleTranslation(text, source: source, target: target)
  }

  /// Runs off the main actor with a session created here, so the non-Sendable session never
  /// crosses an isolation boundary.
  @available(iOS 26.0, *)
  nonisolated private static func runAppleTranslation(
    _ text: String, source: Locale.Language, target: Locale.Language
  ) async -> String? {
    let session = TranslationSession(installedSource: source, target: target)
    do {
      return try await session.translate(text).targetText
    } catch {
      return nil
    }
  }

  private func claudeTranslate(_ text: String) async -> String? {
    let system = """
      You translate live speech overheard through smart glasses into natural spoken English. \
      The input is one phrase from a speech-to-text system, so it may be cut off mid-sentence or \
      have recognition errors; translate what's there as naturally as possible. Reply with the \
      English translation only: no quotes, notes, or explanations. If it is already English, \
      reply with an empty message.
      """
    do {
      let reply = try await claude.send(
        text: text, jpegImages: [], system: system, keepHistory: false,
        model: AppSettings.shared.translationModel, effort: "low", maxTokens: 400)
      return reply.refused ? nil : reply.text
    } catch {
      return nil
    }
  }

  // MARK: - Helpers

  private static let bestEnglishVoice: AVSpeechSynthesisVoice? = {
    let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
    return english.first { $0.quality == .premium }
      ?? english.first { $0.quality == .enhanced }
      ?? AVSpeechSynthesisVoice(language: "en-US")
  }()

  /// Removes Whisper's bracketed non-speech tags like [Music] or (laughs).
  private static func clean(_ s: String) -> String {
    s.replacingOccurrences(of: "\\[[^\\]]*\\]|\\([^)]*\\)|<\\|[^>]*\\|>", with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func normalize(_ s: String) -> String {
    s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
  }

  /// True when two phrases are mostly the same words (a confirmed segment that matches a
  /// phrase we already translated at a pause).
  private static func similar(_ a: String, _ b: String) -> Bool {
    if a == b { return true }
    if min(a.count, b.count) >= 12, a.contains(b) || b.contains(a) { return true }
    let wa = Set(a.split(separator: " ")), wb = Set(b.split(separator: " "))
    guard !wa.isEmpty, !wb.isEmpty else { return false }
    let overlap = Double(wa.intersection(wb).count) / Double(min(wa.count, wb.count))
    return overlap >= 0.75
  }
}
