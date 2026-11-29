// FineTuneTests/BS1770MeterTests.swift
import Foundation
import Testing
@testable import FineTune

@Suite("BS1770Meter & KWeightingFilter")
struct BS1770MeterTests {

    @Test("48 kHz K-weighting matches official ITU-R BS.1770-4 Table 1 coefficients")
    func matchesITUTable1At48kHz() {
        let filter = KWeightingFilter(sampleRate: 48000.0)
        let expected: [Double] = [
            // Stage 1
            1.53512485958697,
            -2.69169618940638,
            1.19839281085285,
            -1.69065929318241,
            0.73248077421585,
            // Stage 2
            1.0,
            -2.0,
            1.0,
            -1.99004745483398,
            0.99007225036621,
        ]
        let actual = filter.coefficients
        #expect(actual.count == expected.count)
        for i in 0..<expected.count {
            #expect(abs(actual[i] - expected[i]) < 1e-13, "Coeff[\(i)] mismatch: \(actual[i]) vs \(expected[i])")
        }
    }

    @Test("997 Hz 0 dBFS stereo sine reads ~0.00 LUFS across 44.1 kHz to 192 kHz",
          arguments: [44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0])
    func multiRateCalibrationAt997Hz(sampleRate: Double) {
        let meter = BS1770Meter(sampleRate: sampleRate)
        let totalFrames = Int(sampleRate * 2.0)  // 2 seconds
        let omega = 2.0 * Double.pi * 997.0 / sampleRate

        var lastSnap: BS1770Meter.HopSnapshot?
        for f in 0..<totalFrames {
            let s = Float(sin(omega * Double(f)))
            if let snap = meter.ingestStereoFrame(left: s, right: s) {
                lastSnap = snap
            }
        }

        // Wait: mono 0 dBFS sine on L and R simultaneously has power z_L + z_R = 0.5 + 0.5 = 1.0 -> 0.00 LUFS!
        // Because -0.691 + 10*log10(1.0 * 10^(+0.691/10)) = 0.00 LUFS.
        let momentary = lastSnap?.momentaryLUFS ?? -120.0
        let integrated = lastSnap?.integratedLUFS ?? -120.0
        #expect(abs(momentary - 0.0) < 0.015, "At \(sampleRate) Hz expected momentary ~0.0 LUFS, got \(momentary)")
        #expect(abs(integrated - 0.0) <= 0.06, "At \(sampleRate) Hz expected integrated within 0.1 LU bin (±0.05), got \(integrated)")
    }

    @Test("Uncorrelated and anti-phase stereo signals measure same LUFS as in-phase at equal channel power")
    func stereoPhaseInvariance() {
        let sr = 48000.0
        let frames = Int(sr * 1.5)

        func measure(leftFreq: Double, rightFreq: Double, rightSign: Float) -> Float {
            let meter = BS1770Meter(sampleRate: sr)
            var last: BS1770Meter.HopSnapshot?
            for f in 0..<frames {
                let l = Float(0.25 * sin(2.0 * Double.pi * leftFreq * Double(f) / sr))
                let r = rightSign * Float(0.25 * sin(2.0 * Double.pi * rightFreq * Double(f) / sr))
                if let snap = meter.ingestStereoFrame(left: l, right: r) {
                    last = snap
                }
            }
            return last?.integratedLUFS ?? -120.0
        }

        let inPhase = measure(leftFreq: 997.0, rightFreq: 997.0, rightSign: 1.0)
        let antiPhase = measure(leftFreq: 997.0, rightFreq: 997.0, rightSign: -1.0)
        let uncorrelated = measure(leftFreq: 997.0, rightFreq: 1003.0, rightSign: 1.0)

        #expect(abs(inPhase - antiPhase) < 0.05, "In-phase (\(inPhase)) vs anti-phase (\(antiPhase)) must match")
        #expect(abs(inPhase - uncorrelated) < 0.1, "In-phase (\(inPhase)) vs uncorrelated (\(uncorrelated)) must match")
    }

    @Test("Absolute gate rejects -75 LKFS silence and relative gate retroactively expels -38 LUFS intro")
    func dualStageGating() {
        let sr = 48000.0
        let meter = BS1770Meter(sampleRate: sr)
        let hopFrames = meter.hopFrames

        // Feed 2.0 s of -75 LKFS (below -70 LKFS absolute gate)
        let silentAmp = Float(pow(10.0, -75.0 / 20.0))
        var lastSnap: BS1770Meter.HopSnapshot?
        for f in 0..<(hopFrames * 20) {
            let s = silentAmp * Float(sin(2.0 * Double.pi * 1000.0 * Double(f) / sr))
            if let snap = meter.ingestStereoFrame(left: s, right: s) {
                lastSnap = snap
            }
        }
        #expect((lastSnap?.gatedBlockCount ?? 99) == 0, "Signals below -70 LKFS must never enter histogram")

        // Feed 4.0 s of -38 LUFS intro (passes -70 absolute gate)
        let introAmp = Float(pow(10.0, -38.0 / 20.0))
        for f in 0..<(hopFrames * 40) {
            let s = introAmp * Float(sin(2.0 * Double.pi * 997.0 * Double(f) / sr))
            if let snap = meter.ingestStereoFrame(left: s, right: s) {
                lastSnap = snap
            }
        }
        let introLUFS = lastSnap?.integratedLUFS ?? -120.0
        #expect(introLUFS < -35.0 && introLUFS > -41.0, "Intro-only integrated should be ~-38 LUFS, got \(introLUFS)")

        // Now feed 3.0 s of -14 LUFS main section: relative gate (-10 LU) must expel all -38 LUFS blocks
        let mainAmp = Float(pow(10.0, -14.0 / 20.0))
        for f in 0..<(hopFrames * 30) {
            let s = mainAmp * Float(sin(2.0 * Double.pi * 997.0 * Double(f) / sr))
            if let snap = meter.ingestStereoFrame(left: s, right: s) {
                lastSnap = snap
            }
        }
        let postMainLUFS = lastSnap?.integratedLUFS ?? -120.0
        #expect(abs(postMainLUFS - (-14.0)) < 0.5,
                "Relative gate must expel quiet intro so integrated snaps to ~-14.0 LUFS, got \(postMainLUFS)")
    }
}
