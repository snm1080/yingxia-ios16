import Foundation

/// Small, deterministic block matching on an 8-bit luminance thumbnail.
/// The resulting vectors drive a spatial warp, never a repeated-frame fps filter.
enum KSGlobalMotionEstimator {
    static func estimate(previous: [UInt8], current: [UInt8], width: Int, height: Int,
                         maximumDisplacement: Int) -> (dx: Int, dy: Int) {
        guard width > maximumDisplacement * 2, height > maximumDisplacement * 2,
              previous.count == width * height, current.count == previous.count else { return (0, 0) }
        var best = Double.infinity, vector = (dx: 0, dy: 0)
        for dy in -maximumDisplacement...maximumDisplacement {
            for dx in -maximumDisplacement...maximumDisplacement {
                var cost = 0
                for y in stride(from: maximumDisplacement, to: height - maximumDisplacement, by: 2) {
                    for x in stride(from: maximumDisplacement, to: width - maximumDisplacement, by: 2) {
                        cost += abs(Int(previous[y * width + x]) - Int(current[(y + dy) * width + x + dx]))
                    }
                }
                let score = Double(cost) + Double(abs(dx) + abs(dy)) * 0.01
                if score < best { best = score; vector = (dx, dy) }
            }
        }
        return vector
    }
}

struct KSNativeMotionField {
    let width: Int
    let height: Int
    /// RG is displacement in normalized image coordinates; B is mean match error.
    let vectors: [SIMD4<Float>]
    let meanResidual: Float

    static func estimate(previous: [UInt8], current: [UInt8], width: Int, height: Int) -> Self {
        let tile = 8, columns = (width + 7) / 8, rows = (height + 7) / 8
        let global = KSGlobalMotionEstimator.estimate(previous: previous, current: current,
            width: width, height: height, maximumDisplacement: 6)
        var vectors = [SIMD4<Float>](), residual: Float = 0
        vectors.reserveCapacity(columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let cx = min(width - 1, column * tile + tile / 2)
                let cy = min(height - 1, row * tile + tile / 2)
                var best: Float = .infinity, bestDX = 0, bestDY = 0
                for dy in min(-3, global.dy - 3)...max(3, global.dy + 3) {
                    for dx in min(-3, global.dx - 3)...max(3, global.dx + 3) {
                        var cost = 0, count = 0
                        for oy in stride(from: -5, through: 5, by: 2) {
                            let y = cy + oy, ny = y + dy
                            guard y >= 0, y < height, ny >= 0, ny < height else { continue }
                            for ox in stride(from: -5, through: 5, by: 2) {
                                let x = cx + ox, nx = x + dx
                                guard x >= 0, x < width, nx >= 0, nx < width else { continue }
                                cost += abs(Int(previous[y * width + x]) - Int(current[ny * width + nx])); count += 1
                            }
                        }
                        guard count >= 9 else { continue }
                        let score = Float(cost) / Float(count * 255) + Float(abs(dx) + abs(dy)) * 0.00005
                        if score < best { best = score; bestDX = dx; bestDY = dy }
                    }
                }
                let error = best.isFinite ? best : 1
                vectors.append(SIMD4(Float(bestDX) / Float(width), Float(bestDY) / Float(height), error, 1))
                residual += error
            }
        }
        return Self(width: columns, height: rows, vectors: vectors,
                    meanResidual: residual / Float(max(1, vectors.count)))
    }
}

enum KSNativeEnhancementGrid {
    /// Absolute media PTS grid, so 24 fps alternates 2/3 slots at 60 Hz.
    static func times(from start: Double, to end: Double, outputRate: Double, playbackRate: Double) -> [Double] {
        guard start.isFinite, end.isFinite, end > start, end - start < 0.1,
              outputRate > 0, playbackRate > 0, playbackRate.isFinite else { return [] }
        let step = playbackRate / outputRate
        var time = (floor(start / step + 0.000001) + 1) * step
        var result = [Double]()
        while time < end - 0.000001, result.count < 5 {
            result.append(time); time += step
        }
        return result
    }
}

/// A failed work size is remembered across episodes for 30 minutes. Smaller
/// pictures can still be attempted; super resolution and interpolation have
/// independent limits so a slow model does not disable motion processing.
final class KSNativeEnhancementBudget: @unchecked Sendable {
    static let shared = KSNativeEnhancementBudget()
    private let lock = NSLock()
    private var limits: [Bool: (pixels: Int, until: Double)] = [:]

    func allows(pixels: Int, superResolution: Bool, now: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let limit = limits[superResolution], now < limit.until else { return true }
        return pixels < limit.pixels
    }

    func recordSlow(pixels: Int, superResolution: Bool, now: Double) {
        lock.lock(); defer { lock.unlock() }
        let old = limits[superResolution]
        let minimum = old.map { now < $0.until ? min(pixels, $0.pixels) : pixels } ?? pixels
        limits[superResolution] = (minimum, now + 1800)
    }
}
