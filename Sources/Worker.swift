import Foundation
import IOKit.ps

// Use process-scoped idle-system assertions. Never inhibit locking, display
// sleep, explicit sleep, or low-battery shutdown.
enum BackgroundPower {
  static let preference = "KeepConnectedOnAC"
  static var enabled: Bool { UserDefaults.standard.object(forKey: preference) as? Bool ?? false }
  static var onAC: Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
    else { return false }
    return source as String == kIOPSACPowerValue
  }
  static func hold(_ reason: String) -> NSObjectProtocol {
    ProcessInfo.processInfo.beginActivity(
      options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
  }
}

// Only this serial consumer initiates a paid request. A crash leaves either
// the interruption notice or the final answer, never a request to regenerate.
struct Delivery {
  let path: URL
  private func persist(_ message: JSONObject) throws {
    do {
      try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        .write(to: path, options: .atomic)
    } catch { throw Failure.disk }
  }
  func attempt(_ job: Job, produce: () throws -> JSONObject) throws -> Failure? {
    guard !FileManager.default.fileExists(atPath: path.path) else { throw Failure.disk }
    var pending = job.address
    pending["error"] = "interrupted"
    try persist(pending)
    var response = job.address
    var issue: Failure?
    do {
      let payload = try produce()
      for field in [
        "answer", "image", "input_tokens", "output_tokens", "cached_tokens", "cache_write_tokens",
      ] {
        response[field] = payload[field]
      }
    } catch {
      let failure = (error as? Failure) ?? .api
      let allowed: [Failure] = [.api, .model, .region, .invalid, .quota, .network, .format, .disk]
      issue = allowed.contains(failure) ? failure : .api
      response["error"] = issue!.rawValue
    }
    try persist(response)
    return issue
  }
  @discardableResult
  func flush(_ send: (JSONObject) throws -> JSONObject) throws -> Bool {
    guard FileManager.default.fileExists(atPath: path.path) else { return false }
    guard let data = try? Data(contentsOf: path),
      let message = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
      let id = message["run_id"] as? String, UUID(uuidString: id) != nil,
      let ticket = message["ticket"] as? String, UUID(uuidString: ticket) != nil
    else { throw Failure.disk }
    let result = try send(message)
    guard result["received"] as? Bool == true else { throw Failure.cabinet }
    do { try FileManager.default.removeItem(at: path) } catch { throw Failure.disk }
    return true
  }
}

final class Worker {
  private let queue = DispatchQueue(
    label: "io.github.seivaofficial.cravestudiomac.queue", qos: .utility)
  private let delivery = Delivery(path: Storage.outbox)
  private var next: DispatchWorkItem?
  private var verifiedUntil = Date.distantPast
  private var knownIssue: Failure?
  private var waiting: NSObjectProtocol?
  private var connected = false
  private func maintainConnection(_ ready: Bool) {
    connected = ready
    if ready && BackgroundPower.enabled && BackgroundPower.onAC {
      if waiting == nil {
        waiting = BackgroundPower.hold("Crave Studio Mac · ожидание заданий от сети")
      }
    } else if let activity = waiting {
      ProcessInfo.processInfo.endActivity(activity)
      waiting = nil
    }
  }
  private var presets: [ImagePreset] = []
  private var pictures: Bool { !presets.isEmpty }
  private func remember(_ checked: [ImagePreset]) {
    presets = Settings.images ? checked : []
    // Record only our allowlisted model names, never the project model list or key.
    let summary = Array(Set(presets.map { $0.model })).sorted()
    if let data = try? JSONSerialization.data(withJSONObject: summary) {
      try? data.write(
        to: Storage.directory.appendingPathComponent("image-models.json"), options: .atomic)
    }
  }
  private var hasKey = false
  private var actionMessage = ""
  var display: ((String, String, Bool, Bool) -> Void)?

  private func show(_ state: String, _ detail: String, working: Bool = false) {
    let keyStored = hasKey
    DispatchQueue.main.async { self.display?(state, detail, keyStored, working) }
  }
  func start() { queue.async { self.cycle() } }
  func recheck() {
    queue.async {
      self.verifiedUntil = .distantPast
      self.cycle()
    }
  }
  func save(_ input: String) {
    queue.async {
      self.show("Проверяю доступ", "Сверяю список моделей в твоём проекте OpenAI.", working: true)
      do {
        let allowed = try Provider.validate(input)
        try Vault.write(input, to: .openai)
        self.remember(allowed)
        self.hasKey = true
        self.knownIssue = nil
        self.verifiedUntil = Date().addingTimeInterval(6 * 3600)
        self.actionMessage = "Ключ проверен и сохранён на Mac."
      } catch {
        self.actionMessage = "Ключ не сохранён. " + ((error as? Failure) ?? .locked).description
      }
      self.cycle()
    }
  }
  func remove() {
    queue.async {
      do {
        try Vault.removeAPIKey()
        self.remember([])
        self.hasKey = false
        self.verifiedUntil = .distantPast
        self.actionMessage = "Ключ удалён с Mac."
      } catch { self.actionMessage = Failure.locked.description }
      self.cycle()
    }
  }
  private func note(_ issue: Failure) {
    knownIssue = issue
    presets = []
    verifiedUntil = Date().addingTimeInterval(
      [.network, .api, .quota].contains(issue) ? 180 : 3600)
  }
  private func heartbeat(_ key: String?) -> String {
    guard let key else { return "no_key" }
    if verifiedUntil < Date() {
      do {
        remember(try Provider.validate(key))
        verifiedUntil = Date().addingTimeInterval(6 * 3600)
        knownIssue = nil
      } catch { note((error as? Failure) ?? .network) }
    }
    guard let issue = knownIssue else { return "ready" }
    return [.invalid, .model, .region].contains(issue) ? issue.rawValue : "unreachable"
  }
  private func cycle() {
    next?.cancel()
    var delay: Double = 25
    maintainConnection(connected)
    Storage.expireDraft()
    defer {
      let item = DispatchWorkItem { [weak self] in self?.cycle() }
      next = item
      queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
    do {
      guard let token = try Vault.read(.device) else { throw Failure.noDevice }
      let upload: (JSONObject) throws -> JSONObject = { payload in
        try Cabinet.post(.result, token: token, payload: payload)
      }
      if FileManager.default.fileExists(atPath: Storage.outbox.path) {
        let held = BackgroundPower.hold("Crave Studio Mac · доставка результата")
        defer { ProcessInfo.processInfo.endActivity(held) }
        if try delivery.flush(upload) { delay = 2 }
      }
      let key: String?
      let status: String
      do {
        let saved = try Vault.read(.openai)
        key = saved
        hasKey = saved != nil
        status = heartbeat(saved)
      } catch {
        status = "locked"
        key = nil
      }
      let result = try Cabinet.post(
        .poll, token: token,
        payload: [
          "status": status, "images": status == "ready" && pictures,
          "editorial_team": Provider.supportsTeam,
          "editorial_revision": Provider.supportsTeam,
          "image_presets": status == "ready" ? presets.map { $0.rawValue } : [],
        ])
      maintainConnection(status == "ready" && result["state"] as? String != "paused")
      if let raw = result["job"] as? JSONObject {
        guard status == "ready", let key, result["state"] as? String == "assigned" else {
          throw Failure.cabinet
        }
        let job = try Job(raw)
        let held = BackgroundPower.hold("Crave Studio Mac · генерация и доставка")
        defer { ProcessInfo.processInfo.endActivity(held) }
        // Liveness only. A second worker must never claim another job while
        // this process is waiting for a long paid request.
        let pulse = DispatchSource.makeTimerSource(
          queue: DispatchQueue(label: "io.github.seivaofficial.cravestudiomac.pulse", qos: .utility)
        )
        pulse.schedule(deadline: .now() + 30, repeating: 30)
        let images = pictures
        pulse.setEventHandler {
          _ = try? Cabinet.post(
            .poll, token: token, payload: ["status": "ready", "images": images, "observe": true])
        }
        pulse.resume()
        defer { pulse.cancel() }
        show(
          job.agent?.label ?? (job.stage == "text" ? "Готовлю текст" : "Создаю иллюстрацию"),
          "Задание получено из очереди.", working: true)
        let issue = try delivery.attempt(job) {
          guard job.stage == "text" || (self.pictures && presets.contains(job.preset)) else {
            throw Failure.format
          }
          return try Provider.perform(job, key: key)
        }
        if let issue, [.region, .invalid, .model, .quota, .network].contains(issue) { note(issue) }
        show("Возвращаю результат", "Жду подтверждения от кабинета.", working: true)
        try delivery.flush(upload)
        delay = 1
        show(
          issue == nil ? "Результат доставлен" : "Обработка остановлена",
          issue?.description ?? "Ответ передан в очередь заданий.")
        return
      }
      let state = result["state"] as? String
      let title = state == "paused" ? "Очередь на паузе" : "Mac на связи"
      var detail: String
      if status == "no_key" {
        detail = "Добавь ключ OpenAI для обработки заданий."
      } else if status == "locked" {
        detail = Failure.locked.description
      } else if let issue = knownIssue {
        detail = issue.description
      } else if state == "paused" {
        detail = "Проверь настройки очереди на сервере."
      } else if state == "limit" {
        detail = "Сервер приостановил выдачу по лимиту."
      } else if state == "waiting" {
        detail = "Очередь ждёт доступ к модели. Проверь тип задания и настройки иллюстраций."
      } else if state == "busy" {
        detail = "Задание уже выдано. Проверь его статус в очереди."
      } else {
        detail =
          pictures
          ? (presets.contains(.sunburst)
            ? "Доступен Sunburst 2.6. Качество задаёт очередь."
            : "Готов к работе. Доступны тексты и иллюстрации.")
          : "Готов к работе с текстом."
      }
      show(title, actionMessage.isEmpty ? detail : actionMessage)
      actionMessage = ""
    } catch {
      let issue = (error as? Failure) ?? .cabinet
      let label = issue == .revoked || issue == .noDevice ? "Нет привязки" : "Проверяю подключение"
      show(
        label, actionMessage.isEmpty ? issue.description : actionMessage + " " + issue.description)
      actionMessage = ""
      if [.revoked, .noDevice, .locked].contains(issue) {
        maintainConnection(false)
        delay = 120
      }
    }
  }
}
