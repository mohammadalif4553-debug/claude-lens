import CoreGraphics
import Foundation
import ImageIO
import Vision

#if canImport(FoundationModels)
@preconcurrency import FoundationModels
#endif

/// Free, offline answers from Apple's on-device foundation model (Apple Intelligence).
/// Images go in as attachments (iOS 27+), and any text in them is also read with Vision OCR
/// and added to the prompt, which helps a lot with worksheets and math.
actor OnDeviceModel {
  enum LocalError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
      switch self {
      case .unavailable(let why): return why
      }
    }
  }

  /// The on-device context window is small (about 4K tokens), so live conversations restart
  /// often. Stored as an opaque value so this type also compiles on older SDKs.
  private var savedTranscript: Any?
  private(set) var turnCount = 0

  func resetConversation() {
    savedTranscript = nil
    turnCount = 0
  }

  func send(text: String, jpegImages: [Data], system: String, keepHistory: Bool) async throws -> String {
    #if canImport(FoundationModels)
    guard #available(iOS 27.0, *) else {
      throw LocalError.unavailable(
        "Free mode needs iOS 27 with Apple Intelligence. Or add a Claude API key in Settings.")
    }
    try Self.checkAvailability()

    // The on-device model isn't Claude; keep the prompts honest and short.
    let instructions = system.replacingOccurrences(of: "You are Claude, ", with: "You are ")
      + " Keep answers brief: two to four spoken sentences unless solving problems."

    // Keep at most one image: each one uses a big share of the small context window.
    let images = jpegImages.suffix(1).compactMap(Self.cgImage(from:))
    var ocrText = ""
    for image in images {
      ocrText += Self.recognizeText(in: image)
    }
    var prompt = text
    if !ocrText.isEmpty {
      prompt += "\n\nText read from the image (may contain recognition errors):\n"
        + String(ocrText.prefix(1500))
    }

    if keepHistory, turnCount >= 4 { resetConversation() }
    let previous = keepHistory ? savedTranscript as? Transcript : nil

    let (answer, transcript) = try await Self.run(
      instructions: instructions, previous: previous, prompt: prompt, images: images)
    if keepHistory {
      savedTranscript = transcript
      turnCount += 1
    }
    return answer
    #else
    throw LocalError.unavailable("This build has no on-device model. Add a Claude API key in Settings.")
    #endif
  }

  #if canImport(FoundationModels)
  @available(iOS 27.0, *)
  private static func checkAvailability() throws {
    switch SystemLanguageModel.default.availability {
    case .available:
      return
    case .unavailable(.deviceNotEligible):
      throw LocalError.unavailable(
        "This iPhone can't run Apple Intelligence, so free mode won't work. Add a Claude API key in Settings.")
    case .unavailable(.appleIntelligenceNotEnabled):
      throw LocalError.unavailable(
        "Turn on Apple Intelligence in iPhone Settings, then try again.")
    case .unavailable(.modelNotReady):
      throw LocalError.unavailable(
        "Apple Intelligence is still downloading its model. Try again in a few minutes.")
    case .unavailable:
      throw LocalError.unavailable("The on-device model isn't available right now.")
    }
  }

  /// Runs one turn in a session created here, so the session never crosses actors.
  @available(iOS 27.0, *)
  nonisolated private static func run(
    instructions: String, previous: Transcript?, prompt: String, images: [CGImage]
  ) async throws -> (String, Transcript) {
    let session: LanguageModelSession
    if let previous {
      session = LanguageModelSession(transcript: previous)
    } else {
      session = LanguageModelSession(instructions: instructions)
    }
    let response: LanguageModelSession.Response<String>
    if let image = images.first {
      response = try await session.respond {
        prompt
        Attachment(image)
      }
    } else {
      response = try await session.respond(to: prompt)
    }
    return (response.content, session.transcript)
  }
  #endif

  // MARK: - Images

  static func cgImage(from jpeg: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  /// Reads printed or handwritten text with Vision, top to bottom.
  static func recognizeText(in image: CGImage) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return ""
    }
    let lines = (request.results ?? [])
      .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
      .compactMap { $0.topCandidates(1).first?.string }
    return lines.joined(separator: "\n")
  }
}
