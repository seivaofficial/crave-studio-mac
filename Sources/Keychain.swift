import CryptoKit
import Foundation
import Security

enum Failure: String, Error {
  case locked, invalid, model, quota, region, api, format, network, disk, cabinet, revoked, noDevice
  var description: String {
    switch self {
    case .locked: return "Проверь доступ к «Связке ключей» macOS."
    case .invalid: return "OpenAI отклонил ключ или его разрешения."
    case .model: return "В проекте нет доступа к \(Settings.textModel)."
    case .quota: return "Проверь баланс и лимиты проекта OpenAI."
    case .region: return "OpenAI не обслуживает регион устройства. Генерация остановлена."
    case .api: return "OpenAI не принял запрос."
    case .format: return "Не удалось проверить формат ответа."
    case .network: return "Нет связи с OpenAI. Повторим проверку позже."
    case .disk: return "Не удалось сохранить результат на Mac."
    case .cabinet: return "Очередь недоступна. Повторим подключение автоматически."
    case .revoked: return "Сервер отклонил привязку. Нужна повторная настройка."
    case .noDevice: return "Этот Mac пока не связан с очередью."
    }
  }
}

enum Vault {
  enum Account: String { case openai, device }
  private static let service = "io.github.seivaofficial.cravestudiomac." + Settings.scope
  private static func query(_ account: Account) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: account.rawValue, kSecAttrSynchronizable as String: false,
    ]
  }
  static func read(_ account: Account) throws -> String? {
    var attrs = query(account)
    attrs[kSecReturnData as String] = true
    attrs[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(attrs as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes = item as? Data,
      let value = String(data: bytes, encoding: .utf8)
    else { throw Failure.locked }
    return value
  }
  static func write(_ value: String, to account: Account) throws {
    var attrs = query(account)
    attrs[kSecAttrLabel as String] =
      account == .device ? "Crave Studio Mac · Очередь" : "Crave Studio Mac · OpenAI"
    attrs[kSecValueData as String] = Data(value.utf8)
    var status = SecItemAdd(attrs as CFDictionary, nil)
    if status == errSecDuplicateItem {
      status = SecItemUpdate(
        query(account) as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
    }
    guard status == errSecSuccess else { throw Failure.locked }
  }
  static func removeAPIKey() throws {
    let status = SecItemDelete(query(.openai) as CFDictionary)
    if status != errSecSuccess && status != errSecItemNotFound { throw Failure.locked }
  }
  // Enrollment returns the digest only. There is deliberately no command to display a key.
  static func enrollmentDigest() throws -> String {
    if try read(.device) == nil {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw Failure.locked
      }
      try write(bytes.map { String(format: "%02x", $0) }.joined(), to: .device)
    }
    guard let token = try read(.device), token.utf8.count == 64 else { throw Failure.noDevice }
    return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
