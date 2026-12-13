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
        50, 55, 60, 70, 80, 90, 100, 120
    ]

    /// Целевая частота после достройки (меньше 30 не имеет смысла).
    static let interpolationFPSOptions = fpsOptions.filter { $0 >= 30 }

    /// 0 означает «авто».
    static let bitrateOptions = [
        0, 2, 4, 6, 8, 10, 12, 16,
        20, 25, 30, 40, 50, 60, 80, 100
    ]

    /// Короткая сторона для увеличения после записи. 0 — не увеличивать.
    static let upscaleOptions = [0, 720, 900, 1080, 1440, 2160]

    static func upscaleTitle(_ shortSide: Int) -> String {
        switch shortSide {
        case 0: return "Выкл"
        case 720: return "720p · HD"
        case 900: return "900p"
        case 1080: return "1080p · Full HD"
        case 1440: return "1440p · 2K"
        case 2160: return "2160p · 4K"
        default: return "\(shortSide)p"
        }
    }

    var resolution: Resolution = .original
    var bitrateMbps: Int = 0
    var fps: Int = 60
    /// Достроить кадры после окончания записи (нейросеть RIFE).
    var interpolate: Bool = false
    /// Целевая частота кадров после достройки.
    var interpolationFPS: Int = 60
    /// Увеличить видео до этой короткой стороны после записи. 0 — выключено.
    var upscaleShortSide: Int = 0

    init() {}

    // Старые файлы настроек не содержат новых полей, поэтому читаем каждое с запасным значением.
    private enum CodingKeys: String, CodingKey {
        case resolution, bitrateMbps, fps, interpolate, interpolationFPS, upscaleShortSide
        case interpolateTo60 // прежнее имя
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(Resolution.self, forKey: .resolution) ?? .original
        bitrateMbps = try c.decodeIfPresent(Int.self, forKey: .bitrateMbps) ?? 0
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        interpolate = try c.decodeIfPresent(Bool.self, forKey: .interpolate)
            ?? c.decodeIfPresent(Bool.self, forKey: .interpolateTo60)
            ?? false
        interpolationFPS = try c.decodeIfPresent(Int.self, forKey: .interpolationFPS) ?? 60
        upscaleShortSide = try c.decodeIfPresent(Int.self, forKey: .upscaleShortSide) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(resolution, forKey: .resolution)
        try c.encode(bitrateMbps, forKey: .bitrateMbps)
        try c.encode(fps, forKey: .fps)
        try c.encode(interpolate, forKey: .interpolate)
        try c.encode(interpolationFPS, forKey: .interpolationFPS)
        try c.encode(upscaleShortSide, forKey: .upscaleShortSide)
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
    var interpolate: Bool
    var targetFPS: Int
    var upscaleShortSide: Int

    var needsProcessing: Bool { interpolate || upscaleShortSide > 0 }

    init(interpolate: Bool, targetFPS: Int, upscaleShortSide: Int) {
        self.interpolate = interpolate
        self.targetFPS = targetFPS
        self.upscaleShortSide = upscaleShortSide
    }

    private enum CodingKeys: String, CodingKey {
        case interpolate, targetFPS, upscaleShortSide
        case interpolateTo60 // прежнее имя
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        interpolate = try c.decodeIfPresent(Bool.self, forKey: .interpolate)
            ?? c.decodeIfPresent(Bool.self, forKey: .interpolateTo60)
            ?? false
        targetFPS = try c.decodeIfPresent(Int.self, forKey: .targetFPS) ?? 60
        upscaleShortSide = try c.decodeIfPresent(Int.self, forKey: .upscaleShortSide) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(interpolate, forKey: .interpolate)
        try c.encode(targetFPS, forKey: .targetFPS)
        try c.encode(upscaleShortSide, forKey: .upscaleShortSide)
    }
}
