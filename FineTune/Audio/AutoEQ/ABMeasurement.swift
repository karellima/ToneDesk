import Foundation
import Synchronization

/// One stereo writer. Once complete, the sample storage is immutable and
/// ownership passes to the analysis worker via the release/acquire flag.
nonisolated final class ABSample: @unchecked Sendable {
    let rate: Double
    private let count: Int
    private let samples: UnsafeMutablePointer<Float>
    private var written = 0
    private let ready = Atomic<Bool>(false)
    var complete: Bool { ready.load(ordering: .acquiring) }

    init(rate: Double) {
        self.rate = rate
        count = Int(rate * 3) * 2
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
    }

    deinit { samples.deallocate() }

    func append(_ input: UnsafePointer<Float>, frames: Int) {
        let n = min(count - written, frames * 2)
        guard n > 0 else { return }
        samples.advanced(by: written).update(from: input, count: n)
        written += n
        if written == count { ready.store(true, ordering: .releasing) }
    }

    func loudness(using processor: AutoEQProcessor) -> Float? {
        guard complete, processor.activeFilterCount > 0 else { return nil }
        // Finish the initial dry-to-wet transition before measuring.
        var audio = [Float](repeating: 0, count: count)
        audio.withUnsafeMutableBufferPointer { buf in
            let p = buf.baseAddress!
            processor.process(input: p, output: p, frameCount: Int(rate * 0.05))
            processor.process(input: samples, output: p, frameCount: count / 2)
        }
        let meter = BS1770Meter(sampleRate: rate)
        var result: Float?
        for i in stride(from: 0, to: count, by: 2) {
            if let hop = meter.ingestStereoFrame(left: audio[i], right: audio[i + 1]),
               hop.gatedBlockCount > 0 { result = hop.integratedLUFS }
        }
        return result
    }
}

struct ABMeasurementKey: Equatable {
    let uid: String
    let a: AutoEQProfile
    let b: AutoEQProfile
    let preamp: Bool
}

extension AudioEngine {
    var measurementKey: ABMeasurementKey? {
        let ab = autoEQAB
        guard ab.levelMatch, ab.isConfigured, let uid = autoEQTargetDeviceUID,
              let idA = ab.profileA, let idB = ab.profileB else { return nil }
        func profile(_ id: String) -> AutoEQProfile? {
            guard let base = autoEQProfileManager.profile(for: id) else { return nil }
            return DeviceParametricEQ.combinedProfile(deviceUID: uid, baseAutoEQ: base,
                parametricEQ: settingsManager.getDeviceParametricEQ(for: uid))
        }
        guard let a = profile(idA), let b = profile(idB) else { return nil }
        return ABMeasurementKey(uid: uid, a: a, b: b, preamp: settingsManager.autoEQPreampEnabled)
    }

    func resetABMeasurement() {
        measuredAB = nil
        measurementMessage = nil
        applyAutoEQToAllTaps()
    }

    func measureAB() async {
        guard !measuringAB, let key = measurementKey else { return }
        guard let tap = measurementTap(uid: key.uid), let sample = tap.beginABSample() else {
            measurementMessage = "Play audio on the default output and retry."
            return
        }
        measuringAB = true
        measurementMessage = "Measuring \(tap.app.name)…"
        defer {
            tap.endABSample()
            measuringAB = false
        }
        for _ in 0..<50 {
            if sample.complete || Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard sample.complete, !Task.isCancelled, tap.currentDeviceUID == key.uid,
              tap.captureRate == sample.rate, measurementKey == key else {
            measurementMessage = "Measurement interrupted. Check stereo playback and retry."
            return
        }
        func prepare(_ profile: AutoEQProfile) -> AutoEQProcessor {
            let processor = AutoEQProcessor(sampleRate: sample.rate)
            processor.setPreampEnabled(key.preamp)
            processor.updateProfile(profile)
            return processor
        }
        let a = prepare(key.a), b = prepare(key.b)
        let levels = await Task.detached(priority: .userInitiated) {
            (sample.loudness(using: a), sample.loudness(using: b))
        }.value
        guard let la = levels.0, let lb = levels.1, measurementKey == key,
              abs(la - lb) <= 30 else {
            measurementMessage = "No reliable match. Retry with steady playback."
            return
        }
        measuredAB = (key, min(0, lb - la), min(0, la - lb), tap.app.name)
        measurementMessage = nil
        applyAutoEQToAllTaps()
    }
}
