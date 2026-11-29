import AppKit
import SwiftUI
import XCTest
@testable import Pidgy

@MainActor
final class OnboardingRethinkTests: XCTestCase {
    private func makeModel() -> OnboardingConversationModel {
        OnboardingConversationModel(
            telegramService: TelegramService(),
            aiService: AIService(testingProvider: NoAIProvider(), isConfigured: false),
            pigeon: PigeonActor(), observeServices: false, onFinished: {}
        )
    }

    func testDeferringSourcesAndAIKeepsSetupOpenAndDoesNotConnectAnything() {
        let model = makeModel()
        model.configurePreview(step: .sources)
        model.skipSources()
        XCTAssertEqual(model.step, .intelligence)
        XCTAssertTrue(model.picked.isEmpty)
        XCTAssertFalse(model.aiService.isConfigured)
        model.primaryAction()
        XCTAssertEqual(model.step, .shortcut)
        model.back()
        XCTAssertEqual(model.step, .intelligence)
        model.back()
        XCTAssertEqual(model.step, .sources)
    }

    func testAIStepHasNoKeyEntryAndCanBeDeferred() {
        let model = makeModel()
        model.configurePreview(step: .intelligence)
        // Engine status not known yet: tapping an engine never configures
        // anything or leaves the step.
        model.chooseEngine(.claudeCode)
        model.chooseEngine(.codex)
        XCTAssertEqual(model.step, .intelligence)
        XCTAssertFalse(model.aiService.isConfigured)
        model.primaryAction()
        XCTAssertEqual(model.step, .shortcut)
        XCTAssertFalse(model.aiService.isConfigured)
    }

    func testEngineTilesFollowWhatIsInstalledAndSignedIn() {
        let missing = LocalAgentStatus.missing(.codex)
        let signedOut = LocalAgentStatus(kind: .claudeCode, binaryPath: "/bin/claude", isSignedIn: false, accountLabel: nil, problem: "x")
        let ready = LocalAgentStatus(kind: .claudeCode, binaryPath: "/bin/claude", isSignedIn: true, accountLabel: "a · max", problem: nil)
        XCTAssertEqual(EngineTile(status: nil, inUse: false), .checking)
        XCTAssertEqual(EngineTile(status: missing, inUse: false), .missing)
        XCTAssertEqual(EngineTile(status: signedOut, inUse: true), .signedOut)
        XCTAssertEqual(EngineTile(status: ready, inUse: false), .ready)
        XCTAssertEqual(EngineTile(status: ready, inUse: true), .inUse)
        XCTAssertEqual(EngineTile.signedOut.title(for: .claudeCode), "Sign in to Claude Code")
    }

    func testUnavailableSourcesRemainDiscoverableButCannotBeSelected() {
        let model = makeModel()
        model.configurePreview(step: .sources, sources: [.telegram: .available, .whatsapp: .available])
        XCTAssertEqual(model.visibleSources, [.telegram, .slack, .gmail, .whatsapp, .agents])
        XCTAssertEqual(model.sourceSelectionIndices, [0, 3])
        model.pick(.gmail)
        model.pick(.slack)
        XCTAssertTrue(model.picked.isEmpty)
        XCTAssertNil(model.sourceDetail)
    }

    func testCompletedSetupCanOpenWithoutTelegramCredentials() {
        XCTAssertTrue(OnboardingRouting.canOpenDashboard(didComplete: true, hasTelegramCredentials: false))
        XCTAssertTrue(OnboardingRouting.canOpenDashboard(didComplete: true, hasTelegramCredentials: true))
        XCTAssertFalse(OnboardingRouting.canOpenDashboard(didComplete: false, hasTelegramCredentials: false))
    }

    func testConfiguredAIGoesStraightToDone() {
        let model = makeModel()
        model.aiService.isConfigured = true
        model.configurePreview(step: .launchAtLogin)
        model.primaryAction()
        XCTAssertEqual(model.step, .done)
    }

    func testSkippingAIIsNotUndoneByTheLaterLoginStep() {
        XCTAssertEqual(OnboardingRouting.afterLaunchAtLogin(), .done)
        let model = makeModel()
        model.configurePreview(step: .intelligence)
        model.primaryAction()
        model.skipShortcut()
        model.primaryAction()
        XCTAssertEqual(model.step, .done)
        XCTAssertFalse(model.aiService.isConfigured)
    }

    func testRenderSetupScreensForReview() async throws {
        guard let directory = ProcessInfo.processInfo.environment["PIDGY_ONBOARDING_SNAPSHOTS"] else {
            throw XCTSkip("Set PIDGY_ONBOARDING_SNAPSHOTS to export deterministic UI review captures.")
        }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stages: [(String, OnboardingStep)] = [
            ("01-welcome", .welcome), ("02-sources", .sources), ("03-ai", .intelligence),
            ("03b-ai-ready", .intelligence), ("03c-ai-none", .intelligence), ("06b-ready-no-ai", .done),
            ("04-shortcut", .shortcut), ("05-login", .launchAtLogin), ("06-ready", .done),
            ("08-pidgy-account", .signIn), ("09-invite", .invite),
            ("10-phone", .telegramPhone), ("11-code", .telegramCode), ("12-password", .telegramPassword),
            ("13-sources-connected", .sources), ("14-telegram-qr", .sources), ("15-sources-busy", .sources)
        ]
        for size in [CGSize(width: 1512, height: 982), CGSize(width: 1000, height: 700)] {
            for (name, step) in stages {
                let model = makeModel()
                let connected = name.hasSuffix("connected")
                model.configurePreview(
                    step: step,
                    sources: [.telegram: connected ? .connected("Pratyush") : .available, .slack: .available,
                              .gmail: name.hasSuffix("busy") ? .busy("In your browser…") : .available, .whatsapp: .available,
                              .agents: connected ? .connected("Claude Code") : .available],
                    detail: name.hasSuffix("qr") ? .telegramQR(link: "tg://login?token=preview-only") : nil
                )
                if name.hasSuffix("ai-ready") || name == "06-ready" {
                    model.aiService.previewEngines([
                        .claudeCode: LocalAgentStatus(kind: .claudeCode, binaryPath: "/usr/local/bin/claude", isSignedIn: true,
                                                      accountLabel: "you@example.com · max", problem: nil),
                        .codex: LocalAgentStatus(kind: .codex, binaryPath: "/usr/local/bin/codex", isSignedIn: true,
                                                 accountLabel: "Logged in using ChatGPT", problem: nil),
                    ], selected: .claudeCode)
                } else if name.hasSuffix("ai-none") {
                    model.aiService.previewEngines([
                        .claudeCode: LocalAgentStatus(kind: .claudeCode, binaryPath: "/usr/local/bin/claude", isSignedIn: false,
                                                      accountLabel: nil, problem: "Run `claude auth login`"),
                        .codex: .missing(.codex),
                    ], selected: nil)
                }
                let layout = OnboardingLayout(size: size)
                let panel = VoicePanel()
                panel.minX = layout.columnX
                panel.maxX = layout.columnMaxX
                panel.bottom = layout.panelBottom
                panel.height = layout.panelHeight
                panel.opacity = 1
                let light = VoiceLight()
                light.place(at: layout.center.x)
                let pigeon = model.pigeon
                pigeon.x = layout.perch.x
                pigeon.y = layout.perch.y
                pigeon.opacity = 1
                pigeon.shadow = 1
                let view = ZStack(alignment: .topLeading) {
                    OnboardingPhotoBackdrop(size: size)
                    OnboardingSky(size: size, active: false)
                    VoicePanelView(panel: panel, light: light, stage: size)
                    OnboardingCardView(model: model, layout: layout, light: light, panel: panel)
                    PigeonSprite(pigeon: pigeon)
                }
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark)
                .environmentObject(model.aiService)
                let host = NSHostingView(rootView: view)
                host.frame = CGRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                try await Task.sleep(for: .milliseconds(1500))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("\(name)-\(Int(size.width)).png"))
                window.orderOut(nil)
            }
        }
    }

    func testRenderFilmKeyframesForReview() async throws {
        guard let directory = ProcessInfo.processInfo.environment["PIDGY_ONBOARDING_SNAPSHOTS"] else {
            throw XCTSkip("Set PIDGY_ONBOARDING_SNAPSHOTS to export deterministic UI review captures.")
        }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = CGSize(width: 1512, height: 982)
        let layout = OnboardingLayout(size: size)
        for frame in ["f1-wordmark", "f2-replies", "f3-promises", "f4-digest"] {
            let film = FilmState()
            let pill = FilmPill()
            let panel = VoicePanel()
            let light = VoiceLight()
            let pigeon = PigeonActor()
            light.place(at: layout.center.x)
            panel.opacity = 1
            pigeon.opacity = 1
            pigeon.shadow = 1
            if frame == "f1-wordmark" {
                film.wordmarkShown = true
                film.taglineShown = true
                let hairline = VoiceType.width(OnboardingWordmarkView.tagline, size: 24, weight: 400) / 2 + 14
                panel.minX = layout.center.x - hairline
                panel.maxX = layout.center.x + hairline
                panel.bottom = layout.hairlineY
                panel.height = 0.6
                let tittle = Wordmark.geometry(size: Wordmark.size(for: size), centerX: layout.center.x,
                                               baseline: layout.wordmarkBaseline).tittle
                pigeon.x = tittle.x
                pigeon.y = tittle.y
                pigeon.size = 38
                pigeon.facing = -1
            } else {
                panel.minX = layout.columnX
                panel.maxX = layout.columnMaxX
                panel.bottom = layout.panelBottom
                panel.height = layout.panelHeight
                pigeon.x = layout.perch.x
                pigeon.y = layout.perch.y
                film.pillShown = true
                let index = ["f2-replies": 0, "f3-promises": 1, "f4-digest": 2][frame] ?? 0
                let vignette = FilmScript.vignettes[index]
                pill.typed = vignette.query
                pill.answered = true
                pill.caret = false
                film.voice = FilmState.Voice(id: index, lines: vignette.answer.enumerated().map {
                    VoiceWords.Line(text: $1, size: 34, opacity: $0 == 0 ? 0.96 : 0.7)
                })
                film.cards = vignette.cards
                film.cardsRevealed = 3
            }
            let view = ZStack(alignment: .topLeading) {
                OnboardingPhotoBackdrop(size: size)
                VoicePanelView(panel: panel, light: light, stage: size)
                OnboardingFilmView(film: film, pill: pill, layout: layout)
                PigeonSprite(pigeon: pigeon)
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(1500))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(frame).png"))
            window.orderOut(nil)
        }
    }
}


// MARK: - Hero geometry

@MainActor
final class OnboardingHeroLayoutTests: XCTestCase {
    private let sizes = [CGSize(width: 1000, height: 700), CGSize(width: 1440, height: 900), CGSize(width: 2560, height: 1440)]
    private let steps: [(OnboardingStep, OnboardingConversationModel.SourceDetail?)] = [
        (.welcome, nil), (.signIn, nil), (.invite, nil), (.sources, nil),
        (.sources, .telegramQR(link: nil)), (.sources, .whatsAppQR),
        (.telegramPhone, nil), (.telegramCode, nil), (.telegramPassword, nil),
        (.intelligence, nil), (.shortcut, nil), (.launchAtLogin, nil), (.done, nil)
    ]

    private func input(_ step: OnboardingStep, _ detail: OnboardingConversationModel.SourceDetail?,
                       signedIn: Bool, connected: Int, highlighted: Int = 0) -> HeroInputs {
        var input = HeroInputs(step: step, detail: detail)
        input.signedIn = signedIn
        input.accountLabel = "Pratyush"
        for (i, kind) in OnboardingConversationModel.SourceKind.allCases.enumerated() {
            input.sourceStates[kind] = i < connected ? .connected("Account \(i)") : .available
        }
        input.highlighted = highlighted
        input.aiConfigured = connected > 0
        return input
    }

    func testEveryTileFitsUnderThePanelAndAboveTheFooter() {
        for size in sizes {
            let layout = OnboardingLayout(size: size)
            for (step, detail) in steps {
                for signedIn in [false, true] {
                    for connected in [0, 2] {
                        let scene = HeroLayout.scene(input(step, detail, signedIn: signedIn, connected: connected), layout: layout)
                        let label = "\(step) \(String(describing: detail)) \(Int(size.width))x\(Int(size.height))"
                        XCTAssertEqual(scene.cells.map(\.id), HeroLayout.ids, label)
                        XCTAssertTrue(scene.cells.contains { !$0.collapsed }, label)
                        for cell in scene.cells where !cell.collapsed {
                            XCTAssertGreaterThanOrEqual(cell.frame.minX, 40, "\(label) \(cell.id) left")
                            XCTAssertLessThanOrEqual(cell.frame.maxX, size.width - 40, "\(label) \(cell.id) right")
                            XCTAssertGreaterThanOrEqual(cell.frame.minY, layout.controlsTop - 0.5, "\(label) \(cell.id) top")
                        }
                        XCTAssertLessThanOrEqual(scene.contentBottom, layout.footerTop - 24, "\(label) bottom")
                        XCTAssertLessThanOrEqual(scene.linkY, layout.footerTop - 12, "\(label) links")
                        XCTAssertLessThanOrEqual(layout.panelBottom, size.height - 24, "\(label) window")
                    }
                }
            }
        }
    }

    func testPigeonPerchesOnThePanelsTopEdge() {
        for size in sizes {
            let layout = OnboardingLayout(size: size)
            XCTAssertEqual(layout.perch.y, layout.panelTop)
            XCTAssertGreaterThan(layout.perch.x, layout.center.x)
            XCTAssertLessThan(layout.perch.x, layout.columnMaxX - 40, "clear of the rounded corner")
            XCTAssertGreaterThanOrEqual(layout.panelTop, 104, "room for the bird above the window")
        }
    }

    func testFilmHandsOverTheLauncherAsTheFirstTile() {
        for size in sizes {
            let layout = OnboardingLayout(size: size)
            var handoff = HeroInputs(step: .welcome)
            handoff.fromFilm = true
            let pill = HeroLayout.scene(handoff, layout: layout).cell("hero")
            XCTAssertEqual(pill?.kind, .launcher)
            XCTAssertEqual(pill?.frame, CGRect(x: layout.innerX, y: layout.pillTop, width: layout.innerWidth, height: layout.pillHeight))
            let cta = HeroLayout.scene(HeroInputs(step: .welcome), layout: layout).cell("hero")
            XCTAssertEqual(cta?.frame.midX ?? 0, layout.center.x, accuracy: 0.5)
            XCTAssertEqual(cta?.frame.minY ?? 0, layout.splashControlsTop, accuracy: 0.5)
            XCTAssertTrue(cta?.isProminent ?? false)
        }
    }

    func testQRSwellsOneDropletAndMergesTheRestIntoIt() {
        let layout = OnboardingLayout(size: CGSize(width: 1440, height: 900))
        for (detail, owner) in [(OnboardingConversationModel.SourceDetail.telegramQR(link: nil), OnboardingConversationModel.SourceKind.telegram),
                                (.whatsAppQR, .whatsapp)] {
            let scene = HeroLayout.scene(HeroInputs(step: .sources, detail: detail), layout: layout)
            let tile = scene.cell(HeroLayout.sourceID(owner))
            XCTAssertEqual(tile?.kind, .qr(detail))
            XCTAssertFalse(tile?.collapsed ?? true)
            XCTAssertEqual(tile?.frame.width, layout.qrSide)
            for cell in scene.cells where cell.id != tile?.id {
                XCTAssertTrue(cell.collapsed, cell.id)
                XCTAssertTrue(tile?.frame.contains(CGPoint(x: cell.frame.midX, y: cell.frame.midY)) ?? false, cell.id)
            }
        }
    }

    func testKeycapsMeltIntoTheLauncherWhenTheShortcutWorks() {
        let layout = OnboardingLayout(size: CGSize(width: 1440, height: 900))
        let keys = HeroLayout.scene(HeroInputs(step: .shortcut), layout: layout)
        XCTAssertEqual(keys.cells.filter { if case .keycap = $0.kind { return true }; return false }.count, 3)
        var pressed = HeroInputs(step: .shortcut)
        pressed.shortcutPressed = true
        let melted = HeroLayout.scene(pressed, layout: layout)
        let launcher = melted.cell("hero")
        XCTAssertEqual(launcher?.kind, .launcher)
        for id in ["c1", "c2"] {
            let cell = melted.cell(id)
            XCTAssertEqual(cell?.collapsed, true)
            XCTAssertTrue(launcher?.frame.contains(CGPoint(x: cell?.frame.midX ?? -1, y: cell?.frame.midY ?? -1)) ?? false)
        }
    }

    func testDefaultActionIsTheOneLightSurfacePerStep() {
        let layout = OnboardingLayout(size: CGSize(width: 1440, height: 900))
        for (step, detail) in steps where detail == nil {
            for connected in [0, 2] {
                let scene = HeroLayout.scene(input(step, nil, signedIn: false, connected: connected), layout: layout)
                let prominent = scene.cells.filter(\.isProminent).count
                XCTAssertLessThanOrEqual(prominent, 1, "\(step) has \(prominent) default actions")
            }
        }
    }
}
