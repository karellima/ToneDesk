// FineTune/Views/EQPanelView.swift
import SwiftUI

struct EQPanelView: View {
    @Binding var settings: EQSettings
    let userPresets: [UserEQPreset]
    let onPresetSelected: (EQPreset) -> Void
    let onUserPresetSelected: (UserEQPreset) -> Void
    let onSettingsChanged: (EQSettings) -> Void
    let onSavePreset: (String, EQSettings) -> Void
    let onDeleteUserPreset: (UUID) -> Void
    let onRenameUserPreset: (UUID, String) -> Void
    var appBalance: Float = 0.0
    var onBalanceChange: ((Float) -> Void)? = nil
    var trackLevelerSettings: TrackLevelerSettings = .default
    var trackLevelerStatus: TrackLevelerStatus = .disabled
    var onTrackLevelerChange: ((TrackLevelerSettings) -> Void)? = nil

    @State private var isSaving = false
    @State private var savePresetName = ""
    @FocusState private var isSaveFieldFocused: Bool

    @State private var isRenaming = false
    @State private var renamePresetName = ""
    @State private var renamingPresetID: UUID?
    @FocusState private var isRenameFieldFocused: Bool

    private let frequencyLabels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    // MARK: - Preset Matching

    /// Finds the matching built-in preset for the current band gains, if any.
    private var currentBuiltInPreset: EQPreset? {
        EQPreset.allCases.first { $0.settings.bandGains == settings.bandGains }
    }

    /// Finds the matching user preset for the current band gains, if any.
    private var currentUserPreset: UserEQPreset? {
        userPresets.first { $0.settings.bandGains == settings.bandGains }
    }

    /// The currently selected picker item (built-in, user, or nil for "Custom").
    private var selectedPickerItem: EQPickerItem? {
        if let builtIn = currentBuiltInPreset {
            return EQPickerItem(builtIn: builtIn)
        } else if let user = currentUserPreset {
            return EQPickerItem(user: user)
        }
        return nil
    }

    /// Whether the current curve is custom (doesn't match any preset).
    private var isCustomCurve: Bool { selectedPickerItem == nil }

    var body: some View {
        // Entire EQ panel content inside recessed background
        VStack(spacing: 12) {
            // Header: Toggle left, save field or spacer in middle, Preset right
            HStack {
                // EQ toggle on left
                HStack(spacing: 6) {
                    Toggle("Enable EQ", isOn: $settings.isEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .onChange(of: settings.isEnabled) { _, _ in
                            onSettingsChanged(settings)
                        }
                    Text("EQ")
                        .font(DesignTokens.Typography.pickerText)
                        .foregroundStyle(.primary)
                }

                if isRenaming {
                    renamePresetField
                        .transition(.blurReplace.combined(with: .opacity))
                } else if isSaving {
                    savePresetField
                        .transition(.blurReplace.combined(with: .opacity))
                } else {
                    Spacer()

                    if currentUserPreset != nil {
                        renameButton
                            .transition(.blurReplace.combined(with: .opacity))
                    } else if isCustomCurve {
                        saveButton
                            .transition(.blurReplace.combined(with: .opacity))
                    }
                }

                // Preset picker on right (always visible)
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("Preset")
                        .font(DesignTokens.Typography.pickerText)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)

                    EQPresetPicker(
                        selectedItem: selectedPickerItem,
                        userPresets: userPresets,
                        onBuiltInSelected: onPresetSelected,
                        onUserPresetSelected: onUserPresetSelected,
                        onDeleteUserPreset: onDeleteUserPreset,
                        onRenameUserPreset: onRenameUserPreset
                    )
                }
                .opacity(settings.isEnabled ? 1.0 : 0.5)
            }
            .zIndex(1)  // Ensure dropdown renders above sliders

            HStack(spacing: 0) {
                ForEach(0..<10, id: \.self) { index in
                    EQSliderView(
                        frequency: frequencyLabels[index],
                        gain: Binding(
                            get: { settings.bandGains[index] },
                            set: { newValue in
                                settings.bandGains[index] = newValue
                                onSettingsChanged(settings)
                            }
                        )
                    )
                    .frame(width: 26, height: 100)
                    .frame(maxWidth: .infinity)
                }
            }
            .opacity(settings.isEnabled ? 1.0 : 0.3)
            .allowsHitTesting(settings.isEnabled)
            .animation(.easeInOut(duration: 0.2), value: settings.isEnabled)

            if let onBalanceChange {
                Rectangle()
                    .fill(DesignTokens.Colors.separator)
                    .frame(height: 0.5)

                BalanceSliderRow(
                    balance: appBalance,
                    onChange: onBalanceChange,
                    labelWidth: 50,
                    accessibilitySubject: "App stereo balance"
                )
            }

            if let onTrackLevelerChange {
                Rectangle()
                    .fill(DesignTokens.Colors.separator)
                    .frame(height: 0.5)

                trackLevelerRow(onChange: onTrackLevelerChange)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(DesignTokens.Colors.recessedBackground)
        }
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .animation(DesignTokens.Animation.quick, value: isSaving)
        .animation(DesignTokens.Animation.quick, value: isRenaming)
    }

    // MARK: - Save Button

    private var saveButton: some View {
        Button {
            savePresetName = ""
            isSaving = true
            Task { @MainActor in
                isSaveFieldFocused = true
            }
        } label: {
            Image(systemName: "plus.circle")
                .font(.system(size: 13))
                .iconButtonStyle()
        }
        .buttonStyle(.plain)
        .help("Save current EQ as preset")
        .accessibilityLabel("Save current EQ curve as a new preset")
    }

    // MARK: - Save Preset Field

    private var savePresetField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            TextField("Preset name", text: $savePresetName)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .focused($isSaveFieldFocused)
                .onSubmit { commitSave() }
                .onExitCommand { cancelSave() }

            Button {
                commitSave()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(
                        savePresetName.trimmingCharacters(in: .whitespaces).isEmpty
                            ? DesignTokens.Colors.textTertiary
                            : DesignTokens.Colors.accentPrimary
                    )
                    .frame(
                        minWidth: DesignTokens.Dimensions.minTouchTarget,
                        minHeight: DesignTokens.Dimensions.minTouchTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(savePresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Save preset")
            .accessibilityLabel("Confirm save preset")

            Button {
                cancelSave()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .frame(
                        minWidth: DesignTokens.Dimensions.minTouchTarget,
                        minHeight: DesignTokens.Dimensions.minTouchTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel")
            .accessibilityLabel("Cancel saving preset")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(DesignTokens.Colors.menuBorderHover, lineWidth: 0.5)
        }
    }

    // MARK: - Save Actions

    private func commitSave() {
        let trimmed = savePresetName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // Store with isEnabled = true — isEnabled is per-app state, not preset state
        var presetSettings = settings
        presetSettings.isEnabled = true
        onSavePreset(trimmed, presetSettings)
        isSaving = false
        savePresetName = ""
    }

    private func cancelSave() {
        isSaving = false
        savePresetName = ""
    }

    // MARK: - Rename Button

    private var renameButton: some View {
        Button {
            if let preset = currentUserPreset {
                renamingPresetID = preset.id
                renamePresetName = preset.name
                isRenaming = true
                Task { @MainActor in
                    isRenameFieldFocused = true
                }
            }
        } label: {
            Image(systemName: "pencil")
                .font(.system(size: 12))
                .iconButtonStyle()
        }
        .buttonStyle(.plain)
        .help("Rename preset")
        .accessibilityLabel("Rename current preset")
    }

    // MARK: - Rename Preset Field

    private var renamePresetField: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            TextField("Preset name", text: $renamePresetName)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .focused($isRenameFieldFocused)
                .onSubmit { commitRename() }
                .onExitCommand { cancelRename() }

            Button {
                commitRename()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(
                        renamePresetName.trimmingCharacters(in: .whitespaces).isEmpty
                            ? DesignTokens.Colors.textTertiary
                            : DesignTokens.Colors.accentPrimary
                    )
                    .frame(
                        minWidth: DesignTokens.Dimensions.minTouchTarget,
                        minHeight: DesignTokens.Dimensions.minTouchTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(renamePresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Confirm rename")
            .accessibilityLabel("Confirm rename preset")

            Button {
                cancelRename()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .frame(
                        minWidth: DesignTokens.Dimensions.minTouchTarget,
                        minHeight: DesignTokens.Dimensions.minTouchTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel")
            .accessibilityLabel("Cancel renaming preset")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(DesignTokens.Colors.menuBorderHover, lineWidth: 0.5)
        }
    }

    // MARK: - Rename Actions

    private func commitRename() {
        let trimmed = renamePresetName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let id = renamingPresetID else { return }
        onRenameUserPreset(id, trimmed)
        isRenaming = false
        renamePresetName = ""
        renamingPresetID = nil
    }

    private func cancelRename() {
        isRenaming = false
        renamePresetName = ""
        renamingPresetID = nil
    }

    // MARK: - Track Leveler Row

    @ViewBuilder
    private func trackLevelerRow(onChange: @escaping (TrackLevelerSettings) -> Void) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: 6) {
                Toggle(
                    "Enable Track Leveler",
                    isOn: Binding(
                        get: { trackLevelerSettings.isEnabled },
                        set: { enabled in
                            var updated = trackLevelerSettings
                            updated.isEnabled = enabled
                            onChange(updated)
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()

                Text("Track Leveler")
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(.primary)
                    .help("BS.1770-4 gated track leveler with 5 ms True-Peak lookahead limiter")
            }

            if trackLevelerSettings.isEnabled {
                trackLevelerStatusBadge
            }

            Spacer()

            HStack(spacing: 4) {
                ForEach(TrackLevelerSettings.targetPresetsLUFS, id: \.self) { target in
                    let isSelected = abs(trackLevelerSettings.targetLUFS - target) < 0.5
                    Button {
                        var updated = trackLevelerSettings
                        updated.targetLUFS = target
                        onChange(updated)
                    } label: {
                        Text("\(Int(target))")
                            .font(DesignTokens.Typography.eqLabel)
                            .foregroundStyle(isSelected ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background {
                                RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                                    .fill(isSelected ? DesignTokens.Colors.accentPrimary.opacity(0.18) : DesignTokens.Colors.pickerBackground)
                            }
                    }
                    .buttonStyle(.plain)
                    .help("Target \(Int(target)) LUFS")
                    .accessibilityLabel("Target loudness \(Int(target)) LUFS")
                }
                Text("LUFS")
                    .font(DesignTokens.Typography.eqLabel)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .opacity(trackLevelerSettings.isEnabled ? 1.0 : 0.5)
        }
    }

    @ViewBuilder
    private var trackLevelerStatusBadge: some View {
        switch trackLevelerStatus.phase {
        case .disabled, .standby:
            Text("Waiting…")
                .font(DesignTokens.Typography.eqLabel)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
        case .acquiring:
            Text("Adapting \(Self.formattedGainDB(trackLevelerStatus.gainDB))")
                .font(DesignTokens.Typography.eqLabel)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        case .locked, .microGapVerify:
            HStack(spacing: 3) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8, weight: .semibold))
                Text(Self.formattedGainDB(trackLevelerStatus.gainDB))
                    .font(DesignTokens.Typography.eqLabel)
            }
            .foregroundStyle(DesignTokens.Colors.accentPrimary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(DesignTokens.Colors.accentPrimary.opacity(0.16)))
            .help("Gain locked at \(Self.formattedGainDB(trackLevelerStatus.gainDB)) (\(Int(round(trackLevelerStatus.integratedLUFS))) LUFS)")
        }
    }

    private static func formattedGainDB(_ db: Float) -> String {
        guard db.isFinite else { return "0.0 dB" }
        let rounded = (db * 10).rounded() / 10
        if abs(rounded) < 0.05 { return "0.0 dB" }
        return rounded > 0 ? String(format: "+%.1f dB", rounded) : String(format: "%.1f dB", rounded)
    }
}

// MARK: - Previews

#Preview {
    // Simulating how it appears inside ExpandableGlassRow
    VStack {
        EQPanelView(
            settings: .constant(EQSettings()),
            userPresets: [
                UserEQPreset(name: "My Bass", settings: EQSettings(bandGains: [6, 5, 4, 0, 0, 0, 0, 0, 0, 0]))
            ],
            onPresetSelected: { _ in },
            onUserPresetSelected: { _ in },
            onSettingsChanged: { _ in },
            onSavePreset: { _, _ in },
            onDeleteUserPreset: { _ in },
            onRenameUserPreset: { _, _ in }
        )
    }
    .padding(.horizontal, DesignTokens.Spacing.sm)
    .padding(.vertical, DesignTokens.Spacing.xs)
    .frame(width: 550)
    .padding()
    .background(Color.black.opacity(0.4))
}

#Preview("Custom Curve - Save Visible") {
    VStack {
        EQPanelView(
            settings: .constant(EQSettings(bandGains: [3, 2, 1, 0, -1, 0, 2, 3, 1, 0])),
            userPresets: [],
            onPresetSelected: { _ in },
            onUserPresetSelected: { _ in },
            onSettingsChanged: { _ in },
            onSavePreset: { _, _ in },
            onDeleteUserPreset: { _ in },
            onRenameUserPreset: { _, _ in }
        )
    }
    .padding(.horizontal, DesignTokens.Spacing.sm)
    .padding(.vertical, DesignTokens.Spacing.xs)
    .frame(width: 550)
    .padding()
    .background(Color.black)
}
