import SwiftUI
import PlainsayCore

/// A key field plus a "get one" link.
///
/// Keys are held per provider, so the field repopulates when you switch back
/// rather than making you dig the key out again.
struct APIKeyField: View {
    let title: String
    let signupURL: String?
    let currentKey: String
    let onSave: (String) -> Void

    @State private var draft = ""
    @State private var savedKey: String?

    private var isSaved: Bool {
        savedKey != nil && draft == savedKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField(title, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button(
                    isSaved
                        ? Localization.appString("apiKey.saved", fallback: "Saved")
                        : Localization.appString("apiKey.save", fallback: "Save"),
                    action: save
                )
                .disabled(Self.validatedKey(for: draft) == nil)
            }

            HStack(spacing: 10) {
                if !currentKey.isEmpty {
                    Label("Key stored in Keychain", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
                if let signupURL, let url = URL(string: signupURL) {
                    Link("Get a key", destination: url)
                        .font(.callout)
                }
                Spacer()
                if !currentKey.isEmpty {
                    Button("Remove", role: .destructive) {
                        onSave("")
                        draft = ""
                        savedKey = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                }
            }
        }
        .onAppear { draft = currentKey }
        .onChange(of: currentKey) { _, new in
            if new != draft {
                draft = new
                savedKey = nil
            }
        }
        .onChange(of: draft) { _, new in
            if new != savedKey {
                savedKey = nil
            }
        }
    }

    nonisolated static func validatedKey(for draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func save() {
        guard let key = Self.validatedKey(for: draft) else { return }
        draft = key
        onSave(key)
        savedKey = key
    }
}

/// Lets someone name the languages they actually speak, so a speech model
/// auto-detecting across ~99 languages never lands on one they never use.
///
/// The first language added is the fallback for on-device Whisper retries
/// after a mismatched auto-detection (while single-hint engines — remote/cloud
/// ASR and Parakeet — receive a language hint only when a single distinct
/// language is listed), so order still matters and is shown.
struct SpokenLanguagesField: View {
    @Binding var languages: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if languages.isEmpty {
                Text("Auto-detecting across every language the model knows.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(languages, id: \.self) { code in
                    HStack {
                        Text(SupportedLanguage.named(code))
                        if code == languages.first {
                            Text("main language")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        // Which language is first decides what single-language
                        // engines are set to, and what a wrong-language
                        // transcript falls back to. The list said "primary"
                        // and then offered no way to change it: the only route
                        // was removing every language above the one you wanted
                        // and adding them back afterwards, which is a puzzle
                        // rather than a control.
                        if code != languages.first {
                            Button {
                                languages.removeAll { $0 == code }
                                languages.insert(code, at: 0)
                            } label: {
                                Text("Make main")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(
                                Localization.appFormat(
                                    "spokenLanguages.makePrimary",
                                    fallback: "Make %@ the main language",
                                    SupportedLanguage.named(code)
                                )
                            )
                        }
                        Button {
                            languages.removeAll { $0 == code }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(
                            Localization.appFormat(
                                "spokenLanguages.remove", fallback: "Remove %@", SupportedLanguage.named(code)
                            )
                        )
                    }
                }
            }

            Menu {
                ForEach(Self.availableLanguages(excluding: languages)) { language in
                    Button(language.localizedName) { languages.append(language.code) }
                }
            } label: {
                Label("Add a language", systemImage: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    nonisolated static func availableLanguages(excluding selected: [String]) -> [SupportedLanguage] {
        let selectedPrimary = Set(selected.map(SupportedLanguage.primaryCode))
        return SupportedLanguage.all.filter { !selectedPrimary.contains($0.code) }
    }
}

/// Free-text model name with suggestions.
///
/// A picker alone would go stale the week a provider ships a new model, so the
/// field is authoritative and the menu is a shortcut.
struct ModelField: View {
    let label: String
    let suggestions: [String]
    let placeholder: String
    @Binding var value: String

    var body: some View {
        HStack {
            TextField(label, text: $value, prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)

            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { model in
                        Button(model) { value = model }
                    }
                    Divider()
                    Button("Use provider default") { value = "" }
                } label: {
                    Image(systemName: "list.bullet")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }
}
