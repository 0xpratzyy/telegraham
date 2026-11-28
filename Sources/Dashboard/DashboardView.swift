import SwiftUI

let dashboardUncategorizedTopicId: Int64 = Int64.min

enum DashboardReplyQueueMetrics {
    static func sidebarCount(for items: [FollowUpItem]) -> Int {
        // The sidebar badge represents work that can move forward, not the
        // informational/quiet bucket. Quiet remains available as an explicit
        // tab in Reply queue, but it should not make the queue look larger
        // than the work that actually needs a response.
        items.reduce(into: 0) { count, item in
            if item.category != .quiet { count += 1 }
        }
    }
}

/// Dashboard-wide provider scope shared by every dashboard page in the window.
enum DashboardSourceScope: String, CaseIterable, Identifiable, Hashable {
    case all
    case telegram
    case gmail
    case slack
    case whatsapp
    case x
    case claudeCode
    case codex

    var id: String { rawValue }

    init(kind: MessageSourceKind) {
        switch kind {
        case .telegram: self = .telegram
        case .gmail: self = .gmail
        case .slack: self = .slack
        case .whatsapp: self = .whatsapp
        case .x: self = .x
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        }
    }

    var kind: MessageSourceKind? {
        switch self {
        case .all: return nil
        case .telegram: return .telegram
        case .gmail: return .gmail
        case .slack: return .slack
        case .whatsapp: return .whatsapp
        case .x: return .x
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        }
    }

    var displayName: String {
        kind?.displayName ?? "All"
    }

    func includes(_ chat: TGChat) -> Bool {
        kind == nil || chat.source.kind == kind
    }

    static func available(for connectedKinds: [MessageSourceKind]) -> [DashboardSourceScope] {
        let connected = Set(connectedKinds)
        return [.all] + MessageSourceKind.allCases
            .filter { connected.contains($0) }
            .map(DashboardSourceScope.init(kind:))
    }
}

struct DashboardView: View {
    @StateObject private var coachMarks = DashboardCoachMarksModel()
    /// Kept as a plain reference intentionally. Dashboard data arrives through
    /// `SourceRegistry`; observing the whole Telegram service here caused every
    /// chat-cache publication to invalidate the entire dashboard hierarchy.
    let telegramService: TelegramService
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var sourceRegistry: SourceRegistry
    @StateObject private var attentionStore = AttentionStore.shared
    @StateObject private var taskIndex = TaskIndexCoordinator.shared
    @StateObject private var factExtraction = FactExtractionCoordinator.shared
    @StateObject private var navigation = DashboardNavigationStore.shared
    @StateObject private var archivedChatsStore = ArchivedChatsStore.shared
    @AppStorage(AppConstants.Preferences.includeBotsInAISearchKey) private var includeBotsInAISearch = false
    /// Sidebar collapse — Granola-style. When true the sidebar is
    /// fully hidden (not icon-only) and the main content fills the
    /// width. Toggled by the header button or ⌘S. Persisted.
    @AppStorage("pidgySidebarCollapsed") private var isSidebarCollapsed = false
    @State private var selectedSourceScope = DashboardSourceScope.all

    @State private var selectedTaskId: Int64?
    @State private var selectedReplyChatId: Int64?
    @State private var selectedPersonId: Int64?
    @State private var selectedTopicId: Int64?
    @State private var isAddingTopic = false
    @State private var isShowingFeedbackSheet = false
    @State private var isShowingContextInspector = false
    @State private var feedbackPrefillText: String?
    /// Launcher "Flag answer" hand-off. Observed (not notification-
    /// driven) so presentation can't race the window lifecycle: the
    /// pending value sits in the store until this view consumes it,
    /// whether the dashboard was already open or had to be created.
    @ObservedObject private var feedbackPrefillStore = FeedbackPrefillStore.shared
    @State private var topContacts: [RelationGraph.Node] = []
    @State private var staleContacts: [RelationGraph.Node] = []
    @State private var allContacts: [RelationGraph.Node] = []
    @State private var sidebarTopicItems: [DashboardSidebarTopicSummary] = []
    @State private var discoveredTopicSuggestions: [DashboardTopicSuggestion] = []

    var body: some View {
        let currentPage = navigation.selectedPage ?? .dashboard
        let chromePolicy = DashboardChromePolicy.policy(for: currentPage)

        HStack(spacing: 0) {
            if chromePolicy.showsDashboardSidebar && !isSidebarCollapsed {
                DashboardSidebar(
                    selection: $navigation.selectedPage,
                    selectedTopicId: $selectedTopicId,
                    topicItems: sidebarTopicItems,
                    replyCount: DashboardReplyQueueMetrics.sidebarCount(for: scopedFollowUpItems),
                    openTaskCount: myOpenTaskCount,
                    peopleCount: scopedAllContacts.count,
                    visibleChatCount: scopedVisibleChats.count,
                    lastRefreshAt: taskIndex.lastRefreshAt,
                    accountUser: telegramService.currentUser,
                    accountName: telegramService.currentUser?.displayName ?? "You",
                    canLogOut: telegramService.currentUser != nil,
                    availableSources: availableSourceScopes,
                    selectedSource: $selectedSourceScope,
                    onAddTopic: {
                        isAddingTopic = true
                        Task { await rebuildSidebarTopicItems(includeSuggestions: true) }
                    },
                    onRemoveTopic: { topicId in
                        Task {
                            await taskIndex.removeTopic(id: topicId)
                            await rebuildSidebarTopicItems()
                        }
                    },
                    onOpenPreferences: { navigation.selectedPage = .preferences },
                    onRefresh: refreshDashboard,
                    onLogOut: {
                        NotificationCenter.default.post(name: .pidgyLogOut, object: nil)
                    },
                    onSendFeedback: { isShowingFeedbackSheet = true }
                )
                // Subtle: a short fade plus a small leftward nudge,
                // not a full slide-out. The bulk of the visible motion
                // is the main content gently reflowing to fill the
                // gap (animated by `toggleSidebar`'s spring).
                .transition(
                    .opacity.combined(with: .offset(x: -10))
                )
            }

            VStack(spacing: 0) {
                if chromePolicy.showsDashboardTopBar {
                    // Route per-page state. The Tasks coordinator reloads
                    // on fact-store changes and debounced message bursts,
                    // so its generic `isRefreshing` flips for silent
                    // background loads too. Bind the UI to the
                    // user-initiated subset so the button only spins for
                    // refreshes the user actually asked for.
                    DashboardTopBar(
                        page: currentPage,
                        lastRefreshAt: topBarRefreshDate(for: currentPage),
                        isRefreshing: topBarIsRefreshing(for: currentPage),
                        extractionFailure: factExtraction.lastProviderFailure,
                        extractionRetryAt: factExtraction.nextProviderRetryAt,
                        onRefresh: { refresh(page: currentPage) },
                        // When the sidebar is collapsed the top bar
                        // shifts to the window's left edge, where the
                        // titlebar's traffic lights + sidebar-toggle
                        // accessory sit. Inset the breadcrumb so it
                        // doesn't tuck under those controls.
                        leadingInset: isSidebarCollapsed ? 44 : 0
                    )
                }

                selectedPageView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PidgyDashboardTheme.paper)
                    .id(currentPage)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 4)),
                        removal: .opacity
                    ))
            }
            .animation(PidgyMotion.easeOut, value: currentPage)
        }
        .overlay(ToastOverlay())
        .overlayPreferenceValue(CoachMarkAnchorKey.self) { anchors in
            if coachMarks.isPresented {
                DashboardCoachMarksOverlay(model: coachMarks, anchors: anchors)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pidgyToggleSidebar)) { _ in
            toggleSidebar()
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 1120, minHeight: 720)
        .sheet(isPresented: $isAddingTopic) {
            DashboardAddTopicSheet(
                suggestions: addTopicSuggestions,
                onCancel: { isAddingTopic = false },
                onAdd: addTopic
            )
            .preferredColorScheme(.dark)
            .presentationBackground(PidgyDashboardTheme.paper)
        }
        .sheet(isPresented: $isShowingFeedbackSheet) {
            PidgyFeedbackSheet(
                currentViewLabel: currentPage.feedbackLabel,
                userFirstName: telegramService.currentUser?.firstName,
                attachmentText: feedbackPrefillText,
                onClose: {
                    isShowingFeedbackSheet = false
                    feedbackPrefillText = nil
                }
            )
            .preferredColorScheme(.dark)
            .presentationBackground(Color.Pidgy.bg2)
        }
        // Context layer (#48) inspector (⌘⇧J): sheet + hidden hotkey pulled into
        // one modifier so the body stays type-checkable.
        .modifier(ContextInspectorPresenter(
            isPresented: $isShowingContextInspector,
            telegramService: telegramService
        ))
        // Launcher "Flag answer" hand-off. onChange covers prefills
        // parked while this view is alive; onAppear covers the cold
        // path where the prefill was parked before the window existed.
        .onAppear { presentPendingFeedbackPrefillIfNeeded() }
        .onChange(of: feedbackPrefillStore.pending) {
            presentPendingFeedbackPrefillIfNeeded()
        }
        // ⌘⇧F anywhere in the dashboard opens Send Feedback. The
        // shortcut lives on a hidden Button rendered as a background
        // so SwiftUI registers the keyboard shortcut for the window
        // without leaving any visible chrome.
        .background {
            Button {
                isShowingFeedbackSheet = true
            } label: {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // ⌘S toggles the sidebar (Granola convention). Same hidden-
        // button technique as ⌘⇧F above.
        .background {
            Button(action: toggleSidebar) {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut("s", modifiers: [.command])
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // ⌘K opens the "Jump to anything" launcher panel. The sidebar
        // button already advertises this shortcut but nothing was
        // bound to it — this registers the actual key. Posts the same
        // notification the sidebar button does; AppDelegate toggles
        // the launcher panel. Works even when the sidebar (and its
        // button) is collapsed.
        .background {
            Button {
                NotificationCenter.default.post(name: .requestLauncherAsk, object: nil)
            } label: {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: [.command])
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .task {
            attentionStore.loadFollowUps(
                telegramService: telegramService,
                includeBots: includeBotsInAISearch
            )
            telegramService.scheduleBotMetadataWarm(
                for: telegramService.visibleChats,
                includeBots: includeBotsInAISearch
            )
            async let peopleLoad: Void = loadPeople()
            await taskIndex.loadFromStore(
                telegramService: telegramService,
                includeBotsInAISearch: includeBotsInAISearch
            )
            await peopleLoad
        }
        .task {
            // Poll the relation graph while it's still being built so the
            // People page (and the "+" picker on the Tasks chip strip)
            // populates in step with the initial sync. Once the count
            // settles for ~30 s, stop polling — anything later goes through
            // the manual Refresh in Preferences or the next launch.
            var lastCount = 0
            var stableTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if Task.isCancelled { return }
                let snapshotCountBefore = allContacts.count
                await loadPeople()
                let snapshotCountAfter = allContacts.count

                if snapshotCountAfter == lastCount {
                    stableTicks += 1
                    if stableTicks >= 8 { return }   // ~32 s steady → stop
                } else {
                    stableTicks = 0
                    lastCount = snapshotCountAfter
                }
                _ = snapshotCountBefore
            }
        }
        .task(id: sidebarTopicRefreshKey) {
            await rebuildSidebarTopicItems()
        }
        .onChange(of: includeBotsInAISearch) {
            telegramService.scheduleBotMetadataWarm(
                for: telegramService.visibleChats,
                includeBots: includeBotsInAISearch
            )
            Task {
                await taskIndex.setBotInclusion(
                    includeBotsInAISearch,
                    telegramService: telegramService
                )
                attentionStore.loadFollowUps(
                    telegramService: telegramService,
                    includeBots: includeBotsInAISearch
                )
            }
        }
        .onChange(of: telegramService.botMetadataRefreshVersion) {
            Task {
                await taskIndex.setBotInclusion(
                    includeBotsInAISearch,
                    telegramService: telegramService
                )
            }
        }
        .onChange(of: visibleChatIDs) {
            telegramService.scheduleBotMetadataWarm(
                for: telegramService.visibleChats,
                includeBots: includeBotsInAISearch
            )
            Task {
                await taskIndex.setBotInclusion(
                    includeBotsInAISearch,
                    telegramService: telegramService
                )
                attentionStore.loadFollowUps(
                    telegramService: telegramService,
                    includeBots: includeBotsInAISearch
                )
            }
        }
        .onChange(of: selectedSourceScope) { _, scope in
            sourceScopeDidChange(scope)
        }
        .onChange(of: availableSourceScopeIDs) { _, scopeIDs in
            availableSourceScopesDidChange(scopeIDs)
        }
    }

    private func sourceScopeDidChange(_ scope: DashboardSourceScope) {
        selectedTaskId = nil
        selectedReplyChatId = nil
        selectedPersonId = nil
        selectedTopicId = nil
        Task { await rebuildSidebarTopicItems() }
    }

    private func availableSourceScopesDidChange(_ scopeIDs: [String]) {
        guard scopeIDs.contains(selectedSourceScope.rawValue) else {
            selectedSourceScope = .all
            return
        }
    }

    private var availableSourceScopes: [DashboardSourceScope] {
        DashboardSourceScope.available(for: sourceRegistry.sources.map(\.kind))
    }

    private var availableSourceScopeIDs: [String] {
        availableSourceScopes.map(\.rawValue)
    }

    private var scopedVisibleChats: [TGChat] {
        // Resolve Gmail eligibility once for the whole projection. The old
        // predicate called `proactiveGmailChatIds` for every chat, rebuilding
        // the full follow-up/task set hundreds of times during each SwiftUI
        // body update and pinning the main thread near 100% CPU.
        let eligibleGmailChatIds = proactiveGmailChatIds
        return sourceRegistry.visibleChats.filter {
            selectedSourceScope.includes($0)
                && (includeBotsInAISearch || !sourceRegistry.isLikelyBot(chat: $0))
                && isProactiveSurfaceChat($0, eligibleGmailChatIds: eligibleGmailChatIds)
        }
    }

    private var scopedAllChats: [TGChat] {
        let eligibleGmailChatIds = proactiveGmailChatIds
        return sourceRegistry.chats.filter {
            selectedSourceScope.includes($0)
                && (includeBotsInAISearch || !sourceRegistry.isLikelyBot(chat: $0))
                && isProactiveSurfaceChat($0, eligibleGmailChatIds: eligibleGmailChatIds)
        }
    }

    private var proactiveGmailChatIds: Set<Int64> {
        let gmailChatIds = Set(sourceRegistry.chats.lazy
            .filter { $0.source.kind == .gmail }
            .map(\.id))
        return Set(attentionStore.followUpItems
            .filter { $0.chat.source.kind == .gmail }
            .map(\.chat.id))
            .union(taskIndex.tasks.lazy
                .filter { gmailChatIds.contains($0.chatId) }
                .map(\.chatId))
    }

    private func isProactiveSurfaceChat(
        _ chat: TGChat,
        eligibleGmailChatIds: Set<Int64>
    ) -> Bool {
        chat.source.kind != .gmail || eligibleGmailChatIds.contains(chat.id)
    }

    private var scopedChatIds: Set<Int64> {
        Set((scopedVisibleChats + scopedAllChats).map(\.id))
    }

    private var scopedFollowUpItems: [FollowUpItem] {
        guard selectedSourceScope != .all else { return attentionStore.followUpItems }
        let chatIds = scopedChatIds
        return attentionStore.followUpItems.filter { chatIds.contains($0.chat.id) }
    }

    private var scopedContactIds: Set<Int64> {
        Set(scopedAllChats.compactMap { chat in
            guard case .privateChat(let userId) = chat.chatType else { return nil }
            return userId
        })
    }

    private var scopedTopContacts: [RelationGraph.Node] {
        guard selectedSourceScope != .all else { return topContacts }
        let contactIds = scopedContactIds
        return topContacts.filter { contactIds.contains($0.entityId) }
    }

    private var scopedStaleContacts: [RelationGraph.Node] {
        guard selectedSourceScope != .all else { return staleContacts }
        let contactIds = scopedContactIds
        return staleContacts.filter { contactIds.contains($0.entityId) }
    }

    private var scopedAllContacts: [RelationGraph.Node] {
        guard selectedSourceScope != .all else { return allContacts }
        // `scopedContactIds` scans the source's full chat collection. Resolve
        // it once per projection rather than once for every contact; the old
        // nested computed-property access made Slack scope O(contacts × chats)
        // on every SwiftUI body update and could pin the main thread at 100%.
        let contactIds = scopedContactIds
        return allContacts.filter { contactIds.contains($0.entityId) }
    }

    private var scopedCurrentUser: TGUser? {
        selectedSourceScope.kind.flatMap(sourceRegistry.currentUser(for:)) ?? telegramService.currentUser
    }

    private var visibleChatIDs: [String] {
        sourceRegistry.visibleChats
            .map { "\($0.source.rawValue):\($0.id)" }
            .sorted()
    }

    /// `taskIndex.tasks` minus any chats the user has archived.
    /// Archiving filters out future task extraction at the pipeline
    /// level, but already-extracted tasks for a just-archived chat
    /// would linger until the next scan — this drops them from the
    /// UI immediately. Single chokepoint so every tasks surface
    /// (page, home, counts) respects the archive.
    private var activeTasks: [DashboardTask] {
        let archived = archivedChatsStore.ids
        let chatIds = selectedSourceScope == .all ? nil : scopedChatIds
        return taskIndex.tasks.filter { task in
            !archived.contains(task.chatId)
                && (chatIds == nil || chatIds?.contains(task.chatId) == true)
        }
    }

    private var myTasks: [DashboardTask] {
        DashboardTaskFilter.apply(
            activeTasks,
            ownerFilter: .mine,
            currentUser: scopedCurrentUser
        )
    }

    private var myOpenTaskCount: Int {
        myTasks.filter { $0.status == .open }.count
    }

    private var sidebarTopicRefreshKey: String {
        let topicKey = taskIndex.topics
            .map { "\($0.id):\($0.name):\($0.rationale):\($0.rank):\($0.score):\($0.updatedAt.timeIntervalSince1970)" }
            .joined(separator: "|")
        // Use only structurally-stable chat fields (id + title) — NOT
        // `lastMessage.id`. Including the last message id made every
        // Telegram message arrival in any chat invalidate the key, which
        // re-fired DashboardTopicMatcher.sidebarItems and regex-normalized
        // ~1000 chat titles + previews. Sidebar topic counts only need to
        // update when chats are added/removed or renamed; the preview-text
        // contribution to topic matching is a minor signal not worth the
        // CPU cost of recomputing on every inbound message.
        let chatKey = scopedVisibleChats
            .map { "\($0.source.rawValue):\($0.id):\($0.title)" }
            .joined(separator: "|")
        // Topic suggestions also use extracted tasks and reply intent. Track
        // one compact revision per dataset instead of every message body so a
        // completed extraction refreshes suggestions without returning to the
        // expensive per-message invalidation that caused high CPU usage.
        let latestTaskRevision = activeTasks.map(\.updatedAt).max()?.timeIntervalSince1970 ?? 0
        let latestReplyRevision = scopedFollowUpItems.map(\.lastMessage.date).max()?.timeIntervalSince1970 ?? 0
        let signalKey = "\(activeTasks.count):\(latestTaskRevision):\(scopedFollowUpItems.count):\(latestReplyRevision)"
        return "\(topicKey)#\(chatKey)#\(signalKey)"
    }

    private var addTopicSuggestions: [DashboardTopicSuggestion] {
        discoveredTopicSuggestions
    }

    @ViewBuilder
    private var selectedPageView: some View {
        switch navigation.selectedPage ?? .dashboard {
        case .dashboard:
            DashboardHomePage(
                tasks: myTasks,
                followUpItems: scopedFollowUpItems,
                isLoading: !attentionStore.hasLoadedFactReplies || taskIndex.isRefreshing,
                aiConfigured: aiService.isConfigured,
                onOpenTask: { task in
                    navigation.selectedPage = .tasks
                    selectedTaskId = task.id
                },
                onOpenReply: { item in
                    navigation.selectedPage = .replyQueue
                    selectedReplyChatId = item.chat.id
                }
            )

        case .replyQueue:
            DashboardReplyQueuePage(
                items: scopedFollowUpItems,
                isLoading: !attentionStore.hasLoadedFactReplies,
                selectedChatId: $selectedReplyChatId,
                // Single Refresh entry point — top bar only. Re-projects the
                // queue from the current open-loop facts.
                onRefresh: {
                    attentionStore.loadFollowUps(
                        telegramService: telegramService,
                        includeBots: includeBotsInAISearch
                    )
                },
                onOpenChat: { chat, targetMessageId in
                    openChat(chat, targetMessageId: targetMessageId)
                }
            )
            .environmentObject(attentionStore)

        case .tasks:
            DashboardTasksPage(
                tasks: activeTasks,
                evidenceByTaskId: taskIndex.evidenceByTaskId,
                ownerPeople: scopedAllContacts,
                currentUser: scopedCurrentUser,
                // User-initiated only — see top-bar binding above.
                isRefreshing: taskIndex.isUserInitiatedRefreshing,
                aiConfigured: aiService.isConfigured,
                selectedTaskId: $selectedTaskId,
                onUpdateStatus: { task, status, snoozedUntil in
                    Task {
                        await taskIndex.updateStatus(
                            task: task,
                            status: status,
                            snoozedUntil: snoozedUntil
                        )
                    }
                },
                onOpenChat: { chatId in openChat(chatId: chatId) }
            )

        case .topics:
            DashboardTopicsPage(
                topics: taskIndex.topics,
                tasks: activeTasks,
                followUpItems: scopedFollowUpItems,
                sourceChats: scopedAllChats,
                selectedTopicId: $selectedTopicId,
                onOpenTask: { task in
                    navigation.selectedPage = .tasks
                    selectedTaskId = task.id
                },
                onOpenReply: { item in
                    navigation.selectedPage = .replyQueue
                    selectedReplyChatId = item.chat.id
                },
                onOpenChat: { chatId in openChat(chatId: chatId) }
            )

        case .people:
            DashboardPeoplePage(
                topContacts: scopedTopContacts,
                staleContacts: scopedStaleContacts,
                allContacts: scopedAllContacts,
                tasks: activeTasks,
                followUpItems: scopedFollowUpItems,
                selectedPersonId: $selectedPersonId,
                onOpenTask: { task in
                    navigation.selectedPage = .tasks
                    selectedTaskId = task.id
                },
                onOpenChat: { chat in openChat(chat) }
            )

        case .preferences:
            DashboardPreferencesPage(
                onBackToDashboard: {
                    navigation.selectedPage = .dashboard
                },
                onRefreshDashboard: refreshDashboard,
                onRefreshUsage: {
                    Task {
                        await taskIndex.loadFromStore(
                            telegramService: telegramService,
                            includeBotsInAISearch: includeBotsInAISearch
                        )
                    }
                }
            )
        }
    }

    private func presentPendingFeedbackPrefillIfNeeded() {
        guard let prefill = FeedbackPrefillStore.shared.consume() else { return }
        feedbackPrefillText = prefill
        isShowingFeedbackSheet = true
    }

    private func topBarRefreshDate(for page: DashboardPage) -> Date? {
        switch page {
        case .replyQueue:
            return attentionStore.lastFollowUpsRefreshAt
        default:
            return taskIndex.lastRefreshAt
        }
    }

    private func topBarIsRefreshing(for page: DashboardPage) -> Bool {
        switch page {
        case .replyQueue:
            return taskIndex.isUserInitiatedRefreshing || !attentionStore.hasLoadedFactReplies || attentionStore.isProjecting
        default:
            return taskIndex.isUserInitiatedRefreshing
        }
    }

    private func refresh(page: DashboardPage) {
        refreshDashboard()
    }

    private func addTopic(_ name: String, description: String) {
        Task { @MainActor in
            let rationale = description.trimmingCharacters(in: .whitespacesAndNewlines)
            if let topic = await taskIndex.addTopic(
                named: name,
                rationale: rationale.isEmpty ? "Added manually." : rationale
            ) {
                selectedTopicId = topic.id
                navigation.selectedPage = .topics
            }
            isAddingTopic = false
        }
    }

    private func loadPeople() async {
        async let top = RelationGraph.shared.topContacts(category: nil, limit: 200)
        async let stale = RelationGraph.shared.staleContacts(
            olderThan: AppConstants.FollowUp.staleThresholdSeconds,
            category: nil
        )
        async let grouped = RelationGraph.shared.contactsByCategory()
        let topLoaded = await top
        let staleLoaded = Array(await stale.prefix(120))
        let groupedLoaded = await grouped
        let groupedContacts = groupedLoaded.values.flatMap { $0 }
        topContacts = topLoaded
        staleContacts = staleLoaded
        allContacts = mergeContacts(topLoaded + staleLoaded + groupedContacts)
    }

    private func mergeContacts(_ contacts: [RelationGraph.Node]) -> [RelationGraph.Node] {
        var seen = Set<Int64>()
        return contacts.filter { contact in
            seen.insert(contact.entityId).inserted
        }
    }

    private func rebuildSidebarTopicItems(includeSuggestions: Bool = false) async {
        // Collapse bursts from task/reply/source publication into one rebuild.
        // `.task(id:)` cancels this sleep when a newer snapshot arrives, so we
        // never fan out several expensive detached matchers at launch.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }

        let topics = taskIndex.topics
        let taskSignals = Dictionary(grouping: activeTasks.filter { $0.status != .ignored }, by: \.chatId)
        let replySignals = Dictionary(grouping: scopedFollowUpItems, by: { $0.chat.id })
        let snapshots = scopedVisibleChats.map {
            let taskText = (taskSignals[$0.id] ?? []).prefix(3).flatMap {
                [$0.title, $0.summary, $0.suggestedAction]
            }
            let replyText = (replySignals[$0.id] ?? []).prefix(3).compactMap(\.suggestedAction)
            let semanticPreview = ([$0.lastMessage?.displayText] + taskText.map(Optional.some) + replyText.map(Optional.some))
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return DashboardTopicMatcher.ChatSnapshot(
                id: $0.id,
                title: $0.title,
                preview: semanticPreview.isEmpty ? nil : semanticPreview
            )
        }

        // If we have no topics yet (initial load) or no chats (TDLib hasn't
        // populated visibleChats), don't overwrite the sidebar with []. Empty
        // inputs always produce empty output via sidebarItems, which made the
        // "Main Topics" section briefly disappear during any concurrent
        // taskIndex.loadFromStore pass (it momentarily re-publishes `topics`
        // even when the new array equals the old, and rapid republishes can
        // overlap with the sidebar rebuild). Keep the last-good list visible
        // until we have inputs that can produce a real answer.
        guard !snapshots.isEmpty else { return }

        let result = await Task.detached(priority: .utility) {
            let items = DashboardTopicMatcher.sidebarItems(topics: topics, chats: snapshots)
            let suggestions = includeSuggestions
                ? DashboardTopicSuggestionEngine.rankedSuggestions(
                    chats: snapshots,
                    existingTopicNames: topics.map(\.name)
                )
                : []
            return (items, suggestions)
        }.value
        let (items, suggestions) = result

        guard !Task.isCancelled else { return }
        if includeSuggestions {
            let mappedSuggestions = suggestions.map {
                DashboardTopicSuggestion(
                    name: $0.name,
                    count: $0.chatCount,
                    tintSeed: $0.tintSeed,
                    description: $0.description
                )
            }
            if discoveredTopicSuggestions != mappedSuggestions {
                discoveredTopicSuggestions = mappedSuggestions
            }
        }
        // Same defense: if the rebuild produced nothing (e.g. no topic
        // matched), keep prior items rather than flashing an empty sidebar.
        // Pinned topics with score >= 9000 should always satisfy the
        // sidebarItems filter, so empty output is suspicious.
        guard !items.isEmpty else { return }
        if sidebarTopicItems != items {
            sidebarTopicItems = items
        }
    }

    private func toggleSidebar() {
        // Gentle spring, no bounce (high damping) — the content
        // glides into place rather than snapping or sliding hard.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.9)) {
            isSidebarCollapsed.toggle()
        }
    }

    private func refreshDashboard() {
        // The ONE refresh entry point. Bound to the top-bar button and the
        // burger menu's "Refresh dashboard". A user refresh means "include my
        // latest messages", so run one cursor-safe extraction pass before
        // re-projecting Tasks/Reply Queue. This also bypasses a stale provider
        // cooldown once; a fresh failure installs a new controlled cooldown.
        Task {
            async let peopleRefresh: Void = loadPeople()
            await taskIndex.refreshNow(
                telegramService: telegramService,
                includeBotsInAISearch: includeBotsInAISearch,
                userInitiated: true,
                extractLatest: true
            )
            attentionStore.loadFollowUps(
                telegramService: telegramService,
                includeBots: includeBotsInAISearch
            )
            await peopleRefresh
        }
    }

    private func openChat(chatId: Int64) {
        guard let chat = sourceRegistry.chat(id: chatId) else {
            return
        }
        openChat(chat)
    }

    private func openChat(_ chat: TGChat, targetMessageId: Int64? = nil) {
        Task { @MainActor in
            ChatOpenState.shared.openingChatId = chat.id
            defer { ChatOpenState.shared.openingChatId = nil }
            Task {
                await IndexScheduler.shared.prioritize(chatId: chat.id)
                await RecentSyncCoordinator.shared.prioritize(chatId: chat.id)
            }
            if chat.source.kind != .telegram {
                _ = await DeepLinkGenerator.openExternalChat(chat, targetMessageId: targetMessageId)
                return
            }
            let hints = await telegramService.getDeepLinkHints(for: chat)
            let opened = DeepLinkGenerator.openChat(
                chat,
                username: hints.username,
                phoneNumber: hints.phoneNumber,
                targetMessageId: targetMessageId
            )
            if !opened, let fallback = URL(string: "tg://resolve?domain=telegram") {
                _ = DeepLinkGenerator.openInTelegram(fallback)
            }
        }
    }
}

@MainActor
final class DashboardNavigationStore: ObservableObject {
    static let shared = DashboardNavigationStore()

    @Published var selectedPage: DashboardPage? = .dashboard

    private init() {}

    func show(_ page: DashboardPage) {
        selectedPage = page
    }
}

enum DashboardPage: String, CaseIterable, Identifiable, Hashable {
    case dashboard = "Home"
    case replyQueue = "Reply queue"
    case tasks = "Tasks"
    case topics = "Topics"
    case people = "People"
    case preferences = "Preferences"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .dashboard:
            return "house"
        case .replyQueue:
            return "tray"
        case .tasks:
            return "checkmark.square"
        case .topics:
            return "folder"
        case .people:
            return "person.2"
        case .preferences:
            return "gearshape"
        }
    }

    var subtitle: String {
        switch self {
        case .dashboard:
            return "Your brief from Pidgy"
        case .replyQueue:
            return "Chats that need attention"
        case .tasks:
            return "Extracted from connected sources"
        case .topics:
            return "Workspaces and recent context"
        case .people:
            return "Contacts and context"
        case .preferences:
            return "Setup, privacy, and diagnostics"
        }
    }
}

enum DashboardChromePolicy: Equatable {
    case standard
    case focusedPreferences

    static func policy(for page: DashboardPage?) -> DashboardChromePolicy {
        (page ?? .dashboard) == .preferences ? .focusedPreferences : .standard
    }

    var showsDashboardSidebar: Bool {
        self == .standard
    }

    var showsDashboardTopBar: Bool {
        self == .standard
    }
}

struct DashboardTopBar: View {
    let page: DashboardPage
    let lastRefreshAt: Date?
    let isRefreshing: Bool
    let extractionFailure: String?
    let extractionRetryAt: Date?
    let onRefresh: () -> Void
    /// Extra leading space for the breadcrumb when the sidebar is
    /// collapsed, so it clears the titlebar's traffic lights +
    /// sidebar-toggle accessory at the window's left edge.
    var leadingInset: CGFloat = 0

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(page.rawValue)
                    .font(PidgyDashboardTheme.metadataMediumFont)
                    .foregroundStyle(PidgyDashboardTheme.primary)
                Text("· \(page.subtitle)")
                    .font(PidgyDashboardTheme.metadataFont)
                    .foregroundStyle(PidgyDashboardTheme.secondary)
                    .lineLimit(1)
            }
            .padding(.leading, leadingInset)

            Spacer()

            if let extractionFailure {
                Label("AI retrying", systemImage: "exclamationmark.triangle.fill")
                    .font(PidgyDashboardTheme.metadataFont)
                    .foregroundStyle(Color.Pidgy.warning)
                    .lineLimit(1)
                    .help(extractionFailureHelp(extractionFailure))
            }

            if let lastRefreshAt {
                Text(refreshTimestampLabel(for: lastRefreshAt))
                    .font(PidgyDashboardTheme.metadataFont)
                    .foregroundStyle(PidgyDashboardTheme.secondary)
                    .lineLimit(1)
            }

            Button(action: onRefresh) {
                HStack(spacing: 7) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(PidgyDashboardTheme.metadataMediumFont)
                            .frame(width: 14, height: 14)
                    }
                    Text(isRefreshing ? "Refreshing" : "Refresh")
                        .font(PidgyDashboardTheme.metadataMediumFont)
                }
                .frame(height: 30)
                .padding(.horizontal, 12)
                .pidgyCapsuleBackground()
                .opacity(isRefreshing ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(PidgyDashboardTheme.primary)
            .disabled(isRefreshing)
            .help(refreshHelp)
        }
        .padding(.horizontal, PidgyDashboardTheme.pageHorizontalPadding)
        .frame(height: 50)
        .background(PidgyDashboardTheme.paper)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(PidgyDashboardTheme.rule)
                .frame(height: 1)
        }
    }

    private var refreshHelp: String {
        if let lastRefreshAt {
            return "Last refreshed \(refreshTimestampLabel(for: lastRefreshAt).replacingOccurrences(of: "Updated ", with: ""))"
        }
        return "Refresh dashboard"
    }

    private func extractionFailureHelp(_ message: String) -> String {
        guard let extractionRetryAt else { return message }
        return "\(message) Next attempt around \(extractionRetryAt.formatted(date: .omitted, time: .shortened))."
    }

    private func refreshTimestampLabel(for date: Date) -> String {
        let compact = DateFormatting.compactRelativeTime(from: date)
        // "now" → "Updated just now" (avoids the grammatical "now ago").
        // Everything else gets the "Updated <Xm/Xh/Xd> ago" form.
        if compact == "now" {
            return "Updated just now"
        }
        return "Updated \(compact) ago"
    }
}

struct DashboardSidebar: View {
    @Binding var selection: DashboardPage?
    @Binding var selectedTopicId: Int64?
    let topicItems: [DashboardSidebarTopicSummary]
    let replyCount: Int
    let openTaskCount: Int
    let peopleCount: Int
    let visibleChatCount: Int
    let lastRefreshAt: Date?
    let accountUser: TGUser?
    let accountName: String
    let canLogOut: Bool
    let availableSources: [DashboardSourceScope]
    @Binding var selectedSource: DashboardSourceScope
    let onAddTopic: () -> Void
    let onRemoveTopic: (Int64) -> Void
    let onOpenPreferences: () -> Void
    let onRefresh: () -> Void
    let onLogOut: () -> Void
    let onSendFeedback: () -> Void

    @State private var showAccountMenu = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarHeader
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 12)

            sidebarLauncherShortcut
                .coachMarkTarget(.launcher)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)

            VStack(spacing: 2) {
                ForEach(DashboardPage.allCases.filter { $0 != .topics && $0 != .preferences }) { page in
                    if page == .replyQueue {
                        sidebarButton(page, count: count(for: page))
                            .coachMarkTarget(.replyQueue)
                    } else {
                        sidebarButton(page, count: count(for: page))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)

            Spacer()

            sidebarTopicsSection
                .padding(.horizontal, 16)
                .padding(.bottom, 14)

            VStack(alignment: .leading, spacing: 12) {
                Rectangle()
                    .fill(PidgyDashboardTheme.rule)
                    .frame(height: 1)

                if accountUser == nil {
                    sidebarSetupCTA
                } else {
                    accountMenu
                }
            }
            .coachMarkTarget(.sources)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .background {
                // ⌘⇧F still opens feedback now that the account menu is a popover
                // (the shortcut used to live on the old Menu's feedback item).
                Button("", action: onSendFeedback)
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 240)
        .frame(maxHeight: .infinity)
        .background(PidgyDashboardTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(PidgyDashboardTheme.rule)
                .frame(width: 1)
        }
    }

    private var sidebarHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            PidgyMascotMark(size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(PidgyBranding.appName)
                    .font(PidgyDashboardTheme.brandTitleFont)
                    .tracking(-0.4)
                    .foregroundStyle(PidgyDashboardTheme.primary)
                    .lineLimit(1)
                sourceMenu
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var sourceMenu: some View {
        if availableSources.count > 1 {
            Menu {
                ForEach(availableSources) { source in
                    Button {
                        selectedSource = source
                    } label: {
                        if selectedSource == source {
                            Label(sourceMenuTitle(source), systemImage: "checkmark")
                        } else {
                            Text(sourceMenuTitle(source))
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(sourceMenuTitle(selectedSource))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(PidgyDashboardTheme.tertiary)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Filter dashboard by source")
            .accessibilityLabel("Dashboard source: \(sourceMenuTitle(selectedSource))")
        } else {
            Text(availableSources.first.map(sourceMenuTitle) ?? PidgyBranding.dashboardTagline)
                .font(.system(size: 10.5))
                .foregroundStyle(PidgyDashboardTheme.tertiary)
                .lineLimit(1)
        }
    }

    private func sourceMenuTitle(_ source: DashboardSourceScope) -> String {
        source == .all ? "All sources" : source.displayName
    }

    private var sidebarLauncherShortcut: some View {
        SidebarLauncherShortcutButton {
            NotificationCenter.default.post(name: .requestLauncherAsk, object: nil)
        }
    }

    private func sidebarButton(_ page: DashboardPage, count: Int?) -> some View {
        Button {
            selection = page
        } label: {
            HStack(spacing: 10) {
                Image(systemName: page.systemImage)
                    .font(PidgyDashboardTheme.metadataMediumFont)
                    .frame(width: 18)
                Text(page.rawValue)
                    .font(PidgyDashboardTheme.detailBodyFont.weight(.regular))
                    .lineLimit(1)
                Spacer()
                if let count, count > 0 {
                    Text("\(count)")
                        .font(PidgyDashboardTheme.monoCaptionFont)
                        .foregroundStyle(selection == page ? Color.white : PidgyDashboardTheme.secondary)
                }
            }
            .foregroundStyle(selection == page ? Color.white : PidgyDashboardTheme.primary)
            .padding(.horizontal, 10)
            .frame(height: PidgyDashboardTheme.sidebarRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selection == page ? Color.Pidgy.bg4 : Color.clear)
            )
            .contentShape(Rectangle())
            .animation(PidgyMotion.easeOutFast, value: selection)
        }
        .buttonStyle(.plain)
        .pidgyHoverRow(cornerRadius: 8)
    }

    private var sidebarTopicsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MAIN TOPICS")
                    .font(PidgyDashboardTheme.captionMediumFont)
                    .tracking(0.8)
                    .foregroundStyle(PidgyDashboardTheme.tertiary)
                Spacer()
                Button(action: onAddTopic) {
                    Image(systemName: "plus")
                        .font(PidgyDashboardTheme.captionMediumFont)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pidgyPress)
                .foregroundStyle(PidgyDashboardTheme.secondary)
                .help("Add topic")
            }

            if mainTopicItems.isEmpty {
                Button(action: onAddTopic) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(PidgyDashboardTheme.captionMediumFont)
                        Text("Add topic")
                            .font(PidgyDashboardTheme.metadataMediumFont)
                    }
                    .foregroundStyle(PidgyDashboardTheme.secondary)
                    .frame(height: 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pidgyHoverRow(cornerRadius: 8)
            } else {
                VStack(spacing: 1) {
                    ForEach(mainTopicItems) { item in
                        Button {
                            selectedTopicId = item.id
                            selection = .topics
                        } label: {
                            HStack(spacing: 9) {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(isTopicSelected(item) ? PidgyDashboardTheme.brand : item.tint.opacity(0.75))
                                    .frame(width: 8, height: 8)
                                Text(item.name)
                                    .font(PidgyDashboardTheme.metadataMediumFont.weight(.regular))
                                    .foregroundStyle(isTopicSelected(item) ? Color.white : PidgyDashboardTheme.primary)
                                    .lineLimit(1)
                                Spacer()
                                if item.chatCount > 0 {
                                    Text("\(item.chatCount)")
                                        .font(PidgyDashboardTheme.monoCaptionFont)
                                        .foregroundStyle(isTopicSelected(item) ? Color.white : PidgyDashboardTheme.secondary)
                                }
                            }
                            .padding(.horizontal, 6)
                            .frame(height: 30)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isTopicSelected(item) ? Color.Pidgy.bg4 : Color.clear)
                            )
                            .contentShape(Rectangle())
                            .animation(PidgyMotion.easeOutFast, value: isTopicSelected(item))
                            .contextMenu {
                                Button(role: .destructive) {
                                    onRemoveTopic(item.id)
                                } label: {
                                    Label("Remove from sidebar", systemImage: "minus.circle")
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .pidgyHoverRow(cornerRadius: 8)
                    }
                }
            }
        }
    }

    private var sidebarSetupCTA: some View {
        // Single primary button — no avatar, no subtitle. Replaces the
        // disabled-looking account menu when there's no signed-in user.
        Button {
            NotificationCenter.default.post(name: .pidgyShowOnboardingWindow, object: nil)
        } label: {
            HStack(spacing: 6) {
                Text("Complete setup")
                    .font(.system(size: 13, weight: .semibold))
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.Pidgy.bg1)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: PidgyRadius.md, style: .continuous)
                    .fill(Color.Pidgy.fg1)
            )
            .contentShape(RoundedRectangle(cornerRadius: PidgyRadius.md, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // A real Button (not Menu) so the whole row is full-width, highlights on
    // hover, and shows the pointing-hand cursor — SwiftUI's borderless Menu
    // can't do any of that. Click opens the account actions as a popover.
    private var accountMenu: some View {
        Button {
            showAccountMenu = true
        } label: {
            HStack(spacing: 10) {
                DashboardTelegramUserAvatar(
                    user: accountUser,
                    fallbackTitle: accountName,
                    size: UserPhotoManager.accountMenuThumbnailSide
                )

                Text(accountTitle)
                    .font(PidgyDashboardTheme.detailBodyFont.weight(.regular))
                    .foregroundStyle(PidgyDashboardTheme.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PidgyDashboardTheme.tertiary)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pidgyHoverRow(cornerRadius: 8)
        .popover(isPresented: $showAccountMenu, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 1) {
                accountMenuRow("Settings", systemImage: "gearshape", action: onOpenPreferences)
                accountMenuRow("Refresh dashboard", systemImage: "arrow.clockwise", action: onRefresh)
                Divider().padding(.vertical, 5)
                accountMenuRow("Send feedback…", systemImage: "paperplane", action: onSendFeedback)
                if canLogOut {
                    Divider().padding(.vertical, 5)
                    accountMenuRow("Log out", systemImage: "rectangle.portrait.and.arrow.right", isDestructive: true, action: onLogOut)
                }
            }
            .padding(6)
            .frame(width: 232)
        }
    }

    @ViewBuilder
    private func accountMenuRow(
        _ title: String,
        systemImage: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            showAccountMenu = false
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(PidgyDashboardTheme.detailBodyFont.weight(.regular))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDestructive ? Color.Pidgy.danger : PidgyDashboardTheme.primary)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pidgyHoverRow(cornerRadius: 6)
    }

    private var accountTitle: String {
        accountUser?.username ?? accountName
    }

    private func count(for page: DashboardPage) -> Int? {
        switch page {
        case .dashboard:
            return nil
        case .replyQueue:
            return replyCount
        case .tasks:
            return openTaskCount
        case .topics:
            return nil
        case .people:
            return peopleCount
        case .preferences:
            return nil
        }
    }

    private var syncText: String {
        guard let lastRefreshAt else { return "not synced" }
        return "synced \(DateFormatting.compactRelativeTime(from: lastRefreshAt)) ago"
    }

    private var mainTopicItems: [DashboardSidebarTopicItem] {
        topicItems.map {
            DashboardSidebarTopicItem(
                id: $0.id,
                name: $0.name,
                chatCount: $0.chatCount,
                rank: $0.rank,
                tint: PidgyDashboardTheme.topicTint($0.id),
                isPinned: $0.isPinned
            )
        }
    }

    private func isTopicSelected(_ item: DashboardSidebarTopicItem) -> Bool {
        selection == .topics && selectedTopicId == item.id
    }

}

struct DashboardSidebarTopicItem: Identifiable {
    let id: Int64
    let name: String
    let chatCount: Int
    let rank: Int
    let tint: Color
    let isPinned: Bool
}

struct DashboardTopicSuggestion: Identifiable, Equatable {
    let name: String
    let count: Int
    let tintSeed: Int64
    let description: String

    var id: String { name.lowercased() }
}

struct DashboardAddTopicSheet: View {
    let suggestions: [DashboardTopicSuggestion]
    let onCancel: () -> Void
    let onAdd: (String, String) -> Void

    @State private var topicName = ""
    @State private var topicDescription = ""

    private var trimmedName: String {
        topicName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add topic")
                    .font(PidgyDashboardTheme.displayTitleFont)
                    .foregroundStyle(PidgyDashboardTheme.primary)
                Text("Define a theme and Pidgy will gather related conversations across every source.")
                    .font(PidgyDashboardTheme.detailBodyFont)
                    .foregroundStyle(PidgyDashboardTheme.secondary)
            }

            TextField("Billing problems", text: $topicName)
                .textFieldStyle(.plain)
                .font(PidgyDashboardTheme.detailBodyFont)
                .foregroundStyle(PidgyDashboardTheme.primary)
                .padding(.horizontal, 14)
                .frame(height: 42)
                .pidgyCapsuleBackground()
                .onSubmit(save)

            VStack(alignment: .leading, spacing: 7) {
                Text("What belongs in this topic?")
                    .font(PidgyDashboardTheme.captionMediumFont)
                    .foregroundStyle(PidgyDashboardTheme.secondary)

                TextField(
                    "For example: failed payments, renewals, card declines, and invoice issues",
                    text: $topicDescription,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(PidgyDashboardTheme.detailBodyFont)
                .foregroundStyle(PidgyDashboardTheme.primary)
                .lineLimit(2...4)
                .padding(12)
                .frame(minHeight: 64, alignment: .topLeading)
                .pidgyCapsuleBackground()

                Text("Pidgy uses this description to find related conversations across every connected source.")
                    .font(PidgyDashboardTheme.captionFont)
                    .foregroundStyle(PidgyDashboardTheme.tertiary)
            }

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Popular across chats")
                        .font(PidgyDashboardTheme.captionMediumFont)
                        .tracking(0.7)
                        .foregroundStyle(PidgyDashboardTheme.tertiary)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 138), spacing: 8, alignment: .leading)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                topicName = suggestion.name
                                if suggestion.description != "Added manually." {
                                    topicDescription = suggestion.description
                                }
                            } label: {
                                DashboardTopicSuggestionChip(suggestion: suggestion)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Spacer()
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(PidgyDashboardTheme.metadataMediumFont)
                        .foregroundStyle(PidgyDashboardTheme.primary)
                        .frame(width: 78, height: 34)
                        .pidgyCapsuleBackground()
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                Button(action: save) {
                    Text("Add")
                        .font(PidgyDashboardTheme.metadataMediumFont)
                        .foregroundStyle(trimmedName.isEmpty ? PidgyDashboardTheme.secondary : Color.white)
                        .frame(width: 72, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(trimmedName.isEmpty ? PidgyDashboardTheme.raised : PidgyDashboardTheme.brand)
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(26)
        .frame(width: 470)
        .background(PidgyDashboardTheme.paper)
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        onAdd(trimmedName, topicDescription.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct DashboardTopicSuggestionChip: View {
    let suggestion: DashboardTopicSuggestion

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(PidgyDashboardTheme.topicTint(suggestion.tintSeed))
                .frame(width: 9, height: 9)

            Text(suggestion.name)
                .font(PidgyDashboardTheme.metadataMediumFont)
                .foregroundStyle(PidgyDashboardTheme.primary)
                .lineLimit(1)

            Spacer(minLength: 2)

            if suggestion.count > 0 {
                Text("\(suggestion.count) chats")
                    .font(PidgyDashboardTheme.monoCaptionFont)
                    .foregroundStyle(PidgyDashboardTheme.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .pidgyCapsuleBackground()
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
