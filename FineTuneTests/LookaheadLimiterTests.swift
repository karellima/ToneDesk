// FineTuneTests/LookaheadLimiterTests.swift
import Foundation
import Testing
@testable import FineTune

@Suite("LookaheadLimiter — True-Peak Brickwall Guarantees")
struct LookaheadLimiterTests {

    @Test("Output never exceeds -0.3 dBTP ceiling for impulses, steps, and extreme Float values",
          arguments: [44100.0, 48000.0, 96000.0, 192000.0])
    func strictBrickwallCeiling(sampleRate: Double) {
        let limiter = LookaheadLimiter(sampleRate: Float(sampleRate))
        let frames = 4096
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        for i in 0..<(frames * 2) { buf[i] = 0 }
        // Step burst, impulse, and Float.greatestFiniteMagnitude
        for f in 500..<900 {
            buf[f * 2] = 4.0
            buf[f * 2 + 1] = -3.0
        }
        buf[1500 * 2] = 100.0
        buf[2200 * 2 + 1] = Float.greatestFiniteMagnitude
        buf[2600 * 2] = -Float.greatestFiniteMagnitude

        limiter.process(buffer: buf, frameCount: frames)

        for i in 0..<(frames * 2) {
            let y = buf[i]
            #expect(y.isFinite, "Sample \(i) must be finite")
            #expect(abs(y) <= limiter.ceiling, "Sample \(i) (\(y)) exceeded ceiling \(limiter.ceiling)")
        }
    }

    @Test("Descending double-peak inside 5 ms lookahead window never overshoots ceiling")
    func descendingDoublePeakImmunity() {
        let sr: Float = 48000.0
        let limiter = LookaheadLimiter(sampleRate: sr)
        let frames = 2048
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        for i in 0..<(frames * 2) { buf[i] = 0 }
        // Peak 1 at frame 200 (requires ~0.24 gain), Peak 2 180 frames (< 5 ms) later (requires ~0.48 gain)
        buf[200 * 2] = 4.0
        buf[200 * 2 + 1] = 4.0
        buf[380 * 2] = 2.0
        buf[380 * 2 + 1] = 2.0

        limiter.process(buffer: buf, frameCount: frames)

        for i in 0..<(frames * 2) {
            #expect(abs(buf[i]) <= limiter.ceiling,
                    "Descending double peak overshoot at sample \(i): \(buf[i]) > \(limiter.ceiling)")
        }
    }

    @Test("4x True-Peak sidechain limits worst-case Nyquist inter-sample peak signal at 48 kHz")
    func interSamplePeakProtectionAt48kHz() {
        let limiter = LookaheadLimiter(sampleRate: 48000.0)
        // [ +0.9, +0.9, -0.9, -0.9 ] has sample peaks <= 0.90 (below ceiling!),
        // but continuous-time reconstruction has +1.27 (> +2 dBTP) inter-sample peaks!
        let frames = 2048
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        let pattern: [Float] = [0.9, 0.9, -0.9, -0.9]
        for f in 0..<frames {
            let s = pattern[f % 4]
            buf[f * 2] = s
            buf[f * 2 + 1] = s
        }

        limiter.process(buffer: buf, frameCount: frames)

        // Check steady-state output after lookahead fill: samples should be attenuated below ~0.70
        // because ISP is ~1.414 * 0.9 = 1.273, requiring gain <= 0.966 / 1.273 ≈ 0.759!
        var steadyMax: Float = 0
        for f in 1000..<frames {
            steadyMax = max(steadyMax, abs(buf[f * 2]))
        }
        #expect(steadyMax < 0.78, "True-Peak detector must attenuate Nyquist ISP stream, got steadyMax=\(steadyMax)")
    }

    @Test("NaN and ±Infinity inputs are sanitized cleanly without poisoning subsequent audio")
    func nanAndInfSanitization() {
        let limiter = LookaheadLimiter(sampleRate: 48000.0)
        let frames = 1024
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        for f in 0..<frames {
            buf[f * 2] = 0.25
            buf[f * 2 + 1] = -0.25
        }
        buf[100 * 2] = .nan
        buf[101 * 2 + 1] = .infinity
        buf[102 * 2] = -.infinity

        limiter.process(buffer: buf, frameCount: frames)

        for i in 0..<(frames * 2) {
            #expect(buf[i].isFinite, "Sample \(i) was poisoned to non-finite")
            #expect(abs(buf[i]) <= limiter.ceiling)
        }
        // Later clean audio must recover cleanly
        let tailIdx = (frames - 1) * 2
        #expect(abs(buf[tailIdx] - 0.25) < 1e-4)
        #expect(abs(buf[tailIdx + 1] - (-0.25)) < 1e-4)
    }

    @Test("Stereo-linked limiting preserves exact L/R image ratio")
    func stereoImagePreservation() {
        let limiter = LookaheadLimiter(sampleRate: 48000.0)
        let frames = 2048
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        for f in 0..<frames {
            let s = Float(sin(2.0 * Double.pi * 500.0 * Double(f) / 48000.0))
            buf[f * 2] = 2.0 * s       // Left 2x louder than Right
            buf[f * 2 + 1] = 1.0 * s
        }

        limiter.process(buffer: buf, frameCount: frames)

        var maxRatioError: Float = 0
        for f in 600..<frames {
            let l = buf[f * 2]
            let r = buf[f * 2 + 1]
            if abs(r) > 0.05 {
                let ratio = l / r
                maxRatioError = max(maxRatioError, abs(ratio - 2.0))
            }
        }
        #expect(maxRatioError < 1e-4, "Stereo L/R ratio drifted by \(maxRatioError)")
    }

    @Test("Unity gain passes quiet audio bit-exact after latency delay")
    func unityGainBitExact() {
        let limiter = LookaheadLimiter(sampleRate: 48000.0)
        let frames = 1024
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { buf.deallocate() }

        var expected = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            let l = Float(0.2 * sin(2.0 * Double.pi * 440.0 * Double(f) / 48000.0))
            let r = Float(0.15 * cos(2.0 * Double.pi * 440.0 * Double(f) / 48000.0))
            buf[f * 2] = l
            buf[f * 2 + 1] = r
            expected[f * 2] = l
            expected[f * 2 + 1] = r
        }

        limiter.process(buffer: buf, frameCount: frames)

        let d = limiter.latencyFrames
        for f in d..<frames {
            #expect(buf[f * 2] == expected[(f - d) * 2])
            #expect(buf[f * 2 + 1] == expected[(f - d) * 2 + 1])
        }
    }
}

extension LookaheadLimiterTests {
    @Test("An intersample transient is limited identically across buffer boundaries")
    func blockInvariance() {
        func render(_ size: Int, onset: Int = 100) -> [Float] {
            let limiter = LookaheadLimiter(sampleRate: 48000)
            var audio = [Float](repeating: 0, count: 4096)
            for j in 0..<12 {
                let x: Float = min(j, 11 - j) % 2 == 1 ? 0.67 : -0.67
                audio[2 * (onset + j)] = x
                audio[2 * (onset + j) + 1] = x
            }
            audio[1800] = 0.68
            audio.withUnsafeMutableBufferPointer { p in
                for i in stride(from: 0, to: 2048, by: size) {
                    limiter.process(buffer: p.baseAddress! + 2 * i, frameCount: size)
                }
            }
            return audio
        }
        let small = render(512)
        #expect(small == render(1024))
        let delay = LookaheadLimiter(sampleRate: 48000).latencyFrames
        let isolated = render(512, onset: 500)
        var midpoint = 0.0
        var boundary = 0.0
        for j in 0..<12 {
            let angle = Double.pi * (Double(j) - 5.5)
            boundary += Double(isolated[2 * (delay + 500 + j)]) * sin(angle) / angle
            midpoint += Double(small[2 * (delay + 100 + j)]) * sin(angle) / angle
        }
        #expect(abs(boundary) <= Double(LookaheadLimiter.defaultCeiling))
        #expect(abs(midpoint) <= Double(LookaheadLimiter.defaultCeiling))
    }
}
