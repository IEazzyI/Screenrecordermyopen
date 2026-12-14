import Foundation
import Security
import SwiftUI

/// Настройки подписки. Адрес и токен заполняются после развёртывания сервера (см. server/README.md).
enum SubscriptionConfig {
    static let serverURL = "https://CHANGE-ME.workers.dev"
    static let appToken = "CHANGE-ME"
    static let priceText = "200 ₽ / месяц"

    /// Пока сервер не настроен, ограничения выключены, чтобы приложение работало.
    static var isEnforced: Bool { !serverURL.contains("CHANGE-ME") }
}

@MainActor
final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()

    @Published private(set) var active = false
    @Published private(set) var expires: Date?
    @Published private(set) var autoRenew = false
    @Published private(set) var busy = false
    @Published private(set) var trialAvailable = true
    @Published var error: String?

    /// Обработка разрешена: подписка активна или проверки ещё не включены.
    var allowsProcessing: Bool { !SubscriptionConfig.isEnforced || active }

    private let defaults = UserDefaults.standard
    private let deviceID: String

    private init() {
        deviceID = Keychain.deviceID()
        // Последний известный статус: работает без сети, пока срок не вышел.
        let cached = defaults.double(forKey: "sub.expires")
        if cached > 0 {
            expires = Date(timeIntervalSince1970: cached)
            active = (expires ?? .distantPast) > Date()
        }
        autoRenew = defaults.bool(forKey: "sub.autoRenew")
    }

    func refresh() async {
        guard SubscriptionConfig.isEnforced else { return }
        do {
            let data = try await request("status?device=\(deviceID)", method: "GET", body: nil)
            let status = try JSONDecoder().decode(Status.self, from: data)
            let date = status.expires > 0 ? Date(timeIntervalSince1970: status.expires / 1000) : nil
            expires = date
            active = status.active
            autoRenew = status.autoRenew
            trialAvailable = status.trialAvailable ?? true
            defaults.set(date?.timeIntervalSince1970 ?? 0, forKey: "sub.expires")
            defaults.set(status.autoRenew, forKey: "sub.autoRenew")
        } catch {
            // Нет сети — остаёмся на сохранённом статусе.
            active = (expires ?? .distantPast) > Date()
        }
    }

    /// Возвращает адрес страницы оплаты ЮKassa.
    func startPayment() async -> URL? {
        busy = true
        defer { busy = false }
        do {
            let body = try JSONEncoder().encode(["device": deviceID])
            let data = try await request("buy", method: "POST", body: body)
            let reply = try JSONDecoder().decode(BuyReply.self, from: data)
            guard let url = URL(string: reply.url) else { throw URLError(.badURL) }
            return url
        } catch {
            self.error = "Не удалось открыть оплату: \(error.localizedDescription)"
            return nil
        }
    }

    func startTrial() async {
        await post("trial", body: ["device": deviceID], failure: "Пробный период недоступен")
    }

    func redeem(_ code: String) async {
        await post("redeem", body: ["device": deviceID, "code": code], failure: "Промокод не подошёл")
    }

    private func post(_ path: String, body: [String: String], failure: String) async {
        busy = true
        defer { busy = false }
        do {
            _ = try await request(path, method: "POST", body: try JSONEncoder().encode(body))
            await refresh()
        } catch {
            self.error = failure
        }
    }

    func cancelAutoRenew() async {
        busy = true
        defer { busy = false }
        do {
            let body = try JSONEncoder().encode(["device": deviceID])
            _ = try await request("cancel", method: "POST", body: body)
            await refresh()
        } catch {
            self.error = "Не удалось отключить автопродление: \(error.localizedDescription)"
        }
    }

    private struct Status: Decodable { let active: Bool; let expires: Double; let autoRenew: Bool; let trialAvailable: Bool? }
    private struct BuyReply: Decodable { let url: String }

    private func request(_ path: String, method: String, body: Data?) async throws -> Data {
        guard let url = URL(string: "\(SubscriptionConfig.serverURL)/\(path)") else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue(SubscriptionConfig.appToken, forHTTPHeaderField: "x-app-token")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

/// Идентификатор устройства в Keychain: переживает переустановку приложения.
private enum Keychain {
    static func deviceID() -> String {
        let key = "vsr.device.id"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data, let id = String(data: data, encoding: .utf8) {
            return id
        }
        let id = UUID().uuidString
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String: Data(id.utf8)
        ]
        SecItemAdd(add as CFDictionary, nil)
        return id
    }
}
