import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}
for target in [15, 23, 24, 25, 30, 35, 40, 45, 50, 55, 60] {
    var pacer = FramePacer(fps: target)
    let accepted = (0..<3600).filter { pacer.shouldAccept(Double($0) / 60) }.count
    require(abs(Double(accepted) / 60 - Double(target)) < 0.05, "FPS pacing failed: \(target) -> \(accepted)")
    print("60 -> \(target) FPS: \(accepted) frames in 60s")
}
var gapPacer = FramePacer(fps: 60)
require(gapPacer.shouldAccept(0), "first frame")
require(!gapPacer.shouldAccept(0), "duplicate PTS")
require(gapPacer.shouldAccept(10), "resume after gap")
require(!gapPacer.shouldAccept(10.001), "no burst after gap")
require(gapPacer.shouldAccept(10 + 1.0/60), "normal cadence after gap")
require(!gapPacer.shouldAccept(.nan), "invalid PTS")
var jitterPacer = FramePacer(fps: 60)
let jittered = (0..<600).filter { i in
    jitterPacer.shouldAccept(Double(i)/60 + (i == 0 ? 0 : Double(i % 3 - 1) * 0.0005))
}.count
require(jittered == 600, "small jitter must not drop 60 FPS")
for count in 0...100 {
    for limit in 1...8 {
        let indices = interpolationIndices(count: count, limit: limit)
        require(indices.count == min(count, limit), "bounded batch size")
        require(Set(indices).count == indices.count, "unique indices")
        require(indices == indices.sorted(), "monotonic indices")
        require(indices.allSatisfy { $0 >= 0 && $0 < count }, "valid indices")
    }
}
print("Frame pacing and bounded interpolation selection passed")
