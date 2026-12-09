import Foundation

/// Google Gemini API client (free tier from Google AI Studio). Raw REST, like ClaudeClient.
/// Free-tier requests may be used by Google to improve its products.
actor GeminiClient {
  enum GeminiError: LocalizedError {
    case missingKey
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
      switch self {
      case .missingKey: return "Add a Gemini API key in Settings."
      case .http(let code, let body): return "Gemini error \(code): \(body.prefix(300))"
      case .badResponse: return "Couldn't read Gemini's reply."
      }
    }

    /// Worth trying a smaller model or the on-device model instead.
    var isRetryable: Bool {
      switch self {
      case .http(let code, _): return code == 429 || code >= 500 || code == 404
      case .badResponse: return true
      case .missingKey: return false
      }
    }
  }

  /// Best free vision model first, then a lighter one with more free quota.
  static let models = ["gemini-3.8-flash", "gemini-3.5-flash-lite"]

  private let session: URLSession
  private var history: [[String: Any]] = []

  init() {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 45
    session = URLSession(configuration: config)
  }

  var turnCount: Int { history.count / 2 }

  func resetConversation() { history.removeAll() }

  func send(
    text: String, jpegImages: [Data], system: String, keepHistory: Bool, key: String,
    maxTokens: Int
  ) async throws -> String {
    guard !key.isEmpty else { throw GeminiError.missingKey }
    var parts: [[String: Any]] = jpegImages.map {
      ["inline_data": ["mime_type": "image/jpeg", "data": $0.base64EncodedString()]]
    }
    parts.append(["text": text])
    let userTurn: [String: Any] = ["role": "user", "parts": parts]

    var lastError: Error = GeminiError.badResponse
    for model in Self.models {
      do {
        let reply = try await request(
          model: model, system: system, contents: (keepHistory ? history : []) + [userTurn],
          key: key, maxTokens: maxTokens)
        if keepHistory {
          // Keep only the text of past turns so history stays small.
          history.append(["role": "user", "parts": [["text": text]]])
          history.append(["role": "model", "parts": [["text": reply]]])
        }
        return reply
      } catch let error as GeminiError where error.isRetryable {
        lastError = error
        continue
      }
    }
    throw lastError
  }

  private func request(
    model: String, system: String, contents: [[String: Any]], key: String, maxTokens: Int
  ) async throws -> String {
    let url = URL(
      string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
    let body: [String: Any] = [
      "system_instruction": ["parts": [["text": system]]],
      "contents": contents,
      "generationConfig": ["maxOutputTokens": maxTokens],
    ]
    req.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await session.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      throw GeminiError.http(status, String(data: data, encoding: .utf8) ?? "")
    }
    guard
      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let candidates = json["candidates"] as? [[String: Any]],
      let content = candidates.first?["content"] as? [String: Any],
      let parts = content["parts"] as? [[String: Any]]
    else { throw GeminiError.badResponse }
    let text = parts
      .filter { ($0["thought"] as? Bool) != true }
      .compactMap { $0["text"] as? String }
      .joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw GeminiError.badResponse }
    return text
  }
}
