import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Настройки записи. Приложение сохраняет их в общую папку, расширение читает при старте трансляции.
struct RecordingSettings: Codable, Equatable {
    enum Resolution: String, Codable, CaseIterable, Identifiable {
        case original, p1080, p720, p480

        var id: String { rawValue }

        /// Размер короткой стороны кадра. nil — не менять.
        var shortSide: Int? {
            switch self {
            case .original: return nil
            case .p1080: return 1080
            case .p720: return 720
            case .p480: return 480
            }
        }

        var title: String {
            switch self {
            case .original: return "Оригинал"
            case .p1080: return "1080p"
            case .p720: return "720p"
            case .p480: return "480p"
            }
        }
    }

    static let fpsOptions = [24, 30, 60]
    /// 0 означает «авто».
    static let bitrateOptions = [0, 4, 8, 12, 20, 30, 50]

    var resolution: Resolution = .original
    var bitrateMbps: Int = 0
    var fps: Int = 60
    /// Достроить кадры до 60 FPS после окончания записи (имеет смысл при fps < 60).
    var interpolateTo60: Bool = false

    // MARK: - Хранение

    /// Без App Group пробуем передать настройки через именованный буфер обмена (может не сработать).
    private static let pasteboardName = "com.ieazzyi.screenrecorder.settings"

    static func load() -> RecordingSettings {
        var data: Data?
        if let url = Shared.settingsURL {
            data = try? Data(contentsOf: url)
        }
        #if canImport(UIKit)
        if data == nil {
            data = UIPasteboard(name: UIPasteboard.Name(pasteboardName), create: false)?.string?.data(using: .utf8)
        }
        #endif
        guard let data, let settings = try? JSONDecoder().decode(RecordingSettings.self, from: data) else {
            return RecordingSettings()
        }
        return settings
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        if let url = Shared.settingsURL {
            try? data.write(to: url, options: .atomic)
        }
        #if canImport(UIKit)
        if Shared.settingsURL == nil, let text = String(data: data, encoding: .utf8) {
            UIPasteboard(name: UIPasteboard.Name(Self.pasteboardName), create: true)?.string = text
        }
        #endif
    }
}

/// Файл рядом с записью: что с ней нужно сделать после окончания.
struct RecordingMeta: Codable {
    var fps: Int
    var interpolateTo60: Bool
}
