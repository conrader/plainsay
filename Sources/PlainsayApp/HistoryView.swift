import SwiftUI
import PlainsayCore

/// Every dictation, newest first.
///
/// This is the recovery path for the failure the app cannot prevent: a paste
/// that silently doesn't land. The text is written here before insertion is
/// attempted, so it is always retrievable even when the paste vanished.
struct HistoryView: View {
    let history: TranscriptHistory
    @Bindable var settings: PlainsaySettings
    /// Clearing history must also erase the raw staged audio, which the
    /// coordinator owns — hence the callback rather than calling `history.clear()`
    /// directly.
    let onClearAll: () -> Void
    /// Pushes a changed switch or window into the store. Turning history off
    /// deletes what is already saved, so this is not a cosmetic refresh.
    let onPolicyChange: () -> Void
    /// Supplies the "Private next dictation" section; nil leaves it out.
    var coordinator: DictationCoordinator? = nil
    @State private var query = ""
    @State private var copiedID: UUID?
    @State private var resetCopyTask: Task<Void, Never>?

    /// Offered windows, in days. No "forever": the point of the control is
    /// that transcripts stop accumulating, and an unbounded option would be
    /// the one most people leave selected.
    private static let retentionChoices = [7, 30, 90, 365]

    private var filtered: [TranscriptRecord] {
        let all = history.records.filter { !$0.text.isEmpty }
        guard !query.isEmpty else { return all }
        return all.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            diskProblems
            if let coordinator { PrivateDictationSettingsSection(coordinator: coordinator) }

            if !settings.historyEnabled {
                ContentUnavailableView(
                    "History is off",
                    systemImage: "clock.badge.xmark",
                    description: Text(
                        // Only claim the deletion once it has happened.
                        history.deletionFailed
                            ? Localization.appString(
                                "history.disabledDescriptionNotDeleted",
                                fallback: "Dictations are not being saved, but some saved before could not be deleted yet. Use Try again above."
                            )
                            : Localization.appString(
                                "history.disabledDescription",
                                fallback: "Dictations are not being saved, and anything previously saved has been deleted. Plainsay can no longer recover a dictation whose paste silently failed — you would have to say it again."
                            )
                    )
                )
            } else if history.records.isEmpty {
                ContentUnavailableView(
                    "No dictations yet",
                    systemImage: "text.quote",
                    description: Text(
                        Localization.appString(
                            "history.emptyDescription",
                            fallback: "Hold your hotkey and speak. Completed transcripts appear here before Plainsay attempts to insert them, so you can copy one again if needed."
                        )
                    )
                )
            } else {
                List {
                    ForEach(filtered) { record in
                        HistoryRow(
                            record: record,
                            justCopied: copiedID == record.id,
                            onCopy: { copy(record) }
                        )
                    }
                }
                .searchable(text: $query, prompt: "Search dictations")
            }

            if settings.historyEnabled {
                HStack {
                    Text(
                        Localization.appFormat(
                            "history.savedCount", fallback: "%d saved on this Mac", history.records.count
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear history", role: .destructive) {
                        clearCopyFeedback()
                        query = ""
                        onClearAll()
                    }
                }
                .padding(12)
            }
        }
        .onDisappear {
            clearCopyFeedback()
        }
    }

    private func copy(_ record: TranscriptRecord) {
        guard history.copyToClipboard(record) else { return }
        copiedID = record.id
        resetCopyTask?.cancel()
        resetCopyTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if copiedID == record.id {
                copiedID = nil
            }
            resetCopyTask = nil
        }
    }

    private func clearCopyFeedback() {
        resetCopyTask?.cancel()
        resetCopyTask = nil
        copiedID = nil
    }

    /// A delete or a write that did not reach the disk, said where the user
    /// looks for their dictations — never only in the log.
    @ViewBuilder
    private var diskProblems: some View {
        if history.deletionFailed {
            HStack(alignment: .firstTextBaseline) {
                Label(
                    Localization.appString(
                        "history.deletionFailed",
                        fallback: "Some dictations that should have been deleted are still on this Mac."
                    ),
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(Localization.appString("history.retryDeletion", fallback: "Try again")) {
                    _ = history.retryDeletion()
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        if settings.historyEnabled, history.saveFailed {
            Label(
                history.unsavedInMemory
                    ? Localization.appString(
                        "history.saveFailed",
                        fallback: "Recent dictations could not be saved to disk. They are listed here only until Plainsay quits; the next dictation tries again."
                    )
                    : Localization.appString(
                        "history.saveUnprotected",
                        fallback: "Dictations were saved, but could not be made readable by your account only and excluded from Time Machine. The next dictation tries again."
                    ),
                systemImage: "exclamationmark.triangle"
            )
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $settings.historyEnabled) {
                Text("Save dictations on this Mac")
            }
            .onChange(of: settings.historyEnabled) { _, enabled in
                if !enabled {
                    clearCopyFeedback()
                    query = ""
                }
                onPolicyChange()
            }

            if settings.historyEnabled {
                Picker(selection: $settings.historyRetentionDays) {
                    ForEach(Self.retentionChoices, id: \.self) { days in
                        Text(label(forDays: days)).tag(days)
                    }
                } label: {
                    Text("Delete after")
                }
                .pickerStyle(.menu)
                .fixedSize()
                .onChange(of: settings.historyRetentionDays) { _, _ in onPolicyChange() }
            }

            Text(
                settings.historyEnabled
                    ? Localization.appString(
                        "history.explainerOn",
                        fallback: "Transcripts are stored on this Mac only, readable by your account alone, and excluded from Time Machine. They are kept so a dictation whose paste silently failed is not lost."
                    )
                    : Localization.appString(
                        "history.explainerOff",
                        fallback: "Turning this on starts saving new dictations. It does not bring back anything already deleted."
                    )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
    }

    private func label(forDays days: Int) -> String {
        days == 365
            ? Localization.appString("history.retention.year", fallback: "1 year")
            : Localization.appPlural("history.retention.days", fallback: "\(days) days", count: days)
    }
}

private struct HistoryRow: View {
    let record: TranscriptRecord
    let justCopied: Bool
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(record.text)
                .lineLimit(4)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Text(record.date.formatted(date: .abbreviated, time: .shortened))
                Text("·")
                Text(
                    Localization.appFormat(
                        "history.durationSeconds", fallback: "%@s",
                        record.durationSeconds.formatted(.number.precision(.fractionLength(1)))
                    )
                )
                if let app = record.targetApp {
                    Text("·")
                    Text(app.split(separator: ".").last.map(String.init) ?? app)
                }
                if record.outcome == .insertedWithoutCleanup {
                    Text("·")
                    // Worth flagging: this one skipped the cleanup pass.
                    Text("raw").foregroundStyle(.orange)
                }
                if record.outcome == .insertionUnverified
                    || record.outcome == .insertionUnverifiedAcknowledged
                {
                    Text("·")
                    Text(Localization.appString("history.notPasted", fallback: "not pasted"))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button(
                    justCopied
                        ? Localization.appString("history.copied", fallback: "Copied")
                        : Localization.appString("history.copy", fallback: "Copy"),
                    action: onCopy
                )
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

extension HistoryView {
    /// The Settings tab's wiring, kept here so SettingsView.swift does not grow.
    init(coordinator: DictationCoordinator, settings: PlainsaySettings) {
        self.init(
            history: coordinator.history,
            settings: settings,
            onClearAll: { coordinator.clearAllStoredDictations() },
            onPolicyChange: { coordinator.applyHistoryPolicy() },
            coordinator: coordinator
        )
    }
}
