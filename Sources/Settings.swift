import CryptoKit
import Foundation

// The queue can send content. It can never choose a host, API key, executable or arbitrary model.
enum Settings {
  static let demo = CommandLine.arguments.dropFirst().first == "--demo"
  static let origin = Bundle.main.object(forInfoDictionaryKey: "QueueOrigin") as? String ?? ""
  static let images = Bundle.main.object(forInfoDictionaryKey: "EnableImages") as? Bool ?? false
  static let textModel = "gpt-6.2-sol"
  static let scope = SHA256.hash(data: Data(origin.utf8)).prefix(12)
    .map { String(format: "%02x", $0) }.joined()

  static func valid(_ value: String, localOnly: Bool = false) -> Bool {
    guard let parts = URLComponents(string: value),
      let host = parts.host, !host.isEmpty,
      parts.port.map({ (1...65535).contains($0) }) ?? true,
      host.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z"#, options: .regularExpression) != nil
    else { return false }
    let port = parts.port.map { ":\($0)" } ?? ""
    if host == "127.0.0.1" && value == "http://127.0.0.1" + port { return true }
    return !localOnly && value == "https://" + host + port
  }

  static func checkDemo() throws {
    // Test the same poll, job validation, outbox and acknowledgement code as the app.
    // The local harness supplies a disposable device secret via stdin. Never touch Keychain.
    guard CommandLine.arguments.count == 3, valid(CommandLine.arguments[2], localOnly: true),
      let token = readLine(), Provider.supportsTeam
    else { throw Failure.format }
    let response = try Cabinet.post(
      .poll, token: token,
      payload: [
        "status": "ready", "images": false, "observe": false, "editorial_team": true,
        "editorial_revision": true, "image_presets": [String](),
      ])
    guard let raw = response["job"] as? JSONObject else { throw Failure.cabinet }
    let job = try Job(raw)
    guard job.stage == "text" else { throw Failure.format }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let outbox = Delivery(path: tmp.appendingPathComponent("delivery.json"))
    let failure = try outbox.attempt(job) {
      let result = ["title": "Демо без API", "body": "Swift получил задачу: " + job.content]
      let json = try JSONSerialization.data(withJSONObject: result)
      return ["answer": String(decoding: json, as: UTF8.self)]
    }
    guard failure == nil else { throw Failure.format }
    try outbox.flush { try Cabinet.post(.result, token: token, payload: $0) }
  }
}
