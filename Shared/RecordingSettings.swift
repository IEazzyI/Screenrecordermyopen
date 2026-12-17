import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Настройки записи. Приложение сохраняет их в общую папку, расширение читает при старте трансляции.
struct RecordingSettings: Codable, Equatable {
    enum Resolution: String, Codable, CaseIterable, Identifiable {
        case original
        case p2160
        case p1440
        case p1080
        case p900
        case p720
        case p540
        case p480
        case p360

        var id: String { rawValue }

        /// Размер короткой стороны кадра. nil — не менять.
        var shortSide: Int? {
            switch self {
            case .original: return nil
            case .p2160: return 2160
            case .p1440: return 1440
            case .p1080: return 1080
            case .p900: return 900
            case .p720: return 720
            case .p540: return 540
            case .p480: return 480
            case .p360: return 360
            }
        }

        var title: String {
            switch self {
            case .original: return "Оригинал"
            case .p2160: return "2160p · 4K"
            case .p1440: return "1440p · 2K"
            case .p1080: return "1080p · Full HD"
            case .p900: return "900p"
            case .p720: return "720p · HD"
            case .p540: return "540p"
            case .p480: return "480p"
            case .p360: return "360p"
            }
        }
    }

    /// Частота кадров записи.
    static let fpsOptions = [
        15, 23, 24, 25, 30, 35, 40, 45,
        50, 55, 60
    ]

    /// Целевая частота после достройки (меньше 30 не имеет смысла).
    static let interpolationFPSOptions = [
        30, 35, 40, 45, 50, 55, 60,
        70, 80, 90, 100, 120
    ]

    /// 0 означает «авто».
    static let bitrateOptions = [
        0, 2, 4, 6, 8, 10, 12, 16,
        20, 25, 30, 40, 50, 60, 80, 100
    ]

    enum Quality: String, Codable, CaseIterable, Identifiable {
        case fast, balanced, best
        var id: String { rawValue }
        var title: String {
            switch self {
            case .fast: return "Быстро"
            case .balanced: return "Баланс"
            case .best: return "Максимум"
            }
        }
    }

    /// Готовые наборы настроек записи.
    struct Preset: Identifiable {
        let id: String
        let title: String
        let resolution: Resolution
        let bitrateMbps: Int
        let fps: Int
        let interpolationFPS: Int
    }

    static let presets: [Preset] = [
        Preset(id: "game", title: "Игра 60 FPS", resolution: .original, bitrateMbps: 0, fps: 60, interpolationFPS: 120),
        Preset(id: "light", title: "Лёгкий файл", resolution: .p720, bitrateMbps: 6, fps: 30, interpolationFPS: 60),
        Preset(id: "max", title: "Макс. качество", resolution: .original, bitrateMbps: 40, fps: 60, interpolationFPS: 120)
    ]

    mutating func apply(_ preset: Preset) {
        resolution = preset.resolution
        bitrateMbps = preset.bitrateMbps
        fps = preset.fps
        interpolationFPS = preset.interpolationFPS
    }

    var resolution: Resolution = .original
    var bitrateMbps: Int = 0
    /// Кодек записи: HEVC даёт лучшее качество при том же битрейте, H.264 — самый совместимый.
    var useHEVC: Bool = false
    var fps: Int = 60
    /// Целевая частота кадров после достройки (нейросеть RIFE, достройка всегда включена).
    var interpolationFPS: Int = 120
    /// Качество нейросети: скорость против точности.
    var quality: Quality = .balanced

    init() {}

    // Старые файлы настроек не содержат новых полей, поэтому читаем каждое с запасным значением.
    private enum CodingKeys: String, CodingKey {
        case resolution, bitrateMbps, useHEVC, fps, interpolationFPS, quality
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(Resolution.self, forKey: .resolution) ?? .original
        bitrateMbps = try c.decodeIfPresent(Int.self, forKey: .bitrateMbps) ?? 0
        useHEVC = try c.decodeIfPresent(Bool.self, forKey: .useHEVC) ?? false
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        interpolationFPS = try c.decodeIfPresent(Int.self, forKey: .interpolationFPS) ?? 120
        quality = try c.decodeIfPresent(Quality.self, forKey: .quality) ?? .balanced
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(resolution, forKey: .resolution)
        try c.encode(bitrateMbps, forKey: .bitrateMbps)
        try c.encode(useHEVC, forKey: .useHEVC)
        try c.encode(fps, forKey: .fps)
        try c.encode(interpolationFPS, forKey: .interpolationFPS)
        try c.encode(quality, forKey: .quality)
    }

    // MARK: - Хранение

    /// Без App Group пробуем передать настройки через именованный буфер обмена (может не сработать).
    private static let pasteboardName = "com.visualsreenrecorder.workaholic.settings"

    static func load() -> RecordingSettings {
        var data: Data?

        if let url = Shared.settingsURL {
            data = try? Data(contentsOf: url)
        }

        #if canImport(UIKit)
        if data == nil, !Bundle.main.bundlePath.hasSuffix(".appex") {
            data = UserDefaults.standard.data(forKey: Self.pasteboardName)
        }
        if data == nil {
            data = UIPasteboard(
                name: UIPasteboard.Name(pasteboardName),
                create: false
            )?.string?.data(using: .utf8)
        }
        #endif

        guard let data,
              let settings = try? JSONDecoder().decode(RecordingSettings.self, from: data) else {
            return RecordingSettings()
        }
        return settings
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }

        if !Bundle.main.bundlePath.hasSuffix(".appex") {
            UserDefaults.standard.set(data, forKey: Self.pasteboardName)
        }
        if let url = Shared.settingsURL {
            try? data.write(to: url, options: .atomic)
        }

        #if canImport(UIKit)
        if Shared.settingsURL == nil, let text = String(data: data, encoding: .utf8) {
            UIPasteboard(
                name: UIPasteboard.Name(Self.pasteboardName),
                create: true
            )?.string = text
        }
        #endif
    }
}

/// Что нужно сделать с записью после окончания. Хранится рядом с видео в виде .json.
struct RecordingMeta: Codable {
    var targetFPS: Int
    var quality: RecordingSettings.Quality? = nil
}
