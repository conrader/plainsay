import AppKit
import Observation
import SwiftUI
import PlainsayCore

/// Owns the async request lifecycle and form state for `CloudSettingsView` so
/// cancellation, re-entrancy guards, and input validation are directly testable.
@MainActor
@Observable
final class CloudSettingsState {
    var email = ""
    var code = ""
    var awaitingCode = false
    private(set) var busy = false
    var refreshing = false
    private(set) var message: String?
    private(set) var isError = false
    @ObservationIgnored private(set) var activationTask: Task<Void, Never>?

    nonisolated static func isPlausibleEmail(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
    }

    func resetEmailEntry() {
        guard !busy else { return }
        awaitingCode = false
        code = ""
        message = nil
        isError = false
    }

    func run(_ success: String?, _ work: @escaping () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await work()
            isError = false
            message = success
        } catch is CancellationError {
            return
        } catch {
            isError = true
            message = error.localizedDescription
        }
    }

    func scheduleActivationRefresh(_ action: @escaping @MainActor () async -> Void) {
        guard !busy, !refreshing else { return }
        activationTask?.cancel()
        activationTask = Task { @MainActor [weak self] in
            defer { self?.activationTask = nil }
            await action()
        }
    }

    func cancelBackgroundTasks() {
        activationTask?.cancel()
        activationTask = nil
    }
}

/// Sign-in and subscription for Plainsay Cloud.
///
/// Deliberately blunt about what changes when you turn this on: it is the one
/// setting in the app that sends your voice to someone else's computer, and
/// burying that in a footnote would be dishonest.
struct CloudSettingsView: View {
    let cloud: PlainsayCloudClient
    let onCredentialsChanged: () -> Void
    /// The transcription-minutes bar is misleading when this view is shown
    /// from the Polishing provider picker: the visible quota is measured in
    /// transcription minutes, not Polishing requests.
    var showsUsage: Bool = true

    @State private var state = CloudSettingsState()

    var body: some View {
        Group {
            if cloud.isSignedIn {
                signedIn
            } else {
                signIn
            }

            if let message = state.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(state.isError ? Color.orange : Color.secondary)
            }
        }
        .task(id: cloud.isSignedIn) {
            guard cloud.isSignedIn else { return }
            await refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Returning from Stripe is the common path here. Refreshing on
            // activation makes the newly active subscription appear without
            // asking the user to close the assistant or relaunch Plainsay.
            guard cloud.isSignedIn else { return }
            state.scheduleActivationRefresh { await refresh() }
        }
        .onDisappear {
            state.cancelBackgroundTasks()
        }
    }

    // MARK: - Signed out

    @ViewBuilder
    private var signIn: some View {
        let emailValid = CloudSettingsState.isPlausibleEmail(state.email)
        let trimmedCode = state.code.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.awaitingCode {
            HStack {
                TextField("Six-digit code", text: $state.code)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        guard trimmedCode.count >= 6, !state.busy else { return }
                        Task { await verify() }
                    }
                Button("Sign in") { Task { await verify() } }
                    .disabled(trimmedCode.count < 6 || state.busy)
            }
            Button("Use a different address") {
                state.resetEmailEntry()
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .disabled(state.busy)
        } else {
            HStack {
                TextField("Email", text: $state.email, prompt: Text("you@example.com"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        guard emailValid, !state.busy else { return }
                        Task { await requestCode() }
                    }
                Button("Send code") { Task { await requestCode() } }
                    .disabled(!emailValid || state.busy)
            }
            Text("We email a six-digit code. No password to remember.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Signed in

    @ViewBuilder
    private var signedIn: some View {
        if let account = cloud.account {
            LabeledContent(
                "Account",
                value: account.email ?? Localization.appString("cloud.signedIn", fallback: "signed in")
            )
            LabeledContent("Subscription") {
                if account.isActive {
                    Label(account.status, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label(
                        account.status == "none"
                            ? Localization.appString("cloud.notSubscribed", fallback: "not subscribed")
                            : account.status,
                        systemImage: "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(.orange)
                }
            }

            if showsUsage, account.isActive, account.limitSeconds > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(
                        value: min(max(Double(account.usedSeconds), 0), Double(account.limitSeconds)),
                        total: Double(account.limitSeconds)
                    )
                    Text(
                        Localization.appFormat(
                            "cloud.minutesUsed", fallback: "%d of %d minutes used in the last 30 days",
                            account.usedSeconds / 60, account.limitSeconds / 60
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            if showsUsage {
                Text(
                    Localization.appString(
                        "cloud.rollingLimit",
                        fallback: "Up to 900 transcription minutes in any rolling 30-day window; Local mode is unmetered."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack {
                if account.isActive {
                    Button("Manage subscription") { Task { await openPortal() } }
                        .disabled(state.busy)
                } else {
                    Button(
                        Localization.appString(
                            "cloud.subscribeMonthly",
                            fallback: "Subscribe — US$4 gross/month (VAT included)"
                        )
                    ) { Task { await subscribe(annual: false) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.busy)
                    Button(
                        Localization.appString("cloud.subscribeAnnual", fallback: "US$40 gross/year (VAT included)")
                    ) { Task { await subscribe(annual: true) } }
                        .disabled(state.busy)
                }
                Spacer()
                Button("Sign out") { Task { await signOut() } }
                    .buttonStyle(.borderless)
                    .disabled(state.busy)
            }
        } else {
            HStack(spacing: 10) {
                if state.busy || state.message == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
                Text(
                    state.busy || state.message == nil
                        ? Localization.appString("cloud.checking", fallback: "Checking your subscription…")
                        : Localization.appString("cloud.unavailable", fallback: "Account status is unavailable")
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { Task { await refresh() } }
                    .disabled(state.busy)
                Button("Sign out") { Task { await signOut() } }
                    .buttonStyle(.borderless)
                    .disabled(state.busy)
            }
        }
    }

    // MARK: - Actions

    private func requestCode() async {
        let trimmedEmail = state.email.trimmingCharacters(in: .whitespacesAndNewlines)
        await state.run(Localization.appString("cloud.codeSent", fallback: "Code sent. Check your email.")) {
            try await cloud.requestEmailCode(trimmedEmail)
            state.awaitingCode = true
        }
    }

    private func verify() async {
        let trimmedEmail = state.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = state.code.trimmingCharacters(in: .whitespacesAndNewlines)
        var verified = false
        await state.run(nil) {
            try await cloud.verifyEmailCode(trimmedEmail, code: trimmedCode)
            state.awaitingCode = false
            state.code = ""
            verified = true
        }
        // Run `refresh()` after the outer `run` finishes so a refresh failure
        // is not overwritten with `message = nil`, which would leave the
        // signed-in view stuck on an indefinite "Checking your subscription…"
        // spinner.
        if verified {
            await refresh()
        }
    }

    private func subscribe(annual: Bool) async {
        await state.run(
            Localization.appString(
                "cloud.finishInBrowser", fallback: "Finish in your browser, then come back — this updates on its own."
            )
        ) {
            NSWorkspace.shared.open(try await cloud.checkoutURL(annual: annual))
        }
    }

    private func openPortal() async {
        await state.run(nil) { NSWorkspace.shared.open(try await cloud.portalURL()) }
    }

    private func signOut() async {
        await state.run(nil) {
            try await cloud.signOut()
            if ProviderFactory.cloudSessionToken != nil {
                clearCloudState()
                onCredentialsChanged()
            }
        }
    }

    /// Pulls account state and, if subscribed, the session token.
    private func refresh() async {
        guard !state.refreshing, !state.busy else { return }
        state.refreshing = true
        defer { state.refreshing = false }

        await state.run(nil) {
            do {
                let account = try await cloud.refreshAccount()
                guard account.isActive else {
                    if ProviderFactory.cloudSessionToken != nil {
                        clearCloudState()
                        onCredentialsChanged()
                    }
                    return
                }
                if ProviderFactory.cloudSessionToken != cloud.sessionToken {
                    ProviderFactory.cloudSessionToken = cloud.sessionToken
                    onCredentialsChanged()
                }
            } catch let error as CloudError {
                let shouldClear: Bool = switch error {
                case .noSubscription, .notSignedIn: true
                case .http(let status, _) where status == 401: true
                default: false
                }
                if shouldClear, ProviderFactory.cloudSessionToken != nil {
                    clearCloudState()
                    onCredentialsChanged()
                }
                throw error
            }
        }
    }

    private func clearCloudState() {
        ProviderFactory.cloudSessionToken = nil
    }
}
