import Foundation
import Synchronization

/// One main-actor publisher, HAL readers. Sequential consistency orders reader
/// registration before pointer lookup and pointer replacement before reclamation.
/// The publisher keeps ownership until every earlier reader has left.
@MainActor
final class AudioSnapshot<Value: AnyObject & Sendable> {
    private nonisolated let pointer = Atomic<UInt>(0)
    private nonisolated let readers = Atomic<Int>(0)
    private(set) var current: Value?
    private var retired: [Value] = []

    func publish(_ value: Value?) {
        if let current { retired.append(current) }
        current = value
        pointer.store(value.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0,
                      ordering: .sequentiallyConsistent)
        if retired.count == 1 { reclaim() }
    }

    private func reclaim() {
        if readers.load(ordering: .sequentiallyConsistent) == 0 {
            retired.removeAll(keepingCapacity: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { self.reclaim() }
        }
    }

    nonisolated func withValue(_ body: (Value?) -> Void) {
        readers.wrappingAdd(1, ordering: .sequentiallyConsistent)
        if let p = UnsafeRawPointer(bitPattern: pointer.load(ordering: .sequentiallyConsistent)) {
            body(Unmanaged<Value>.fromOpaque(p).takeUnretainedValue())
        } else {
            body(nil)
        }
        readers.wrappingSubtract(1, ordering: .sequentiallyConsistent)
    }
}

nonisolated final class LevelerChain: Sendable {
    let leveler: TrackLeveler
    let limiter: LookaheadLimiter

    init(settings: TrackLevelerSettings, rate: Double, seed: TrackLeveler.SeedPolicy,
         reusing limiter: LookaheadLimiter? = nil) {
        leveler = TrackLeveler(settings: settings, sampleRate: rate, seed: seed)
        if let limiter, limiter.sampleRate == Float(rate) {
            self.limiter = limiter
        } else {
            self.limiter = LookaheadLimiter(sampleRate: Float(rate))
        }
    }
}
