// FineTune/Audio/Loudness/TrackLeveler.swift
import AudioToolbox
import Foundation
import Synchronization

/// Track-aware ReplayGain-style audio leveler driven by ITU-R BS.1770-4 gated
/// loudness integration (`BS1770Meter`) and a 4-state track-boundary / gain-locking
/// machine (`standby -> acquiring -> locked <-> microGapVerify`).
///
/// **RT-safety contract**:
/// - All mutable DSP state is owned exclusively by a single HAL I/O thread after `init`.
/// - Main-thread UI status polling reads lock-free `Atomic<UInt32>` telemetry fields.
/// - Settings changes, crossfade promotion, and rate changes instantiate a new
///   `TrackLeveler` seeded via `SeedPolicy` and publish both processors together.
nonisolated final class TrackLeveler: @unchecked Sendable {

    // MARK: - Lifecycle Seed Types

    struct StateSnapshot: Equatable, Sendable {
        var phase: TrackLevelerStatus.Phase
        var gainDB: Float
        var lockedRefLUFS: Float
        var lockedCeilingDB: Float
        var activeTimeSec: Float
        var standbyElapsedSec: Float
        var standbyUnlockGainDB: Float
        var seedGainDB: Float
        var seedLUFS: Float
        var sustainedShortTermLUFS: Float
    }

    enum SeedPolicy: Equatable, Sendable {
        /// Initial app launch or newly enabled leveler.
        case coldStart
        /// Device switch / crossfade secondary tap: preserves locked state identically.
        case preserveExact(StateSnapshot)
        /// DAC sample-rate switch (`44.1 <-> 96 kHz`): likely a new Hi-Res track, so
        /// unlocks softly from a safe capped seed gain and re-acquires quickly.
        case softUnlock(previousGainDB: Float)
        /// User changed target LUFS while enabled: keeps track lock and glides smoothly.
        case retarget(StateSnapshot)
    }

    // MARK: - Tuning Constants (Consensus Parameters)

    private static let activeHopThresholdLUFS: Float = -65.0
    private static let masteringSilenceThresholdLUFS: Float = -68.0
    private static let masteringSilencePeakThreshold: Float = 1.0e-3  // -60 dBFS

    private static let bitZeroUnlockDurationSec: Float = 0.35
    private static let masteringSilenceUnlockDurationSec: Float = 1.20
    private static let microGapMinSec: Float = 0.04

    private static let microGapProbeHops: Int = 12             // 1.2 s active probe
    private static let microGapSkipDeltaLU: Float = 4.5

    private static let whisperFloorLUFS: Float = -40.0
    private static let fullBoostLUFS: Float = -22.0

    private static let priorTauBoostSec: Float = 2.0
    private static let priorTauCutSec: Float = 0.3
    private static let maxBoostSlewPerHopDB: Float = 0.25       // +2.5 dB/s

    private static let minLockActiveSec: Float = 8.0
    private static let maxLockActiveSec: Float = 16.0
    private static let lockConvergenceToleranceDB: Float = 1.0

    private static let crestAllowanceLU: Float = 5.0
    private static let ratchetDeadbandLU: Float = 1.5
    private static let ratchetRefTauSec: Float = 0.8
    private static let ratchetGlideTauSec: Float = 0.6

    private static let standbyBoostHoldSec: Float = 5.0
    private static let standbyBoostBleedTauSec: Float = 15.0
    private static let standbyCutHoldSec: Float = 15.0
    private static let standbyCutBleedTauSec: Float = 45.0

    // MARK: - Immutable Configuration

    let settings: TrackLevelerSettings
    let sampleRate: Double

    private let meter: BS1770Meter
    private let sampleSmoothCoeff: Float
    private let sustAlphaUp: Float
    private let sustAlphaDown: Float
    private let ratchetRefAlpha: Float
    private let ratchetGlideAlpha: Float

    // MARK: - RT-Owned Mutable State

    private var phase: TrackLevelerStatus.Phase
    private var gainDB: Float
    private var currentLinearGain: Float
    private var targetLinearGain: Float

    private var lockedRefLUFS: Float
    private var lockedCeilingDB: Float
    private var activeTimeSec: Float
    private var standbyElapsedSec: Float
    private var standbyUnlockGainDB: Float
    private var seedGainDB: Float
    private var seedLUFS: Float
    private var sustainedShortTermLUFS: Float
    private var lastIntegratedLUFS: Float = -70.0

    private var masteringSilenceSec: Float = 0.0
    private var probeEnergySum: Double = 0.0
    private var probeHopCount: Int = 0

    // MARK: - Lock-Free Telemetry (Written on RT Thread, Read on Main Thread)

    private let atomicPhaseRaw = Atomic<UInt8>(0)
    private let atomicGainDBBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicIntegratedLUFSBits = Atomic<UInt32>(Float(-70.0).bitPattern)
    private let atomicLockedRefLUFSBits = Atomic<UInt32>(Float(-16.0).bitPattern)
    private let atomicLockedCeilingDBBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicActiveTimeSecBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicStandbyElapsedSecBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicStandbyUnlockGainDBBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicSeedGainDBBits = Atomic<UInt32>(Float(0).bitPattern)
    private let atomicSeedLUFSBits = Atomic<UInt32>(Float(-16.0).bitPattern)
    private let atomicSustainedSTLUFSBits = Atomic<UInt32>(Float(-16.0).bitPattern)

    // MARK: - Init

    init(
        settings: TrackLevelerSettings,
        sampleRate: Double,
        seed: SeedPolicy = .coldStart
    ) {
        let validatedSettings = settings.validated()
        let safeRate = (sampleRate.isFinite && sampleRate >= 8000.0) ? sampleRate : 48000.0
        self.settings = validatedSettings
        self.sampleRate = safeRate
        self.meter = BS1770Meter(sampleRate: safeRate)

        // 10 ms per-sample micro-smoother eliminates 10 Hz hop-boundary zipper steps.
        self.sampleSmoothCoeff = Float(1.0 - exp(-1.0 / (safeRate * 0.010)))
        self.sustAlphaUp = Float(1.0 - exp(-0.1 / 2.5))
        self.sustAlphaDown = Float(1.0 - exp(-0.1 / 1.0))
        self.ratchetRefAlpha = Float(1.0 - exp(-0.1 / Double(Self.ratchetRefTauSec)))
        self.ratchetGlideAlpha = Float(1.0 - exp(-0.1 / Double(Self.ratchetGlideTauSec)))

        if !validatedSettings.isEnabled {
            self.phase = .disabled
            self.gainDB = 0.0
            self.lockedRefLUFS = validatedSettings.targetLUFS
            self.lockedCeilingDB = 0.0
            self.activeTimeSec = 0.0
            self.standbyElapsedSec = 0.0
            self.standbyUnlockGainDB = 0.0
            self.seedGainDB = 0.0
            self.seedLUFS = validatedSettings.targetLUFS
            self.sustainedShortTermLUFS = validatedSettings.targetLUFS
        } else {
            switch seed {
            case .coldStart:
                self.phase = .standby
                self.gainDB = 0.0
                self.lockedRefLUFS = validatedSettings.targetLUFS
                self.lockedCeilingDB = 0.0
                self.activeTimeSec = 0.0
                self.standbyElapsedSec = 0.0
                self.standbyUnlockGainDB = 0.0
                self.seedGainDB = 0.0
                self.seedLUFS = validatedSettings.targetLUFS
                self.sustainedShortTermLUFS = validatedSettings.targetLUFS

            case .preserveExact(let snap):
                if snap.phase == .disabled {
                    self.phase = .standby
                    self.gainDB = 0.0
                    self.lockedRefLUFS = validatedSettings.targetLUFS
                    self.lockedCeilingDB = 0.0
                    self.activeTimeSec = 0.0
                    self.standbyElapsedSec = 0.0
                    self.standbyUnlockGainDB = 0.0
                    self.seedGainDB = 0.0
                    self.seedLUFS = validatedSettings.targetLUFS
                    self.sustainedShortTermLUFS = validatedSettings.targetLUFS
                } else {
                    self.phase = snap.phase
                    self.gainDB = Self.clamp(snap.gainDB, min: -validatedSettings.maxCutDB, max: validatedSettings.maxBoostDB)
                    self.lockedRefLUFS = snap.lockedRefLUFS
                    self.lockedCeilingDB = snap.lockedCeilingDB
                    self.activeTimeSec = snap.activeTimeSec
                    self.standbyElapsedSec = snap.standbyElapsedSec
                    self.standbyUnlockGainDB = snap.standbyUnlockGainDB
                    self.seedGainDB = snap.seedGainDB
                    self.seedLUFS = snap.seedLUFS
                    self.sustainedShortTermLUFS = snap.sustainedShortTermLUFS
                }

            case .softUnlock(let previousGainDB):
                let capped = Self.clamp(previousGainDB, min: -validatedSettings.maxCutDB, max: min(2.0, validatedSettings.maxBoostDB))
                self.phase = .acquiring
                self.gainDB = capped
                self.lockedRefLUFS = validatedSettings.targetLUFS - capped
                self.lockedCeilingDB = capped
                self.activeTimeSec = 0.0
                self.standbyElapsedSec = 0.0
                self.standbyUnlockGainDB = capped
                self.seedGainDB = capped
                self.seedLUFS = validatedSettings.targetLUFS - capped
                self.sustainedShortTermLUFS = validatedSettings.targetLUFS - capped

            case .retarget(let snap):
                if snap.phase == .disabled || snap.phase == .standby {
                    self.phase = .standby
                    self.gainDB = snap.gainDB
                    self.lockedRefLUFS = validatedSettings.targetLUFS
                    self.lockedCeilingDB = 0.0
                    self.activeTimeSec = 0.0
                    self.standbyElapsedSec = snap.standbyElapsedSec
                    self.standbyUnlockGainDB = snap.standbyUnlockGainDB
                    self.seedGainDB = snap.gainDB
                    self.seedLUFS = validatedSettings.targetLUFS
                    self.sustainedShortTermLUFS = snap.sustainedShortTermLUFS
                } else if snap.phase == .locked || snap.phase == .microGapVerify {
                    let retargeted = Self.desiredGainDB(
                        forLUFS: snap.lockedRefLUFS,
                        settings: validatedSettings
                    )
                    self.phase = .locked
                    self.gainDB = retargeted
                    self.lockedRefLUFS = snap.lockedRefLUFS
                    self.lockedCeilingDB = retargeted
                    self.activeTimeSec = snap.activeTimeSec
                    self.standbyElapsedSec = 0.0
                    self.standbyUnlockGainDB = retargeted
                    self.seedGainDB = retargeted
                    self.seedLUFS = snap.lockedRefLUFS
                    self.sustainedShortTermLUFS = snap.sustainedShortTermLUFS
                } else {
                    self.phase = .acquiring
                    self.gainDB = Self.clamp(snap.gainDB, min: -validatedSettings.maxCutDB, max: validatedSettings.maxBoostDB)
                    self.lockedRefLUFS = snap.lockedRefLUFS
                    self.lockedCeilingDB = snap.lockedCeilingDB
                    self.activeTimeSec = snap.activeTimeSec
                    self.standbyElapsedSec = 0.0
                    self.standbyUnlockGainDB = snap.gainDB
                    self.seedGainDB = snap.seedGainDB
                    self.seedLUFS = snap.seedLUFS
                    self.sustainedShortTermLUFS = snap.sustainedShortTermLUFS
                }
            }
        }

        let initialLinear = validatedSettings.isEnabled ? Self.dbToLinear(self.gainDB) : 1.0
        self.currentLinearGain = initialLinear
        self.targetLinearGain = initialLinear
        publishTelemetry()
    }

    // MARK: - Public Telemetry & Snapshots

    var isEnabled: Bool { settings.isEnabled }

    var currentStatus: TrackLevelerStatus {
        let phase = TrackLevelerStatus.Phase(rawValue: atomicPhaseRaw.load(ordering: .relaxed)) ?? .disabled
        let gain = Float(bitPattern: atomicGainDBBits.load(ordering: .relaxed))
        let lufs = Float(bitPattern: atomicIntegratedLUFSBits.load(ordering: .relaxed))
        return TrackLevelerStatus(phase: phase, gainDB: gain, integratedLUFS: lufs)
    }

    var currentSnapshot: StateSnapshot {
        StateSnapshot(
            phase: TrackLevelerStatus.Phase(rawValue: atomicPhaseRaw.load(ordering: .relaxed)) ?? .disabled,
            gainDB: Float(bitPattern: atomicGainDBBits.load(ordering: .relaxed)),
            lockedRefLUFS: Float(bitPattern: atomicLockedRefLUFSBits.load(ordering: .relaxed)),
            lockedCeilingDB: Float(bitPattern: atomicLockedCeilingDBBits.load(ordering: .relaxed)),
            activeTimeSec: Float(bitPattern: atomicActiveTimeSecBits.load(ordering: .relaxed)),
            standbyElapsedSec: Float(bitPattern: atomicStandbyElapsedSecBits.load(ordering: .relaxed)),
            standbyUnlockGainDB: Float(bitPattern: atomicStandbyUnlockGainDBBits.load(ordering: .relaxed)),
            seedGainDB: Float(bitPattern: atomicSeedGainDBBits.load(ordering: .relaxed)),
            seedLUFS: Float(bitPattern: atomicSeedLUFSBits.load(ordering: .relaxed)),
            sustainedShortTermLUFS: Float(bitPattern: atomicSustainedSTLUFSBits.load(ordering: .relaxed))
        )
    }

    // MARK: - Real-Time Processing

    /// Ingest one pre-fader stereo frame and return the smoothed linear leveler gain.
    /// RT-safe: zero allocations, zero locks, zero ObjC/logging.
    @inline(__always)
    func processFrameGain(left: Float, right: Float) -> Float {
        guard settings.isEnabled else { return 1.0 }

        if let hop = meter.ingestStereoFrame(left: left, right: right) {
            handleHop(hop)
        }

        currentLinearGain += (targetLinearGain - currentLinearGain) * sampleSmoothCoeff
        return currentLinearGain
    }

    /// Keeps BS.1770 gating and track-boundary detection alive in the background while
    /// the app is muted in ToneDesk (`_isMuted == true`), preventing unmute blasts
    /// when tracks change while muted.
    func analyzeMutedBuffer(inputBuffers: UnsafeMutableAudioBufferListPointer) {
        guard settings.isEnabled, inputBuffers.count > 0 else { return }
        let inputBuffer = inputBuffers[inputBuffers.count - 1]
        guard let inputData = inputBuffer.mData else { return }

        let samples = inputData.assumingMemoryBound(to: Float.self)
        let channels = max(1, Int(inputBuffer.mNumberChannels))
        let sampleCount = Int(inputBuffer.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = sampleCount / channels
        guard frameCount > 0 else { return }

        if channels >= 2 {
            for frame in 0..<frameCount {
                let base = frame * channels
                _ = processFrameGain(left: samples[base], right: samples[base + 1])
            }
        } else {
            for frame in 0..<frameCount {
                let s = samples[frame]
                _ = processFrameGain(left: s, right: s)
            }
        }
    }

    // MARK: - State Machine (Runs Once per 100 ms Hop)

    private func handleHop(_ hop: BS1770Meter.HopSnapshot) {
        if hop.gatedBlockCount > 0 {
            lastIntegratedLUFS = hop.integratedLUFS
        } else if hop.subBlockCount > 0 {
            lastIntegratedLUFS = hop.momentaryLUFS
        }

        // 1. Update Tier 2 mastering-silence accumulator
        if hop.hopLUFS < Self.masteringSilenceThresholdLUFS && hop.hopPeak < Self.masteringSilencePeakThreshold {
            masteringSilenceSec += 0.1
        } else {
            masteringSilenceSec = 0.0
        }

        let maxZeroGapSec = max(hop.completedZeroRunSec, hop.trailingZeroRunSec)
        let isDefiniteSilenceGap = (maxZeroGapSec >= Self.bitZeroUnlockDurationSec)
            || (masteringSilenceSec >= Self.masteringSilenceUnlockDurationSec)
        let isActiveSignal = hop.hopLUFS > Self.activeHopThresholdLUFS
            && hop.hopPeak >= BS1770Meter.bitZeroThreshold

        // 2. Check definite Track Boundary Unlock (Tiers 1 & 2)
        if phase != .standby && isDefiniteSilenceGap {
            transitionToStandby()
        }

        // 3. State-specific transition & gain evaluation
        switch phase {
        case .disabled:
            break

        case .standby:
            if isActiveSignal && hop.trailingZeroRunSec < Self.bitZeroUnlockDurationSec {
                // Waking up into a new track
                meter.resetIntegration(keepCurrentSubBlock: true)
                seedGainDB = gainDB
                seedLUFS = settings.targetLUFS - gainDB
                activeTimeSec = 0.0
                standbyElapsedSec = 0.0
                masteringSilenceSec = 0.0
                sustainedShortTermLUFS = hop.hopLUFS
                phase = .acquiring
                stepAcquiring(hop: hop)
            } else {
                standbyElapsedSec += 0.1
                gainDB = standbyBleedGain(
                    unlockGainDB: standbyUnlockGainDB,
                    elapsedSec: standbyElapsedSec
                )
            }

        case .acquiring:
            stepAcquiring(hop: hop)

        case .locked:
            // Tier 3: pre-buffered Next-Track skip micro-gap detector (40–349 ms bit-zero)
            if isActiveSignal
                && hop.completedZeroRunSec >= Self.microGapMinSec
                && hop.completedZeroRunSec < Self.bitZeroUnlockDurationSec {
                phase = .microGapVerify
                probeEnergySum = hop.hopEnergy
                probeHopCount = 1
            } else {
                stepLocked(hop: hop)
            }

        case .microGapVerify:
            if isActiveSignal {
                probeEnergySum += hop.hopEnergy
                probeHopCount += 1
            }
            if probeHopCount >= Self.microGapProbeHops {
                let probeLUFS = BS1770Meter.energyToLUFS(probeEnergySum / Double(probeHopCount))
                if abs(probeLUFS - lockedRefLUFS) > Self.microGapSkipDeltaLU {
                    // Confirmed track skip! Re-acquire seeded near current gain (capped safely).
                    meter.resetIntegration(keepCurrentSubBlock: true)
                    let safeSeedGain = Self.clamp(gainDB, min: -settings.maxCutDB, max: min(2.0, settings.maxBoostDB))
                    gainDB = safeSeedGain
                    seedGainDB = safeSeedGain
                    seedLUFS = probeLUFS
                    activeTimeSec = 1.2
                    sustainedShortTermLUFS = probeLUFS
                    phase = .acquiring
                    stepAcquiring(hop: hop)
                } else {
                    // Stutter edit or same-loudness track: resume locked seamlessly.
                    phase = .locked
                    stepLocked(hop: hop)
                }
            }
        }

        targetLinearGain = Self.dbToLinear(gainDB)
        publishTelemetry()
    }

    private func transitionToStandby() {
        phase = .standby
        standbyElapsedSec = 0.0
        // Release a previous track’s positive gain during confirmed silence.
        gainDB = min(0, gainDB)
        standbyUnlockGainDB = gainDB
        probeEnergySum = 0.0
        probeHopCount = 0
    }

    private func stepAcquiring(hop: BS1770Meter.HopSnapshot) {
        updateSustainedShortTerm(hop.shortTermLUFS)

        let measuredI: Float
        if hop.gatedBlockCount > 0 {
            measuredI = hop.integratedLUFS
        } else {
            measuredI = hop.momentaryLUFS
        }

        if hop.momentaryLUFS > -70.0 {
            activeTimeSec += 0.1
        }

        // Asymmetric prior shrinkage: fast trust for loud cuts, cautious trust for quiet boosts.
        let tauPrior = (measuredI < seedLUFS) ? Self.priorTauBoostSec : Self.priorTauCutSec
        let wPrior = exp(-activeTimeSec / tauPrior)
        var lHat = wPrior * seedLUFS + (1.0 - wPrior) * measuredI

        // During the first 500 ms before the 400 ms window stabilizes, let loud 100 ms peaks cut fast.
        if activeTimeSec <= 0.5 && hop.hopLUFS > lHat {
            lHat = hop.hopLUFS
        }

        // The prior may be much louder than the actual intro. Never let it
        // authorize a boost that the measured signal would not allow.
        let estimate = Self.desiredGainDB(forLUFS: lHat, settings: settings)
        let desiredDB = measuredI <= Self.whisperFloorLUFS ? min(0, estimate) : estimate

        // Expanding horizon smoothing over activeTimeSec in [0, 8 s]
        let progress = Self.clamp(activeTimeSec / Self.minLockActiveSec, min: 0.0, max: 1.0)
        let tauCut: Float = 0.25 + 1.25 * progress * progress
        let tauBoost: Float = 0.80 + 1.70 * progress * progress
        if desiredDB < gainDB {
            let alpha = Float(1.0 - exp(-0.1 / Double(tauCut)))
            let delta = alpha * (desiredDB - gainDB)
            gainDB = Self.clamp(gainDB + delta, min: -settings.maxCutDB, max: settings.maxBoostDB)
        } else if gainDB < 0.0 && activeTimeSec >= 0.4 {
            // Releasing attenuation from a previous loud track back toward 0 dB unity
            let tauRelease: Float = 0.60 + 1.40 * progress * progress
            let alpha = Float(1.0 - exp(-0.1 / Double(tauRelease)))
            let targetUpToUnity = min(desiredDB, 0.0)
            var nextGain = gainDB + min(alpha * (desiredDB - gainDB), 0.50)
            if nextGain > targetUpToUnity {
                // Above 0 dB, enforce the strict +0.25 dB/hop boost slew cap
                let boostAlpha = Float(1.0 - exp(-0.1 / Double(tauBoost)))
                let fromZero = min(boostAlpha * desiredDB, Self.maxBoostSlewPerHopDB)
                nextGain = min(nextGain, fromZero)
            }
            gainDB = Self.clamp(nextGain, min: -settings.maxCutDB, max: settings.maxBoostDB)
        } else {
            let alpha = Float(1.0 - exp(-0.1 / Double(tauBoost)))
            let rawDelta = alpha * (desiredDB - gainDB)
            let slewedDelta = min(rawDelta, Self.maxBoostSlewPerHopDB)
            gainDB = Self.clamp(gainDB + slewedDelta, min: -settings.maxCutDB, max: settings.maxBoostDB)
        }

        let converged = activeTimeSec >= Self.minLockActiveSec
            && abs(desiredDB - gainDB) < Self.lockConvergenceToleranceDB
        if converged || activeTimeSec >= Self.maxLockActiveSec {
            lockedRefLUFS = lHat
            lockedCeilingDB = gainDB
            phase = .locked
        }
    }

    private func stepLocked(hop: BS1770Meter.HopSnapshot) {
        updateSustainedShortTerm(hop.shortTermLUFS)

        let baseI = hop.gatedBlockCount > 0 ? hop.integratedLUFS : lockedRefLUFS
        let lEff = max(baseI, sustainedShortTermLUFS - Self.crestAllowanceLU)

        // Deadbanded one-way downward ratchet: 0.000 dB upward gain change in LOCKED.
        if lEff > lockedRefLUFS + Self.ratchetDeadbandLU {
            lockedRefLUFS += ratchetRefAlpha * (lEff - lockedRefLUFS)
        }

        // Always finish gliding monotonically downward to desiredTarget so gainDB is never
        // stranded mid-glide once lockedRefLUFS settles within the 1.5 LU deadband.
        let desiredTarget = min(lockedCeilingDB, Self.desiredGainDB(forLUFS: lockedRefLUFS, settings: settings))
        if desiredTarget < gainDB {
            let nextGain = gainDB + ratchetGlideAlpha * (desiredTarget - gainDB)
            gainDB = min(gainDB, nextGain)
        }
    }

    private func updateSustainedShortTerm(_ shortTermLUFS: Float) {
        guard shortTermLUFS > -100.0 else { return }
        let alpha = shortTermLUFS > sustainedShortTermLUFS ? sustAlphaUp : sustAlphaDown
        sustainedShortTermLUFS += alpha * (shortTermLUFS - sustainedShortTermLUFS)
    }

    private func standbyBleedGain(unlockGainDB: Float, elapsedSec: Float) -> Float {
        if unlockGainDB > 0 {
            let excess = max(0.0, elapsedSec - Self.standbyBoostHoldSec)
            return unlockGainDB * exp(-excess / Self.standbyBoostBleedTauSec)
        } else {
            let excess = max(0.0, elapsedSec - Self.standbyCutHoldSec)
            return unlockGainDB * exp(-excess / Self.standbyCutBleedTauSec)
        }
    }

    private func publishTelemetry() {
        atomicPhaseRaw.store(phase.rawValue, ordering: .relaxed)
        atomicGainDBBits.store(gainDB.bitPattern, ordering: .relaxed)
        atomicIntegratedLUFSBits.store(lastIntegratedLUFS.bitPattern, ordering: .relaxed)
        atomicLockedRefLUFSBits.store(lockedRefLUFS.bitPattern, ordering: .relaxed)
        atomicLockedCeilingDBBits.store(lockedCeilingDB.bitPattern, ordering: .relaxed)
        atomicActiveTimeSecBits.store(activeTimeSec.bitPattern, ordering: .relaxed)
        atomicStandbyElapsedSecBits.store(standbyElapsedSec.bitPattern, ordering: .relaxed)
        atomicStandbyUnlockGainDBBits.store(standbyUnlockGainDB.bitPattern, ordering: .relaxed)
        atomicSeedGainDBBits.store(seedGainDB.bitPattern, ordering: .relaxed)
        atomicSeedLUFSBits.store(seedLUFS.bitPattern, ordering: .relaxed)
        atomicSustainedSTLUFSBits.store(sustainedShortTermLUFS.bitPattern, ordering: .relaxed)
    }

    // MARK: - Pure Math Helpers

    /// Pure 1:1 ReplayGain gain law with $C^1$ Hermite Whisper-Protection ceiling
    /// between `-40.0 LUFS` (0 dB boost) and `-22.0 LUFS` (full `maxBoostDB`).
    static func desiredGainDB(forLUFS lufs: Float, settings: TrackLevelerSettings) -> Float {
        let u = clamp((lufs - whisperFloorLUFS) / (fullBoostLUFS - whisperFloorLUFS), min: 0.0, max: 1.0)
        let whisperMaxBoost = settings.maxBoostDB * u * u * (3.0 - 2.0 * u)
        let raw = settings.targetLUFS - lufs
        return clamp(raw, min: -settings.maxCutDB, max: whisperMaxBoost)
    }

    @inline(__always)
    static func dbToLinear(_ db: Float) -> Float {
        pow(10.0, db / 20.0)
    }

    @inline(__always)
    static func clamp(_ value: Float, min: Float, max: Float) -> Float {
        Swift.min(Swift.max(value, min), max)
    }
}
