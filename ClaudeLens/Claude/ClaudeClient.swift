import Foundation

/// Minimal Claude Messages API client (raw HTTP; there is no official Swift SDK).
///
/// The conversation is append-only: assistant turns are stored exactly as the API
/// returned them (including thinking blocks), so replaying history keeps working
/// with models that check that earlier turns weren't edited.
actor ClaudeClient {
  struct Reply: Sendable {
    let text: String
    let refused: Bool
  }

  enum ClientError: LocalizedError {
    case missingAPIKey
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
      switch self {
      case .missingAPIKey: return "Add your Anthropic API key in Settings."
      case .http(let code, let body): return "Claude API error \(code): \(body.prefix(300))"
      case .badResponse: return "Couldn't read Claude's reply."
      }
    }
  }

  private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
  private let session: URLSession
  /// Raw JSON message objects, oldest first.
  private var history: [[String: Any]] = []

  init() {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 60
    session = URLSession(configuration: config)
  }

  func resetConversation() {
    history.removeAll()
  }

  var turnCount: Int { history.count / 2 }

  /// Sends one user turn (optional JPEG images + text) and returns Claude's text reply.
  /// - Parameter keepHistory: when false, this is a one-shot request (quick look).
  func send(
    text: String,
    jpegImages: [Data],
    system: String,
    keepHistory: Bool,
    model: String? = nil,
    effort: String? = nil,
    maxTokens: Int = 4000
  ) async throws -> Reply {
    let saved = await AppSettings.snapshot()
    let settings = AppSettings.Snapshot(
      apiKey: saved.apiKey, model: model ?? saved.model, effort: effort ?? saved.effort)
    guard !settings.apiKey.isEmpty else { throw ClientError.missingAPIKey }

    var content: [[String: Any]] = jpegImages.map { data in
      [
        "type": "image",
        "source": [
          "type": "base64",
          "media_type": "image/jpeg",
          "data": data.base64EncodedString(),
        ],
      ]
    }
    content.append(["type": "text", "text": text])
    let userMessage: [String: Any] = ["role": "user", "content": content]

    let messages = keepHistory ? history + [userMessage] : [userMessage]

    var body: [String: Any] = [
      "model": settings.model,
      "max_tokens": maxTokens,
      "system": system,
      "messages": messages,
      "output_config": ["effort": settings.effort],
    ]
    var betas: [String] = []
    if settings.model.hasPrefix("claude-opus-5") || settings.model.hasPrefix("claude-fable-5")
      || settings.model.hasPrefix("claude-sonnet-5-5")
    {
      // Re-run on a fallback model if a safety classifier declines.
      body["fallbacks"] = "default"
      betas.append("server-side-fallback-2026-07-01")
    }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue(settings.apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    if !betas.isEmpty {
      request.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ClientError.badResponse }
    guard http.statusCode == 200 else {
      throw ClientError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
    }
    guard
      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let blocks = json["content"] as? [[String: Any]]
    else { throw ClientError.badResponse }

    let stopReason = json["stop_reason"] as? String
    if stopReason == "refusal" {
      // Don't keep a refused turn in the conversation.
      return Reply(text: "Claude can't help with that one.", refused: true)
    }

    let text =
      blocks
      .filter { ($0["type"] as? String) == "text" }
      .compactMap { $0["text"] as? String }
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)

    if keepHistory {
      history.append(userMessage)
      // Echo the assistant content back unchanged on later turns.
      history.append(["role": "assistant", "content": blocks])
    }
    return Reply(text: text.isEmpty ? "I didn't catch anything to say about that." : text, refused: false)
  }
}
