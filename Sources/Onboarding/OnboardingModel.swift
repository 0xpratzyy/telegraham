//
//  OnboardingModel.swift
//  Pidgy
//
//  Onboarding's brain. A short film (OnboardingFilmView) introduces the
//  launcher; setup then happens on the same stage, with the launcher pill
//  as a morphing glass hero (OnboardingHero / OnboardingCardView) and the
//  pigeon perched on it, reacting as you go. At the end the bird flies to
//  the menu bar and the stage fades back to the desktop.
//
//  This file: the step graph (`OnboardingStep` + `OnboardingRouting`, unit-
//  tested), the state machine (`OnboardingConversationModel`), and the
//  window controller that owns the full-screen stage, the film's cue sheet
//  (sound + pigeon), and the pigeon's perch handoff.
//

import AppKit
import Combine
import SwiftUI
import TDLibKit

// MARK: - Notifications

extension Foundation.Notification.Name {
    /// Replay onboarding (Preferences → About) or right after a Reset.
    static let pidgyReplayOnboarding = Foundation.Notification.Name("pidgyReplayOnboarding")
    /// Bring the onboarding panel forward without resetting progress.
    static let pidgyShowOnboardingWindow = Foundation.Notification.Name("pidgyShowOnboardingWindow")
    /// "Log out" buttons — AppDelegate runs the full logout.
    static let pidgyLogOut = Foundation.Notification.Name("pidgyLogOut")
    /// ⌘⇧T pressed while onboarding is up — routed here instead of toggling
    /// the launcher so the "try the shortcut" turn can react.
    static let pidgyOnboardingHotkey = Foundation.Notification.Name("pidgyOnboardingHotkey")
}

// MARK: - Steps

enum OnboardingStep: Equatable {
    case welcome, signIn, invite, sources
    case telegramPhone, telegramCode, telegramPassword
    case intelligence, shortcut, launchAtLogin
    case done

    var isTelegramAuth: Bool {
        switch self {
        case .telegramPhone, .telegramCode, .telegramPassword: return true
        default: return false
        }
    }
}

/// Pure routing so the skip rules are testable without views.
enum OnboardingRouting {
    static func canOpenDashboard(didComplete: Bool, hasTelegramCredentials: Bool) -> Bool {
        // A completed setup may use Slack/Gmail/WhatsApp, or defer sources.
        didComplete || hasTelegramCredentials
    }
    static func afterWelcome(accountConfigured: Bool, signedIn: Bool, inviteGateRequired: Bool, inviteRegistered: Bool) -> OnboardingStep {
        if accountConfigured && !signedIn { return .signIn }
        return afterSignIn(inviteGateRequired: inviteGateRequired, inviteRegistered: inviteRegistered)
    }

    static func afterSignIn(inviteGateRequired: Bool, inviteRegistered: Bool) -> OnboardingStep {
        (inviteGateRequired && !inviteRegistered) ? .invite : .sources
    }

    static func afterLaunchAtLogin() -> OnboardingStep { .done }

    static func back(from step: OnboardingStep, accountConfigured: Bool, inviteGateRequired: Bool, inviteRegistered: Bool) -> OnboardingStep? {
        switch step {
        case .welcome, .done: return nil
        case .signIn: return .welcome
        case .invite: return accountConfigured ? .signIn : .welcome
        case .sources:
            if inviteGateRequired && !inviteRegistered { return .invite }
            return accountConfigured ? .signIn : .welcome
        case .telegramPhone: return .sources
        // TDLib cannot return to an earlier challenge without restarting auth.
        case .telegramCode, .telegramPassword: return .sources
        case .intelligence: return .sources
        case .shortcut: return .intelligence
        case .launchAtLogin: return .shortcut
        }
    }
}

// MARK: - Model

@MainActor
final class OnboardingConversationModel: ObservableObject {
    struct Turn: Identifiable, Equatable {
        let id = UUID()
        var line: String
        var reply: String?
    }

    enum SourceKind: String, CaseIterable, Identifiable {
        case telegram, slack, gmail, whatsapp, x, agents
        var id: String { rawValue }
        var title: String {
            switch self {
            case .telegram: return "Telegram"
            case .slack: return "Slack"
            case .gmail: return "Gmail"
            case .whatsapp: return "WhatsApp"
            case .x: return "X"
            case .agents: return "Agents"
            }
        }
    }

    enum SourceState: Equatable {
        case available, busy(String), connected(String), failed(String), unavailable
        var isConnected: Bool { if case .connected = self { return true }; return false }
    }

    /// What's expanded under the source chips.
    enum SourceDetail: Equatable {
        case telegramQR(link: String?)
        case whatsAppQR
    }

    let telegramService: TelegramService
    let aiService: AIService
    let pigeon: PigeonActor
    let onFinished: () -> Void

    @Published private(set) var step: OnboardingStep = .welcome
    @Published private(set) var transcript: [Turn] = []
    @Published var inputText = ""
    @Published private(set) var errorText: String?
    @Published private(set) var isBusy = false
    @Published private(set) var signingInProvider: AccountService.Provider?
    @Published private(set) var sourceDetail: SourceDetail?
    @Published private(set) var panelBounceToken = 0
    /// Sources the user has actually tapped this session — spinners only
    /// show for these, not for background reconnects.
    @Published private(set) var picked: Set<SourceKind> = []

    private var cancellables: Set<AnyCancellable> = []
    private var lastTelegramState: AuthState?
    private var didStartTelegramQR = false
    private var telegramAuthTask: Task<Void, Never>?
    @Published private var sourceRequestsInFlight: Set<SourceKind> = []
    private var didFinish = false
    private var completionTask: Task<Void, Never>?
    private let browserConnector: @MainActor (SourceKind) async -> Void
    /// Restore this setup session after the browser returns a success or error.
    var browserConnectionFinished: (() -> Void)?
    @Published private(set) var codeResendAvailableAt: Foundation.Date?
    @Published private(set) var statusText: String?
    /// Bumps on every success worth celebrating; the stage's flock startles.
    @Published private(set) var celebrationToken = 0
    /// Bumped on each good moment (a source connects, the engine is chosen,
    /// setup finishes): the stage launches a flock.
    @Published private(set) var flockToken = 0
    /// Re-checks Claude Code / Codex sign-in while the AI step is up, so a
    /// login finished in Terminal shows up without pressing anything.
    private var engineWatchTask: Task<Void, Never>?
    /// A short "that worked" line the panel shows under the heading until
    /// the step changes ("You're in. Welcome to the beta.").
    @Published private(set) var successNote: String?
    /// ⌘⇧T was pressed on the shortcut step: the keycaps melt into the
    /// launcher before moving on.
    @Published private(set) var shortcutPressed = false
    /// "Open Pidgy" was pressed: the stage is folding away.
    @Published private(set) var isFinishing = false

    var account: AccountService { AccountService.shared }
    var invites: InviteService { InviteService.shared }
    var slack: SlackConnectionManager { SlackConnectionManager.shared }
    var gmail: GmailConnectionManager { GmailConnectionManager.shared }
    var whatsApp: WhatsAppConnectionManager { WhatsAppConnectionManager.shared }
    var xDMs: XConnectionManager { XConnectionManager.shared }
    var agentSessions: AgentSessionConnectionManager { AgentSessionConnectionManager.shared }

    init(telegramService: TelegramService, aiService: AIService, pigeon: PigeonActor, observeServices: Bool = true,
         browserConnector: @escaping @MainActor (SourceKind) async -> Void = { kind in
             switch kind {
             case .slack: await SlackConnectionManager.shared.connect()
             case .gmail: await GmailConnectionManager.shared.connect()
             case .x: await XConnectionManager.shared.connect()
             default: break
             }
         }, onFinished: @escaping () -> Void) {
        self.telegramService = telegramService
        self.aiService = aiService
        self.pigeon = pigeon
        self.onFinished = onFinished
        self.browserConnector = browserConnector
        transcript = [Turn(line: "Everything you owe, in one list.")]
        if observeServices { observe() }
    }

    // MARK: Derived

    var currentTurn: Turn? { transcript.last }
    var heading: String {
        if step == .sources {
            switch sourceDetail {
            case .telegramQR: return "Scan with Telegram on your phone."
            case .whatsAppQR: return "Scan with WhatsApp on your phone."
            case nil:
                let names = connectedSourceNames
                guard let first = names.first else { return "What should Pidgy watch?" }
                if names.count == 1 { return "\(first) is connected." }
                return "\(ListFormatter.localizedString(byJoining: names)) are connected."
            }
        }
        if step == .intelligence {
            if let agent = aiService.selectedAgent, aiService.isConfigured {
                return "Pidgy will think with \(agent.displayName)."
            }
            if !aiService.engineStatuses.isEmpty, !aiService.engineStatuses.values.contains(where: \.isReady) {
                return "Pidgy needs Claude Code or Codex."
            }
        }
        return opener(for: step)
    }

    /// The quieter line under the heading.
    var subline: String {
        switch step {
        case .welcome: return "Tasks and replies from your chats, mail and coding agents. Stored on this Mac."
        case .signIn: return "Your invites and plan follow you. Your messages never do."
        case .invite: return "Got a code? It’s in your invite email."
        case .sources:
            switch sourceDetail {
            case .telegramQR: return "Settings › Devices › Link Desktop Device"
            case .whatsAppQR: return "Settings › Linked devices › Link a device. Experimental."
            case nil:
                return connectedCount == 0
                    ? "Read-only. Start with one, add the rest anytime."
                    : "Add the rest now, or anytime from the menu bar."
            }
        case .telegramPhone: return "Include the country code. Telegram sends you a login code."
        case .telegramCode: return "Check Telegram on another device, or your SMS."
        case .telegramPassword: return "The cloud password you set in Telegram."
        case .intelligence:
            if let agent = aiService.selectedAgent, aiService.isConfigured {
                return "Runs on your own \(agent == .claudeCode ? "Claude" : "ChatGPT") plan. No servers in between."
            }
            return "Sign in to either one. It runs on your own plan — no API keys."
        case .shortcut: return "Press ⌘ ⇧ T together, from any app."
        case .launchAtLogin: return "Start Pidgy with your Mac so ⌘⇧T always works."
        case .done:
            let names = connectedSourceNames
            guard aiService.isConfigured else {
                return "Connect Claude Code or Codex in Preferences › AI and Pidgy starts finding tasks."
            }
            guard !names.isEmpty else { return "Add a source anytime from the menu bar. ⌘⇧T opens Pidgy anywhere." }
            return "Pidgy is reading \(ListFormatter.localizedString(byJoining: names)). Your first tasks land in a few minutes."
        }
    }

    private var connectedSourceNames: [String] {
        SourceKind.allCases.filter { sourceState($0).isConnected }.map(\.title)
    }
    var sourceInstructions: String {
        "Choose one to start. You can add more later."
    }
    var canSubmitInput: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isBusy
    }
    var pastTurns: [Turn] { Array(transcript.dropLast()) }

    var canGoBack: Bool {
        !isBusy && OnboardingRouting.back(
            from: step,
            accountConfigured: AccountService.isConfigured,
            inviteGateRequired: InviteService.gateRequired,
            inviteRegistered: invites.isRegistered
        ) != nil
    }

    #if DEBUG
    // Deterministic view previews and regression tests never connect real accounts.
    private var previewSources: [SourceKind: SourceState]?
    func configurePreview(step: OnboardingStep, sources: [SourceKind: SourceState] = [.telegram: .available, .slack: .available, .whatsapp: .available], detail: SourceDetail? = nil, error: String? = nil) {
        self.step = step
        self.sourceDetail = detail
        self.errorText = error
        self.previewSources = sources
        self.transcript = [Turn(line: opener(for: step))]
    }
    #endif

    #if DEBUG
    /// Launch-flag entry (PIDGY_ONBOARDING_STEP): open setup at a step with
    /// real services, unlike `configurePreview`'s canned source states.
    func debugJump(to step: OnboardingStep, detail: SourceDetail? = nil) {
        self.step = step
        self.sourceDetail = detail
        self.errorText = nil
        self.transcript = [Turn(line: opener(for: step))]
        if step == .sources, detail == .whatsAppQR { whatsApp.connect() }
    }
    #endif

    func sourceState(_ kind: SourceKind) -> SourceState {
        #if DEBUG
        if let previewSources { return previewSources[kind] ?? .unavailable }
        #endif
        if sourceRequestsInFlight.contains(kind) { return .busy("In your browser…") }
        switch kind {
        case .telegram:
            switch telegramService.authState {
            case .ready: return .connected(telegramService.currentUser?.firstName ?? "Signed in")
            case .waitingForQrCode, .waitingForCode, .waitingForPassword:
                return picked.contains(.telegram) ? .busy("Linking…") : .available
            default: return .available
            }
        case .slack:
            switch slack.state {
            case .unavailable: return .unavailable
            case .disconnected: return .available
            case .connecting: return .busy("In your browser…")
            case .connected(let ws): return .connected(ws)
            case .failed(let m): return .failed(m)
            }
        case .gmail:
            if gmail.isConnecting { return .busy("In your browser…") }
            if let first = gmail.accounts.first {
                return .connected(gmail.accounts.count == 1 ? first.email : "\(gmail.accounts.count) accounts")
            }
            if !gmail.canAddAccount { return .unavailable }
            if case .failed(let m) = gmail.state { return .failed(m) }
            return .available
        case .whatsapp:
            switch whatsApp.state {
            case .unavailable: return .unavailable
            case .connected: return .connected(whatsApp.accountName ?? "Linked")
            case .pairing: return picked.contains(.whatsapp) ? .busy("Scan the code") : .available
            case .connecting: return picked.contains(.whatsapp) || whatsApp.hasPairedSession ? .busy("Connecting…") : .available
            case .failed(let m): return .failed(m)
            case .disconnected: return .available
            }
        case .x:
            switch xDMs.state {
            case .unavailable: return .unavailable
            case .disconnected: return .available
            case .connecting: return .busy("In your browser…")
            case .connected(let name), .syncing(let name): return .connected(name)
            case .failed(let m): return .failed(m)
            }
        case .agents:
            let installed = AgentSessionKind.allCases.filter { agentSessions.isInstalled($0) }
            guard !installed.isEmpty else { return .unavailable }
            let enabled = installed.filter { agentSessions.isEnabled($0) }
            return enabled.isEmpty ? .available : .connected(enabled.map(\.source.displayName).joined(separator: " · "))
        }
    }

    var connectedCount: Int { SourceKind.allCases.filter { sourceState($0).isConnected }.count }

    /// Keep every supported source discoverable, even in a source build
    /// without OAuth configuration. Unavailable rows explain their state.
    /// X only appears in builds that can connect it — an unconfigured
    /// paid API isn't worth a greyed-out tile.
    var visibleSources: [SourceKind] {
        SourceKind.allCases.filter { $0 != .x || BundledSecrets.hasXClientId }
    }

    var sourceSelectionIndices: [Int] {
        visibleSources.indices.filter { sourceState(visibleSources[$0]) != .unavailable }
            + (connectedCount > 0 ? [visibleSources.count] : [])
    }

    // MARK: Turn helpers

    private func say(_ line: String, replyingWith reply: String? = nil) {
        if let reply, !transcript.isEmpty {
            transcript[transcript.count - 1].reply = reply
        }
        transcript.append(Turn(line: line))
        errorText = nil
        statusText = nil
        successNote = nil
        inputText = ""
    }

    /// Show a success line under the heading (and keep it in the transcript).
    private func note(_ line: String) {
        aside(line)
        successNote = line
    }

    /// Append a follow-up without closing the current turn (e.g. "Telegram's in.").
    private func aside(_ line: String) {
        transcript.append(Turn(line: line))
    }

    private func go(_ next: OnboardingStep, reply: String? = nil) {
        telegramAuthTask?.cancel()
        if next != step { OnboardingSound.shared.play(.swish) }
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.3)) {
            step = next
            if next == .intelligence { watchEngines() } else { engineWatchTask?.cancel() }
            if next == .shortcut {
                keyShortcutAcknowledged = false
                shortcutPressed = false
            }
            sourceDetail = nil
            say(opener(for: next), replyingWith: reply)
        }
    }

    private func opener(for step: OnboardingStep) -> String {
        switch step {
        case .welcome: return "Everything you owe, in one list."
        case .signIn: return "Sign in to Pidgy."
        case .invite: return "This beta is invite-only."
        case .sources: return "What should Pidgy watch?"
        case .telegramPhone: return "What’s your Telegram number?"
        case .telegramCode: return "Telegram just sent you a code."
        case .telegramPassword: return "And your two-step password."
        case .intelligence: return "Which AI should Pidgy use?"
        case .shortcut: return "One shortcut. Everything you owe."
        case .launchAtLogin: return "Ready when you are."
        case .done: return "You’re all set."
        }
    }

    // MARK: - Feedback

    /// Something worked: the pigeon hops, a chime, the flock startles.
    private func celebrate() {
        pigeon.hop()
        OnboardingSound.shared.play(.chime)
        celebrationToken += 1
        flockToken += 1
    }

    /// Something didn't: head shake and a soft knock.
    private func reject() {
        pigeon.shake()
        OnboardingSound.shared.play(.error)
    }

    // MARK: - Actions

    func start() {
        // Welcome is already the first turn.
    }

    /// Return key / default chip.
    func primaryAction() {
        guard !isBusy else { return }
        switch step {
        case .welcome: advanceFromWelcome()
        case .signIn:
            if account.isSignedIn { continueWithoutAccount() } else { signIn(with: .google) }
        case .invite: redeemInvite()
        case .sources: if connectedCount > 0 { finishSources() }
        case .intelligence: continueFromIntelligence()
        case .telegramPhone: Task { await submitPhoneNumber() }
        case .telegramCode: Task { await submitVerificationCode() }
        case .telegramPassword: Task { await submitPassword() }
        case .shortcut: skipShortcut()
        case .launchAtLogin: setLaunchAtLogin(false)
        case .done: finish()
        }
    }

    func back() {
        guard !isBusy else { return }
        telegramAuthTask?.cancel()
        guard let prev = OnboardingRouting.back(
            from: step,
            accountConfigured: AccountService.isConfigured,
            inviteGateRequired: InviteService.gateRequired,
            inviteRegistered: invites.isRegistered
        ) else { return }
        // Drop the current turn instead of stacking a "went back" line.
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.25)) {
            if transcript.count > 1 { transcript.removeLast() }
            if !transcript.isEmpty { transcript[transcript.count - 1].reply = nil }
            step = prev
            if !transcript.isEmpty { transcript[transcript.count - 1].line = opener(for: prev) }
            sourceDetail = nil
            errorText = nil
            statusText = nil
            successNote = nil
            inputText = ""
        }
    }

    // Welcome
    func advanceFromWelcome() {
        // Probe the engines quietly now so the AI step is already answered.
        Task { await aiService.refreshEngineStatus() }
        let next = OnboardingRouting.afterWelcome(
            accountConfigured: AccountService.isConfigured,
            signedIn: account.isSignedIn,
            inviteGateRequired: InviteService.gateRequired,
            inviteRegistered: invites.isRegistered
        )
        go(next, reply: "Let's go")
    }

    // Account
    func signIn(with provider: AccountService.Provider) {
        guard step == .signIn, !isBusy else { return }
        isBusy = true
        signingInProvider = provider
        errorText = nil
        pigeon.glance()
        Task { @MainActor in
            defer { isBusy = false; signingInProvider = nil }
            do {
                try await account.signIn(with: provider)
                let name = account.profile?.displayName?.split(separator: " ").first.map(String.init)
                note(name.map { "Hey \($0). You’re signed in." } ?? "You’re signed in.")
                celebrate()
                try? await Task.sleep(for: .milliseconds(900))
                go(OnboardingRouting.afterSignIn(inviteGateRequired: InviteService.gateRequired, inviteRegistered: invites.isRegistered),
                   reply: account.profile?.email ?? provider.title)
            } catch let error as AccountService.SignInError {
                if error != .cancelled {
                    errorText = error.errorDescription
                    reject()
                }
            } catch {
                errorText = error.localizedDescription
                reject()
            }
        }
    }

    func switchAccount() {
        guard step == .signIn, !isBusy else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            await account.signOut()
        }
    }

    func continueWithoutAccount() {
        guard !isBusy else { return }
        go(OnboardingRouting.afterSignIn(inviteGateRequired: InviteService.gateRequired, inviteRegistered: invites.isRegistered),
           reply: account.isSignedIn ? (account.profile?.email ?? "Signed in") : "Skip for now")
    }

    // Invite
    func redeemInvite() {
        let code = inputText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard step == .invite, !code.isEmpty, !isBusy, !invites.isRedeeming else { return }
        isBusy = true
        errorText = nil
        Task { @MainActor in
            defer { isBusy = false }
            do {
                try await invites.redeem(code: code)
                celebrate()
                note("You’re in. Welcome to the beta.")
                try? await Task.sleep(for: .milliseconds(900))
                go(.sources, reply: code)
            } catch let error as InviteService.RedeemError {
                errorText = error.errorDescription
                reject()
            } catch {
                errorText = InviteService.RedeemError.network.errorDescription
                reject()
            }
        }
    }

    #if DEBUG
    func debugSkipInvite() { guard !isBusy else { return }; go(.sources, reply: "Skipped (debug)") }
    #endif

    // Sources
    func pick(_ kind: SourceKind) {
        guard step == .sources, !isBusy else { return }
        switch sourceState(kind) {
        case .connected, .unavailable: return
        case .busy where kind == .slack || kind == .gmail || kind == .x: return
        default: break
        }
        errorText = nil
        picked.insert(kind)
        OnboardingSound.shared.play(.pop)
        switch kind {
        case .telegram:
            if case .connected = sourceState(.telegram) { return }
            telegramAuthTask?.cancel()
            telegramAuthTask = Task { await beginTelegramAuth() }
        case .agents:
            // Local and read-only: no account, so a tap is the whole setup.
            Task {
                for agent in AgentSessionKind.allCases where agentSessions.isInstalled(agent) {
                    await agentSessions.setEnabled(agent, true)
                }
                objectWillChange.send()
                celebrate()
                note("Pidgy will track what you ask your coding agents.")
            }
        case .slack, .gmail, .x:
            pigeon.glance()
            sourceRequestsInFlight.insert(kind)
            Task {
                await browserConnector(kind)
                sourceRequestsInFlight.remove(kind)
                // Connecting a source never advances or completes onboarding.
                // A closed session clears this callback, so late OAuth results
                // cannot resurrect a discarded setup window.
                if step == .sources { browserConnectionFinished?() }
            }
        case .whatsapp:
            if case .connected = sourceState(.whatsapp) { return }
            switch whatsApp.state {
            case .failed: whatsApp.reconnect()
            case .pairing, .connecting: break
            default: whatsApp.connect()
            }
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.25)) { sourceDetail = .whatsAppQR }
        }
    }

    func retrySourceDetail() {
        guard step == .sources else { return }
        errorText = nil
        switch sourceDetail {
        case .whatsAppQR: whatsApp.reconnect()
        case .telegramQR: pick(.telegram)
        case nil: break
        }
    }

    private var isTelegramQRActive: Bool {
        if case .telegramQR = sourceDetail { return true }
        return false
    }

    func closeSourceDetail() {
        telegramAuthTask?.cancel()
        errorText = nil
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.25)) { sourceDetail = nil }
    }

    func finishSources() {
        guard step == .sources, connectedCount > 0, !isBusy else { return }
        let names = SourceKind.allCases.filter { sourceState($0).isConnected }.map(\.title)
        go(.intelligence, reply: names.joined(separator: ", "))
    }

    func skipSources() {
        guard step == .sources, !isBusy else { return }
        go(.intelligence, reply: "I'll connect a source later")
    }

    func continueFromIntelligence() {
        guard step == .intelligence, !isBusy else { return }
        let reply = aiService.selectedAgent.map { "\($0.displayName) connected" } ?? "I'll choose later"
        go(.shortcut, reply: aiService.isConfigured ? reply : "I'll choose later")
    }

    /// One tap on an engine tile: use it if it's signed in, otherwise open
    /// Terminal on its sign-in command (or its install page).
    func chooseEngine(_ kind: LocalAgentKind) {
        guard step == .intelligence, !isBusy else { return }
        errorText = nil
        pigeon.glance()
        guard let status = aiService.engineStatuses[kind] else {
            Task { await aiService.refreshEngineStatus() }
            return
        }
        if status.isReady {
            aiService.configure(type: kind.providerType)
            celebrate()
            note("\(kind.displayName) is connected. Pidgy uses your existing plan.")
        } else if status.isInstalled {
            LocalAgentTerminal.run(kind.loginCommand)
            note("Finish signing in in Terminal. Pidgy will notice.")
        } else {
            NSWorkspace.shared.open(kind.installURL)
            note("Install \(kind.displayName), sign in, then come back.")
        }
    }

    /// The quiet "Use Codex instead" link when both engines are signed in.
    var alternateEngine: LocalAgentKind? {
        guard aiService.isConfigured, let current = aiService.selectedAgent else { return nil }
        return LocalAgentKind.allCases.first { $0 != current && aiService.engineStatuses[$0]?.isReady == true }
    }

    func useAlternateEngine() {
        guard let other = alternateEngine else { return }
        aiService.configure(type: other.providerType)
        pigeon.glance()
    }

    private func watchEngines() {
        engineWatchTask?.cancel()
        engineWatchTask = Task { @MainActor [weak self] in
            var wasReady = self?.aiService.isConfigured ?? false
            while let self, self.step == .intelligence, !Task.isCancelled {
                await self.aiService.refreshEngineStatus()
                if !wasReady, self.aiService.isConfigured, self.step == .intelligence {
                    // Signed in from Terminal: bring the stage back and say so.
                    self.browserConnectionFinished?()
                    self.celebrate()
                }
                wasReady = self.aiService.isConfigured
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    func usePhoneInstead() {
        go(.telegramPhone)
    }

    // Shortcut
    private var keyShortcutAcknowledged = false

    func hotkeyPressed() {
        guard step == .shortcut, !keyShortcutAcknowledged else { return }
        keyShortcutAcknowledged = true
        panelBounceToken += 1
        pigeon.hop()
        OnboardingSound.shared.play(.keycap)
        celebrationToken += 1
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        note("Nice. That’s your door to Pidgy.")
        Task { @MainActor in
            // The keys stay down a beat, then melt into the launcher.
            try? await Task.sleep(for: .milliseconds(600))
            guard step == .shortcut else { return }
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.85)) {
                shortcutPressed = true
            }
            try? await Task.sleep(for: .milliseconds(1300))
            guard step == .shortcut else { return }
            go(.launchAtLogin, reply: "⌘⇧T")
        }
    }

    func skipShortcut() {
        go(.launchAtLogin, reply: "Later")
    }

    // Launch at login
    func setLaunchAtLogin(_ enabled: Bool) {
        if enabled {
            do {
                try LaunchAtLogin.set(enabled: true)
            } catch {
                errorText = "macOS declined that — you can turn it on later in Preferences."
                reject()
                return
            }
        }
        go(OnboardingRouting.afterLaunchAtLogin(), reply: enabled ? "Yes" : "Not now")
    }

    // Done
    var flyOutRequested: (() -> Void)?

    /// How long the finale plays before setup closes: the panel folds into
    /// its light, the bird flies into the menu bar, the night lifts.
    static let finaleDuration: Double = 3.1

    func finish() {
        guard step == .done, !didFinish else { return }
        didFinish = true
        flockToken += 1
        OnboardingSound.shared.play(.finale)
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.9)) {
            isFinishing = true
        }
        flyOutRequested?()
        completionTask = Task { @MainActor in
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                do { try await Task.sleep(for: .milliseconds(Int(Self.finaleDuration * 1000))) } catch { return }
            }
            guard !Task.isCancelled else { return }
            onFinished()
        }
    }

    func cancelPendingOperations() {
        browserConnectionFinished = nil
        telegramAuthTask?.cancel()
        completionTask?.cancel()
        cancellables.removeAll()
    }

    // MARK: - Telegram

    private func beginTelegramAuth() async {
        switch telegramService.authState {
        case .ready:
            return
        case .waitingForCode:
            go(.telegramCode); return
        case .waitingForPassword:
            go(.telegramPassword); return
        case .waitingForQrCode(let link):
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.25)) { sourceDetail = .telegramQR(link: link) }
            return
        default:
            break
        }

        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.25)) { sourceDetail = .telegramQR(link: nil) }

        if telegramService.authState == .uninitialized || telegramService.authState == .closed {
            if let bundledId = BundledSecrets.telegramApiId, let bundledHash = BundledSecrets.telegramApiHash {
                telegramService.start(apiId: Int(bundledId), apiHash: bundledHash)
            } else if let storedIdRaw = (try? KeychainManager.retrieve(for: .apiId)),
                      let storedId = Int(storedIdRaw),
                      let storedHash = (try? KeychainManager.retrieve(for: .apiHash)) {
                telegramService.start(apiId: storedId, apiHash: storedHash)
            } else {
                errorText = "Telegram isn’t available in this build. Choose another source or contact Pidgy support for an updated build."
                sourceDetail = nil
                return
            }
        }

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            guard !Task.isCancelled else { return }
            switch telegramService.authState {
            case .waitingForPhoneNumber:
                guard !didStartTelegramQR else { return }
                didStartTelegramQR = true
                defer { didStartTelegramQR = false }
                do {
                    try await telegramService.requestQrCodeAuth()
                } catch {
                    guard !Task.isCancelled else { return }
                    errorText = Self.friendly(error)
                    didStartTelegramQR = false
                }
                return
            case .ready, .waitingForQrCode, .waitingForCode, .waitingForPassword:
                return
            default:
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard !Task.isCancelled else { return }
        errorText = "Telegram took too long to respond. Check your connection and try again."
    }

    private func observe() {
        telegramService.$authState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.telegramStateChanged(state) }
            .store(in: &cancellables)
        Publishers.Merge(account.objectWillChange, invites.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Any connection-manager change re-renders the chips.
        Publishers.Merge3(
            slack.objectWillChange.map { _ in () },
            gmail.objectWillChange.map { _ in () },
            whatsApp.objectWillChange.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.objectWillChange.send() }
        .store(in: &cancellables)
        whatsApp.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self, case .connected = state, self.sourceDetail == .whatsAppQR else { return }
                self.closeSourceDetail()
                self.celebrate()
                self.aside("WhatsApp's in.")
            }
            .store(in: &cancellables)
        slack.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self, case .connected(let ws) = state, self.step == .sources else { return }
                self.celebrate()
                self.aside("Slack's in — \(ws).")
            }
            .store(in: &cancellables)
        gmail.$accounts
            .receive(on: RunLoop.main)
            .scan((0, 0)) { ($0.1, $1.count) }
            .sink { [weak self] prev, now in
                guard let self, now > prev, self.step == .sources else { return }
                self.celebrate()
                self.aside("Gmail's in.")
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .pidgyOnboardingHotkey)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.hotkeyPressed() }
            .store(in: &cancellables)
    }

    private func telegramStateChanged(_ state: AuthState) {
        defer { lastTelegramState = state }
        switch state {
        case .waitingForQrCode(let link):
            if case .telegramQR = sourceDetail {
                sourceDetail = .telegramQR(link: link)
            }
        case .waitingForCode(let info):
            codeResendAvailableAt = info?.canResend == true ? Date().addingTimeInterval(Double(info?.timeout ?? 0)) : nil
            errorText = nil
            if (step == .sources && isTelegramQRActive) || step == .telegramPhone { go(.telegramCode) }
        case .waitingForPassword:
            errorText = nil
            if (step == .sources && isTelegramQRActive) || step.isTelegramAuth, step != .telegramPassword { go(.telegramPassword) }
        case .ready:
            didStartTelegramQR = false
            guard lastTelegramState != .ready else { return }
            if step.isTelegramAuth {
                go(.sources, reply: "Linked")
                celebrate()
                aside("Telegram's in.")
            } else if step == .sources {
                if isTelegramQRActive { closeSourceDetail() }
                celebrate()
                aside("Telegram's in.")
            }
        default:
            break
        }
    }

    private func submitPhoneNumber() async {
        guard !isBusy, step == .telegramPhone else { return }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { errorText = "I need a number."; return }
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        await ensureTelegramServiceRunning()
        do {
            try await telegramService.setPhoneNumber(trimmed)
            transcript[transcript.count - 1].reply = trimmed
        } catch {
            errorText = Self.friendly(error)
            reject()
        }
    }

    private func submitVerificationCode() async {
        guard !isBusy, step == .telegramCode else { return }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { errorText = "Type the code Telegram sent you."; return }
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        do {
            try await telegramService.submitVerificationCode(trimmed)
            transcript[transcript.count - 1].reply = "•••••"
        } catch {
            errorText = Self.friendly(error)
            reject()
        }
    }

    func resendTelegramCode() {
        guard step == .telegramCode, !isBusy,
              let availableAt = codeResendAvailableAt, Date() >= availableAt else { return }
        isBusy = true
        errorText = nil
        statusText = nil
        Task { @MainActor in
            defer { isBusy = false }
            do {
                try await telegramService.resendVerificationCode()
                statusText = "A new code was requested. Check Telegram or your SMS."
            } catch {
                errorText = Self.friendly(error)
            }
        }
    }

    private func submitPassword() async {
        guard !isBusy, step == .telegramPassword else { return }
        guard !inputText.isEmpty else { errorText = "Password, please."; return }
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        do {
            try await telegramService.submitPassword(inputText)
            transcript[transcript.count - 1].reply = "••••••••"
        } catch {
            errorText = Self.friendly(error)
            reject()
        }
    }

    private func ensureTelegramServiceRunning() async {
        guard telegramService.authState == .uninitialized || telegramService.authState == .closed else { return }
        if let bundledId = BundledSecrets.telegramApiId, let bundledHash = BundledSecrets.telegramApiHash {
            telegramService.start(apiId: Int(bundledId), apiHash: bundledHash)
        } else if let storedIdRaw = (try? KeychainManager.retrieve(for: .apiId)),
                  let storedId = Int(storedIdRaw),
                  let storedHash = (try? KeychainManager.retrieve(for: .apiHash)) {
            telegramService.start(apiId: storedId, apiHash: storedHash)
        }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if case .waitingForPhoneNumber = telegramService.authState { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private static func friendly(_ error: Swift.Error) -> String {
        guard let td = error as? TDLibKit.Error else { return error.localizedDescription }
        let t = td.message.uppercased()
        if t.contains("PASSWORD_HASH_INVALID") { return "Wrong password. Try again." }
        if t.contains("PHONE_CODE_INVALID") { return "That code didn't match." }
        if t.contains("PHONE_CODE_EXPIRED") { return "That code expired — request a new one." }
        if t.contains("PHONE_NUMBER_INVALID") { return "That number doesn't look right. Check the country code." }
        if t.contains("PHONE_NUMBER_BANNED") { return "Telegram has banned this number." }
        if t.contains("FLOOD") { return "Too many attempts. Give it a minute." }
        if t.contains("PASSWORD_TOO_FRESH") { return "Telegram is still securing a recent password change. Try again shortly." }
        return "Couldn't continue (\(td.message.replacingOccurrences(of: "_", with: " ").lowercased()))."
    }
}

// MARK: - Window

/// Full-screen, borderless. Takes keyboard focus (the invite / phone / code
/// fields need it).
private final class OnboardingStageWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class OnboardingWindowController {
    private weak var telegramService: TelegramService?
    private weak var aiService: AIService?
    private let onComplete: () -> Void
    /// Screen-space frame of the menu bar status item, for the final flight.
    private let menuBarAnchor: () -> NSRect?

    private var window: NSWindow?
    private var model: OnboardingConversationModel?
    private var choreography: Task<Void, Never>?
    private var finaleTask: Task<Void, Never>?
    private var resignObserver: NSObjectProtocol?
    private let pigeon = PigeonActor()
    private let stage = OnboardingStage()
    private var layout: OnboardingLayout?

    var isActive: Bool { window?.isVisible == true }
    var hasSession: Bool { window != nil }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @discardableResult
    func resumeIfNeeded() -> Bool {
        guard hasSession else { return false }
        show()
        return true
    }

    init(
        telegramService: TelegramService,
        aiService: AIService,
        menuBarAnchor: @escaping () -> NSRect? = { nil },
        onComplete: @escaping () -> Void
    ) {
        self.telegramService = telegramService
        self.aiService = aiService
        self.menuBarAnchor = menuBarAnchor
        self.onComplete = onComplete
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            pigeon.resumeIdle()
            return
        }
        guard let telegramService, let aiService else { return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        let model = OnboardingConversationModel(
            telegramService: telegramService,
            aiService: aiService,
            pigeon: pigeon,
            onFinished: { [weak self] in self?.close(markCompleted: true) }
        )
        self.model = model
        model.browserConnectionFinished = { [weak self] in
            self?.resumeIfNeeded()
        }

        let frame = screen.frame
        let menuBar = menuBarAnchor().map { CGPoint(x: $0.midX - frame.minX, y: frame.maxY - $0.midY) }
        let layout = OnboardingLayout(size: frame.size, menuBarPoint: menuBar)
        self.layout = layout
        stage.light.place(at: layout.center.x)

        let window = OnboardingStageWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isMovable = false
        window.contentView = NSHostingView(rootView: OnboardingRootView(
            stage: stage,
            model: model,
            pigeon: pigeon,
            layout: layout,
            onSkip: { [weak self] in self?.endFilm() },
            onDismiss: { [weak self] in self?.hide() }
        )
        .environmentObject(aiService))
        window.setFrame(frame, display: true)
        self.window = window

        // Switching to another app (⌘-tab, Dock) steps out. Progress is
        // kept; the menu bar item or the launcher's handoff brings it back.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Ignore a queued resign event if the OAuth callback has
                // already brought this window back to the front.
                guard self?.window?.isKeyWindow != true else { return }
                guard self?.model?.isBusy != true, self?.model?.isFinishing != true else { return }
                self?.hide()
            }
        }

        model.flyOutRequested = { [weak self] in self?.finale() }

        OnboardingSound.shared.preload()
        if stage.phase == .setup { OnboardingSound.shared.startAmbient() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if reduceMotion {
            settleIntoSetup()
            return
        }
        choreography = Task { @MainActor [weak self] in
            await self?.playFilm()
        }
    }

    // MARK: Film

    /// The film's cue sheet: every beat is a state change (animated by
    /// SwiftUI) plus its sound, against one clock.
    private func playFilm() async {
        guard let layout else { return }
        let start = Date()
        let sound = OnboardingSound.shared
        let film = stage.film
        let pill = stage.pill
        let panel = stage.panel
        let light = stage.light

        func at(_ t: Double) async -> Bool {
            let remaining = t - Date().timeIntervalSince(start)
            if remaining > 0 {
                do { try await Task.sleep(for: .milliseconds(Int(remaining * 1000))) } catch { return false }
            }
            return !Task.isCancelled
        }

        // Night falls.
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.6)) { stage.night = 1 }
        sound.play(.whoosh, volume: 0.8)
        guard await at(0.3) else { return }
        withAnimation(.linear(duration: 0.3)) { stage.chrome = 1 }

        // The flock writes the wordmark; Pidgy lands as the dot of the i.
        guard await at(0.6) else { return }
        film.flockStart = Date()
        let wordmark = Wordmark.geometry(size: Wordmark.size(for: layout.size), centerX: layout.center.x,
                                         baseline: layout.wordmarkBaseline)
        let tittle = wordmark.tittle
        Task { @MainActor [pigeon] in
            await pigeon.arriveOnWordmark(from: CGPoint(x: tittle.x - 150, y: tittle.y - 60), to: tittle,
                                          size: 38, duration: 0.92)
        }
        guard await at(1.62) else { return }
        sound.play(.pop, volume: 0.35)
        withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.5)) { film.wordmarkShown = true }
        guard await at(1.72) else { return }
        sound.play(.chime, volume: 0.55)
        guard await at(1.92) else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { film.taglineShown = true }

        // A line of light draws itself under the tagline.
        guard await at(2.12) else { return }
        let hairline = VoiceType.width(OnboardingWordmarkView.tagline, size: 24, weight: 400) / 2 + 14
        panel.bottom = layout.hairlineY
        panel.height = 0.6
        panel.minX = layout.center.x
        panel.maxX = layout.center.x
        panel.opacity = 1
        light.place(at: layout.center.x)
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.6)) {
            panel.minX = layout.center.x - hairline
            panel.maxX = layout.center.x + hairline
        }
        sound.play(.whoosh, volume: 0.35)

        // Lift-off: the type leaves, the line rises and widens, the glass
        // grows up out of it, and Pidgy comes down onto it.
        guard await at(4.12) else { return }
        withAnimation(.timingCurve(0.42, 0, 1, 1, duration: 0.45)) { film.wordmarkGone = true }
        sound.play(.flutter, volume: 0.8)
        let apex = CGPoint(x: layout.perch.x + 14, y: layout.panelTop - 30)
        Task { @MainActor [pigeon] in
            await pigeon.liftToPerch(layout.perch, apex: apex, rise: 1.2, descend: 0.26)
        }
        guard await at(4.57) else { return }
        film.flockStart = nil
        withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.35)) {
            panel.bottom = layout.panelBottom
            panel.minX = layout.columnX
            panel.maxX = layout.columnMaxX
        }
        guard await at(4.92) else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { panel.height = layout.panelHeight }
        guard await at(5.22) else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { film.pillShown = true }
        guard await at(5.26) else { return }
        speak([.init(text: FilmScript.intro, size: 34)], id: 0)
        guard await at(5.6) else { return }
        sound.play(.pop, volume: 0.6)

        // Three questions, each typed, thought about and answered.
        var t = 5.26 + VoiceWords.duration(of: [.init(text: FilmScript.intro, size: 34)], sub: false) + 0.06
        for (index, vignette) in FilmScript.vignettes.enumerated() {
            if index > 0 {
                withAnimation(.timingCurve(0.3, 0, 0.2, 1, duration: 0.18)) {
                    film.cards = nil
                    film.cardsRevealed = 0
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    pill.typed = ""
                    pill.answered = false
                }
                pill.caret = true
                t += 0.35
            }
            pigeon.look(-6)
            let characters = Array(vignette.query)
            var nextTick = t
            for k in 1...characters.count {
                let when = t + Double(k - 1) / FilmScript.typingRate
                guard await at(when) else { return }
                pill.typed = String(characters.prefix(k))
                light.listen(at: launcherCaretX(pill.typed, layout))
                if when >= nextTick {
                    sound.play(.tick, volume: 0.7)
                    nextTick += 0.115
                }
            }
            let returnAt = t + Double(characters.count - 1) / FilmScript.typingRate + 0.2
            guard await at(returnAt) else { return }
            sound.play(.keycap, volume: 0.8)
            withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) { pill.pressed = true }
            pill.caret = false
            withAnimation(.timingCurve(0.4, 0, 1, 1, duration: 0.18)) { film.voice = nil }
            light.think()
            guard await at(returnAt + 0.1) else { return }
            withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) { pill.pressed = false }

            let answerAt = returnAt + 0.46
            guard await at(answerAt) else { return }
            light.land()
            sound.play(.chime, volume: 0.35)
            pigeon.nod()
            pigeon.look(0)
            withAnimation(.easeOut(duration: 0.25)) { pill.answered = true }
            speak(vignette.answer.enumerated().map { .init(text: $1, size: 34, opacity: $0 == 0 ? 0.96 : 0.7) },
                  id: index + 1, after: 0.1)
            film.cards = vignette.cards
            for i in 0..<3 {
                guard await at(answerAt + 0.28 + 0.16 * Double(i)) else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { film.cardsRevealed = i + 1 }
                sound.play(.pop, volume: Float(0.55 - 0.1 * Double(i)))
            }
            t = answerAt + 0.28 + 0.32 + 0.35 + 2.0
        }
        guard await at(t) else { return }
        endFilm()
    }

    /// Put a line in the panel and sweep the light under it.
    private func speak(_ lines: [VoiceWords.Line], id: Int, after delay: Double = 0) {
        guard let layout, let first = lines.first else { return }
        stage.film.voice = FilmState.Voice(id: id, lines: lines)
        let start = layout.columnX + 36
        let width = min(layout.columnWidth - 72, VoiceType.width(first.text, size: first.size))
        let words = first.text.split(separator: " ").count
        stage.light.speak(from: start, to: start + width,
                          duration: Double(max(0, words - 1)) * VoiceWords.stagger + VoiceWords.wordDuration,
                          delay: delay)
    }

    /// The caret in the film's launcher, for the light to follow.
    private func launcherCaretX(_ typed: String, _ layout: OnboardingLayout) -> CGFloat {
        let font = GlassType.sans(20)
        let width = NSAttributedString(string: typed, attributes: [.font: font]).size().width
        return min(layout.columnMaxX - 90, layout.columnX + LauncherPillContent.textInset + width)
    }

    /// Step out without losing progress. If the film is still running it
    /// ends here — nobody wants to rewatch it.
    func hide() {
        guard let window, window.isVisible else { return }
        if stage.phase == .film { endFilm() }
        pigeon.stopAnimations()
        OnboardingSound.shared.stopAmbient(fade: 0.4)
        window.orderOut(nil)
    }

    /// Film → setup. Whatever was mid-air settles: the night, the panel
    /// and the bird. If the launcher was on screen, setup's first tile
    /// starts in its shape.
    private func endFilm() {
        guard stage.phase == .film, let layout else { return }
        choreography?.cancel()
        choreography = nil
        let film = stage.film
        let panel = stage.panel
        let handoff = film.pillShown

        withAnimation(.easeOut(duration: 0.3)) {
            stage.night = 1
            stage.chrome = 1
        }
        film.flockStart = nil
        withAnimation(.timingCurve(0.42, 0, 1, 1, duration: 0.3)) {
            film.wordmarkGone = true
        }
        withAnimation(.timingCurve(0.4, 0, 1, 1, duration: 0.18)) {
            film.voice = nil
            film.cards = nil
            film.cardsRevealed = 0
        }
        stage.pill.typed = ""
        stage.pill.answered = false
        stage.pill.caret = false

        if panel.opacity < 0.5 {
            // The panel never formed: start it as a line where it will sit.
            panel.bottom = layout.panelBottom
            panel.height = 0.6
            panel.minX = layout.center.x - 140
            panel.maxX = layout.center.x + 140
            panel.opacity = 1
            stage.light.place(at: layout.center.x)
        }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
            panel.minX = layout.columnX
            panel.maxX = layout.columnMaxX
            panel.bottom = layout.panelBottom
            panel.height = layout.panelHeight
        }
        stage.light.rest()
        if !pigeon.hasLanded {
            Task { @MainActor [pigeon] in
                await pigeon.flyIn(from: CGPoint(x: -90, y: layout.size.height * 0.3), to: layout.perch, reduceMotion: false)
            }
        }
        stage.handoff = handoff
        OnboardingSound.shared.startAmbient()
        // Let the film's voice and answers leave before setup takes over.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(handoff ? 200 : 120))
            guard let self, self.stage.phase == .film else { return }
            self.stage.phase = .setup
        }
    }

    /// Reduce Motion: no film, setup straight away.
    private func settleIntoSetup() {
        guard let layout else { return }
        stage.night = 1
        stage.chrome = 1
        let panel = stage.panel
        panel.minX = layout.columnX
        panel.maxX = layout.columnMaxX
        panel.bottom = layout.panelBottom
        panel.height = layout.panelHeight
        panel.opacity = 1
        stage.light.place(at: layout.center.x)
        stage.phase = .setup
        OnboardingSound.shared.startAmbient()
        Task { @MainActor [pigeon] in
            await pigeon.flyIn(from: layout.perch, to: layout.perch, reduceMotion: true)
        }
    }

    // MARK: Done

    /// "Open Pidgy": the glass folds into its light, the light gathers
    /// under Pidgy, the bird flies into the menu bar and the night lifts.
    private func finale() {
        guard let layout else { return }
        let panel = stage.panel
        let light = stage.light
        OnboardingSound.shared.stopAmbient(fade: 2)
        OnboardingSound.shared.play(.whoosh, volume: 0.6)
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.4)) {
                stage.night = 0
                stage.chrome = 0
                panel.opacity = 0
            }
            Task { @MainActor [pigeon] in await pigeon.flyOut(to: layout.menuBarPoint, reduceMotion: true) }
            return
        }
        finaleTask = Task { @MainActor [weak self, pigeon] in
            guard let self else { return }
            func wait(_ seconds: Double) async -> Bool {
                do { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) } catch { return false }
                return true
            }
            withAnimation(.easeOut(duration: 0.25)) { self.stage.chrome = 0 }
            guard await wait(0.45) else { return }
            OnboardingSound.shared.play(.swish, volume: 0.5)
            withAnimation(.timingCurve(0.45, 0, 0.2, 1, duration: 0.6)) { panel.height = 0.6 }
            light.gather(at: layout.perch.x)
            guard await wait(0.4) else { return }
            withAnimation(.timingCurve(0.3, 0, 0.7, 1, duration: 0.55)) {
                panel.minX = layout.perch.x - 66
                panel.maxX = layout.perch.x + 66
            }
            light.narrow(to: 66, duration: 0.55)
            guard await wait(0.2) else { return }
            light.flare(1.8, duration: 0.35)
            guard await wait(0.33) else { return }
            let flight = Task { @MainActor in await pigeon.flyOut(to: layout.menuBarPoint, reduceMotion: false) }
            guard await wait(0.22) else { return }
            light.flare(0, duration: 0.25)
            withAnimation(.linear(duration: 0.22)) { panel.opacity = 0 }
            guard await wait(0.9) else { return }
            OnboardingSound.shared.play(.chime, volume: 0.55)
            guard await wait(0.15) else { return }
            withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.45)) { self.stage.night = 0 }
            _ = await flight.value
        }
    }

    #if DEBUG
    /// PIDGY_ONBOARDING_STEP: skip the film and open setup at a step.
    func debugStart(at step: OnboardingStep, detail: OnboardingConversationModel.SourceDetail? = nil) {
        show()
        endFilm()
        model?.debugJump(to: step, detail: detail)
    }
    #endif

    func close(markCompleted: Bool) {
        choreography?.cancel()
        finaleTask?.cancel()
        model?.cancelPendingOperations()
        pigeon.stopAll()
        stage.light.cancel()
        OnboardingSound.shared.stopAmbient(fade: 0.3)
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        window?.orderOut(nil)
        window = nil
        model = nil
        if markCompleted {
            UserDefaults.standard.set(true, forKey: AppConstants.Preferences.didCompleteOnboardingKey)
            onComplete()
        }
    }
}
