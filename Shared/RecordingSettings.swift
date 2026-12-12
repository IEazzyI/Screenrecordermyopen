import Foundation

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

    static func load() -> RecordingSettings {
        guard let url = Shared.settingsURL,
              let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(RecordingSettings.self, from: data) else {
            return RecordingSettings()
        }
        return settings
    }

    func save() {
        guard let url = Shared.settingsURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Файл рядом с записью: что с ней нужно сделать после окончания.
struct RecordingMeta: Codable {
    var fps: Int
    var interpolateTo60: Bool
}
