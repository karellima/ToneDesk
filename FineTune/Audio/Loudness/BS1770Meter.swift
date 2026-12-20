// FineTune/Audio/Loudness/BS1770Meter.swift
import Foundation

/// Real-time ITU-R BS.1770-4 / EBU R128 stereo loudness meter with zero-drift
/// 100 ms sub-blocks, 400 ms Momentary, 3.0 s Short-Term, and an unbounded
/// 1000-bin two-pass gated Integrated LUFS histogram.
///
/// **RT-safety:** All mutable buffers (`binCounts`, `subBlockRing`) are allocated
/// once as raw pointers in `init` and freed in `deinit`. Zero heap allocations,
/// locks, ObjC, or logging occur in `ingestStereoFrame` or `resetIntegration`.
nonisolated final class BS1770Meter: @unchecked Sendable {

    // MARK: - Snapshot Output

    struct HopSnapshot: Sendable {
        let hopLUFS: Float
        let momentaryLUFS: Float
        let shortTermLUFS: Float
        let integratedLUFS: Float
        let hopEnergy: Double
        let hopPeak: Float
        let completedZeroRunSec: Float
        let trailingZeroRunSec: Float
        let gatedBlockCount: UInt32
        let subBlockCount: Int
    }

    // MARK: - Standard BS.1770-4 Constants

    static let minBinLUFS: Double = -70.0
    static let maxBinLUFS: Double = 30.0
    static let binResolutionLU: Double = 0.1
    static let binCount: Int = 1000
    static let subBlockCapacity: Int = 30  // 30 × 100 ms = 3.0 s short-term window

    /// Absolute gate (-70.0 LKFS) converted directly to linear weighted power.
    static let absoluteGateEnergy: Double = pow(10.0, (-70.0 + 0.691) / 10.0)

    /// Bit-zero / stream-silence peak threshold (`-84 dBFS`).
    static let bitZeroThreshold: Float = 6.3095734e-5  // 10^(-84 / 20)

    /// Shared immutable LUT of linear bin-center energies (`8 KB` static).
    private static let binCenterEnergyLUT: [Double] = {
        (0..<binCount).map { bin in
            let lufs = minBinLUFS + (Double(bin) + 0.5) * binResolutionLU
            return pow(10.0, (lufs + 0.691) / 10.0)
        }
    }()

    // MARK: - Immutable Configuration

    let sampleRate: Double
    let hopFrames: Int
    private let invSampleRate: Double

    // MARK: - RT-Owned State

    private let filterL: KWeightingFilter
    private let filterR: KWeightingFilter

    private let binCounts: UnsafeMutablePointer<UInt32>
    private let subBlockRing: UnsafeMutablePointer<Double>

    private var subBlockWriteIdx: Int = 0
    private var subBlockCount: Int = 0

    private var absGateEnergySum: Double = 0
    private var absGateBlockCount: UInt64 = 0
    private var minActiveBin: Int = BS1770Meter.binCount
    private var maxActiveBin: Int = -1

    private var hopEnergySum: Double = 0
    private var hopFrameCounter: Int = 0
    private var hopPeak: Float = 0

    private var currentZeroRunFrames: Int = 0
    private var completedZeroRunFramesInHop: Int = 0

    // MARK: - Init / Deinit

    init(sampleRate: Double) {
        let safeRate = (sampleRate.isFinite && sampleRate >= 8000.0) ? sampleRate : 48000.0
        _ = Self.binCenterEnergyLUT  // Build on the setup thread.
        self.sampleRate = safeRate
        self.invSampleRate = 1.0 / safeRate
        self.hopFrames = max(1, Int((0.100 * safeRate).rounded()))

        self.filterL = KWeightingFilter(sampleRate: safeRate)
        self.filterR = KWeightingFilter(sampleRate: safeRate)

        self.binCounts = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.binCount)
        self.binCounts.initialize(repeating: 0, count: Self.binCount)

        self.subBlockRing = UnsafeMutablePointer<Double>.allocate(capacity: Self.subBlockCapacity)
        self.subBlockRing.initialize(repeating: 0.0, count: Self.subBlockCapacity)
    }

    deinit {
        binCounts.deinitialize(count: Self.binCount)
        binCounts.deallocate()
        subBlockRing.deinitialize(count: Self.subBlockCapacity)
        subBlockRing.deallocate()
    }

    // MARK: - Real-Time Ingestion

    /// Ingest one stereo frame (pre-fader, pre-EQ). Returns a `HopSnapshot` every
    /// `100 ms` hop, or `nil` between hop boundaries.
    @inline(__always)
    func ingestStereoFrame(left: Float, right: Float) -> HopSnapshot? {
        let safeL = left.isFinite ? left : 0.0
        let safeR = right.isFinite ? right : 0.0

        let absL = abs(safeL)
        let absR = abs(safeR)
        let framePeak = absL > absR ? absL : absR
        if framePeak > hopPeak { hopPeak = framePeak }

        if framePeak < Self.bitZeroThreshold {
            currentZeroRunFrames &+= 1
        } else {
            if currentZeroRunFrames > completedZeroRunFramesInHop {
                completedZeroRunFramesInHop = currentZeroRunFrames
            }
            currentZeroRunFrames = 0
        }

        let yL = filterL.processSample(Double(safeL))
        let yR = filterR.processSample(Double(safeR))
        hopEnergySum += yL * yL + yR * yR

        hopFrameCounter &+= 1
        if hopFrameCounter < hopFrames {
            return nil
        }

        return emitHopSnapshot()
    }

    /// Resets gated histogram and optionally clears the 3.0 s sub-block ring
    /// (on track unlock). Keeping the current sub-block preserves the very first
    /// `100 ms` of a newly waking track without discarding its attack transient.
    func resetIntegration(keepCurrentSubBlock: Bool) {
        binCounts.initialize(repeating: 0, count: Self.binCount)
        absGateEnergySum = 0
        absGateBlockCount = 0
        minActiveBin = Self.binCount
        maxActiveBin = -1

        if keepCurrentSubBlock && subBlockCount > 0 {
            let lastIdx = (subBlockWriteIdx - 1 + Self.subBlockCapacity) % Self.subBlockCapacity
            let lastEnergy = subBlockRing[lastIdx]
            subBlockRing.initialize(repeating: 0.0, count: Self.subBlockCapacity)
            subBlockRing[0] = lastEnergy
            subBlockWriteIdx = 1
            subBlockCount = 1
        } else {
            subBlockRing.initialize(repeating: 0.0, count: Self.subBlockCapacity)
            subBlockWriteIdx = 0
            subBlockCount = 0
        }
    }

    /// Resets everything including filters and silence counters (e.g. cold restart).
    func resetAll() {
        resetIntegration(keepCurrentSubBlock: false)
        filterL.reset()
        filterR.reset()
        hopEnergySum = 0
        hopFrameCounter = 0
        hopPeak = 0
        currentZeroRunFrames = 0
        completedZeroRunFramesInHop = 0
    }

    // MARK: - Hop Computation

    private func emitHopSnapshot() -> HopSnapshot {
        let frames = Double(hopFrameCounter)
        let hopEnergy = hopEnergySum / frames
        let peak = hopPeak
        let completedZeroSec = Float(Double(completedZeroRunFramesInHop) * invSampleRate)
        let trailingZeroSec = Float(Double(currentZeroRunFrames) * invSampleRate)

        hopEnergySum = 0
        hopFrameCounter = 0
        hopPeak = 0
        completedZeroRunFramesInHop = 0

        // Push 100 ms sub-block into 30-element ring
        subBlockRing[subBlockWriteIdx] = hopEnergy
        subBlockWriteIdx += 1
        if subBlockWriteIdx == Self.subBlockCapacity {
            subBlockWriteIdx = 0
        }
        if subBlockCount < Self.subBlockCapacity {
            subBlockCount += 1
        }

        // Compute 400 ms Momentary (last up to 4 sub-blocks) and 3.0 s Short-Term (up to 30)
        var sum4: Double = 0
        var sum30: Double = 0
        let count30 = subBlockCount
        let count4 = min(count30, 4)

        var idx = subBlockWriteIdx
        for i in 0..<count30 {
            idx = (idx == 0) ? (Self.subBlockCapacity - 1) : (idx - 1)
            let e = subBlockRing[idx]
            sum30 += e
            if i < count4 {
                sum4 += e
            }
        }

        let momentaryEnergy = sum4 / Double(count4)
        let shortTermEnergy = sum30 / Double(count30)

        let hopLUFS = Self.energyToLUFS(hopEnergy)
        let momentaryLUFS = Self.energyToLUFS(momentaryEnergy)
        let shortTermLUFS = Self.energyToLUFS(shortTermEnergy)

        // Feed exact 400 ms blocks into the two-stage BS.1770-4 gated histogram
        if count30 >= 4 && momentaryEnergy > Self.absoluteGateEnergy {
            let blockLUFS = -0.691 + 10.0 * log10(momentaryEnergy)
            let rawBin = Int((blockLUFS - Self.minBinLUFS) * 10.0)
            let bin = min(max(rawBin, 0), Self.binCount - 1)

            binCounts[bin] &+= 1
            absGateEnergySum += momentaryEnergy
            absGateBlockCount &+= 1
            if bin < minActiveBin { minActiveBin = bin }
            if bin > maxActiveBin { maxActiveBin = bin }
        }

        // Pass 1 (O(1)) + Pass 2 (bounded bin scan) BS.1770-4 relative gating
        let (integratedLUFS, gatedBlocks) = computeGatedIntegrated(fallbackLUFS: momentaryLUFS)

        return HopSnapshot(
            hopLUFS: hopLUFS,
            momentaryLUFS: momentaryLUFS,
            shortTermLUFS: shortTermLUFS,
            integratedLUFS: integratedLUFS,
            hopEnergy: hopEnergy,
            hopPeak: peak,
            completedZeroRunSec: completedZeroSec,
            trailingZeroRunSec: trailingZeroSec,
            gatedBlockCount: gatedBlocks,
            subBlockCount: count30
        )
    }

    private func computeGatedIntegrated(fallbackLUFS: Float) -> (lufs: Float, count: UInt32) {
        guard absGateBlockCount > 0, minActiveBin <= maxActiveBin else {
            return (fallbackLUFS, 0)
        }

        let absMeanEnergy = absGateEnergySum / Double(absGateBlockCount)
        let relGateEnergy = 0.1 * absMeanEnergy  // Exact -10.0 LU relative gate in linear power
        let relGateLUFS = -0.691 + 10.0 * log10(max(relGateEnergy, 1e-12))

        // Start scanning slightly below relGateLUFS to avoid boundary rounding misses
        let startBin = max(minActiveBin, min(Self.binCount - 1, Int(floor((relGateLUFS - Self.minBinLUFS) * 10.0))))

        var gatedSum: Double = 0
        var gatedCount: UInt64 = 0

        Self.binCenterEnergyLUT.withUnsafeBufferPointer { lut in
            for b in startBin...maxActiveBin {
                let c = binCounts[b]
                guard c > 0 else { continue }
                let e = lut[b]
                if e > relGateEnergy {
                    gatedSum += Double(c) * e
                    gatedCount &+= UInt64(c)
                }
            }
        }

        guard gatedCount > 0 else {
            return (Self.energyToLUFS(absMeanEnergy), 0)
        }

        let clampedCount = gatedCount > UInt64(UInt32.max) ? UInt32.max : UInt32(gatedCount)
        return (Self.energyToLUFS(gatedSum / Double(gatedCount)), clampedCount)
    }

    @inline(__always)
    static func energyToLUFS(_ energy: Double) -> Float {
        guard energy > 1e-12 else { return -120.0 }
        return Float(-0.691 + 10.0 * log10(energy))
    }
}
