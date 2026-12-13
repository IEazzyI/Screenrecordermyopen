import Foundation

/// Константы и пути, общие для приложения и расширения записи.
///
/// Программы для переподписи (dorittSign, Sideloadly, ESign и т.п.) часто меняют bundle id и имя App Group,
/// поэтому группа определяется на лету: перебираем кандидатов (из встроенного профиля подписи и по bundle id)
/// и берём первую, к которой реально есть доступ.
enum Shared {
    static let defaultAppGroup = "group.com.visualsreenrecorder.workaholic"
    static let defaultExtensionBundleID = "com.visualsreenrecorder.workaholic.broadcast"

    // MARK: - App Group

    static var candidateGroups: [String] {
        var list: [String] = []
        func add(_ group: String) {
            if !group.contains("*"), !list.contains(group) { list.append(group) }
        }
        add(defaultAppGroup)
        groupsFromProvisioningProfile().sorted().forEach(add)
        add("group." + appBundleID)
        return list
    }

    private static let resolved: (id: String, url: URL)? = {
        for group in candidateGroups {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                return (group, url)
            }
        }
        return nil
    }()

    static var resolvedGroupID: String? { resolved?.id }

    /// Есть ли общая папка между приложением и расширением.
    static var hasGroup: Bool { resolved != nil }

    /// Текст для показа пользователю, если общая папка недоступна.
    static var diagnostics: String {
        "Сертификат не даёт приложению и расширению общую папку (App Group; пробовал: \(candidateGroups.joined(separator: ", "))). "
        + "Запись сохраняется прямо в «Фото». Разрешение, битрейт и FPS могут не примениться, "
        + "а достроить кадры можно вручную: выбери видео из «Фото» кнопкой ниже."
    }

    /// Готовые записи: расширение кладёт сюда завершённые файлы, приложение их забирает.
    static var recordingsDirectory: URL? { directory(named: "Recordings") }

    /// Файлы, которые пишутся прямо сейчас (приложение их не трогает).
    static var tempDirectory: URL? { directory(named: "Temp") }

    /// Файл настроек записи в общей папке.
    static var settingsURL: URL? { resolved?.url.appendingPathComponent("settings.json") }

    private static func directory(named name: String) -> URL? {
        guard let url = resolved?.url.appendingPathComponent(name, isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Bundle ids

    /// Bundle id расширения, которое лежит внутри приложения (после переподписи он может отличаться).
    static var extensionBundleID: String {
        if let plugins = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil),
           let id = items
               .filter({ $0.pathExtension == "appex" })
               .compactMap({ Bundle(url: $0)?.bundleIdentifier })
               .first {
            return id
        }
        return defaultExtensionBundleID
    }

    /// Bundle id основного приложения (из расширения отрезаем последний компонент).
    private static var appBundleID: String {
        let id = Bundle.main.bundleIdentifier ?? "com.visualsreenrecorder.workaholic"
        guard Bundle.main.bundlePath.hasSuffix(".appex") else { return id }
        return id.split(separator: ".").dropLast().joined(separator: ".")
    }

    // MARK: - Provisioning profile

    private static func groupsFromProvisioningProfile() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return [] }

        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
                as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups
    }
}
