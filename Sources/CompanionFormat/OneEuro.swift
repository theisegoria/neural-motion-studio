import Foundation
import simd

/// The One Euro filter (Casiez, Roussel and Vogel, 2012): a first-order low-pass filter whose
/// cutoff rises with the filtered speed, so slow motion is smoothed and fast motion is not
/// delayed.
enum OneEuro {
    static func alpha(cutoff: Double, dt: Double) -> Float {
        let tau = 1 / (2 * Double.pi * cutoff)
        return Float(1 / (1 + tau / dt))
    }

    struct Vector {
        let settings: FilterSettings
        let dt: Double
        var previous: SIMD3<Float>?
        var estimate = SIMD3<Float>.zero
        var speed = SIMD3<Float>.zero

        mutating func step(_ x: SIMD3<Float>) -> SIMD3<Float> {
            guard let last = previous else {
                previous = x
                estimate = x
                return x
            }
            let rate = (x - last) / Float(dt)
            speed += (rate - speed) * alpha(cutoff: settings.derivativeCutoff, dt: dt)
            let cutoff = settings.minCutoff + settings.beta * Double(simd_length(speed))
            estimate += (x - estimate) * alpha(cutoff: cutoff, dt: dt)
            previous = x
            return estimate
        }
    }

    /// The slerp form for unit quaternions. Speed is the angular speed in radians per second.
    struct Rotation {
        let settings: FilterSettings
        let dt: Double
        var previous: simd_quatf?
        var estimate = simd_quatf(real: 1, imag: .zero)
        var speed: Float = 0

        mutating func step(_ sample: simd_quatf) -> simd_quatf {
            guard let last = previous else {
                previous = sample
                estimate = sample
                return sample
            }
            // Keep to one hemisphere so the angle between samples is the short one.
            let q = simd_dot(sample.vector, last.vector) < 0 ? simd_quatf(vector: -sample.vector) : sample
            let rate = 2 * acos(min(1, abs(simd_dot(q.vector, last.vector)))) / Float(dt)
            speed += (rate - speed) * alpha(cutoff: settings.derivativeCutoff, dt: dt)
            let cutoff = settings.minCutoff + settings.beta * Double(speed)
            estimate = simd_slerp(estimate, q, alpha(cutoff: cutoff, dt: dt)).normalized
            previous = q
            return estimate
        }
    }
}

extension MotionTake {
    /// Filters the root position and every joint rotation. The first frame is unchanged.
    public func filtered(_ settings: FilterSettings) -> MotionTake {
        guard settings.valid else { return self }
        var result = self
        let dt = 1 / frameRate
        var root = OneEuro.Vector(settings: settings, dt: dt)
        var joints = [OneEuro.Rotation](repeating: OneEuro.Rotation(settings: settings, dt: dt), count: names.count)
        for f in 0..<frameCount {
            result.positions[f] = root.step(positions[f])
            for j in names.indices { result.rotations[f][j] = joints[j].step(rotations[f][j]) }
        }
        return result
    }
}
