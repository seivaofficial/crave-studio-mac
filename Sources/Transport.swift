import Darwin
import Foundation

typealias JSONObject = [String: Any]

enum Storage {
  static let directory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Crave Studio Mac", isDirectory: true)
    .appendingPathComponent(Settings.scope, isDirectory: true)
  static let outbox = directory.appendingPathComponent("delivery.json")

  static func expireDraft() {
    let file = directory.appendingPathComponent("recent-draft.json")
    if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate,
      date.timeIntervalSinceNow < -86400
    {
      try? FileManager.default.removeItem(at: file)
    }
  }
  static func prepare() throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

}

// Only these exact model / quality pairs can be requested by the cabinet.
enum ImagePreset: String, CaseIterable {
  case flare, sunburst, sunburst25
  case sunburstCover = "sunburst_cover"
  var model: String {
    switch self {
    case .flare: return "gpt-image-2.5-flare"
    case .sunburst, .sunburstCover: return "gpt-image-2.6-sunburst"
    case .sunburst25: return "gpt-image-2.5-sunburst"
    }
  }
}

enum EditorialAgent: String, CaseIterable {
  case scout, analyst, writer, editor, checker
  var label: String {
    switch self {
    case .scout: return "1/5 · Выбираю тему"
    case .analyst: return "2/5 · Разбираю источники"
    case .writer: return "3/5 · Хук и удержание"
    case .editor: return "4/5 · Редактирую выпуск"
    case .checker: return "5/5 · Проверяю утверждения"
    }
  }
}

enum Provider {
  private static let config: JSONObject = {
    guard let url = Bundle.main.url(forResource: "Editorial", withExtension: "json"),
      let data = try? Data(contentsOf: url),
      let obj = try? JSONSerialization.jsonObject(with: data) as? JSONObject
    else { return [:] }
    return obj
  }()
  private static let agents = config["agents"] as? [String: JSONObject] ?? [:]
  static var supportsTeam: Bool {
    EditorialAgent.allCases.allSatisfy { agents[$0.rawValue] != nil }
  }
  // Keep the provider on the normal system route. Force TCP to avoid stalled
  // HTTP/3 requests. Neither credentials nor editorial data are command arguments.
  private enum Endpoint: String { case models, responses, pictures = "images/generations" }
  private static func request(_ endpoint: Endpoint, key: String?, payload: JSONObject? = nil) throws
    -> JSONObject
  {
    let process = Process()
    let stdout = Pipe()
    let stdin = Pipe()
    var configLines = ""
    if let key {
      guard key.range(of: #"\Ask-[a-zA-Z0-9._-]{13,509}\z"#, options: .regularExpression) != nil
      else {
        throw Failure.invalid
      }
      configLines += "header = \"Authorization: Bearer \(key)\"\n"
    }
    if let payload {
      let body = try JSONSerialization.data(
        withJSONObject: payload, options: [.withoutEscapingSlashes])
      let escaped = String(decoding: body, as: UTF8.self).replacingOccurrences(
        of: "\\", with: "\\\\"
      ).replacingOccurrences(of: "\"", with: "\\\"")
      configLines += "header = \"Content-Type: application/json\"\ndata-binary = \"\(escaped)\"\n"
    }
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    process.arguments = [
      "-q", "--http1.1", "--silent", "--proto", "=https", "--connect-timeout", "15",
      "--max-time", endpoint == .models ? "20" : (endpoint == .responses ? "300" : "540"),
      "--keepalive-time", "10", "--max-filesize", "16000000", "--config", "-", "--write-out",
      "\n%{http_code}",
      "https://api.openai.com/v1/" + endpoint.rawValue,
    ]
    process.environment = ["PATH": "/usr/bin:/bin"]
    process.standardOutput = stdout
    process.standardInput = stdin
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { throw Failure.network }
    try? stdin.fileHandleForWriting.write(contentsOf: Data(configLines.utf8))
    try? stdin.fileHandleForWriting.close()
    let reply = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard reply.count >= 4, let status = Int(String(decoding: reply.suffix(3), as: UTF8.self)),
      status > 0
    else {
      throw Failure.network
    }
    let bytes = Data(reply.dropLast(4))
    if endpoint == .responses && status == 200 && !bytes.starts(with: [123]) {
      return try completedResponse(bytes)
    }
    guard process.terminationStatus == 0 else { throw Failure.network }
    return try decode(status: status, bytes: bytes, probe: endpoint == .models && key == nil)
  }
  static func completedResponse(_ bytes: Data) throws -> JSONObject {
    // Only the final event contains the validated output and usage. Never submit
    // partial JSON, and never retry a paid POST when the stream is interrupted.
    for line in bytes.split(separator: 10).reversed() where line.starts(with: "data:".utf8) {
      guard
        let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5))) as? JSONObject
      else { continue }
      if event["type"] as? String == "response.completed",
        let response = event["response"] as? JSONObject
      {
        return response
      }
      if ["response.incomplete", "response.failed", "error"].contains(
        event["type"] as? String ?? "")
      {
        throw Failure.api
      }
    }
    throw Failure.network
  }

  private static func receipt(
    _ job: Job, _ data: JSONObject, _ model: String, answer: String? = nil
  ) {
    // Private usage ledger. Retain the last draft briefly in case validation on
    // the server fails. Never store headers, input prompts or provider keys here.
    let folder = Storage.directory.appendingPathComponent("receipts").appendingPathComponent(
      job.run)
    do {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      var record = job.address
      record["model"] = model
      record["stage"] = job.stage
      if let agent = job.agent { record["agent"] = agent.rawValue }
      if job.stage == "image" {
        record["quality"] = job.imageQuality
        record["image_index"] = job.imageIndex
      }
      record["at"] = ISO8601DateFormatter().string(from: Date())
      record["usage"] = data["usage"] as? JSONObject ?? [:]
      // Each accepted provider response gets its own receipt.
      try JSONSerialization.data(withJSONObject: record).write(
        to: folder.appendingPathComponent(job.ticket + ".json"), options: .atomic)
      if let answer, !answer.isEmpty {
        try Data(answer.utf8).write(
          to: Storage.directory.appendingPathComponent("recent-draft.json"), options: .atomic)
      }
    } catch { /* delivery of a paid response takes priority over local accounting */  }
  }

  static func decode(status: Int, bytes: Data, probe: Bool) throws -> JSONObject {
    let body = (try? JSONSerialization.jsonObject(with: bytes)) as? JSONObject ?? [:]
    if (body["error"] as? JSONObject)?["code"] as? String == "unsupported_country_region_territory"
    {
      throw Failure.region
    }
    if probe && status == 401 { return [:] }
    switch status {
    case 200...299: return body
    case 401, 403: throw Failure.invalid
    case 429: throw Failure.quota
    default: throw Failure.api
    }
  }
  static func validate(_ key: String) throws -> [ImagePreset] {
    guard key.range(of: "^sk-[a-zA-Z0-9._-]{13,509}$", options: .regularExpression) != nil else {
      throw Failure.invalid
    }
    _ = try request(.models, key: nil)
    return try permissions(request(.models, key: key))
  }
  static func permissions(_ result: JSONObject) throws -> [ImagePreset] {
    let models = result["data"] as? [JSONObject] ?? []
    let ids = Set(models.compactMap { $0["id"] as? String })
    guard ids.contains(Settings.textModel) else { throw Failure.model }
    return ImagePreset.allCases.filter { ids.contains($0.model) }  // intersect with local settings in Worker
  }
  static func perform(_ job: Job, key: String) throws -> JSONObject {
    guard !Settings.demo else { throw Failure.format }
    if job.stage == "text" {
      // Only a named policy bundled in the signed app can select the role or its budget.
      let policy: JSONObject
      if let agent = job.agent {
        guard let entry = agents[agent.rawValue] else { throw Failure.format }
        policy = entry
      } else {
        policy = config
      }
      let limit = policy["limit"] as? Int ?? 4000
      guard let instructions = policy["instructions"] as? String,
        let schema = policy["schema"] as? JSONObject, (1...4000).contains(limit),
        !instructions.isEmpty, job.content.utf8.count <= 32_000
      else { throw Failure.format }
      let body: JSONObject = [
        "model": Settings.textModel, "store": false, "stream": true, "max_output_tokens": limit,
        "reasoning": ["effort": "low"], "instructions": instructions, "input": job.content,
        "text": [
          "format": [
            "type": "json_schema", "name": "editorial_" + (job.agent?.rawValue ?? "draft"),
            "strict": true, "schema": schema,
          ]
        ],
      ]
      let data = try request(.responses, key: key, payload: body)
      guard data["status"] as? String == "completed", let messages = data["output"] as? [JSONObject]
      else { throw Failure.format }
      let answer = messages.filter { $0["type"] as? String == "message" }.flatMap {
        $0["content"] as? [JSONObject] ?? []
      }.filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }
        .joined()
      guard !answer.isEmpty, answer.count < 50000, !answer.contains(key) else {
        throw Failure.format
      }
      receipt(
        job, data, Settings.textModel,
        answer: job.agent == nil || job.agent == .editor ? answer : nil)
      let usage = data["usage"] as? JSONObject
      let details = usage?["input_tokens_details"] as? JSONObject
      var result: JSONObject = [
        "answer": answer, "input_tokens": usage?["input_tokens"] as? Int ?? 0,
        "output_tokens": usage?["output_tokens"] as? Int ?? 0,
      ]
      for field in ["cached_tokens", "cache_write_tokens"] {
        if let n = details?[field] as? Int, n > 0 { result[field] = n }
      }
      return result
    }
    guard Settings.images, job.stage == "image", job.content.count < 5000 else {
      throw Failure.format
    }
    let body: JSONObject = [
      "model": job.preset.model, "prompt": job.content, "n": 1,
      "size": job.kind == "reel" ? "1152x2048" : "1024x1280", "quality": job.imageQuality,
      "output_format": "jpeg",
    ]
    let data = try request(.pictures, key: key, payload: body)
    receipt(job, data, job.preset.model)
    guard let first = (data["data"] as? [JSONObject])?.first,
      let jpeg = first["b64_json"] as? String,
      jpeg.utf8.count <= 11_200_000, jpeg.hasPrefix("/9j/")
    else { throw Failure.format }
    let usage = data["usage"] as? JSONObject
    return [
      "image": jpeg, "input_tokens": usage?["input_tokens"] as? Int ?? 0,
      "output_tokens": usage?["output_tokens"] as? Int ?? 0,
    ]
  }
}

struct Job {
  let run: String
  let ticket: String
  let kind: String
  let stage: String
  let agent: EditorialAgent?
  let content: String
  let preset: ImagePreset
  let imageIndex: Int?
  var imageQuality: String {
    if preset == .sunburstCover && imageIndex == 0 { return "max" }
    return preset == .flare ? "medium" : "high"
  }
  var address: JSONObject { ["run_id": run, "ticket": ticket] }
  init(_ payload: JSONObject) throws {
    guard let id = payload["run_id"] as? String, UUID(uuidString: id) != nil,
      let claim = payload["ticket"] as? String, UUID(uuidString: claim) != nil,
      let format = payload["kind"] as? String, ["reel", "carousel", "post"].contains(format),
      let step = payload["stage"] as? String, ["text", "image"].contains(step),
      let content = payload["content"] as? String, !content.isEmpty, content.utf8.count <= 32000
    else { throw Failure.format }
    if let value = payload["agent"], !(value is NSNull) {
      guard step == "text", let name = value as? String,
        let role = EditorialAgent(rawValue: name)
      else { throw Failure.format }
      agent = role
    } else {
      agent = nil
    }
    if let name = payload["image_preset"] {
      guard let label = name as? String, let allowed = ImagePreset(rawValue: label) else {
        throw Failure.format
      }
      preset = allowed
    } else {
      preset = .flare
    }
    imageIndex = step == "image" ? payload["image_index"] as? Int : nil
    if preset == .sunburstCover {
      guard format == "reel" || format == "carousel" else { throw Failure.format }
      // Never assume a missing position is a paid Max cover.
      if step == "image" {
        guard let imageIndex, (0...2).contains(imageIndex),
          let number = payload["image_index"] as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID()
        else { throw Failure.format }
      }
    }
    run = id
    ticket = claim
    kind = format
    stage = step
    self.content = content
  }
}

enum Cabinet {
  enum Endpoint: String { case poll, result }
  // Normal system route. Only the local example may use HTTP.
  private static func send(_ endpoint: Endpoint, token: String, body: URL) throws -> (
    Int, Data
  ) {
    let process = Process()
    let stdout = Pipe()
    let stdin = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    let base = Settings.demo ? CommandLine.arguments[2] : Settings.origin
    guard Settings.valid(base, localOnly: Settings.demo) else { throw Failure.cabinet }
    let scheme = base.hasPrefix("https://") ? "=https" : "=http"
    var args = [
      "-q", "--http1.1", "--silent", "--proto", scheme, "--connect-timeout", "7", "--max-time",
      endpoint == .result ? "90" : "18", "--max-filesize", "320000", "--header", "@-", "--header",
      "Content-Type: application/json", "--data-binary", "@" + body.path, "--write-out",
      "\n%{http_code}",
    ]
    args.append(base + "/api/v1/content-studio/mac/" + endpoint.rawValue)
    process.arguments = args
    process.environment = ["PATH": "/usr/bin:/bin"]
    process.standardOutput = stdout
    process.standardInput = stdin
    process.standardError = FileHandle.nullDevice
    try process.run()
    try? stdin.fileHandleForWriting.write(
      contentsOf: Data(("Authorization: Bearer " + token + "\n").utf8))
    try? stdin.fileHandleForWriting.close()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, data.count >= 4,
      let code = Int(String(decoding: data.suffix(3), as: UTF8.self))
    else { throw Failure.cabinet }
    return (code, Data(data.dropLast(4)))
  }
  static func post(_ endpoint: Endpoint, token: String, payload: JSONObject) throws -> JSONObject {
    guard token.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
      throw Failure.noDevice
    }
    if !Settings.demo { try Storage.prepare() }
    let parent = Settings.demo ? FileManager.default.temporaryDirectory : Storage.directory
    let url = parent.appendingPathComponent("sending-" + UUID().uuidString + ".json")
    try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]).write(
      to: url, options: .atomic)
    defer { try? FileManager.default.removeItem(at: url) }
    let reply = try send(endpoint, token: token, body: url)
    if reply.0 == 401 { throw Failure.revoked }
    guard reply.0 == 200, reply.1.count <= 320000,
      let object = try? JSONSerialization.jsonObject(with: reply.1) as? JSONObject
    else { throw Failure.cabinet }
    return object
  }
}
