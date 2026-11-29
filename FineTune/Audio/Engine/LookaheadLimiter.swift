// FineTune/Audio/Engine/LookaheadLimiter.swift
import Accelerate
import Foundation
import simd

/// RT-safe mastering-grade 5 ms lookahead True-Peak brickwall limiter.
///
/// Replaces instantaneous waveshaping (`SoftLimiter`) exclusively on apps where
/// `TrackLeveler` is enabled, keeping 0.0 ms added latency on all other apps.
///
/// Architecture:
/// - **Ingress NaN/±Inf sanitization** before delay line & sidechain.
/// - **Rate-adaptive ITU-R BS.1770-4 12-tap Kaiser-sinc True-Peak sidechain**:
///   - `<= 50 kHz`: 4x oversampling (`3` fractional phases)
///   - `50..100 kHz`: 2x oversampling (`1` midpoint phase)
///   - `> 100 kHz`: 1x native sample-peak (zero oversampling CPU at 176.4/192/384 kHz)
/// - **Stereo-linked Lemire monotonic ring deque** (`O(1)` amortized) — immune to
///   descending double-peak hold-counter overshoot.
/// - **Two-stage program-dependent auto-release** (`40 ms` fast transient /
///   `100 ms` slow charge / `600 ms` slow program release) in `Double`.
/// - **Cascaded dual-boxcar $C^1$ quadratic S-curve attack** (`M1 = K+1`, `M2 = K+1`)
///   with shadow-accumulator reset for zero floating-point drift over infinite uptime.
/// - **Exact unity-gain fast path** when peaks stay well below ceiling.
nonisolated final class LookaheadLimiter: @unchecked Sendable {

    // MARK: - Constants

    /// Default True-Peak ceiling: `-0.3 dBTP` (`≈ 0.96605086`).
    static let defaultCeilingDB: Float = -0.3
    static let defaultCeiling: Float = pow(10.0, defaultCeilingDB / 20.0)

    private static let delayRingCap = 2048  // > D_max = 1926 @ 384 kHz
    private static let delayRingMask = 2047
    private static let dequeCap = 2048      // > W_max = 1922 @ 384 kHz
    private static let dequeMask = 2047
    private static let boxcarCap = 1024     // > M1_max = 961 @ 384 kHz
    private static let boxcarMask = 1023
    private static let firHistCap = 16      // > 12 taps, mask = 15
    private static let firHistMask = 15

    // MARK: - Precomputed 12-Tap Kaiser-Windowed Sinc Phases (ITU BS.1770-4 Annex 2)

    private struct TruePeakFIRTables {
        let phase25: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let phase50: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let phase75: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    }

    private static let firTables: TruePeakFIRTables = {
        func besselI0(_ x: Double) -> Double {
            var sum = 1.0
            var term = 1.0
            let halfX = 0.5 * x
            for k in 1...25 {
                term *= (halfX / Double(k))
                sum += term * term
            }
            return sum
        }

        func makeTaps(phase: Double) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
            let beta = 6.5
            let denom = besselI0(beta)
            var taps = [Double](repeating: 0.0, count: 12)
            var sum = 0.0
            for k in 0..<12 {
                // Centered between k=5 (n-5) and k=6 (n-6) -> distance from tap k to (6 - phase)
                // wait: sample k=6 is at offset 0, k=5 is at offset +1; fractional point is at (6 - phase):
                let dist = (6.0 - Double(k)) - phase
                let sincVal = abs(dist) < 1e-12 ? 1.0 : sin(Double.pi * dist) / (Double.pi * dist)
                let norm = dist / 6.0
                let arg = max(0.0, 1.0 - norm * norm)
                let win = besselI0(beta * sqrt(arg)) / denom
                taps[k] = sincVal * win
                sum += taps[k]
            }
            let invSum = 1.0 / sum
            let f = taps.map { Float($0 * invSum) }
            return (
                SIMD4<Float>(f[0], f[1], f[2], f[3]),
                SIMD4<Float>(f[4], f[5], f[6], f[7]),
                SIMD4<Float>(f[8], f[9], f[10], f[11])
            )
        }

        return TruePeakFIRTables(
            phase25: makeTaps(phase: 0.25),
            phase50: makeTaps(phase: 0.50),
            phase75: makeTaps(phase: 0.75)
        )
    }()

    // MARK: - Immutable Configuration

    let sampleRate: Float
    let ceiling: Float
    let latencyFrames: Int

    private let ceilingSafe: Double
    private let fastPathThreshold: Float
    private let halfLookaheadK: Int
    private let delayFramesD: Int
    private let windowLenW: UInt32
    private let boxcarLenM: Int
    private let invBoxcarLenM: Double
    private let tpMode: UInt8  // 0 = 1x (>100k), 1 = 2x (50..100k), 2 = 4x (<=50k)
    private let alphaAttSlow: Double
    private let alphaRelSlow: Double
    private let alphaRelFast: Double

    // MARK: - Pre-Allocated Raw RT Buffers

    private let delayBuf: UnsafeMutablePointer<Float>
    private let dequeVal: UnsafeMutablePointer<Double>
    private let dequeIdx: UnsafeMutablePointer<UInt32>
    private let boxcar1Buf: UnsafeMutablePointer<Double>
    private let boxcar2Buf: UnsafeMutablePointer<Double>
    private let firHistL: UnsafeMutablePointer<Float>
    private let firHistR: UnsafeMutablePointer<Float>

    // MARK: - Scalar RT State

    private var delayWriteIdx: Int = 0
    private var firWriteIdx: Int = 0
    private var frameCounter: UInt32 = 0
    private var dequeHead: Int = 0
    private var dequeCount: Int = 1
    private var box1Idx: Int = 0
    private var box2Idx: Int = 0
    private var acc1Active: Double
    private var acc1Shadow: Double = 0.0
    private var acc2Active: Double
    private var acc2Shadow: Double = 0.0
    private var eSlow: Double = 1.0
    private var eFast: Double = 1.0
    private var idleFrames: Int = 0
    private var pendingMuteReset: Bool = false

    // MARK: - Init / Deinit

    init(sampleRate: Float, ceiling: Float = LookaheadLimiter.defaultCeiling) {
        let safeRate = (sampleRate.isFinite && sampleRate >= 8000.0) ? min(sampleRate, 384000.0) : 48000.0
        let safeCeiling = (ceiling.isFinite && ceiling > 0.01 && ceiling <= 1.0) ? ceiling : Self.defaultCeiling

        self.sampleRate = safeRate
        self.ceiling = safeCeiling
        // 4 Float32 ULPs below ceiling so Double->Float rounding stays strictly <= ceiling
        self.ceilingSafe = Double(safeCeiling) * (1.0 - 4.0 * 1.1920929e-7)
        self.fastPathThreshold = safeCeiling * 0.70

        let k = max(1, min(955, Int((0.0025 * Double(safeRate)).rounded())))
        self.halfLookaheadK = k

        if safeRate <= 50000.0 {
            self.tpMode = 2
            self.delayFramesD = 2 * k + 6
            self.windowLenW = UInt32(2 * k + 2)
        } else if safeRate <= 100000.0 {
            self.tpMode = 1
            self.delayFramesD = 2 * k + 6
            self.windowLenW = UInt32(2 * k + 2)
        } else {
            self.tpMode = 0
            self.delayFramesD = 2 * k
            self.windowLenW = UInt32(2 * k + 1)
        }
        self.latencyFrames = self.delayFramesD

        self.boxcarLenM = k + 1
        self.invBoxcarLenM = 1.0 / Double(k + 1)
        self.acc1Active = Double(k + 1)
        self.acc2Active = Double(k + 1)

        let srDouble = Double(safeRate)
        self.alphaAttSlow = 1.0 - exp(-1.0 / (srDouble * 0.100))
        self.alphaRelSlow = 1.0 - exp(-1.0 / (srDouble * 0.600))
        self.alphaRelFast = 1.0 - exp(-1.0 / (srDouble * 0.040))

        self.delayBuf = UnsafeMutablePointer<Float>.allocate(capacity: Self.delayRingCap * 2)
        self.delayBuf.initialize(repeating: 0.0, count: Self.delayRingCap * 2)

        self.dequeVal = UnsafeMutablePointer<Double>.allocate(capacity: Self.dequeCap)
        self.dequeVal.initialize(repeating: 1.0, count: Self.dequeCap)

        self.dequeIdx = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.dequeCap)
        self.dequeIdx.initialize(repeating: 0xFFFF_FFFF, count: Self.dequeCap)

        self.boxcar1Buf = UnsafeMutablePointer<Double>.allocate(capacity: Self.boxcarCap)
        self.boxcar1Buf.initialize(repeating: 1.0, count: Self.boxcarCap)

        self.boxcar2Buf = UnsafeMutablePointer<Double>.allocate(capacity: Self.boxcarCap)
        self.boxcar2Buf.initialize(repeating: 1.0, count: Self.boxcarCap)

        self.firHistL = UnsafeMutablePointer<Float>.allocate(capacity: Self.firHistCap)
        self.firHistL.initialize(repeating: 0.0, count: Self.firHistCap)

        self.firHistR = UnsafeMutablePointer<Float>.allocate(capacity: Self.firHistCap)
        self.firHistR.initialize(repeating: 0.0, count: Self.firHistCap)

        self.idleFrames = 2 * self.delayFramesD + 16
    }

    deinit {
        delayBuf.deinitialize(count: Self.delayRingCap * 2)
        delayBuf.deallocate()
        dequeVal.deinitialize(count: Self.dequeCap)
        dequeVal.deallocate()
        dequeIdx.deinitialize(count: Self.dequeCap)
        dequeIdx.deallocate()
        boxcar1Buf.deinitialize(count: Self.boxcarCap)
        boxcar1Buf.deallocate()
        boxcar2Buf.deinitialize(count: Self.boxcarCap)
        boxcar2Buf.deallocate()
        firHistL.deinitialize(count: Self.firHistCap)
        firHistL.deallocate()
        firHistR.deinitialize(count: Self.firHistCap)
        firHistR.deallocate()
    }

    // MARK: - Mute Reset

    /// Marks the limiter to clear its 5 ms delay line cleanly on the first unmuted
    /// callback (RT-safe single-byte store, zero allocation).
    func resetOnMute() {
        pendingMuteReset = true
    }

    private func performImmediateReset() {
        delayBuf.initialize(repeating: 0.0, count: Self.delayRingCap * 2)
        firHistL.initialize(repeating: 0.0, count: Self.firHistCap)
        firHistR.initialize(repeating: 0.0, count: Self.firHistCap)
        boxcar1Buf.initialize(repeating: 1.0, count: Self.boxcarCap)
        boxcar2Buf.initialize(repeating: 1.0, count: Self.boxcarCap)
        delayWriteIdx = 0
        firWriteIdx = 0
        frameCounter = 0
        dequeHead = 0
        dequeCount = 1
        dequeVal[0] = 1.0
        dequeIdx[0] = 0xFFFF_FFFF
        box1Idx = 0
        box2Idx = 0
        acc1Active = Double(boxcarLenM)
        acc1Shadow = 0.0
        acc2Active = Double(boxcarLenM)
        acc2Shadow = 0.0
        eSlow = 1.0
        eFast = 1.0
        idleFrames = 2 * delayFramesD + 16
        pendingMuteReset = false
    }

    // MARK: - Real-Time Audio Processing

    /// Process a stereo pair inside an interleaved buffer of stride `channelStride`
    /// (`leftChannel`, `rightChannel` support multichannel interfaces like 3/4).
    func process(
        buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        channelStride: Int = 2,
        leftChannel: Int = 0,
        rightChannel: Int = 1
    ) {
        guard frameCount > 0, channelStride >= 2 else { return }
        let safeL = max(0, min(leftChannel, channelStride - 1))
        let safeR = max(0, min(rightChannel, channelStride - 1))
        guard safeL != safeR else { return }

        if pendingMuteReset {
            performImmediateReset()
        }

        // Fast path: if limiter has been at exact unity for >= 2*D+16 frames AND
        // all samples in this buffer are finite and <= 0.70 * ceiling, we only advance
        // the delay line and FIR history without running the envelope/boxcar pipeline.
        if idleFrames >= 2 * delayFramesD + 16 && isBufferSafeForFastPath(buffer: buffer, frameCount: frameCount, channelStride: channelStride, safeL: safeL, safeR: safeR) {
            processFastPath(buffer: buffer, frameCount: frameCount, channelStride: channelStride, safeL: safeL, safeR: safeR)
            return
        }

        let tables = Self.firTables
        let dMask = Self.delayRingMask
        let dFrames = delayFramesD
        let qMask = Self.dequeMask
        let wLen = windowLenW
        let bMask = Self.boxcarMask
        let mLen = boxcarLenM
        let invM = invBoxcarLenM
        let fMask = Self.firHistMask

        for frame in 0..<frameCount {
            let base = frame * channelStride
            let rawL = buffer[base + safeL]
            let rawR = buffer[base + safeR]
            let xL = sanitize(rawL)
            let xR = sanitize(rawR)

            // 1. Write sanitized samples to delay line and FIR history
            let dWriteBase = delayWriteIdx * 2
            delayBuf[dWriteBase] = xL
            delayBuf[dWriteBase + 1] = xR

            firHistL[firWriteIdx] = xL
            firHistR[firWriteIdx] = xR

            // 2. Stereo-linked Sample + True-Peak detector
            let framePeak: Float
            if tpMode == 0 {
                let aL = abs(xL)
                let aR = abs(xR)
                framePeak = aL > aR ? aL : aR
            } else {
                // Evaluate sample magnitudes at n-6 and n-5 plus fractional sinc ISPs
                let idx6 = (firWriteIdx &- 6) & fMask
                let idx5 = (firWriteIdx &- 5) & fMask
                var maxP = max(max(abs(firHistL[idx6]), abs(firHistR[idx6])),
                               max(abs(firHistL[idx5]), abs(firHistR[idx5])))

                let vL0 = load4(firHistL, start: firWriteIdx &- 11)
                let vL1 = load4(firHistL, start: firWriteIdx &- 7)
                let vL2 = load4(firHistL, start: firWriteIdx &- 3)
                let vR0 = load4(firHistR, start: firWriteIdx &- 11)
                let vR1 = load4(firHistR, start: firWriteIdx &- 7)
                let vR2 = load4(firHistR, start: firWriteIdx &- 3)

                let isp50L = abs(simd_dot(vL0, tables.phase50.0) + simd_dot(vL1, tables.phase50.1) + simd_dot(vL2, tables.phase50.2))
                let isp50R = abs(simd_dot(vR0, tables.phase50.0) + simd_dot(vR1, tables.phase50.1) + simd_dot(vR2, tables.phase50.2))
                maxP = max(maxP, max(isp50L, isp50R))

                if tpMode == 2 {
                    let isp25L = abs(simd_dot(vL0, tables.phase25.0) + simd_dot(vL1, tables.phase25.1) + simd_dot(vL2, tables.phase25.2))
                    let isp25R = abs(simd_dot(vR0, tables.phase25.0) + simd_dot(vR1, tables.phase25.1) + simd_dot(vR2, tables.phase25.2))
                    let isp75L = abs(simd_dot(vL0, tables.phase75.0) + simd_dot(vL1, tables.phase75.1) + simd_dot(vL2, tables.phase75.2))
                    let isp75R = abs(simd_dot(vR0, tables.phase75.0) + simd_dot(vR1, tables.phase75.1) + simd_dot(vR2, tables.phase75.2))
                    maxP = max(maxP, max(max(isp25L, isp25R), max(isp75L, isp75R)))
                }
                framePeak = maxP
            }

            let pDouble = Double(framePeak)
            let gReq = (pDouble <= ceilingSafe) ? 1.0 : (ceilingSafe / pDouble)

            // 3. Lemire monotonic ring deque for sliding minimum over W frames
            while dequeCount > 0 && (frameCounter &- dequeIdx[dequeHead]) >= wLen {
                dequeHead = (dequeHead + 1) & qMask
                dequeCount -= 1
            }
            while dequeCount > 0 {
                let back = (dequeHead + dequeCount - 1) & qMask
                if dequeVal[back] >= gReq {
                    dequeCount -= 1
                } else {
                    break
                }
            }
            let pushIdx = (dequeHead + dequeCount) & qMask
            dequeIdx[pushIdx] = frameCounter
            dequeVal[pushIdx] = gReq
            dequeCount += 1

            let mVal = dequeVal[dequeHead]

            // 4. Two-stage program-dependent auto-release
            if mVal < eSlow {
                eSlow += alphaAttSlow * (mVal - eSlow)
            } else {
                eSlow += alphaRelSlow * (1.0 - eSlow)
            }
            let recoveredFast = eFast + alphaRelFast * (eSlow - eFast)
            eFast = mVal < recoveredFast ? mVal : recoveredFast

            // 5. Dual-boxcar C^1 S-curve attack smoother with dual-accumulator reset
            let out1 = boxcar1Buf[box1Idx]
            boxcar1Buf[box1Idx] = eFast
            acc1Active += eFast - out1
            acc1Shadow += eFast
            box1Idx += 1
            if box1Idx >= mLen {
                box1Idx = 0
                acc1Active = acc1Shadow
                acc1Shadow = 0.0
            }
            let b1 = acc1Active * invM

            let out2 = boxcar2Buf[box2Idx]
            boxcar2Buf[box2Idx] = b1
            acc2Active += b1 - out2
            acc2Shadow += b1
            box2Idx += 1
            if box2Idx >= mLen {
                box2Idx = 0
                acc2Active = acc2Shadow
                acc2Shadow = 0.0
            }
            let gain = min(1.0, acc2Active * invM)

            if gReq >= 1.0 && gain >= 0.99999999 {
                idleFrames += 1
            } else {
                idleFrames = 0
            }

            // 6. Read delayed stereo frame and scale by stereo-linked gain + branchless safety clamp
            let dReadIdx = (delayWriteIdx - dFrames) & dMask
            let dReadBase = dReadIdx * 2
            let delayedL = Double(delayBuf[dReadBase])
            let delayedR = Double(delayBuf[dReadBase + 1])

            buffer[base + safeL] = clampOutput(Float(delayedL * gain))
            buffer[base + safeR] = clampOutput(Float(delayedR * gain))

            delayWriteIdx = (delayWriteIdx + 1) & dMask
            firWriteIdx = (firWriteIdx + 1) & fMask
            frameCounter &+= 1
        }
    }

    /// Mono 1-channel convenience processing path.
    func processMono(buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if pendingMuteReset { performImmediateReset() }

        let dMask = Self.delayRingMask
        let dFrames = delayFramesD
        let qMask = Self.dequeMask
        let wLen = windowLenW
        let mLen = boxcarLenM
        let invM = invBoxcarLenM
        let fMask = Self.firHistMask
        let tables = Self.firTables

        for frame in 0..<frameCount {
            let x = sanitize(buffer[frame])
            let dWriteBase = delayWriteIdx * 2
            delayBuf[dWriteBase] = x
            delayBuf[dWriteBase + 1] = x
            firHistL[firWriteIdx] = x

            let framePeak: Float
            if tpMode == 0 {
                framePeak = abs(x)
            } else {
                let idx6 = (firWriteIdx &- 6) & fMask
                let idx5 = (firWriteIdx &- 5) & fMask
                var maxP = max(abs(firHistL[idx6]), abs(firHistL[idx5]))
                let v0 = load4(firHistL, start: firWriteIdx &- 11)
                let v1 = load4(firHistL, start: firWriteIdx &- 7)
                let v2 = load4(firHistL, start: firWriteIdx &- 3)
                maxP = max(maxP, abs(simd_dot(v0, tables.phase50.0) + simd_dot(v1, tables.phase50.1) + simd_dot(v2, tables.phase50.2)))
                if tpMode == 2 {
                    maxP = max(maxP, abs(simd_dot(v0, tables.phase25.0) + simd_dot(v1, tables.phase25.1) + simd_dot(v2, tables.phase25.2)))
                    maxP = max(maxP, abs(simd_dot(v0, tables.phase75.0) + simd_dot(v1, tables.phase75.1) + simd_dot(v2, tables.phase75.2)))
                }
                framePeak = maxP
            }

            let pDouble = Double(framePeak)
            let gReq = (pDouble <= ceilingSafe) ? 1.0 : (ceilingSafe / pDouble)

            while dequeCount > 0 && (frameCounter &- dequeIdx[dequeHead]) >= wLen {
                dequeHead = (dequeHead + 1) & qMask
                dequeCount -= 1
            }
            while dequeCount > 0 {
                let back = (dequeHead + dequeCount - 1) & qMask
                if dequeVal[back] >= gReq { dequeCount -= 1 } else { break }
            }
            let pushIdx = (dequeHead + dequeCount) & qMask
            dequeIdx[pushIdx] = frameCounter
            dequeVal[pushIdx] = gReq
            dequeCount += 1

            let mVal = dequeVal[dequeHead]
            if mVal < eSlow {
                eSlow += alphaAttSlow * (mVal - eSlow)
            } else {
                eSlow += alphaRelSlow * (1.0 - eSlow)
            }
            let recoveredFast = eFast + alphaRelFast * (eSlow - eFast)
            eFast = mVal < recoveredFast ? mVal : recoveredFast

            let out1 = boxcar1Buf[box1Idx]
            boxcar1Buf[box1Idx] = eFast
            acc1Active += eFast - out1
            acc1Shadow += eFast
            box1Idx += 1
            if box1Idx >= mLen { box1Idx = 0; acc1Active = acc1Shadow; acc1Shadow = 0.0 }
            let b1 = acc1Active * invM

            let out2 = boxcar2Buf[box2Idx]
            boxcar2Buf[box2Idx] = b1
            acc2Active += b1 - out2
            acc2Shadow += b1
            box2Idx += 1
            if box2Idx >= mLen { box2Idx = 0; acc2Active = acc2Shadow; acc2Shadow = 0.0 }
            let gain = min(1.0, acc2Active * invM)

            let dReadIdx = (delayWriteIdx - dFrames) & dMask
            let delayed = Double(delayBuf[dReadIdx * 2])
            buffer[frame] = clampOutput(Float(delayed * gain))

            delayWriteIdx = (delayWriteIdx + 1) & dMask
            firWriteIdx = (firWriteIdx + 1) & fMask
            frameCounter &+= 1
        }
    }

    // MARK: - Helpers

    private func isBufferSafeForFastPath(
        buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        channelStride: Int,
        safeL: Int,
        safeR: Int
    ) -> Bool {
        let thresh = fastPathThreshold
        for frame in 0..<frameCount {
            let base = frame * channelStride
            let l = buffer[base + safeL]
            let r = buffer[base + safeR]
            // !(abs(x) <= thresh) is true for |x| > thresh AND for NaN / ±Inf.
            if !(abs(l) <= thresh) || !(abs(r) <= thresh) {
                return false
            }
        }
        return true
    }

    private func processFastPath(
        buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        channelStride: Int,
        safeL: Int,
        safeR: Int
    ) {
        let dMask = Self.delayRingMask
        let dFrames = delayFramesD
        let fMask = Self.firHistMask

        for frame in 0..<frameCount {
            let base = frame * channelStride
            let xL = buffer[base + safeL]
            let xR = buffer[base + safeR]

            let dWriteBase = delayWriteIdx * 2
            delayBuf[dWriteBase] = xL
            delayBuf[dWriteBase + 1] = xR

            firHistL[firWriteIdx] = xL
            firHistR[firWriteIdx] = xR

            let dReadBase = ((delayWriteIdx - dFrames) & dMask) * 2
            buffer[base + safeL] = delayBuf[dReadBase]
            buffer[base + safeR] = delayBuf[dReadBase + 1]

            delayWriteIdx = (delayWriteIdx + 1) & dMask
            firWriteIdx = (firWriteIdx + 1) & fMask
        }

        frameCounter &+= UInt32(frameCount)
        dequeHead = 0
        dequeCount = 1
        dequeIdx[0] = frameCounter &- 1
        dequeVal[0] = 1.0
    }

    @inline(__always)
    private func load4(_ ptr: UnsafeMutablePointer<Float>, start: Int) -> SIMD4<Float> {
        let m = Self.firHistMask
        return SIMD4<Float>(
            ptr[start & m],
            ptr[(start &+ 1) & m],
            ptr[(start &+ 2) & m],
            ptr[(start &+ 3) & m]
        )
    }

    @inline(__always)
    private func sanitize(_ x: Float) -> Float {
        // Branchless IEEE-754 exponent == 0xFF check catches NaN, +Inf, -Inf
        (x.bitPattern & 0x7F80_0000) == 0x7F80_0000 ? 0.0 : x
    }

    @inline(__always)
    private func clampOutput(_ y: Float) -> Float {
        min(max(y, -ceiling), ceiling)
    }
}
