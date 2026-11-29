// FineTuneTests/URLHandlerTrackLevelerTests.swift
import AppKit
import Foundation
import Testing
@testable import FineTune

@MainActor
private final class MockURLHandlerEngine: URLHandlerEngine {
    var apps: [AudioApp] = []
    let settingsManager: SettingsManager

    private var activeLevelers: [pid_t: TrackLevelerSettings] = [:]

    init(settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
    }

    func setVolume(for app: AudioApp, to volume: Float) {}
    func getVolume(for app: AudioApp) -> Float { 1.0 }
    func setMute(for app: AudioApp, to muted: Bool) {}
    func getMute(for app: AudioApp) -> Bool { false }
    func setDevice(for app: AudioApp, deviceUID: String?) {}
    func setVolumeForInactive(identifier: String, to volume: Float) {}
    func setMuteForInactive(identifier: String, to muted: Bool) {}
    func getMuteForInactive(identifier: String) -> Bool { false }

    func setTrackLeveler(_ settings: TrackLevelerSettings, for app: AudioApp) {
        activeLevelers[app.id] = settings
        settingsManager.setTrackLevelerSettings(settings, for: app.persistenceIdentifier)
    }

    func getTrackLeveler(for app: AudioApp) -> TrackLevelerSettings {
        activeLevelers[app.id] ?? settingsManager.getTrackLevelerSettings(for: app.persistenceIdentifier)
    }

    func setTrackLevelerForInactive(_ settings: TrackLevelerSettings, identifier: String) {
        settingsManager.setTrackLevelerSettings(settings, for: identifier)
    }

    func getTrackLevelerForInactive(identifier: String) -> TrackLevelerSettings {
        settingsManager.getTrackLevelerSettings(for: identifier)
    }
}

@Suite("URLHandler & AudioScene — Per-App Track Leveler")
@MainActor
struct URLHandlerTrackLevelerTests {

    @Test("set-leveler and toggle-leveler configure Qobuz cleanly without touching other apps")
    func urlHandlerQobuzLeveler() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settingsManager = SettingsManager(directory: dir)
        let engine = MockURLHandlerEngine(settingsManager: settingsManager)
        let qobuz = AudioApp(id: 101, processObjectIDs: [], name: "Qobuz", icon: NSImage(), bundleID: "com.qobuz.desktop")
        let safari = AudioApp(id: 102, processObjectIDs: [], name: "Safari", icon: NSImage(), bundleID: "com.apple.Safari")
        engine.apps = [qobuz, safari]

        let handler = URLHandler(audioEngine: engine)
        handler.handleURL(URL(string: "tonedesk://set-leveler?app=com.qobuz.desktop&enabled=true&target=-18")!)

        #expect(engine.getTrackLeveler(for: qobuz) == TrackLevelerSettings(isEnabled: true, targetLUFS: -18.0))
        #expect(engine.getTrackLeveler(for: safari) == .default)

        handler.handleURL(URL(string: "tonedesk://toggle-leveler?app=com.qobuz.desktop")!)
        #expect(engine.getTrackLeveler(for: qobuz).isEnabled == false)
        #expect(engine.getTrackLeveler(for: qobuz).targetLUFS == -18.0)

        // Inactive app persistence via URL
        handler.handleURL(URL(string: "tonedesk://set-leveler?app=com.roon.Roon&enabled=true&target=-14")!)
        #expect(settingsManager.getTrackLevelerSettings(for: "com.roon.Roon") == TrackLevelerSettings(isEnabled: true, targetLUFS: -14.0))
    }

    @Test("AudioScene round-trips per-app TrackLevelerSettings and decodes legacy scenes cleanly")
    func audioSceneRoundTrip() throws {
        let scene = AudioScene(
            name: "Qobuz Hi-Fi",
            appTrackLeveler: [
                "com.qobuz.desktop": TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0)
            ]
        )
        let data = try JSONEncoder().encode(scene)
        let decoded = try JSONDecoder().decode(AudioScene.self, from: data)
        #expect(decoded.appTrackLeveler["com.qobuz.desktop"] == TrackLevelerSettings(isEnabled: true, targetLUFS: -16.0))

        // Legacy scene JSON without appTrackLeveler
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","name":"Legacy","loudnessCompensationEnabled":true,"loudnessEqualizationEnabled":true}"#
        let legacyDecoded = try JSONDecoder().decode(AudioScene.self, from: legacyJSON.data(using: .utf8)!)
        #expect(legacyDecoded.appTrackLeveler.isEmpty)
        #expect(legacyDecoded.loudnessCompensationEnabled == true)
    }
}
