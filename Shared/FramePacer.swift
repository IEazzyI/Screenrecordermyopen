import Foundation

/// Timestamp-based pacing. Never fabricate frames in the capture extension.
/// The phase is anchored to the first frame, not to the previous accepted frame.
struct FramePacer {
    private let period: Double
    private var origin: Double?
    private var nextSlot: Int64 = 0
    private var lastSeen: Double?

    init(fps: Int) { period = 1 / Double(max(1, min(fps, 60))) }

    mutating func shouldAccept(_ timestamp: Double) -> Bool {
        guard timestamp.isFinite else { return false }
        if let lastSeen, timestamp <= lastSeen { return false }
        lastSeen = timestamp
        guard let origin else {
            self.origin = timestamp
            nextSlot = 1
            return true
        }
        let elapsed = timestamp - origin
        let slot = Int64(floor((elapsed + min(period * 0.1, 0.0015)) / period))
        guard slot >= nextSlot else { return false }
        nextSlot = slot + 1
        return true
    }
}

/// Lightweight capture telemetry stored alongside the completed recording.
struct CaptureDiagnostics: Codable {
    var requestedFPS: Int
    var requestedBitrate: Int = 0
    var codec: String = ""
    var received: Int = 0
    var written: Int = 0
    var pacedOut: Int = 0
    var busyDrops: Int = 0
    var appendFailures: Int = 0
    var audioDrops: Int = 0
    var firstPTS: Double?
    var lastPTS: Double?
}

/// Evenly distributed intermediate indices, bounded by a memory-derived limit.
func interpolationIndices(count: Int, limit: Int) -> [Int] {
    guard count > 0, limit > 0 else { return [] }
    if count <= limit { return Array(0..<count) }
    if limit == 1 { return [count / 2] }
    return (0..<limit).map { Int((Double($0) * Double(count - 1) / Double(limit - 1)).rounded()) }
}
