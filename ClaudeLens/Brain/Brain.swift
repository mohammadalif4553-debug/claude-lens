import Foundation

/// Picks the model for every request:
/// 1. Claude, if an Anthropic API key is set (optional, paid).
/// 2. Google Gemini, if a Gemini key is set (free tier from Google AI Studio).
/// 3. Apple's on-device model (free, offline, needs Apple Intelligence on iOS 27+), also used
///    as the fallback when Gemini is rate-limited or offline.
/// Same call shape as `ClaudeClient.send`, so the rest of the app doesn't care who answers.
actor Brain {
  enum Backend: Sendable { case claude, gemini, onDevice }

  private let claude = ClaudeClient()
  private let gemini = GeminiClient()
  private let local = OnDeviceModel()

  static func backend() async -> Backend {
    let keys = await AppSettings.keys()
    if !keys.anthropic.isEmpty { return .claude }
    if !keys.gemini.isEmpty { return .gemini }
    return .onDevice
  }

  var turnCount: Int {
    get async {
      switch await Self.backend() {
      case .claude: return await claude.turnCount
      case .gemini: return await gemini.turnCount
      case .onDevice: return await local.turnCount
      }
    }
  }

  func resetConversation() async {
    await claude.resetConversation()
    await gemini.resetConversation()
    await local.resetConversation()
  }

  func send(
    text: String,
    jpegImages: [Data],
    system: String,
    keepHistory: Bool,
    model: String? = nil,
    effort: String? = nil,
    maxTokens: Int = 4000
  ) async throws -> ClaudeClient.Reply {
    switch await Self.backend() {
    case .claude:
      return try await claude.send(
        text: text, jpegImages: jpegImages, system: system, keepHistory: keepHistory,
        model: model, effort: effort, maxTokens: maxTokens)
    case .gemini:
      let key = await AppSettings.keys().gemini
      let prompt = system.replacingOccurrences(of: "You are Claude, ", with: "You are ")
      do {
        let answer = try await gemini.send(
          text: text, jpegImages: jpegImages, system: prompt, keepHistory: keepHistory, key: key,
          maxTokens: maxTokens)
        return ClaudeClient.Reply(text: answer, refused: false)
      } catch {
        // Rate limit, outage or no internet: try the free on-device model before giving up.
        if let answer = try? await local.send(
          text: text, jpegImages: jpegImages, system: system, keepHistory: keepHistory)
        {
          return ClaudeClient.Reply(text: answer, refused: false)
        }
        throw error
      }
    case .onDevice:
      let answer = try await local.send(
        text: text, jpegImages: jpegImages, system: system, keepHistory: keepHistory)
      return ClaudeClient.Reply(text: answer, refused: false)
    }
  }
}
