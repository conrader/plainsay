import AppKit
import Observation
import SwiftUI
import PlainsayCore

@MainActor
@Observable
final class DictationCorrectionModel {
    let dictation: LastDictation
    let coordinator: DictationCoordinator
    let settings: PlainsaySettings
    var instruction = "" { didSet { clearPreview() } }
    var proposal: DictationCorrectionProposal?
    var review: VoiceEditReview?
    var busy = false
    var ownsCapture = false
    var detailsReviewed = false
    var message: String?
    /// "Remember this correction?" (remember-correction v1).
    let remember: RememberCorrectionModel
    /// The local `.replace` behind the current preview and the surface text it
    /// matched, read before apply changes `dictation.text`.
    private var pendingReplace: (command: DictationCorrectionCommand, matched: String?)?
    private var work: Task<Void, Never>?
    var activeWork: Task<Void, Never>? { work }
    /// The running hosted Preview, on the live gate (the window may predate arming).
    private let previewRequest: HostedEditSlot
    private let applyAction: @MainActor (DictationCorrectionProposal, LastDictation) async throws -> Void
    private let makeEditor: @MainActor () throws -> any TextEditing
    private let isCurrentDictation: @MainActor () -> Bool
    private let activateApp: @MainActor () -> Void

    init(
        dictation: LastDictation,
        coordinator: DictationCoordinator,
        settings: PlainsaySettings,
        applyAction: (@MainActor (DictationCorrectionProposal, LastDictation) async throws -> Void)? = nil,
        makeEditor: (@MainActor () throws -> any TextEditing)? = nil,
        isCurrentDictation: (@MainActor () -> Bool)? = nil,
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate(ignoringOtherApps: true) }
    ) {
        self.dictation = dictation
        self.coordinator = coordinator
        self.settings = settings
        self.previewRequest = HostedEditSlot(gate: coordinator.privateDictation.hostedEdits)
        self.applyAction = applyAction ?? { try await coordinator.applyCorrection($0, to: $1) }
        self.makeEditor = makeEditor ?? { try ProviderFactory.makeEditor(settings) }
        self.isCurrentDictation = isCurrentDictation ?? { coordinator.lastDictation === dictation }
        self.activateApp = activateApp
        remember = RememberCorrectionModel(settings: settings)
    }

    var recording: Bool { ownsCapture && coordinator.phase == .recording }
    var canApply: Bool {
        !busy && !ownsCapture && isCurrentDictation() && dictation.canReplace
            && proposal?.revision == dictation.revision
            && (proposal?.isUndo == true || review?.needsAttention != true || detailsReviewed)
    }

    private func clearPreview() {
        work?.cancel()
        work = nil
        previewRequest.cancel()
        busy = false
        proposal = nil
        review = nil
        detailsReviewed = false
        message = nil
        pendingReplace = nil
        remember.dismissOffer()
    }

    func toggleRecording() {
        if ownsCapture {
            if recording { coordinator.finishCorrectionCapture() }
            return
        }
        guard !busy else { return }
        guard isCurrentDictation() else {
            message = DictationCorrectionError.stale.localizedDescription
            return
        }
        clearPreview()
        ownsCapture = true
        let started = coordinator.beginCorrectionCapture { [weak self] result in
            guard let self else { return }
            self.ownsCapture = false
            switch result {
            case .success(let command):
                self.instruction = command
                do {
                    let parsed = try DictationCorrectionCommand.parse(command)
                    // Broad rewriting sends the original to the selected editing
                    // provider only after the user chooses Preview correction.
                    if case .rewrite = parsed {
                        self.message = self.settings.cleanupProvider == .plainsay
                            ? VoiceEditError.cloudUnsupported.localizedDescription
                            : "Choose Preview correction to send this request and the dictation to \(self.settings.cleanupProvider.displayName)."
                    } else { self.preview() }
                } catch { self.message = error.localizedDescription }
            case .failure(let error): self.message = error.localizedDescription
            }
        }
        if !started {
            ownsCapture = false
            message = coordinator.editingRefusal ?? coordinator.lastErrorMessage
                ?? "Speech is not ready. Finish setup or type your correction below."
        }
    }

    func preview() {
        guard !ownsCapture else { return }
        guard isCurrentDictation() else {
            message = DictationCorrectionError.stale.localizedDescription
            return
        }
        clearPreview()
        // Live arm, not the state when this window opened: it may predate arming.
        let gate = coordinator.privateDictation.hostedEdits
        do {
            try gate.check()
            let command = try DictationCorrectionCommand.parse(instruction)
            let isUndo = command == .undo
            if !isUndo { remember.reset() }
            if case .replace = command { pendingReplace = (command, try? command.matchedPhrase(in: dictation.text)) }
            if let replacement = try command.localReplacement(in: dictation.text, undoText: dictation.undoText) {
                show(replacement, isUndo: isUndo)
                return
            }
            let editor = try makeEditor()
            let request = VoiceEditRequest(original: dictation.text, instruction: instruction)
            try request.validate()
            let revision = dictation.revision
            busy = true
            // Arming private mid-request settles it with the refusal, not silence.
            previewRequest.start(request, to: editor, onReply: { [weak self] replacement in
                guard let self else { return }
                guard self.isCurrentDictation(), self.dictation.revision == revision else {
                    throw DictationCorrectionError.stale
                }
                guard replacement.count <= 24_000 else { throw CleanupError.truncated }
                let sanitized = sanitizeForInsertion(replacement)
                guard !sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CleanupError.emptyResponse
                }
                self.show(sanitized, isUndo: false)
                self.busy = false
            }, onFailure: { [weak self] error in
                self?.message = error.localizedDescription
                self?.busy = false
            })
        } catch { message = error.localizedDescription }
    }

    private func show(_ replacement: String, isUndo: Bool) {
        proposal = dictation.proposal(replacement: replacement, isUndo: isUndo)
        review = VoiceEditReview(original: dictation.text, replacement: replacement)
        if !dictation.canReplace {
            message = "Plainsay could not verify where this dictation landed. Copy the correction and replace the original manually."
        }
    }

    func apply() {
        guard canApply, let proposal else { return }
        busy = true
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.applyAction(proposal, self.dictation)
                guard !Task.isCancelled else { return }
                self.work = nil
                self.message = proposal.isUndo ? "Undone in the original app." : "Corrected in the original app."
                // Only here, after a verified apply: Copy correction and every
                // thrown error never reach this line (SPEC §2.1, Q4).
                if !proposal.isUndo, let pending = self.pendingReplace {
                    self.remember.present(RememberCorrectionOffer.make(
                        command: pending.command, matched: pending.matched, applied: true, isUndo: false,
                        rules: self.settings.replacementRules, vocabulary: self.remember.vocabulary))
                }
                self.pendingReplace = nil
                self.proposal = nil
                self.review = nil
                self.busy = false
            } catch {
                guard !Task.isCancelled else { return }
                self.work = nil
                self.message = error.localizedDescription
                self.busy = false
                self.activateApp()
            }
        }
    }

    func undoPreview() {
        guard !busy, !ownsCapture else { return }
        instruction = "Undo that"
        preview()
    }

    func copy() {
        guard let proposal, !proposal.replacement.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(proposal.replacement, forType: .string)
        message = "Copied. Select the original dictation and paste this correction."
    }

    func cancel() {
        work?.cancel()
        work = nil
        previewRequest.cancel()
        if ownsCapture { coordinator.cancelCorrectionCapture() }
        ownsCapture = false
        busy = false
    }
}

@MainActor
final class DictationCorrectionWindow: NSObject, NSWindowDelegate {
    private let coordinator: DictationCoordinator
    private let settings: PlainsaySettings
    private let currentDictation: @MainActor () -> LastDictation?
    private let makeWindow: @MainActor (DictationCorrectionModel) -> any ManagedWindow
    private let activateApp: @MainActor () -> Void
    private(set) var window: (any ManagedWindow)?
    private(set) var model: DictationCorrectionModel?

    init(
        coordinator: DictationCoordinator,
        settings: PlainsaySettings,
        currentDictation: (@MainActor () -> LastDictation?)? = nil,
        makeWindow: (@MainActor (DictationCorrectionModel) -> any ManagedWindow)? = nil,
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate(ignoringOtherApps: true) }
    ) {
        self.coordinator = coordinator
        self.settings = settings
        self.currentDictation = currentDictation ?? { coordinator.lastDictation }
        self.makeWindow = makeWindow ?? { model in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
                styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Correct Last Dictation — Plainsay"
            window.contentMinSize = NSSize(width: 660, height: 620)
            window.contentView = NSHostingView(rootView: DictationCorrectionView(model: model))
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        self.activateApp = activateApp
    }

    func show(record: Bool = false) {
        // Private armed or in flight: corrections may call a hosted editor.
        guard !coordinator.refuseEditingIfPrivate() else { return }
        guard let dictation = currentDictation(), !coordinator.isApplyingCorrection else { return }
        if coordinator.phase.isBusy && model?.ownsCapture != true { return }
        if model?.dictation !== dictation {
            model?.cancel()
            model = nil
            if let existing = window {
                existing.delegate = nil
                existing.close()
                window = nil
            }
        }
        if window == nil {
            let model = DictationCorrectionModel(dictation: dictation, coordinator: coordinator, settings: settings)
            let window = makeWindow(model)
            window.delegate = self
            self.model = model
            self.window = window
        }
        activateApp()
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
        if record { model?.toggleRecording() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as AnyObject?, closing === window else { return }
        model?.cancel()
        model = nil
        window?.delegate = nil
        window = nil
    }
}

private struct DictationCorrectionView: View {
    @Bindable var model: DictationCorrectionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Fix what you just said", systemImage: "arrow.uturn.backward.circle")
                .font(.title2.bold())
            Text("Press ⌃⌥⌘R, say the correction, then press it again. No text selection needed.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                Text("Last dictation").font(.headline)
                ScrollView {
                    Text(model.proposal?.original ?? model.dictation.text)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(12)
                }
                .frame(minHeight: 70, maxHeight: .infinity)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack {
                TextField("Change Tuesday to Thursday, or say ‘undo that’…", text: $model.instruction, axis: .vertical)
                    .lineLimit(2...3).textFieldStyle(.roundedBorder).disabled(model.busy || model.ownsCapture)
                    .accessibilityLabel("Correction instruction")
                Button(action: model.toggleRecording) {
                    Label(model.recording ? "Stop" : "Speak", systemImage: model.recording ? "stop.fill" : "mic.fill")
                }
                .disabled(model.busy || (model.ownsCapture && !model.recording))
            }
            if model.ownsCapture {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.recording ? "Listening to your correction… Esc cancels." : "Transcribing your correction…")
                    Spacer()
                    Button("Cancel", action: model.cancel)
                }
            }

            if let proposal = model.proposal {
                Text(proposal.isUndo ? "Undo preview" : "Correction preview").font(.headline)
                ScrollView {
                    Text(proposal.replacement.isEmpty ? "This will remove the last dictation." : proposal.replacement)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12).textSelection(.enabled)
                }
                .frame(minHeight: 60, maxHeight: .infinity)
                .background(.tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                if let review = model.review, review.needsAttention, !proposal.isUndo {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Check changed details", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text((review.removedDetails + review.addedDetails).joined(separator: " · "))
                            .font(.caption).lineLimit(2)
                            .help((review.removedDetails + review.addedDetails).joined(separator: " · "))
                        Toggle("I reviewed these changes", isOn: $model.detailsReviewed)
                    }
                }
            }

            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            RememberCorrectionCard(model: model.remember)
            Spacer(minLength: 0)
            Divider()
            Text(model.settings.cleanupProvider == .plainsay
                ? "Change/replace and undo run on this Mac. Other rewriting needs a separate Polishing provider. Speech uses your selected transcription service."
                : "Change/replace and undo run on this Mac. Other requests use \(model.settings.cleanupProvider.displayName) when you preview. Speech uses your selected transcription service.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Undo last change", action: model.undoPreview)
                    .disabled(model.dictation.undoText == nil || model.busy || model.ownsCapture)
                Spacer()
                if model.busy {
                    ProgressView().controlSize(.small)
                    Button("Cancel", action: model.cancel)
                } else if let proposal = model.proposal {
                    Button("Copy correction", action: model.copy).disabled(proposal.replacement.isEmpty)
                    if model.dictation.canReplace {
                        Button(proposal.isUndo ? "Apply undo" : "Replace last dictation", action: model.apply)
                            .buttonStyle(.borderedProminent).disabled(!model.canApply)
                    }
                } else {
                    Button("Preview correction", action: model.preview)
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            model.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || model.ownsCapture
                        )
                }
            }
        }
        .padding(24)
    }
}

@MainActor
private final class CorrectionPreviewTarget: DictationReplacementTarget {
    let replacedText = ""
    func replace(with text: String) async throws { throw DictationCorrectionError.stale }
}

/// An offline fixture for reviewing layout without recording or editing an app.
@MainActor
func renderCorrectionPreviewIfRequested() -> Bool {
    guard let output = ProcessInfo.processInfo.environment["PLAINSAY_CORRECTION_PREVIEW"] else { return false }
    let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.correction-preview")!)
    settings.cleanupProvider = .plainsay
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("plainsay-correction-preview")
    let coordinator = DictationCoordinator(settings: settings,
        history: TranscriptHistory(directory: root.appendingPathComponent("history")),
        pendingAudio: PendingAudioStore(directory: root.appendingPathComponent("audio")))
    let dictation = LastDictation(text: "Hi Anna, let's meet on Tuesday at 10:30. The project budget is $125.", target: CorrectionPreviewTarget())
    let model = DictationCorrectionModel(dictation: dictation, coordinator: coordinator, settings: settings)
    model.instruction = "Change $125 to $150."
    let replacement = "Hi Anna, let's meet on Tuesday at 10:30. The project budget is $150."
    model.proposal = dictation.proposal(replacement: replacement)
    model.review = VoiceEditReview(original: dictation.text, replacement: replacement)
    let host = NSHostingView(rootView: DictationCorrectionView(model: model)
        .frame(width: 760, height: 680).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
        styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
    do { try png.write(to: URL(fileURLWithPath: output)) } catch { exit(1) }
    exit(0)
}
