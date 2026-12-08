import AppKit
import SwiftUI
import PlainsayCore

// MARK: - Speech: Vocabulary

extension SpeechSettings {
    var vocabularySection: some View {
        Section("Vocabulary") {
            HStack {
                TextField("Add a name or term", text: $newTerm)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTerm)
                Button("Add", action: addTerm)
                    .disabled(Self.normalizedDraftTerm(newTerm) == nil)
            }

            if !termProposals.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        Localization.appString(
                            "settings.vocabulary.suggested",
                            fallback: "Suggested from words you keep saying"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)

                    ForEach(termProposals) { proposal in
                        HStack {
                            Text(proposal.term)
                            Text(Self.occurrenceSummary(proposal.occurrences))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(Localization.appString("settings.vocabulary.accept", fallback: "Add")) {
                                accept(proposal)
                            }
                            .buttonStyle(.borderless)
                            Button {
                                dismissProposal(proposal)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(
                                Localization.appFormat(
                                    "settings.vocabulary.dismiss",
                                    fallback: "Dismiss %@", proposal.term
                                )
                            )
                        }
                    }
                }
            }

            if settings.dictionary.normalizedTerms.isEmpty {
                Text(vocabularyExplanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(settings.dictionary.normalizedTerms, id: \.self) { term in
                    HStack {
                        Text(term)
                        Spacer()
                        Button {
                            remove(term)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(
                            Localization.appFormat("settings.vocabulary.remove", fallback: "Remove %@", term)
                        )
                    }
                }
            }
        }
        .onAppear(perform: pruneRetiredRuleTargets)
        // Retried while open: a prune refused during work, or History
        // retention dropping records, must not leave the overflow fallback
        // hiding every suggestion until Vocabulary is reopened. One key, so
        // a dictation ending (flag and ids change together) prunes once.
        .onChange(of: PruneTrigger(
            workInFlight: coordinator.mayStillWriteHistory,
            unresolvedDiskContents: coordinator.history.hasUnresolvedDiskContents,
            recordIDs: coordinator.history.records.map(\.id)
        )) { pruneRetiredRuleTargets() }
    }

    private struct PruneTrigger: Equatable {
        let workInFlight: Bool
        let unresolvedDiskContents: Bool
        let recordIDs: [UUID]
    }

    /// Storage hygiene only: a retired target stays excluded until History
    /// no longer holds its text, disk contents are resolved, and no dictation
    /// is still writing. Assigns
    /// only on a change, so opening Settings does not rewrite the rules.
    /// Synchronous on the main actor: History and the in-flight flag are read
    /// and the result stored with no suspension in between.
    private func pruneRetiredRuleTargets() {
        let pruned = settings.replacementRules.pruningRetiredTargets(
            history: coordinator.history, workInFlight: coordinator.mayStillWriteHistory,
            index: retiredTargetIndex)
        if pruned != settings.replacementRules { settings.replacementRules = pruned }
    }

    private var vocabularyExplanation: String {
        if settings.transcriptionSource == .onDevice && !settings.model.supportsDecoderPrompt {
            return Localization.appString(
                "settings.vocabulary.explanation.parakeet",
                fallback: "Add names, jargon, and product names that come out garbled. Parakeet does not accept decoder hints, so Plainsay corrects these spellings itself right after transcribing, whether or not editing is on."
            )
        }
        return Localization.appString(
            "settings.vocabulary.explanation.other",
            fallback: "Add names, jargon, and product names that come out garbled. Plainsay feeds them to the speech model, then corrects any spellings it still gets wrong."
        )
    }

    /// Terms worth offering: recurring in the speaker's own dictations, not
    /// already in the vocabulary, not previously turned down, and not written
    /// by a replacement rule (enabled, disabled or retired).
    private var termProposals: [DictionaryProposal] {
        let dismissed = Set(settings.dismissedTermProposals.map { $0.lowercased() })
        let proposals = DictionaryProposer.propose(
            from: coordinator.history.records,
            existing: settings.dictionary
        )
        .filter { !dismissed.contains($0.term.lowercased()) }
        // History holds post-rule text: a rule target is not a new term.
        return settings.replacementRules.excludingTargets(from: proposals)
    }

    private static func occurrenceSummary(_ count: Int) -> String {
        Localization.appPlural(
            "settings.vocabulary.dictationCount",
            fallback: count == 1 ? "in 1 dictation" : "in \(count) dictations",
            count: count
        )
    }

    private func accept(_ proposal: DictionaryProposal) {
        _ = Self.upsertTerm(proposal.term, in: &settings.dictionary.terms)
    }

    private func dismissProposal(_ proposal: DictionaryProposal) {
        Self.dismissTermProposal(proposal.term, in: &settings.dismissedTermProposals)
    }

    private func addTerm() {
        guard Self.upsertTerm(newTerm, in: &settings.dictionary.terms) else { return }
        newTerm = ""
    }

    private func remove(_ term: String) {
        Self.removeTerm(term, from: &settings.dictionary.terms)
    }

    nonisolated static func normalizedDraftTerm(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Inserts `raw` or updates an existing case-insensitive match in place,
    /// removing any hidden duplicates so `TermDictionary.normalizedTerms`
    /// reflects the newest casing without bloating persisted settings.
    @discardableResult
    nonisolated static func upsertTerm(_ raw: String, in terms: inout [String]) -> Bool {
        guard let term = normalizedDraftTerm(raw) else { return false }
        var firstMatch: Int?
        var deduplicated: [String] = []
        deduplicated.reserveCapacity(terms.count + 1)
        for existing in terms {
            let trimmedExisting = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedExisting.caseInsensitiveCompare(term) == .orderedSame {
                if firstMatch == nil {
                    firstMatch = deduplicated.count
                    deduplicated.append(term)
                }
            } else {
                deduplicated.append(existing)
            }
        }
        if firstMatch == nil {
            deduplicated.append(term)
        }
        terms = deduplicated
        return true
    }

    nonisolated static func removeTerm(_ term: String, from terms: inout [String]) {
        guard let target = normalizedDraftTerm(term) else { return }
        terms.removeAll {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(target) == .orderedSame
        }
    }

    nonisolated static func dismissTermProposal(_ term: String, in dismissed: inout [String]) {
        guard let normalized = normalizedDraftTerm(term) else { return }
        guard !dismissed.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(normalized) == .orderedSame
        }) else { return }
        dismissed.append(normalized)
    }
}
