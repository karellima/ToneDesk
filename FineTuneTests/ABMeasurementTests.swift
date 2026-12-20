import Foundation
import Testing
@testable import FineTune

@MainActor
struct ABMeasurementTests {
    @Test("Both profiles see the same three seconds, silence cannot establish a match")
    func compare() throws {
        func processor(_ gain: Float) -> AutoEQProcessor {
            let processor = AutoEQProcessor(sampleRate: 48000)
            processor.updateProfile(AutoEQProfile(
                id: "test", name: "Test", source: .imported, preampDB: 0,
                filters: [AutoEQFilter(type: .peaking, frequency: 1000, gainDB: gain, q: 1)],
                optimizedSampleRate: nil))
            return processor
        }
        let sample = ABSample(rate: 48000)
        let silence = ABSample(rate: 48000)
        let zeros = [Float](repeating: 0, count: 96000)
        let block: [Float] = (0..<96000).map { i in
            0.1 * sin(Float((i / 2) % 48) * Float.pi / 24)
        }
        for _ in 0..<3 {
            #expect(!sample.complete)
            sample.append(block, frames: 48000)
            silence.append(zeros, frames: 48000)
        }
        #expect(sample.complete)
        sample.append(zeros, frames: 48000)
        let flat = try #require(sample.loudness(using: processor(0)))
        let boosted = try #require(sample.loudness(using: processor(6)))
        #expect(abs(boosted - flat - 6) < 0.15)
        #expect(silence.loudness(using: processor(6)) == nil)
    }

    @Test("Publishing a replacement keeps the in-flight pair alive")
    func replace() {
        let slot = AudioSnapshot<LevelerChain>()
        slot.publish(LevelerChain(settings: .init(isEnabled: true), rate: 48000, seed: .coldStart))
        slot.withValue { old in
            slot.publish(nil)
            #expect(old?.limiter.sampleRate == 48000)
            #expect(old?.leveler.isEnabled == true)
        }
        slot.withValue { #expect($0 == nil) }
    }
}
