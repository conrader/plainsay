import AppKit
import SwiftUI
import PlainsayCore

enum MenuSpeechModelPresentation {
    static var options: [OnDeviceModel] { OnDeviceModel.allCases }

    static func isVisible(transcriptionSource: TranscriptionSource) -> Bool {
        transcriptionSource == .onDevice
    }

    static func shortLabel(for model: OnDeviceModel) -> String {
        let full = model.displayName
        guard let separatorRange = full.range(of: " — ") else { return full }
        return String(full[..<separatorRange.lowerBound])
    }

    static func menuTitle(for model: OnDeviceModel, spokenLanguages: [String] = []) -> String {
        let title = Localization.appFormat(
            "menu.speechModel.title",
            fallback: "Speech model: %@",
            shortLabel(for: model)
        )
        return model.unsupportedSpokenLanguages(in: spokenLanguages).isEmpty ? title : "⚠︎ " + title
    }

    static func isOptionDisabled(
        _ option: OnDeviceModel,
        isBusy: Bool,
        isSupportedOnHardware: Bool? = nil
    ) -> Bool {
        let supported = isSupportedOnHardware ?? option.isSupportedOnCurrentHardware
        return isBusy || !supported
    }
}

extension MenuContent {
    /// On-device speech model switcher. Hidden when remote transcription is active.
    @ViewBuilder
    var speechModelMenu: some View {
        if MenuSpeechModelPresentation.isVisible(transcriptionSource: settings.transcriptionSource) {
            Menu(MenuSpeechModelPresentation.menuTitle(for: settings.model, spokenLanguages: settings.spokenLanguages)) {
                if let warning = OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
                    for: settings.model,
                    spokenLanguages: settings.spokenLanguages,
                    interfaceLanguage: settings.interfaceLanguage
                ) {
                    Label(warning, systemImage: "exclamationmark.triangle")
                    Divider()
                }
                ForEach(MenuSpeechModelPresentation.options, id: \.self) { option in
                    Button {
                        guard settings.transcriptionSource == .onDevice, option != settings.model,
                              !coordinator.phase.isBusy, !coordinator.isRemovingCachedModel,
                              option.isSupportedOnCurrentHardware else { return }
                        settings.model = option
                        Task { await coordinator.reloadModel() }
                    } label: {
                        if option == settings.model {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                    .disabled(
                        MenuSpeechModelPresentation.isOptionDisabled(
                            option,
                            isBusy: coordinator.phase.isBusy || coordinator.isRemovingCachedModel
                        )
                    )
                }
            }
        }
    }
    /// Languages offered as translation targets: the ones the speaker listed,
    /// plus English (often not listed as a spoken language) and any active
    /// target removed from `spokenLanguages`, deduplicated in order so SwiftUI
    /// never sees duplicate `ForEach` IDs for regional variants.
    private var translationTargets: [String] {
        Self.resolvedTranslationTargets(
            spokenLanguages: settings.spokenLanguages,
            activeTarget: settings.translationTargetLanguage
        )
    }

    nonisolated static func resolvedTranslationTargets(
        spokenLanguages: [String],
        activeTarget: String?
    ) -> [String] {
        var seen = Set<String>()
        var codes: [String] = []
        for raw in spokenLanguages {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let code = SupportedLanguage.primaryCode(trimmed)
            if !code.isEmpty, seen.insert(code).inserted {
                codes.append(code)
            }
        }
        if seen.insert("en").inserted {
            codes.append("en")
        }
        if let activeTarget {
            let code = SupportedLanguage.primaryCode(activeTarget)
            if !code.isEmpty, seen.insert(code).inserted {
                codes.append(code)
            }
        }
        return codes
    }

    nonisolated static func isTranslationOff(activeTarget: String?) -> Bool {
        guard let activeTarget else { return true }
        return activeTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isEntitled: Bool { coordinator.cloud.account?.isActive == true }

    /// Translation lives in the menu bar rather than in Settings because it is
    /// switched per conversation, not configured once — the whole point is
    /// reaching it without leaving what you are writing.
    @ViewBuilder
    var translationMenu: some View {
        if isEntitled {
            Menu(translationMenuTitle) {
                ForEach(translationTargets, id: \.self) { code in
                    Button {
                        // Picking a language *is* switching translation on.
                        // A separate on/off switch beside a language list is
                        // one control too many for something reached mid-task.
                        settings.translationTargetLanguage = code
                    } label: {
                        if let active = settings.translationTargetLanguage,
                           SupportedLanguage.primaryCode(active) == code {
                            Label(SupportedLanguage.named(code), systemImage: "checkmark")
                        } else {
                            Text(SupportedLanguage.named(code))
                        }
                    }
                }
                Divider()
                Button {
                    settings.translationTargetLanguage = nil
                } label: {
                    if Self.isTranslationOff(activeTarget: settings.translationTargetLanguage) {
                        Label(
                            Localization.appString("menu.translate.off", fallback: "Don't translate"),
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(Localization.appString("menu.translate.off", fallback: "Don't translate"))
                    }
                }

                Divider()
                // The chord is a system-wide event tap, not a menu shortcut, so
                // SwiftUI cannot display it next to an item. Naming it here is
                // the only way it is ever discovered.
                Text(
                    Localization.appFormat(
                        "menu.translate.shortcut",
                        fallback: "%@ toggles translation anywhere",
                        TranslationHotkey.controlOptionCommandT.displayName
                    )
                )
            }
        } else {
            // Shown, not hidden: a feature nobody can see is a feature nobody
            // subscribes for. Disabled with the reason, so it does not read as
            // something broken.
            Button(Localization.appString("menu.translate.locked", fallback: "Translate — needs Plainsay Cloud")) {}
                .disabled(true)
        }
    }

    /// "Private next dictation" (oneshot). Shown disabled with the reason
    /// when the prepared engine is not on-device or not ready, never hidden.
    /// Arming is memory only; every launch starts disarmed.
    @ViewBuilder
    var privateDictationMenu: some View {
        let privateDictation = coordinator.privateDictation
        if privateDictation.isArmed {
            Button {
                coordinator.disarmPrivate()
            } label: {
                Label(
                    Localization.appString("menu.private.armed", fallback: "Private dictation armed — turn off"),
                    systemImage: "checkmark"
                )
            }
        } else {
            Button(Localization.appString("menu.private.arm", fallback: "Private next dictation")) {
                coordinator.armPrivateNextDictation()
            }
            .disabled(coordinator.privateRefusal != nil || coordinator.phase.isBusy)
            if let refusal = coordinator.privateRefusal {
                Text(refusal.menuReason)
            }
        }
        // While it exists, ⇧⌘C copies this rather than the newest History
        // record, which would be the previous, non-private dictation.
        if privateDictation.ephemeral.hasText {
            Button(Localization.appString("menu.private.copy", fallback: "Copy private dictation")) {
                privateDictation.ephemeral.copy()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }
    }

    private var translationMenuTitle: String {
        guard let target = settings.translationTargetLanguage else {
            return Localization.appString("menu.translate.idle", fallback: "Translate")
        }
        return Localization.appFormat(
            "menu.translate.active", fallback: "Translating → %@", SupportedLanguage.named(target)
        )
    }
}
