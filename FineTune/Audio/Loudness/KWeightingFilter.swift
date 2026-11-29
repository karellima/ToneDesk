// FineTune/Audio/Loudness/KWeightingFilter.swift
import Foundation

/// Exact ITU-R BS.1770-4 K-weighting pre-filter using Mansbridge's analytical
/// bilinear-transform parameterization in `Double` (`Float64`) precision.
///
/// Two biquad stages in series:
///   - Stage 1: Acoustic head-sphere high-shelf pre-emphasis (~+4 dB above 1.68 kHz)
///   - Stage 2: RLB high-pass weighting (~38.1 Hz, Q ≈ 0.5003), scaled by
///     `a0_2(48000) / a0_2(sampleRate)` so 48 kHz matches ITU-R BS.1770-4 Table 1
///     to full double precision and 44.1–192 kHz stay calibrated within ±0.006 LU.
///
/// Implemented as scalar transposed direct-form II in `Double` so high-rate
/// poles at 176.4/192 kHz retain full mantissa accuracy with zero allocations.
nonisolated final class KWeightingFilter: @unchecked Sendable {

    // MARK: - Coefficients (Double precision)

    private let s1_b0: Double
    private let s1_b1: Double
    private let s1_b2: Double
    private let s1_a1: Double
    private let s1_a2: Double

    private let s2_b0: Double
    private let s2_b1: Double
    private let s2_b2: Double
    private let s2_a1: Double
    private let s2_a2: Double

    // MARK: - Transposed Direct-Form II State

    private var s1_z1: Double = 0
    private var s1_z2: Double = 0
    private var s2_z1: Double = 0
    private var s2_z2: Double = 0

    // MARK: - Constants (Mansbridge et al., AES 2012 / ITU-R BS.1770-4)

    private static let shelfF0: Double = 1681.974450955533
    private static let shelfGainDB: Double = 3.999843853973347
    private static let shelfQ: Double = 0.7071752369554196
    private static let shelfExponent: Double = 0.4996667741545416

    private static let hpfF0: Double = 38.13547087602444
    private static let hpfQ: Double = 0.5003270373238773

    /// Reference Stage-2 denominator normalization at 48 kHz (`1.0049948987467942`).
    /// Preserves ITU-R BS.1770-4 Table 1's unnormalized `[1, -2, 1]` numerator
    /// whose +0.04328 dB passband offset is baked into the -0.691 LU constant.
    private static let hpfA0At48kHz: Double = {
        let k2 = tan(Double.pi * hpfF0 / 48000.0)
        return 1.0 + k2 / hpfQ + k2 * k2
    }()

    // MARK: - Init

    init(sampleRate: Double) {
        let safeRate = (sampleRate.isFinite && sampleRate >= 8000.0) ? sampleRate : 48000.0

        // Stage 1: High-shelf pre-filter
        let k1 = tan(Double.pi * Self.shelfF0 / safeRate)
        let vh = pow(10.0, Self.shelfGainDB / 20.0)
        let vb = pow(vh, Self.shelfExponent)
        let a0_1 = 1.0 + k1 / Self.shelfQ + k1 * k1
        self.s1_b0 = (vh + vb * (k1 / Self.shelfQ) + k1 * k1) / a0_1
        self.s1_b1 = 2.0 * (k1 * k1 - vh) / a0_1
        self.s1_b2 = (vh - vb * (k1 / Self.shelfQ) + k1 * k1) / a0_1
        self.s1_a1 = 2.0 * (k1 * k1 - 1.0) / a0_1
        self.s1_a2 = (1.0 - k1 / Self.shelfQ + k1 * k1) / a0_1

        // Stage 2: RLB high-pass filter with 48 kHz passband calibration invariant
        let k2 = tan(Double.pi * Self.hpfF0 / safeRate)
        let a0_2 = 1.0 + k2 / Self.hpfQ + k2 * k2
        let g2 = Self.hpfA0At48kHz / a0_2
        self.s2_b0 = g2
        self.s2_b1 = -2.0 * g2
        self.s2_b2 = g2
        self.s2_a1 = 2.0 * (k2 * k2 - 1.0) / a0_2
        self.s2_a2 = (1.0 - k2 / Self.hpfQ + k2 * k2) / a0_2
    }

    convenience init(sampleRate: Float) {
        self.init(sampleRate: Double(sampleRate))
    }

    // MARK: - Processing (RT-Safe)

    /// Process a single `Double` sample through both K-weighting stages.
    @inline(__always)
    func processSample(_ sample: Double) -> Double {
        let x = sample.isFinite ? sample : 0.0

        let y1 = s1_b0 * x + s1_z1
        s1_z1 = s1_b1 * x - s1_a1 * y1 + s1_z2
        s1_z2 = s1_b2 * x - s1_a2 * y1

        let y2 = s2_b0 * y1 + s2_z1
        s2_z1 = s2_b1 * y1 - s2_a1 * y2 + s2_z2
        s2_z2 = s2_b2 * y1 - s2_a2 * y2

        return y2
    }

    /// Convenience `Float` overload for single-sample tests.
    @inline(__always)
    func processSample(_ sample: Float) -> Float {
        Float(processSample(Double(sample)))
    }

    /// Expose coefficients `[s1_b0, s1_b1, s1_b2, s1_a1, s1_a2, s2_b0, s2_b1, s2_b2, s2_a1, s2_a2]` for testing.
    var coefficients: [Double] {
        [s1_b0, s1_b1, s1_b2, s1_a1, s1_a2, s2_b0, s2_b1, s2_b2, s2_a1, s2_a2]
    }

    /// Reset all filter delay state to zero.
    func reset() {
        s1_z1 = 0
        s1_z2 = 0
        s2_z1 = 0
        s2_z2 = 0
    }
}
