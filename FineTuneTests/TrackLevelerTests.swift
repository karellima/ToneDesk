// FineTuneTests/TrackLevelerTests.swift
import Foundation
import Testing
@testable import FineTune

@Suite("TrackLeveler — Gain Lock & Boundary Detection")
struct TrackLevelerTests {

    private func feedSine(
        _ leveler: TrackLeveler,
        seconds: Double,
        lufs: Double,
        sampleRate: Double = 48000.0,
        freq: Double = 997.0
    ) {
        // Stereo 997 Hz sine: L=R=A*sin -> K-weighted power ≈ A^2 -> LUFS ≈ 20*log10(A)
        let amp = Float(pow(10.0, lufs / 20.0))
        let totalFrames = Int((seconds * sampleRate).rounded())
        let omega = 2.0 * Double.pi * freq / sampleRate
        for f in 0..<totalFrames {
            let s = amp * Float(sin(omega * Double(f)))
            _ = leveler.processFrameGain(left: s, right: s)
        }
    }

    private func feedSilence(_ leveler: TrackLeveler, seconds: Double, amplitude: Float = 0.0, sampleRate: Double = 48000.0) {
        let totalFrames = Int((seconds * sampleRate).rounded())
        for f in 0..<totalFrames {
            let s = amplitude == 0.0 ? 0.0 : amplitude * Float(sin(2.0 * Double.pi * 440.0 * Double(f) / sampleRate))
            _ = leveler.processFrameGain(left: s, right: s)
        }
    }

    @Test("Acquires and locks within ~8–12 s on -8 LUFS track targeting -16 LUFS, then freezes on quiet bridge")
    func locksAndPreservesInternalDynamics() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        // Feed 13 s of -8 LUFS track
        feedSine(leveler, seconds: 13.0, lufs: -8.0)

        let statusAtLock = leveler.currentStatus
        #expect(statusAtLock.phase == .locked, "Should reach .locked by 12 s, got \(statusAtLock.phase)")
        #expect(abs(statusAtLock.gainDB - (-8.0)) < 0.6,
                "Expected ~-8.0 dB cut for -8 LUFS -> -16 LUFS, got \(statusAtLock.gainDB)")

        // Now play a quiet -26 LUFS bridge for 15 s: gain must NEVER move upward (0.000 dB change)
        feedSine(leveler, seconds: 15.0, lufs: -26.0)
        let statusAfterBridge = leveler.currentStatus
        #expect(statusAfterBridge.phase == .locked)
        #expect(statusAfterBridge.gainDB == statusAtLock.gainDB,
                "Locked gain must not pump upward on quiet bridge (\(statusAtLock.gainDB) -> \(statusAfterBridge.gainDB))")
    }

    @Test("25s quiet -30 LUFS intro followed by -8 LUFS drop ratchets down smoothly via relative gate")
    func quietIntroThenLoudDrop() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        // 25 s quiet -30 LUFS intro
        feedSine(leveler, seconds: 25.0, lufs: -30.0)
        let introStatus = leveler.currentStatus
        #expect(introStatus.phase == .locked)
        // Whisper ceiling at -30 LUFS caps boost cleanly around +4.6 dB (not +14 dB!)
        #expect(introStatus.gainDB > 2.0 && introStatus.gainDB < 6.0,
                "Whisper protection should cap -30 LUFS intro boost around +4.6 dB, got \(introStatus.gainDB)")

        // Sudden -8 LUFS drop for 6 s -> BS.1770 relative gate + downward ratchet pulls gain down to ~-8 dB
        feedSine(leveler, seconds: 6.0, lufs: -8.0)
        let dropStatus = leveler.currentStatus
        #expect(dropStatus.gainDB < -5.5,
                "One-way downward ratchet + relative gate must pull gain down on drop, got \(dropStatus.gainDB)")
    }

    @Test("Brief 2 s fortissimo spike (+7 LU above locked track) does not pump gain")
    func briefFortissimoDoesNotPump() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        feedSine(leveler, seconds: 30.0, lufs: -18.0)
        let beforeSpike = leveler.currentStatus
        #expect(beforeSpike.phase == .locked)

        // 2 s fortissimo at -11 LUFS (+7 LU above track, but crest allowance + 2.5 s sustAttack absorb it)
        feedSine(leveler, seconds: 2.0, lufs: -11.0)
        let afterSpike = leveler.currentStatus
        #expect(abs(afterSpike.gainDB - beforeSpike.gainDB) < 0.25,
                "Brief 2 s fortissimo should not cause pumping: \(beforeSpike.gainDB) -> \(afterSpike.gainDB)")
    }

    @Test("Tier 1 (>= 400 ms bit-zero silence) unlocks track and adapts to next track")
    func tier1SilenceUnlocksForNewTrack() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        // Track 1: loud -8 LUFS
        feedSine(leveler, seconds: 13.0, lufs: -8.0)
        #expect(leveler.currentStatus.phase == .locked)
        #expect(leveler.currentStatus.gainDB < -7.0)

        // 0.5 s track gap
        feedSilence(leveler, seconds: 0.5)
        #expect(leveler.currentStatus.phase == .standby, "500 ms bit-zero silence must unlock to standby")

        // Track 2: quieter -21 LUFS master -> adapts upward toward +5 dB
        feedSine(leveler, seconds: 13.0, lufs: -21.0)
        #expect(leveler.currentStatus.phase == .locked)
        #expect(leveler.currentStatus.gainDB > 3.5,
                "After unlock, Track 2 (-21 LUFS) should adapt toward +5 dB, got \(leveler.currentStatus.gainDB)")
    }

    @Test("Gapless album (0 ms gap) stays locked in Album Mode")
    func gaplessAlbumMaintainsGain() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        // Track 1 (-15 LUFS)
        feedSine(leveler, seconds: 14.0, lufs: -15.0)
        let track1Gain = leveler.currentStatus.gainDB
        #expect(leveler.currentStatus.phase == .locked)

        // Gapless transition straight to Track 2 (-20 LUFS) with 0 ms silence
        feedSine(leveler, seconds: 10.0, lufs: -20.0)
        #expect(leveler.currentStatus.phase == .locked)
        #expect(leveler.currentStatus.gainDB == track1Gain,
                "Gapless transition to quieter Track 2 must preserve album gain (\(track1Gain) vs \(leveler.currentStatus.gainDB))")
    }

    @Test("Classical Generalpause (-58 dBFS hall floor for 1.5 s) stays locked while -70 LKFS mastering gap unlocks")
    func masteringSilenceVsGeneralpause() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        feedSine(leveler, seconds: 13.0, lufs: -16.0)
        #expect(leveler.currentStatus.phase == .locked)

        // 1.5 s concert-hall noise floor at -58 dBFS -> must NOT unlock
        let hallAmp = Float(pow(10.0, -58.0 / 20.0))
        feedSilence(leveler, seconds: 1.5, amplitude: hallAmp)
        #expect(leveler.currentStatus.phase == .locked, "Hall reverb at -58 dBFS must not false-unlock")

        // 1.5 s mastering black at -72 dBFS (< -68 LKFS & < -60 dBFS) -> MUST unlock
        let blackAmp = Float(pow(10.0, -72.0 / 20.0))
        feedSilence(leveler, seconds: 1.5, amplitude: blackAmp)
        #expect(leveler.currentStatus.phase == .standby, "1.5 s mastering silence <-68 LKFS must unlock")
    }

    @Test("Tier 3 micro-gap (80 ms): large loudness delta confirms skip; same-loudness stutter stays locked")
    func tier3MicroGapSkipVsStutter() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let leveler = TrackLeveler(settings: settings, sampleRate: 48000.0)

        feedSine(leveler, seconds: 13.0, lufs: -8.0)
        let lockedGain = leveler.currentStatus.gainDB
        #expect(leveler.currentStatus.phase == .locked)

        // 80 ms micro-gap followed by same-loudness -9 LUFS stutter edit (delta 1 LU <= 4.5 LU)
        feedSilence(leveler, seconds: 0.08)
        feedSine(leveler, seconds: 1.6, lufs: -9.0)
        #expect(leveler.currentStatus.phase == .locked)
        #expect(leveler.currentStatus.gainDB == lockedGain, "Stutter edit must preserve locked gain")

        // 80 ms micro-gap followed by -21 LUFS Next-Track skip (delta 13 LU > 4.5 LU)
        feedSilence(leveler, seconds: 0.08)
        feedSine(leveler, seconds: 2.0, lufs: -21.0)
        #expect(leveler.currentStatus.phase == .acquiring,
                "Confirmed Next-Track skip (> 4.5 LU delta) should enter .acquiring")
    }

    @Test("SeedPolicy .preserveExact keeps locked gain across device switch; .softUnlock resets cleanly on rate change")
    func seedPolicies() {
        let settings = TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
        let primary = TrackLeveler(settings: settings, sampleRate: 48000.0)
        feedSine(primary, seconds: 13.0, lufs: -9.0)
        let snap = primary.currentSnapshot
        #expect(snap.phase == .locked)

        let secondary = TrackLeveler(settings: settings, sampleRate: 96000.0, seed: .preserveExact(snap))
        #expect(secondary.currentStatus.phase == .locked)
        #expect(abs(secondary.currentStatus.gainDB - snap.gainDB) < 0.01)

        let reRated = TrackLeveler(settings: settings, sampleRate: 96000.0, seed: .softUnlock(previousGainDB: snap.gainDB))
        #expect(reRated.currentStatus.phase == .acquiring)
        #expect(abs(reRated.currentStatus.gainDB - snap.gainDB) < 0.01)
    }
}

extension TrackLevelerTests {
    @Test("Quiet acquisition cannot boost a signal below the whisper floor")
    func quietAcquisition() {
        let leveler = TrackLeveler(settings: .init(isEnabled: true), sampleRate: 48000)
        var peak: Float = 0
        for i in 0..<240000 {
            let x = 0.00794 * sin(Float(i % 48) * .pi / 24)
            peak = max(peak, leveler.processFrameGain(left: x, right: x))
        }
        #expect(peak <= 1)
    }
}
