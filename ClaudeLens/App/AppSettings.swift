import Foundation
import Observation
import Security

/// User settings. The API key lives in the Keychain; everything else in UserDefaults.
@Observable
@MainActor
final class AppSettings {
  static let shared = AppSettings()

  struct Snapshot: Sendable {
    let apiKey: String
    let model: String
    let effort: String
  }

  static let models = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
  static let efforts = ["low", "medium", "high"]

  var apiKey: String {
    didSet { Keychain.save(apiKey, account: "anthropic-api-key") }
  }
  /// Free Google Gemini key from aistudio.google.com (optional).
  var geminiKey: String {
    didSet { Keychain.save(geminiKey, account: "gemini-api-key") }
  }
  var model: String {
    didSet { UserDefaults.standard.set(model, forKey: "model") }
  }
  var effort: String {
    didSet { UserDefaults.standard.set(effort, forKey: "effort") }
  }
  /// Seconds between camera frames kept for the live session.
  var liveFrameInterval: Double {
    didSet { UserDefaults.standard.set(liveFrameInterval, forKey: "liveFrameInterval") }
  }
  /// Gesture sensitivity, 0 (strict) ... 1 (loose).
  var gestureSensitivity: Double {
    didSet { UserDefaults.standard.set(gestureSensitivity, forKey: "gestureSensitivity") }
  }
  var useGlassesButtons: Bool {
    didSet { UserDefaults.standard.set(useGlassesButtons, forKey: "useGlassesButtons") }
  }
  /// Claude model used for live translation (fastest by default).
  var translationModel: String {
    didSet { UserDefaults.standard.set(translationModel, forKey: "translationModel") }
  }
  /// WhisperKit model name; empty = the recommended model for this iPhone.
  var whisperModel: String {
    didSet { UserDefaults.standard.set(whisperModel, forKey: "whisperModel") }
  }
  var showGestureDebug: Bool {
    didSet { UserDefaults.standard.set(showGestureDebug, forKey: "showGestureDebug") }
  }

  private init() {
    let d = UserDefaults.standard
    apiKey = Keychain.load(account: "anthropic-api-key") ?? ""
    geminiKey = Keychain.load(account: "gemini-api-key") ?? ""
    model = d.string(forKey: "model") ?? "claude-opus-5-5"
    effort = d.string(forKey: "effort") ?? "low"
    liveFrameInterval = d.object(forKey: "liveFrameInterval") as? Double ?? 1.0
    gestureSensitivity = d.object(forKey: "gestureSensitivity") as? Double ?? 0.5
    useGlassesButtons = d.bool(forKey: "useGlassesButtons")
    translationModel = d.string(forKey: "translationModel") ?? "claude-haiku-5-5"
    whisperModel = d.string(forKey: "whisperModel") ?? ""
    showGestureDebug = d.object(forKey: "showGestureDebug") as? Bool ?? true
  }

  static func keys() -> (anthropic: String, gemini: String) {
    (
      shared.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
      shared.geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  static func snapshot() -> Snapshot {
    Snapshot(apiKey: shared.apiKey.trimmingCharacters(in: .whitespacesAndNewlines), model: shared.model, effort: shared.effort)
  }
}

enum Keychain {
  static func save(_ value: String, account: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(add as CFDictionary, nil)
  }

  static func load(account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}
