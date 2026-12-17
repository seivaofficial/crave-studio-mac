import Darwin
import Foundation

umask(0o077)
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }
let outbox = Delivery(path: dir.appendingPathComponent("delivery.json"))
let raw: JSONObject = [
  "run_id": UUID().uuidString, "ticket": UUID().uuidString, "kind": "reel", "stage": "text",
  "content": "Задание",
]
let job = try Job(raw)

func expect(_ failure: Failure, _ run: () throws -> Void) throws {
  do {
    try run()
    fatalError("error expected")
  } catch let e as Failure { precondition(e == failure) }
}
var n = 0
let issue = try outbox.attempt(job) {
  n += 1
  return ["answer": "Готово", "untrusted": "ignore", "api_key": "never"]
}
precondition(issue == nil && n == 1)
let fs = try FileManager.default.attributesOfItem(atPath: outbox.path.path)
precondition((fs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
try expect(.cabinet) { try outbox.flush { _ in throw Failure.cabinet } }
try expect(.cabinet) { try outbox.flush { _ in ["received": false] } }
try expect(.disk) {
  _ = try outbox.attempt(job) {
    n += 1
    return [:]
  }
}
try Delivery(path: outbox.path).flush { data in
  precondition(data["answer"] as? String == "Готово" && data["ticket"] as? String == job.ticket)
  precondition(data["untrusted"] == nil && data["api_key"] == nil)
  return ["received": true]
}
let sent = try outbox.flush { _ in fatalError() }
precondition(!sent && n == 1)
let failed = try outbox.attempt(job) {
  let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: outbox.path)) as! JSONObject
  precondition(saved["error"] as? String == "interrupted")
  throw Failure.network
}
precondition(failed == .network)
try outbox.flush { msg in
  precondition(msg["error"] as? String == "network")
  return ["received": true]
}
var altered = raw
altered["agent"] = "foreign"
try expect(.format) { _ = try Job(altered) }
for role in EditorialAgent.allCases {
  altered["agent"] = role.rawValue
  let textJob = try Job(altered)
  precondition(textJob.agent == role)
}
altered["stage"] = "image"
try expect(.format) { _ = try Job(altered) }
altered = raw
altered["stage"] = "shell"
try expect(.format) { _ = try Job(altered) }
let region = Data(#"{"error":{"code":"unsupported_country_region_territory"}}"#.utf8)
try expect(.region) { _ = try Provider.decode(status: 403, bytes: region, probe: true) }
try expect(.quota) { _ = try Provider.decode(status: 429, bytes: Data(), probe: false) }
try expect(.invalid) { _ = try Provider.decode(status: 401, bytes: Data(), probe: false) }
_ = try Provider.decode(status: 401, bytes: Data(), probe: true)
try expect(.model) { _ = try Provider.permissions(["data": [["id": "other"]]]) }
let textOnly = try Provider.permissions(["data": [["id": Settings.textModel]]])
let both = try Provider.permissions([
  "data": [["id": Settings.textModel], ["id": "gpt-image-2.5-flare"]]
])
precondition(textOnly.isEmpty && both == [.flare])
let detailed = try Provider.permissions([
  "data": [["id": Settings.textModel], ["id": "gpt-image-2.6-sunburst"], ["id": "extra-model"]]
])
precondition(detailed == [.sunburst, .sunburstCover])
altered = raw
altered["image_preset"] = "unapproved"
try expect(.format) { _ = try Job(altered) }
altered["image_preset"] = "sunburst"
let high = try Job(altered)
precondition(high.preset.model == "gpt-image-2.6-sunburst")
precondition(high.imageQuality == "high" && job.imageQuality == "medium")
altered["image_preset"] = "sunburst_cover"
let textTask = try Job(altered)
precondition(textTask.imageIndex == nil)
altered["stage"] = "image"
try expect(.format) { _ = try Job(altered) }
for idx in [-1, 3, 10] {
  altered["image_index"] = idx
  try expect(.format) { _ = try Job(altered) }
}
altered["image_index"] = false
try expect(.format) { _ = try Job(altered) }
for kind in ["reel", "carousel"] {
  altered["kind"] = kind
  for idx in 0...2 {
    altered["image_index"] = idx
    let frame = try Job(altered)
    precondition(frame.preset.model == high.preset.model)
    precondition(frame.imageQuality == (idx == 0 ? "max" : "high"))
  }
}
altered["kind"] = "post"
altered["image_index"] = 0
try expect(.format) { _ = try Job(altered) }
try expect(.invalid) { _ = try Provider.validate("not a key") }
try expect(.network) {
  _ = try Provider.completedResponse(Data(#"data: {"type":"response.created"}"#.utf8))
}
let event = Data(#"data: {"type":"response.completed","response":{"status":"completed"}}"#.utf8)
let complete = try Provider.completedResponse(event)
precondition(complete["status"] as? String == "completed")
print(
  "Mac checks passed. Private outbox, relaunch, single generation, protocol, models and failures.")

guard CommandLine.arguments.count == 2, Settings.valid(CommandLine.arguments[1]) else {
  fputs("Queue must be https://host[:port] or http://127.0.0.1:port without a path.\n", stderr)
  exit(1)
}
for url in [
  "http://example.org", "https://alice@example.org", "https://host/path",
  "http://127.0.0.1.evil.example", "https://host#fragment", "http://[::1]",
  "https://example.org?redirect=1", "https://example.org:65536",
] {
  precondition(!Settings.valid(url))
}
precondition(Settings.valid("https://queue.example.org:443"))
precondition(Settings.valid("http://127.0.0.1:8765", localOnly: true))
precondition(!Settings.valid("https://example.org", localOnly: true))
altered = raw
altered["content"] = String(repeating: "x", count: 32_001)
try expect(.format) { _ = try Job(altered) }
