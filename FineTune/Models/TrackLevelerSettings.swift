// FineTune/Models/TrackLevelerSettings.swift
import Foundation

/// Per-app track-aware BS.1770-4 loudness leveler configuration.
/// Stored sparsely in `SettingsManager.Settings.appTrackLeveler` keyed by app
/// `persistenceIdentifier`.
nonisolated struct TrackLevelerSettings: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var targetLUFS: Float
    var maxBoostDB: Float
    var maxCutDB: Float

    static let `default` = TrackLevelerSettings()

    /// Supported 1-click loudness target presets in the UI.
    static let targetPresetsLUFS: [Float] = [-18.0, -16.0, -14.0]

    static let minTargetLUFS: Float = -24.0
    static let maxTargetLUFS: Float = -9.0
    static let minBoostDB: Float = 0.0
    static let maxBoostCeilingDB: Float = 15.0
    static let minCutDB: Float = 0.0
    static let maxCutCeilingDB: Float = 24.0

    init(
        isEnabled: Bool = false,
        targetLUFS: Float = -16.0,
        maxBoostDB: Float = 9.0,
        maxCutDB: Float = 14.0
    ) {
        self.isEnabled = isEnabled
        self.targetLUFS = targetLUFS
        self.maxBoostDB = maxBoostDB
        self.maxCutDB = maxCutDB
    }

    var isDefault: Bool {
        self == .default
    }

    func validated() -> TrackLevelerSettings {
        var copy = self
        if !copy.targetLUFS.isFinite { copy.targetLUFS = -16.0 }
        copy.targetLUFS = min(max(copy.targetLUFS, Self.minTargetLUFS), Self.maxTargetLUFS)

        if !copy.maxBoostDB.isFinite { copy.maxBoostDB = 9.0 }
        copy.maxBoostDB = min(max(copy.maxBoostDB, Self.minBoostDB), Self.maxBoostCeilingDB)

        if !copy.maxCutDB.isFinite { copy.maxCutDB = 14.0 }
        copy.maxCutDB = min(max(copy.maxCutDB, Self.minCutDB), Self.maxCutCeilingDB)

        return copy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        let targetLUFS = try c.decodeIfPresent(Float.self, forKey: .targetLUFS) ?? -16.0
        let maxBoostDB = try c.decodeIfPresent(Float.self, forKey: .maxBoostDB) ?? 9.0
        let maxCutDB = try c.decodeIfPresent(Float.self, forKey: .maxCutDB) ?? 14.0
        self = TrackLevelerSettings(
            isEnabled: isEnabled,
            targetLUFS: targetLUFS,
            maxBoostDB: maxBoostDB,
            maxCutDB: maxCutDB
        ).validated()
    }
}

/// Lock-free UI telemetry snapshot published by `TrackLeveler` from the RT thread.
nonisolated struct TrackLevelerStatus: Equatable, Sendable {
    enum Phase: UInt8, Codable, Equatable, Sendable {
        case disabled = 0
        case standby = 1
        case acquiring = 2
        case locked = 3
        case microGapVerify = 4
    }

    var phase: Phase
    var gainDB: Float
    var integratedLUFS: Float

    init(phase: Phase = .disabled, gainDB: Float = 0.0, integratedLUFS: Float = -70.0) {
        self.phase = phase
        self.gainDB = gainDB
        self.integratedLUFS = integratedLUFS
    }

    static let disabled = TrackLevelerStatus()
}
