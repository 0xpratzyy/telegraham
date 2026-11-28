//
//  OnboardingCardView.swift
//  Pidgy
//
//  Setup on the night stage. Pidgy says each step from the voice panel;
//  under it, five flat tiles rearrange per step (see OnboardingHero) and a
//  quiet link or two sit below them. The panel's light reacts: it listens
//  as you type, breathes while something is checked and flares when it
//  works. Return = default action, arrows move the highlight, Esc = back.
//

import AppKit
import SwiftUI

struct OnboardingCardView: View {
    @ObservedObject var model: OnboardingConversationModel
    @ObservedObject private var aiService: AIService
    let layout: OnboardingLayout
    /// The panel's light, shared with the stage.
    let light: VoiceLight

    init(model: OnboardingConversationModel, layout: OnboardingLayout, light: VoiceLight? = nil,
         handoffFromFilm: Bool = false) {
        self.model = model
        self.aiService = model.aiService
        self.layout = layout
        self.light = light ?? VoiceLight()
        _fromFilm = State(initialValue: handoffFromFilm)
        _entered = State(initialValue: handoffFromFilm)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var inputFocused: Bool
    @FocusState private var cardFocused: Bool
    @State private var highlighted = 0
    @State private var qrTimedOut = false
    @State private var keysDown = false
    @State private var shake: CGFloat = 0
    @State private var fromFilm: Bool
    @State private var loginOn = false
    /// Setup arriving without the film's launcher to grow from.
    @State private var entered: Bool

    private var morph: Animation { .spring(response: 0.52, dampingFraction: 0.82) }

    // MARK: - Body

    var body: some View {
        let scene = HeroLayout.scene(inputs, layout: layout)
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: layout.size.width, height: layout.size.height)
                .allowsHitTesting(false)
            safeZone(scene)
            voice
            Group {
                tileBodies(scene)
                tileContent(scene)
            }
            .offset(x: shake)
            .opacity(entered ? 1 : 0)
            .scaleEffect(entered ? 1 : 0.96, anchor: UnitPoint(x: 0.5, y: layout.controlsTop / max(1, layout.size.height)))
            links(scene)
            hint
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .animation(reduceMotion ? nil : morph, value: scene)
        .animation(.easeOut(duration: 0.25), value: model.errorText)
        .onAppear {
            inputFocused = needsInput
            highlighted = defaultHighlight
            speakHeading()
            updateGaze()
            if fromFilm {
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(reduceMotion ? nil : morph) { fromFilm = false }
                }
            } else if !entered {
                withAnimation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.85).delay(0.15)) { entered = true }
            }
        }
        .onChange(of: model.step) { _, step in
            inputFocused = needsInput
            highlighted = defaultHighlight
            loginOn = false
            if step == .done { celebrateDone() }
        }
        .onChange(of: voiceKey) { _, _ in speakHeading() }
        .onChange(of: model.connectedCount) { _, count in
            if count > 0 { highlighted = model.visibleSources.count }
        }
        .onChange(of: model.sourceDetail) { _, detail in
            qrTimedOut = false
            if detail == nil && model.connectedCount > 0 { highlighted = model.visibleSources.count }
            updateGaze()
        }
        .onChange(of: model.inputText) { _, text in listen(to: text) }
        .onChange(of: isWorking) { _, working in
            if working { light.think() } else if light.isThinking { light.land() }
        }
        .onChange(of: model.celebrationToken) { _, _ in light.succeed(toward: successX) }
        .onChange(of: model.panelBounceToken) { _, _ in pressKeys() }
        .onChange(of: model.errorText) { _, error in
            if error != nil {
                light.fail()
                shakeHero()
            }
        }
        .onChange(of: needsInput) { _, _ in updateGaze() }
        .focusable()
        .focused($cardFocused)
        .focusEffectDisabled()
        .task(id: contentKey) {
            await Task.yield()
            cardFocused = !needsInput
            inputFocused = needsInput
        }
        .onKeyPress(.escape) {
            guard !model.isBusy, !model.isFinishing else { return .handled }
            if model.sourceDetail != nil { model.closeSourceDetail(); return .handled }
            guard model.canGoBack else { return .ignored }
            model.back()
            return .handled
        }
        .onKeyPress(.return) {
            guard !needsInput else { return .ignored }
            guard !model.isBusy, !model.isFinishing else { return .handled }
            if model.sourceDetail != nil { return .ignored }
            if model.step == .sources {
                let rows = model.visibleSources
                if rows.indices.contains(highlighted) { model.pick(rows[highlighted]); return .handled }
            }
            model.primaryAction()
            return .handled
        }
        .onKeyPress(keys: [.downArrow, .rightArrow]) { _ in moveHighlight(forward: true) }
        .onKeyPress(keys: [.upArrow, .leftArrow]) { _ in moveHighlight(forward: false) }
    }

    // MARK: - Derived

    private var inputs: HeroInputs {
        var input = HeroInputs(step: model.step, detail: model.sourceDetail)
        input.signedIn = model.account.isSignedIn
        input.accountLabel = model.account.profile?.label
        input.sources = model.visibleSources
        input.sourceStates = Dictionary(uniqueKeysWithValues: model.visibleSources.map { ($0, model.sourceState($0)) })
        input.highlighted = highlighted
        input.aiConfigured = aiService.isConfigured
        input.engines = Dictionary(uniqueKeysWithValues: LocalAgentKind.allCases.map { kind in
            (kind, EngineTile(status: aiService.engineStatuses[kind],
                              inUse: aiService.isConfigured && aiService.selectedAgent == kind))
        })
        input.fromFilm = fromFilm
        input.shortcutPressed = model.shortcutPressed
        input.canSubmit = model.canSubmitInput
        input.finishing = model.isFinishing
        return input
    }

    private var contentKey: String { "\(model.step)-\(model.sourceDetail != nil)" }

    private var needsInput: Bool {
        switch model.step {
        case .invite, .telegramPhone, .telegramCode, .telegramPassword: return true
        default: return false
        }
    }

    private var isWorking: Bool {
        model.isBusy || model.invites.isRedeeming
    }

    private var defaultHighlight: Int {
        guard model.step == .sources else { return 0 }
        if model.connectedCount > 0 { return model.visibleSources.count }
        return model.sourceSelectionIndices.first ?? 0
    }

    private func moveHighlight(forward: Bool) -> KeyPress.Result {
        guard model.step == .sources, model.sourceDetail == nil else { return .ignored }
        let options = model.sourceSelectionIndices
        let next = forward ? options.first(where: { $0 > highlighted }) : options.last(where: { $0 < highlighted })
        if let next {
            highlighted = next
            OnboardingSound.shared.play(.tick, volume: 0.8)
        }
        return .handled
    }

    // MARK: - Voice

    private var subline: String { model.successNote ?? model.subline }
    private var voiceKey: String { "\(model.heading)|\(subline)" }
    private var voiceWidth: CGFloat { layout.columnWidth - 64 }

    /// Long headings step down a size rather than overflowing the glass.
    private var headingSize: CGFloat {
        let width = VoiceType.width(model.heading, size: 36)
        return width > voiceWidth ? max(28, floor(36 * voiceWidth / width)) : 36
    }

    private var voice: some View {
        ZStack {
            VoiceWords(lines: [.init(text: model.heading, size: headingSize)], delay: 0.22)
                .id(model.heading)
                .transition(.voiceExit(reduceMotion: reduceMotion))
                .position(x: layout.center.x, y: layout.panelTop + 60)
            VoiceWords(lines: [], sub: subline,
                       subColor: model.successNote == nil ? Color.white.opacity(0.64) : NightPalette.success,
                       delay: subDelay)
                .frame(width: voiceWidth)
                .id(subline)
                .transition(.voiceExit(reduceMotion: reduceMotion))
                .position(x: layout.center.x, y: layout.panelTop + 103)
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .opacity(model.isFinishing ? 0 : 1)
        .animation(.timingCurve(0.4, 0, 1, 1, duration: 0.18), value: model.isFinishing)
        .allowsHitTesting(false)
    }

    /// The sub-line follows the heading's last word; a success note on its
    /// own arrives at once.
    private var subDelay: Double {
        guard model.successNote == nil else { return 0 }
        let words = model.heading.split(separator: " ").count
        return 0.22 + Double(max(0, words - 1)) * VoiceWords.stagger
    }

    private func speakHeading() {
        guard !model.isFinishing else { return }
        let width = min(voiceWidth, VoiceType.width(model.heading, size: headingSize))
        let words = model.heading.split(separator: " ").count
        light.speak(from: layout.center.x - width / 2, to: layout.center.x + width / 2,
                    duration: Double(max(0, words - 1)) * VoiceWords.stagger + VoiceWords.wordDuration)
    }

    private func celebrateDone() {
        Task { @MainActor in
            let words = model.heading.split(separator: " ").count
            try? await Task.sleep(for: .milliseconds(Int((0.22 + Double(words) * VoiceWords.stagger + 0.3) * 1000)))
            guard model.step == .done, !model.isFinishing else { return }
            light.celebrate()
            OnboardingSound.shared.play(.chime, volume: 0.6)
        }
    }

    /// Typing pulls the light to the caret.
    private func listen(to text: String) {
        guard needsInput, !text.isEmpty, let field = HeroLayout.scene(inputs, layout: layout).cell("hero") else { return }
        let secure = model.step == .telegramPassword
        let shown = secure ? String(repeating: "•", count: text.count) : text
        let font: NSFont = model.step == .telegramPassword
            ? .systemFont(ofSize: 18, weight: .medium) : .monospacedSystemFont(ofSize: 18, weight: .medium)
        let width = NSAttributedString(string: shown, attributes: [.font: font]).size().width
        light.listen(at: min(field.frame.maxX - 20, field.frame.minX + 28 + width))
    }

    /// Where a success leans the light: toward a source that connected.
    private var successX: CGFloat? {
        guard model.step == .sources, model.sourceDetail == nil,
              let kind = model.visibleSources.last(where: { model.sourceState($0).isConnected }) else { return nil }
        return HeroLayout.scene(inputs, layout: layout).cell(HeroLayout.sourceID(kind))?.frame.midX
    }

    private func updateGaze() {
        if model.sourceDetail != nil {
            model.pigeon.look(-14)
        } else if needsInput {
            model.pigeon.look(-6)
        } else {
            model.pigeon.look(0)
        }
    }

    /// Clicks on the night step out of setup; clicks near the panel and the
    /// controls (a miss between two tiles) shouldn't.
    private func safeZone(_ scene: HeroScene) -> some View {
        let top = layout.panelTop - 120
        let bottom = scene.linkY + 44
        return Color.clear
            .contentShape(Rectangle())
            .frame(width: layout.columnWidth + 48, height: max(0, bottom - top))
            .position(x: layout.center.x, y: (top + bottom) / 2)
            .onTapGesture {}
            .accessibilityHidden(true)
    }

    // MARK: - Tiles

    /// The tiles' bodies: one material, so shapes that overlap while they
    /// morph read as one.
    private func tileBodies(_ scene: HeroScene) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(scene.cells) { cell in
                if case .keycap = cell.kind, !cell.collapsed {
                    RoundedRectangle(cornerRadius: cell.radius, style: .continuous)
                        .fill(NightPalette.skirt)
                        .frame(width: cell.frame.width, height: cell.frame.height)
                        .position(x: cell.frame.midX, y: cell.frame.midY + (keysDown ? 1 : 6))
                        .transition(.opacity)
                }
            }
            ForEach(scene.cells) { cell in
                RoundedRectangle(cornerRadius: cell.radius, style: .continuous)
                    .fill(fill(for: cell))
                    .frame(width: cell.frame.width, height: cell.frame.height)
                    .scaleEffect(scale(for: cell))
                    .offset(y: keyOffset(cell))
                    .position(x: cell.frame.midX, y: cell.frame.midY)
                    .opacity(cell.collapsed ? 0 : 1)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .compositingGroup()
        .opacity(NightPalette.tileOpacity)
        .allowsHitTesting(false)
    }

    private func tileContent(_ scene: HeroScene) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(scene.cells) { cell in
                let labels = cellHasLabels(cell) ? HeroLayout.dropletLabels : 0
                Group {
                    if !cell.collapsed { content(cell) }
                }
                .id(contentID(cell))
                .transition(.tileContent(reduceMotion: reduceMotion))
                .frame(width: cell.frame.width, height: cell.frame.height + labels, alignment: .top)
                .scaleEffect(scale(for: cell), anchor: UnitPoint(x: 0.5, y: cell.frame.height / 2 / max(1, cell.frame.height + labels)))
                .offset(y: keyOffset(cell))
                .position(x: cell.frame.midX, y: cell.frame.midY + labels / 2)
                .allowsHitTesting(!cell.collapsed && !model.isFinishing)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    private func cellHasLabels(_ cell: HeroCell) -> Bool {
        if case .source = cell.kind { return true }
        return false
    }

    private func contentID(_ cell: HeroCell) -> String {
        switch cell.kind {
        case .launcher: return "\(cell.id)-launcher"
        case .action(let title, _, _): return "\(cell.id)-action-\(title)"
        case .field(let placeholder, _, _): return "\(cell.id)-field-\(model.step)-\(placeholder)"
        case .bead: return "\(cell.id)-bead"
        case .source(let kind): return "\(cell.id)-source-\(kind.rawValue)"
        case .qr: return "\(cell.id)-qr"
        case .keycap(let label, _): return "\(cell.id)-key-\(label)"
        case .login: return "\(cell.id)-login"
        case .none: return "\(cell.id)-none"
        }
    }

    private func fill(for cell: HeroCell) -> Color {
        if case .bead = cell.kind, model.successNote != nil, model.step == .invite { return OnboardingBrand.green }
        switch cell.fill {
        case .tile: return isLit(cell) ? NightPalette.tileRaised : NightPalette.tile
        case .raised: return NightPalette.tileRaised
        case .paper: return NightPalette.paper
        case .qr: return NightPalette.qrPaper
        }
    }

    private func isLit(_ cell: HeroCell) -> Bool {
        guard model.step == .sources, model.sourceDetail == nil else { return false }
        if case .source(let kind) = cell.kind { return model.visibleSources.firstIndex(of: kind) == highlighted }
        return false
    }

    private func scale(for cell: HeroCell) -> CGFloat {
        if case .keycap = cell.kind, keysDown, !reduceMotion { return 0.95 }
        return 1
    }

    private func keyOffset(_ cell: HeroCell) -> CGFloat {
        if case .keycap = cell.kind, keysDown, !reduceMotion { return 4 }
        return 0
    }

    // MARK: - Cell content

    @ViewBuilder
    private func content(_ cell: HeroCell) -> some View {
        switch cell.kind {
        case .launcher:
            LauncherPillContent()
        case .action(let title, let symbol, let returnKey):
            actionContent(cell, title: title, symbol: symbol, returnKey: returnKey)
        case .field(let placeholder, let secure, let monospaced):
            fieldContent(placeholder: placeholder, secure: secure, monospaced: monospaced)
        case .bead:
            beadContent
        case .source(let kind):
            sourceContent(kind, side: cell.frame.width, lit: isLit(cell))
        case .qr(let detail):
            qrContent(detail, side: cell.frame.width)
        case .keycap(let label, let caption):
            KeycapContent(label: label, caption: caption, index: ["⌘": 0, "⇧": 1][label] ?? 2,
                          pressed: keysDown && !reduceMotion)
        case .login:
            loginContent
        case .none:
            EmptyView()
        }
    }

    private func actionContent(_ cell: HeroCell, title: String, symbol: String?, returnKey: Bool) -> some View {
        let onPaper = cell.fill == .paper
        let ink = onPaper ? NightPalette.inkSoft : Color.white.opacity(cell.fill == .raised ? 0.95 : 0.78)
        return Button { perform(cell) } label: {
            HStack(spacing: 10) {
                if let symbol {
                    if symbol == HeroCell.letterG {
                        Text("G")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .foregroundStyle(onPaper ? NightPalette.inkSoft : .white)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(symbol == "checkmark.circle.fill" ? OnboardingBrand.green : ink)
                    }
                }
                Text(title)
                    .font(.custom("Inter", size: 16).weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if isBusy(cell) { ProgressView().controlSize(.small).tint(onPaper ? NightPalette.inkSoft : .white) }
            }
            .foregroundStyle(ink)
            .padding(.horizontal, returnKey ? 44 : 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .trailing) {
                if returnKey {
                    ReturnDisc(onLight: onPaper)
                        .padding(.trailing, 12)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TilePressStyle())
        .disabled((model.isBusy && !isBusy(cell)) || model.isFinishing)
        .accessibilityLabel(title)
    }

    private func perform(_ cell: HeroCell) {
        switch model.step {
        case .welcome: model.advanceFromWelcome()
        case .signIn:
            if model.account.isSignedIn { model.continueWithoutAccount() }
            else { model.signIn(with: cell.id == "hero" ? .google : .apple) }
        case .sources: model.finishSources()
        case .intelligence:
            if cell.id == "c4" { model.continueFromIntelligence() }
            else { model.chooseEngine(cell.id == "hero" ? .claudeCode : .codex) }
        case .done: model.finish()
        default: model.primaryAction()
        }
    }

    private func isBusy(_ cell: HeroCell) -> Bool {
        switch (model.step, cell.id) {
        case (.signIn, "hero"): return model.signingInProvider == .google
        case (.signIn, "c1"): return model.signingInProvider == .apple
        case (.intelligence, "hero"): return aiService.engineStatuses[.claudeCode] == nil
        case (.intelligence, "c1"): return aiService.engineStatuses[.codex] == nil
        default: return false
        }
    }

    // MARK: Field

    private var fieldBusy: Bool {
        model.isBusy || (model.step == .invite && model.invites.isRedeeming)
    }

    private func submitField() {
        switch model.step {
        case .invite: model.redeemInvite()
        default: model.primaryAction()
        }
    }

    private func fieldContent(placeholder: String, secure: Bool, monospaced: Bool) -> some View {
        Group {
            if secure {
                SecureField("", text: $model.inputText, prompt: prompt(placeholder))
            } else {
                TextField("", text: $model.inputText, prompt: prompt(placeholder))
            }
        }
        .textFieldStyle(.plain)
        .font(monospaced ? .system(size: 18, weight: .medium, design: .monospaced) : .system(size: 18, weight: .medium))
        .foregroundStyle(Color.white.opacity(0.95))
        .tint(OnboardingBrand.periwinkle)
        .focused($inputFocused)
        .onSubmit { if model.canSubmitInput { submitField() } }
        .accessibilityLabel(inputLabel)
        .disabled(fieldBusy)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func prompt(_ text: String) -> Text {
        Text(text).foregroundStyle(Color.white.opacity(0.38))
    }

    private var beadContent: some View {
        Button(action: submitField) {
            ZStack {
                if fieldBusy {
                    ProgressView().controlSize(.small).tint(.white)
                } else if model.successNote != nil, model.step == .invite {
                    Image(systemName: "checkmark")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Color.white)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else {
                    Image(systemName: "return")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(model.canSubmitInput ? NightPalette.ink : Color.white.opacity(0.4))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Circle())
        }
        .buttonStyle(TilePressStyle())
        .disabled(!model.canSubmitInput || fieldBusy)
        .accessibilityLabel("Continue")
        .help("Continue")
    }

    private var inputLabel: String {
        switch model.step {
        case .invite: return "Invite code"
        case .telegramPhone: return "Phone number including country code"
        case .telegramCode: return "Telegram verification code"
        case .telegramPassword: return "Telegram two-step password"
        default: return "Your response"
        }
    }

    // MARK: Source droplet

    private func sourceContent(_ kind: OnboardingConversationModel.SourceKind, side: CGFloat, lit: Bool) -> some View {
        let state = model.sourceState(kind)
        return Button { model.pick(kind) } label: {
            VStack(spacing: 0) {
                ZStack {
                    if state.isConnected {
                        Circle()
                            .fill(RadialGradient(colors: [OnboardingBrand.green.opacity(0.28), .clear],
                                                 center: .center, startRadius: side * 0.36, endRadius: side * 0.62))
                            .frame(width: side * 1.24, height: side * 1.24)
                    }
                    Circle()
                        .fill(RadialGradient(colors: [SourceMark.color(kind).opacity(0.22), .clear],
                                             center: .center, startRadius: 0, endRadius: side / 2))
                    SourceMark(kind: kind, size: side * 0.42)
                    if state.isConnected {
                        ConnectedRing(side: side)
                    } else if lit {
                        Circle().strokeBorder(Color.white.opacity(0.42), lineWidth: 1.5)
                    }
                }
                .frame(width: side, height: side)
                VStack(spacing: 3) {
                    Text(kind.title)
                        .font(.custom("Inter", size: 14).weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                    sourceStatus(kind, state)
                        .frame(height: 16)
                }
                .padding(.top, 10)
                .fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(TilePressStyle())
        .disabled(state == .unavailable || model.isFinishing)
        .opacity(state == .unavailable ? 0.45 : 1)
        .onHover { hovering in
            guard hovering, let index = model.visibleSources.firstIndex(of: kind), index != highlighted,
                  state != .unavailable else { return }
            highlighted = index
        }
        .accessibilityLabel(kind.title)
        .accessibilityValue(sourceAccessibilityValue(state))
    }

    @ViewBuilder
    private func sourceStatus(_ kind: OnboardingConversationModel.SourceKind, _ state: OnboardingConversationModel.SourceState) -> some View {
        switch state {
        case .available:
            Text(kind == .whatsapp ? "Experimental" : "Connect")
                .font(.custom("Inter", size: 12.5).weight(.medium))
                .foregroundStyle(Color.white.opacity(0.55))
        case .busy(let label):
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini).tint(.white)
                Text(label.replacingOccurrences(of: "In your browser…", with: "In browser…"))
            }
            .font(.custom("Inter", size: 12).weight(.medium))
            .foregroundStyle(Color.white.opacity(0.7))
        case .connected:
            Text("Connected")
                .font(.custom("Inter", size: 12.5).weight(.semibold))
                .foregroundStyle(NightPalette.connected)
        case .failed:
            Text("Try again")
                .font(.custom("Inter", size: 12.5).weight(.semibold))
                .foregroundStyle(OnboardingBrand.coral)
        case .unavailable:
            Text("Unavailable")
                .font(.custom("Inter", size: 12.5))
                .foregroundStyle(Color.white.opacity(0.5))
        }
    }

    private func sourceAccessibilityValue(_ state: OnboardingConversationModel.SourceState) -> String {
        switch state {
        case .available: return "Not connected"
        case .connected(let name): return "Connected, \(name)"
        case .busy(let label): return label
        case .failed(let message): return "Connection failed. \(message). Try again."
        case .unavailable: return "Unavailable"
        }
    }

    // MARK: QR

    @ViewBuilder
    private func qrContent(_ detail: OnboardingConversationModel.SourceDetail, side: CGFloat) -> some View {
        let image: NSImage? = {
            switch detail {
            case .telegramQR(let link): return link.flatMap { WhatsAppQRCodeRenderer.image(for: $0, correctionLevel: "Q") }
            case .whatsAppQR: return model.whatsApp.qrCode.flatMap { WhatsAppQRCodeRenderer.image(for: $0, correctionLevel: "Q") }
            }
        }()
        let owner: OnboardingConversationModel.SourceKind = detail == .whatsAppQR ? .whatsapp : .telegram
        ZStack {
            if let failure = qrFailure(detail) {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 22))
                    Text(failure)
                        .font(.custom("Inter", size: 12.5).weight(.medium))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try again") {
                        qrTimedOut = false
                        model.retrySourceDetail()
                    }
                    .buttonStyle(.plain)
                    .font(.custom("Inter", size: 13).weight(.semibold))
                    .foregroundStyle(NightPalette.ink)
                }
                .foregroundStyle(Color(hex: 0xB3261E))
                .padding(18)
            } else if let image {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .blendMode(.multiply)
                    .padding(14)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                ZStack {
                    Circle().fill(NightPalette.qrPaper)
                    SourceMark(kind: owner, size: side * 0.19)
                }
                .frame(width: side * 0.25, height: side * 0.25)
            } else {
                ProgressView().controlSize(.small).tint(NightPalette.ink)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(image == nil ? "Preparing QR code" : "Scan this QR code with your phone")
        .task(id: image == nil) {
            guard image == nil else { return }
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            qrTimedOut = true
        }
        .onChange(of: image != nil) { _, ready in
            if ready {
                qrTimedOut = false
                OnboardingSound.shared.play(.pop)
            }
        }
    }

    private func qrFailure(_ detail: OnboardingConversationModel.SourceDetail) -> String? {
        if detail == .whatsAppQR {
            switch model.sourceState(.whatsapp) {
            case .failed(let message): return message
            case .unavailable: return "WhatsApp isn’t available in this build."
            default: break
            }
        } else if let error = model.errorText { return error }
        return qrTimedOut ? "The code couldn’t load. Check your connection and try again." : nil
    }

    // MARK: Login

    private var loginContent: some View {
        Button {
            guard !loginOn else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.65)) { loginOn = true }
            OnboardingSound.shared.play(.pop, volume: 0.45)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(380))
                guard model.step == .launchAtLogin else { return }
                model.setLaunchAtLogin(true)
                if model.step == .launchAtLogin { loginOn = false }
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "power")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                Text("Start Pidgy at login")
                    .font(.custom("Inter", size: 16).weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                Spacer(minLength: 12)
                ZStack(alignment: loginOn ? .trailing : .leading) {
                    Capsule().fill(loginOn ? OnboardingBrand.green : Color.white.opacity(0.16))
                    Circle().fill(Color.white).frame(width: 21, height: 21).padding(2.5)
                }
                .frame(width: 46, height: 26)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(TilePressStyle())
        .disabled(model.isBusy)
        .accessibilityLabel("Start Pidgy at login")
        .accessibilityValue(loginOn ? "On" : "Off")
    }

    // MARK: - Links under the tiles

    private func links(_ scene: HeroScene) -> some View {
        VStack(spacing: 14) {
            linkRow
            if let error = model.errorText, model.sourceDetail == nil {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.custom("Inter", size: 13).weight(.medium))
                    .foregroundStyle(NightPalette.error)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(NightPalette.tile.opacity(0.9), in: Capsule())
                    .transition(.opacity)
            }
            if let status = model.statusText {
                Text(status)
                    .font(.custom("Inter", size: 12.5).weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(NightPalette.tile.opacity(0.9), in: Capsule())
            }
            if model.step == .done, !model.invites.codes.isEmpty {
                VStack(spacing: 8) {
                    Text("Your invites. Each friend who joins earns you two more.")
                        .font(.custom("Inter", size: 12.5).weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.6))
                    HStack(spacing: 8) {
                        ForEach(model.invites.codes.prefix(3)) { InviteCodeChip(code: $0) }
                    }
                }
            }
        }
        .frame(width: min(640, layout.size.width - 120))
        .frame(width: min(640, layout.size.width - 120), height: 170, alignment: .top)
        .position(x: layout.center.x, y: scene.linkY - 12 + 85)
        .opacity(model.isFinishing ? 0 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: model.step)
    }

    @ViewBuilder
    private var linkRow: some View {
        HStack(spacing: 28) {
            switch model.step {
            case .signIn:
                if model.account.isSignedIn {
                    quietLink("Switch account") { model.switchAccount() }
                } else {
                    quietLink("Skip for now") { model.continueWithoutAccount() }
                }
            case .invite:
                #if DEBUG
                quietLink("Skip (debug build)") { model.debugSkipInvite() }
                #else
                EmptyView()
                #endif
            case .sources:
                if case .telegramQR = model.sourceDetail {
                    quietLink("Use phone number instead") { model.usePhoneInstead() }
                } else if model.sourceDetail == nil, model.connectedCount == 0 {
                    quietLink("I’ll connect later") { model.skipSources() }
                }
            case .telegramCode:
                if let availableAt = model.codeResendAvailableAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(ceil(availableAt.timeIntervalSince(context.date))))
                        quietLink(remaining > 0 ? "Resend code in \(remaining)s" : "Resend code") { model.resendTelegramCode() }
                            .disabled(remaining > 0 || model.isBusy)
                    }
                }
            case .intelligence:
                if !aiService.isConfigured {
                    quietLink("Decide later") { model.continueFromIntelligence() }
                }
            case .shortcut:
                if !model.shortcutPressed {
                    quietLink("I’ll try it later") { model.skipShortcut() }
                }
            case .launchAtLogin:
                quietLink("Not now") { model.setLaunchAtLogin(false) }
            default:
                EmptyView()
            }
        }
        .frame(height: 24)
    }

    private func quietLink(_ title: String, action: @escaping () -> Void) -> some View {
        QuietLink(title: title, action: action)
            .disabled(model.isBusy || model.isFinishing)
    }

    // MARK: - Footer hint

    private var hint: some View {
        HStack(spacing: 20) {
            if model.canGoBack || model.sourceDetail != nil {
                Button {
                    if model.sourceDetail != nil { model.closeSourceDetail() } else { model.back() }
                } label: { keyHint("esc", "Back") }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
                .help("Back (Esc)")
            }
            if model.step == .sources, model.sourceDetail == nil {
                keyHint("← →", "Choose")
            }
            if model.sourceDetail == nil, !needsInput || model.canSubmitInput {
                keyHint("↵", returnLabel)
            }
        }
        .fixedSize()
        .position(x: layout.center.x, y: layout.size.height - 40)
        .opacity(model.isFinishing ? 0 : 1)
    }

    private var returnLabel: String {
        switch model.step {
        case .sources:
            return highlighted == model.visibleSources.count && model.connectedCount > 0 ? "Continue" : "Connect"
        case .intelligence: return aiService.isConfigured ? "Continue" : "Decide later"
        case .shortcut: return "Skip"
        case .launchAtLogin: return "Not now"
        case .done: return "Open Pidgy"
        default: return "Continue"
        }
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 7) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.white.opacity(0.22)))
            Text(label).font(.custom("Inter", size: 12).weight(.medium))
        }
        .foregroundStyle(Color.white.opacity(0.5))
    }

    // MARK: - Motion

    private func pressKeys() {
        guard !reduceMotion else { return }
        withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) { keysDown = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(560))
            withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { keysDown = false }
        }
    }

    private func shakeHero() {
        guard !reduceMotion else { return }
        Task { @MainActor in
            for x in [-12.0, 10, -7, 5, -2, 0] {
                withAnimation(.easeInOut(duration: 0.06)) { shake = x }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }
}

// MARK: - Pieces

/// The film's launcher, reused when the keycaps melt back into it.
struct LauncherPillContent: View {
    var typed: String = ""
    var caret = false
    var answered = false

    /// Where the text starts, from the pill's leading edge.
    static let textInset: CGFloat = 80

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.55))
                .frame(width: 20, alignment: .leading)
                .padding(.trailing, Self.textInset - 36 - 20)
            ZStack(alignment: .leading) {
                if typed.isEmpty {
                    Text("Search or ask anything…").foregroundStyle(Color.white.opacity(0.4))
                } else {
                    Text(typed).foregroundStyle(Color.white.opacity(answered ? 0.65 : 0.95))
                }
            }
            .font(.custom("Inter", size: 20))
            .lineLimit(1)
            if caret {
                RoundedRectangle(cornerRadius: 1)
                    .fill(OnboardingBrand.periwinkle)
                    .frame(width: 2, height: 24)
                    .padding(.leading, 1)
            }
            Spacer(minLength: 12)
            Text("⌘⇧T")
                .font(.custom("Inter", size: 12.5).weight(.medium))
                .foregroundStyle(Color.white.opacity(0.42))
                .padding(.trailing, 14)
            ZStack {
                Circle().fill(Color.white.opacity(typed.isEmpty || answered ? 0.12 : 0.95))
                Image(systemName: "return")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(typed.isEmpty || answered ? Color.white.opacity(0.6) : NightPalette.ink)
            }
            .frame(width: 28, height: 28)
        }
        .padding(.leading, 36)
        .padding(.trailing, 17)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pidgy launcher")
    }
}

/// The Return disc on a default action.
private struct ReturnDisc: View {
    let onLight: Bool

    var body: some View {
        ZStack {
            Circle().fill(onLight ? NightPalette.inkSoft : Color.white.opacity(0.92))
            Image(systemName: "return")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(onLight ? Color.white.opacity(0.95) : NightPalette.inkSoft)
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }
}

/// A source's real mark, sized for a droplet, a badge or the QR centre.
struct SourceMark: View {
    let kind: OnboardingConversationModel.SourceKind
    let size: CGFloat

    static func color(_ kind: OnboardingConversationModel.SourceKind) -> Color {
        switch kind {
        case .telegram: return Color(hex: 0x2AABEE)
        case .slack: return Color(hex: 0xE01E5A)
        case .gmail: return Color(hex: 0xEA4335)
        case .whatsapp: return Color(hex: 0x25D366)
        }
    }

    var body: some View {
        Group {
            switch kind {
            case .telegram:
                BrandSVGGlyph(name: "TelegramGlyph", size: size)
            case .slack:
                BrandSVGGlyph(name: "SlackGlyph", size: size * 0.86)
            case .gmail:
                BrandSVGGlyph(name: "GmailGlyph", size: size * 0.88)
            case .whatsapp:
                ZStack {
                    Circle().fill(Color(hex: 0x25D366))
                    BrandSVGGlyph(name: "WhatsAppGlyph", size: size * 0.6)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Connected: a green ring trims on and a check pops at the lower right.
private struct ConnectedRing: View {
    let side: CGFloat
    @State private var drawn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let done = drawn || reduceMotion
        ZStack {
            Circle()
                .trim(from: 0, to: done ? 1 : 0)
                .stroke(OnboardingBrand.green.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: side + 6, height: side + 6)
            ZStack {
                Circle().fill(NightPalette.night)
                Circle().fill(OnboardingBrand.green).padding(2)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)
            .scaleEffect(done ? 1 : 0.6)
            .opacity(done ? 1 : 0)
            .offset(x: (side / 2 + 3) * 0.7071, y: (side / 2 + 3) * 0.7071)
        }
        .onAppear {
            withAnimation(.timingCurve(0.45, 0, 0.2, 1, duration: 0.35)) { drawn = true }
        }
        .accessibilityHidden(true)
    }
}

/// One keycap's face: glyph, caption, a top highlight, and an iridescent
/// rim while it's held.
private struct KeycapContent: View {
    let label: String
    let caption: String?
    let index: Int
    let pressed: Bool

    private var rim: [Color] {
        [[OnboardingBrand.teal, OnboardingBrand.periwinkle],
         [OnboardingBrand.periwinkle, OnboardingBrand.pale, OnboardingBrand.violet],
         [OnboardingBrand.violet, OnboardingBrand.peach]][min(2, index)]
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            Group {
                switch label {
                case "⌘": Image(systemName: "command").font(.system(size: 34, weight: .regular))
                case "⇧": Image(systemName: "shift").font(.system(size: 32, weight: .regular))
                default: Text(label).font(.system(size: 36, weight: .light))
                }
            }
            .foregroundStyle(Color.white.opacity(pressed ? 1 : 0.9))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .offset(y: -4)
            if let caption {
                Text(caption)
                    .font(.custom("Inter", size: 11).weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .padding(.leading, 14)
                    .padding(.bottom, 11)
            }
        }
        .overlay {
            shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.16), .clear], startPoint: .top,
                                              endPoint: UnitPoint(x: 0.5, y: 0.12)), lineWidth: 1)
        }
        .overlay {
            shape.strokeBorder(LinearGradient(colors: rim, startPoint: .leading, endPoint: .trailing), lineWidth: 1.6)
                .opacity(pressed ? 0.75 : 0)
        }
        .background {
            if pressed {
                shape.fill(Color.white.opacity(0.06))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["⌘": "Command", "⇧": "Shift"][label] ?? label)
    }
}

/// Plain text that brightens on hover.
private struct QuietLink: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.custom("Inter", size: 13.5).weight(.medium))
                .foregroundStyle(Color.white.opacity(hovering ? 0.92 : 0.58))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// A small press: the tile dips under the pointer.
private struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

// MARK: - Transitions

private struct ContentRise: ViewModifier {
    let opacity: Double
    let offset: CGFloat

    func body(content: Content) -> some View {
        content.opacity(opacity).offset(y: offset)
    }
}

extension AnyTransition {
    /// A tile's content: rises in once the tile has nearly finished moving,
    /// lifts away quickly when the tile changes job.
    static func tileContent(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .modifier(active: ContentRise(opacity: 0, offset: 4), identity: ContentRise(opacity: 1, offset: 0))
                .animation(.spring(response: 0.4, dampingFraction: 0.9).delay(0.3)),
            removal: .modifier(active: ContentRise(opacity: 0, offset: -6), identity: ContentRise(opacity: 1, offset: 0))
                .animation(.timingCurve(0.3, 0, 0.2, 1, duration: 0.14))
        )
    }
}
