import Foundation

/// Picks the model for every request: Claude when an Anthropic API key is set in Settings,
/// otherwise Apple's free on-device model (Apple Intelligence, iOS 27+). Same call shape as
/// `ClaudeClient.send`, so the rest of the app doesn't care which one answers.
actor Brain {
  private let claude = ClaudeClient()
  private let local = OnDeviceModel()

  static func usingClaude() async -> Bool {
    !(await AppSettings.snapshot().apiKey.isEmpty)
  }

  var turnCount: Int {
    get async {
      if await Self.usingClaude() { return await claude.turnCount }
      return await local.turnCount
    }
  }

  func resetConversation() async {
    await claude.resetConversation()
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
    if await Self.usingClaude() {
      return try await claude.send(
        text: text, jpegImages: jpegImages, system: system, keepHistory: keepHistory,
        model: model, effort: effort, maxTokens: maxTokens)
    }
    let answer = try await local.send(
      text: text, jpegImages: jpegImages, system: system, keepHistory: keepHistory)
    return ClaudeClient.Reply(text: answer, refused: false)
  }
}
