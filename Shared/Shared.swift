import Foundation

/// Константы и пути, общие для приложения и расширения записи.
enum Shared {
    static let appGroup = "group.com.ieazzyi.screenrecorder"
    static let extensionBundleID = "com.ieazzyi.screenrecorder.broadcast"

    private static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    /// Готовые записи: расширение кладёт сюда завершённые файлы, приложение их забирает.
    static var recordingsDirectory: URL? { directory(named: "Recordings") }

    /// Файлы, которые пишутся прямо сейчас (приложение их не трогает).
    static var tempDirectory: URL? { directory(named: "Temp") }

    private static func directory(named name: String) -> URL? {
        guard let url = containerURL?.appendingPathComponent(name, isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
