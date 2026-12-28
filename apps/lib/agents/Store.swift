import AppKit
import Foundation
import UserNotifications

extension Notification.Name {
    static let agentJumpStarted = Notification.Name("AgentControlCenter.agentJumpStarted")
}

enum ResumeTarget: String, CaseIterable, Identifiable {
    case ghostty = "Ghostty"
    case tmux = "tmux"
    case herdr = "Herdr"

    var id: String { rawValue }
}

@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [CodexSession] = []
    @Published private(set) var gitStatuses: [String: GitStatus] = [:]
    @Published private(set) var isLoadingSessions = true
    @Published private(set) var isLoadingTranscript = false
    @Published private(set) var messages: [TranscriptMessage] = []
    @Published private(set) var activity: [TimelineEvent] = []
    @Published private(set) var activityRevision = 0
    /// The conversation shown starts partway into the transcript.
    @Published private(set) var hasEarlierMessages = false
    @Published private(set) var unread: [String: Int] = [:]
    @Published var selection: String?
    @Published var query = ""
    @Published var transcriptQuery = "" {
        didSet {
            if transcriptQuery.isEmpty { messageTexts = [] }
            loadEarlierIfNeeded()
        }
    }
    @Published var isSearchingTranscript = false
    @Published var showDashboard = false
    @Published var showInspector = false
    @Published var errorMessage: String?

    @Published private(set) var subagents: [CodexSession] = []
    @Published private(set) var providerHealth: [SessionSource: ProviderHealth] = [:]
    @Published private(set) var providerErrors: [SessionSource: String] = [:]
    @Published private(set) var remoteHealth: [SessionEndpoint: ProviderHealth] = [:]
    @Published private(set) var remoteErrors: [SessionEndpoint: String] = [:]
    @Published private(set) var sshHosts: [String] = []
    @Published private(set) var transcriptError: String?
    let sshEnabled: Bool
    private let startsProviders: Bool
    @Published var expandedRoots: Set<String> = []
    var onOpenWindow: (() -> Void)?
    var onChooseSession: ((String) -> Void)?
    var acceptedSchemes = ["codex-sessions", "agent-control-center"]
    var onNotify: ((CodexSession, String) -> Void)?
    private var providers: [SessionEndpoint: ProviderClient] = [:]
    private var providerSessions: [SessionEndpoint: [CodexSession]] = [:]
    private var providerAgents: [SessionEndpoint: [CodexSession]] = [:]
    private var pendingSelection: String?
    private var archiveRequest: (id: String, archived: Bool, path: URL, requestID: String)?
    private var browserVisible = false
    private var gitRefreshPending = false
    private var lastGitRefresh = Date.distantPast
    private var stopped = false
    private var managesGit = true
    private var freshRequests: [String: (remaining: Set<SessionSource>, complete: (Result<Void, Error>) -> Void)] = [:]
    private var offsets: [String: UInt64] = [:]
    private var lastSizes: [String: Int] = [:]
    private var transcriptGeneration = 0
    private var transcriptReloadPending = false
    // Long transcripts open from the end. How much of it to read, and the messages of a longer
    // reading, which replace the ones shown once it is complete.
    private static let transcriptTail: UInt64 = 4 * 1_024 * 1_024
    private var transcriptWindow = transcriptTail
    private var transcriptStart: UInt64 = 0
    private var longerReading: [TranscriptMessage]?
    private var transcriptActivity = TimelineBuilder()
    /// The conversation `messages` came from.
    private var transcriptID: String?
    /// What was read of the conversations left last, so going back to one reads only what was added since.
    private struct ReadTranscript {
        let id: String, offset: UInt64, window: UInt64, start: UInt64
        let messages: [TranscriptMessage], activity: TimelineBuilder
    }
    private var leftTranscripts: [ReadTranscript] = []
    /// `messages` as searched, in the same order; empty unless a search is open.
    private var messageTexts: [SessionSearchText] = []
    private var pinned: Set<String>
    private let defaults: UserDefaults

    init(startProviders: Bool = true, defaults: UserDefaults = .standard,
         importPreferences: Bool = true, notificationsDefault: Bool = true, managesGit: Bool = true, enableSSH: Bool = false) {
        self.defaults = defaults
        self.sshEnabled = enableSSH
        self.startsProviders = startProviders
        self.managesGit = managesGit
        if importPreferences { Self.migratePreferences(defaults) }
        pinned = Set(defaults.stringArray(forKey: "CodexSessions.pinned") ?? [])
        if defaults.object(forKey: "CodexSessions.notifications") == nil {
            defaults.set(notificationsDefault, forKey: "CodexSessions.notifications")
        }
        guard startProviders else { return }
        NotificationManager.shared.onSession = { [weak self] id in
            Task { @MainActor in self?.openSession(id) }
        }
        for source in [SessionSource.codex, .claude] { startProvider(SessionEndpoint(source: source)) }
        if enableSSH { configureSSH(defaults.string(forKey: "Workspace.sshHosts") ?? "") }
    }

    private func startProvider(_ endpoint: SessionEndpoint) {
        let interval = max(2, Int(ProcessInfo.processInfo.environment[SessionSource.environmentPrefix + "_INTERVAL"] ?? "") ?? 5)
        let provider = ProviderClient(source: endpoint.source, interval: interval, host: endpoint.host)
        provider.onSnapshot = { [weak self, weak provider] snapshot, baseline in
            DispatchQueue.main.async {
                guard let self, let provider, self.providers[endpoint] === provider else { return }
                self.applyProvider(snapshot, baseline: baseline)
            }
        }
        provider.onFailure = { [weak self, weak provider] message in
            DispatchQueue.main.async {
                guard let self, let provider, self.providers[endpoint] === provider else { return }
                self.providerFailed(endpoint.source, message: message, host: endpoint.host)
            }
        }
        providers[endpoint] = provider
        provider.start()
    }

    func configureSSH(_ text: String) {
        guard sshEnabled, !stopped else { return }
        do {
            let hosts = try RemoteSessions.hosts(text)
            let removed = Set(sshHosts).subtracting(hosts)
            sshHosts = hosts
            defaults.set(hosts.joined(separator: "\n"), forKey: "Workspace.sshHosts")
            for endpoint in Array(providers.keys) where removed.contains(endpoint.host) {
                providers.removeValue(forKey: endpoint)?.stop()
            }
            for endpoint in Array(remoteHealth.keys) where removed.contains(endpoint.host) {
                remoteHealth.removeValue(forKey: endpoint); remoteErrors.removeValue(forKey: endpoint)
                providerSessions.removeValue(forKey: endpoint); providerAgents.removeValue(forKey: endpoint)
            }
            subagents = providerAgents.values.flatMap { $0 }
            let previous = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            applyRefresh(providerSessions.values.flatMap { $0 }.sorted(by: CodexSession.orderedBefore), previous: previous, full: false)
            for host in hosts {
                for source in [SessionSource.codex, .claude] {
                    let endpoint = SessionEndpoint(source: source, host: host)
                    guard providers[endpoint] == nil else { continue }
                    remoteHealth[endpoint] = .loading
                    if startsProviders { startProvider(endpoint) }
                }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    static func migratePreferences(_ defaults: UserDefaults, legacy supplied: [String: Any]? = nil) {
        guard !defaults.bool(forKey: "AgentControlCenter.importedCodexSessions") else { return }
        let legacy = supplied ?? defaults.persistentDomain(forName: "local.codex-sessions") ?? [:]
        for (key, value) in legacy where key.hasPrefix("CodexSessions.") && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: "AgentControlCenter.importedCodexSessions")
    }

    func stop() {
        stopped = true
        for request in freshRequests.values { request.complete(.failure(ProviderError("Agent monitoring stopped"))) }
        freshRequests.removeAll()
        providers.values.forEach { $0.stop() }
        providers.removeAll()
    }

    var providerSummary: String? {
        var messages = [SessionSource.codex, .claude].compactMap { source -> String? in
            switch providerHealth[source] {
            case .error: return "\(source.rawValue) is stale: \(providerErrors[source] ?? "refresh failed")"
            case .unavailable where providerSessions[SessionEndpoint(source: source)]?.isEmpty == false:
                return "\(source.rawValue) history is unavailable; showing stale sessions"
            case .loading: return "Loading \(source.rawValue) history…"
            default: return nil
            }
        }
        for endpoint in remoteHealth.keys.sorted(by: { $0.label < $1.label }) {
            if remoteHealth[endpoint] == .error {
                messages.append("\(endpoint.label) disconnected: \(remoteErrors[endpoint] ?? "connection failed")")
            } else if remoteHealth[endpoint] == .unavailable, providerSessions[endpoint]?.isEmpty == false {
                messages.append("\(endpoint.label) history is unavailable; showing stale sessions")
            }
        }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    func children(of root: CodexSession) -> [CodexSession] {
        subagents.filter { $0.source == root.source && $0.rootID == root.id }.sorted(by: CodexSession.orderedBefore)
    }

    var selected: CodexSession? {
        sessions.first { $0.id == selection }
    }

    func toggleInspector() {
        showInspector.toggle()
    }

    var filtered: [CodexSession] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sessions.filter { session in
            guard !needle.isEmpty else { return true }
            return [
                session.title,
                session.cwd,
                session.projectName,
                session.branch,
                session.model,
                session.id,
                session.lastRequest,
                session.sourceLabel,
            ].joined(separator: "\n").lowercased().contains(needle)
        }
    }

    var liveSessions: [CodexSession] {
        sessions.filter(\.isLive)
    }

    var attentionSessions: [CodexSession] {
        sessions.filter { $0.lifecycle.isAttention }
    }

    func isPinned(_ id: String) -> Bool {
        pinned.contains(id)
    }

    func togglePin(_ id: String) {
        if pinned.contains(id) { pinned.remove(id) } else { pinned.insert(id) }
        defaults.set(Array(pinned).sorted(), forKey: "CodexSessions.pinned")
        objectWillChange.send()
    }

    func refresh(full: Bool = false) {
        if full { loadTranscript(reset: true) }
        providers.values.forEach { $0.refresh() }
    }

    /// Confirm that both streams collected a snapshot after this request, not a cached timer result.
    func confirmFreshAgents(timeout: TimeInterval = 15, requestRefresh: ((String) -> Void)? = nil) async throws {
        let id = UUID().uuidString
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            freshRequests[id] = (Set([.codex, .claude]), { continuation.resume(with: $0) })
            if let requestRefresh { requestRefresh(id) }
            else { providers.filter { $0.key.host.isEmpty }.values.forEach { $0.refresh(requestID: id) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.freshRequests.removeValue(forKey: id)?.complete(.failure(ProviderError("Timed out verifying live agents. No protected action was performed.")))
            }
        }
    }

    func useGitStatuses(_ statuses: [String: GitStatus]) {
        if gitStatuses != statuses { gitStatuses = statuses }
    }

    func providerFailed(_ source: SessionSource, message: String, host: String = "") {
        applyProvider(ProviderSnapshot(source: source, health: .error, error: message, sessions: [], subagents: [], host: host), baseline: true)
    }

    // Until its host answers, a saved remote conversation may still exist.
    // A connection failure is retried and cannot establish that history is gone.
    func isSessionDiscoveryPending(_ id: String) -> Bool {
        remoteHealth.contains { endpoint, health in
            id.hasPrefix("ssh:\(endpoint.host):\(endpoint.source.executable):")
                && (health == .loading || health == .error)
        }
    }

    /// Assigning a published value redraws every view that reads the store, even when it is the same value.
    private func publish<Value: Equatable>(_ path: ReferenceWritableKeyPath<SessionStore, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    func applyProvider(_ snapshot: ProviderSnapshot, baseline: Bool) {
        guard !stopped else { return }
        let previous = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let endpoint = snapshot.endpoint
        let wasHealthy = (snapshot.host.isEmpty ? providerHealth[snapshot.source] : remoteHealth[endpoint]) == .ok
        if snapshot.host.isEmpty {
            publish(\.providerHealth[snapshot.source], snapshot.health)
            publish(\.providerErrors[snapshot.source], snapshot.error)
        } else {
            publish(\.remoteHealth[endpoint], snapshot.health)
            publish(\.remoteErrors[endpoint], snapshot.error)
        }
        if snapshot.health == .ok {
            if !baseline && wasHealthy {
                for session in snapshot.sessions {
                    if let old = previous[session.id], old.lifecycle != session.lifecycle {
                        notifyTransition(session, from: old.lifecycle, to: session.lifecycle)
                    }
                }
            }
            providerSessions[endpoint] = snapshot.sessions
            providerAgents[endpoint] = snapshot.subagents
        } else {
            // A failed or unavailable provider cannot turn its last good busy rows into completions.
            providerSessions[endpoint] = providerSessions[endpoint]?.map { var row = $0; row.stale = true; return row }
            providerAgents[endpoint] = providerAgents[endpoint]?.map { var row = $0; row.stale = true; return row }
        }
        publish(\.subagents, providerAgents.values.flatMap { $0 })
        let discovered = providerSessions.values.flatMap { $0 }.sorted(by: CodexSession.orderedBefore)
        applyRefresh(discovered, previous: previous, full: false)
        publish(\.isLoadingSessions, providerHealth.count < 2 || providerHealth.values.contains(.loading))
        refreshGit()
        for id in Array(freshRequests.keys) {
            guard snapshot.host.isEmpty, var request = freshRequests[id], request.remaining.contains(snapshot.source) else { continue }
            if snapshot.health == .error {
                freshRequests.removeValue(forKey: id)
                request.complete(.failure(ProviderError("Cannot verify live agents: \(snapshot.source.rawValue) is \(snapshot.health.rawValue). Refresh and try again.")))
            } else if snapshot.health.knowsAgents && snapshot.refreshIDs.contains(id) {
                request.remaining.remove(snapshot.source)
                if request.remaining.isEmpty {
                    freshRequests.removeValue(forKey: id)
                    request.complete(.success(()))
                } else { freshRequests[id] = request }
            }
        }
        if let request = archiveRequest, snapshot.host.isEmpty, snapshot.source == .codex,
           snapshot.health == .error || snapshot.refreshIDs.contains(request.requestID) {
            archiveRequest = nil
            guard snapshot.health == .ok, !baseline, let fresh = snapshot.sessions.first(where: { $0.id == request.id }),
                  fresh.canArchive, fresh.archived == request.archived, fresh.path == request.path else {
                errorMessage = "Archive cancelled: the session is active, changed, or could not be checked."
                return
            }
            do {
                _ = try CodexData.moveArchive(fresh, archive: !fresh.archived)
                refresh(full: true)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func setBrowserVisible(_ visible: Bool) {
        guard browserVisible != visible else { return }
        browserVisible = visible
        if visible { loadTranscript(reset: true, resuming: true) }
        else {
            leaveTranscript()
            transcriptGeneration &+= 1
            offsets.removeAll()
            clearTranscript()
        }
    }

    private func refreshGit() {
        guard managesGit, !gitRefreshPending else { return }
        gitRefreshPending = true
        let delay = max(0.2, 4 - Date().timeIntervalSince(lastGitRefresh))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            let directories = self.liveSessions.filter { !$0.isRemote }.map(\.cwd)
            DispatchQueue.global(qos: .utility).async {
                let git = GitStatus.snapshots(directories: directories)
                DispatchQueue.main.async {
                    if self.gitStatuses != git { self.gitStatuses = git }
                    self.lastGitRefresh = Date()
                    self.gitRefreshPending = false
                }
            }
        }
    }

    private func applyRefresh(
        _ discovered: [CodexSession],
        previous: [String: CodexSession],
        full: Bool
    ) {
        publish(\.sessions, discovered)

        let oldSelection = selection
        if let pendingSelection, discovered.contains(where: { $0.id == pendingSelection }) {
            selection = pendingSelection
            self.pendingSelection = nil
            showDashboard = false
            onChooseSession?(pendingSelection)
        } else if selection == nil, let first = discovered.first {
            selection = first.id
        }

        for session in discovered {
            let oldSize = lastSizes[session.id] ?? 0
            let newSize = session.stats.fileBytes
            let changed = newSize > oldSize
            if changed && session.id != selection {
                unread[session.id, default: 0] += max(1, session.stats.assistantMessages - (previous[session.id]?.stats.assistantMessages ?? 0))
            }
            lastSizes[session.id] = newSize


        }

        // Whether the transcript is another file now, or was rewritten rather than added to.
        func replaced(_ session: CodexSession) -> Bool {
            let old = previous[session.id]
            return old?.path != session.path || old?.fileIdentity != session.fileIdentity
                || session.stats.fileBytes < (old?.stats.fileBytes ?? 0)
                || (old?.fileModifiedNS != session.fileModifiedNS && old?.stats.fileBytes == session.stats.fileBytes)
        }
        leftTranscripts.removeAll { left in discovered.first { $0.id == left.id }.map(replaced) ?? true }

        if let selected {
            if full || replaced(selected) || selection != oldSelection {
                loadTranscript(reset: true)
            } else if previous[selected.id]?.updatedAt != selected.updatedAt || previous[selected.id]?.stats.fileBytes != selected.stats.fileBytes
                || (previous[selected.id]?.stale == true && !selected.stale) {
                loadTranscript(reset: false)
            }
        } else if !messages.isEmpty || !activity.isEmpty {
            clearTranscript()
        }
    }

    func choose(_ id: String?) {
        transcriptError = nil
        pendingSelection = nil
        leaveTranscript()
        selection = id
        if let id {
            unread[id] = 0
            showDashboard = false
        }
        loadTranscript(reset: true, resuming: true)
        if let id { onChooseSession?(id) }
    }

    func openSession(_ id: String) {
        onOpenWindow?()
        query = ""
        showDashboard = false
        guard sessions.contains(where: { $0.id == id }) else {
            pendingSelection = id
            refresh()
            return
        }
        pendingSelection = nil
        choose(id)
    }

    func handleDeepLink(_ url: URL) {
        guard acceptedSchemes.contains(url.scheme ?? "") else { return }
        guard url.host != "open" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        if url.host == "session", let id = parts.first {
            openSession(id)
        } else if parts.count >= 2, parts[0] == "session" {
            openSession(parts[1])
        } else if let host = url.host, host != "session" {
            openSession(host)
        }
    }

    func nextSession(delta: Int) {
        let rows = filtered
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection } ?? 0
        let next = (current + delta + rows.count) % rows.count
        choose(rows[next].id)
    }

    func resume(_ target: ResumeTarget = .ghostty) {
        guard let session = selected else { return }
        do {
            try launchResume(session, target: target)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func jump(_ session: CodexSession) {
        // The menu bar panel can't show an error, so one opens the window that does.
        func failed(_ error: Error) {
            onOpenWindow?()
            errorMessage = "Could not show “\(session.title.oneLine(limit: 80))”: \(error.localizedDescription)"
        }
        if session.isRemote {
            do { try openSSH(session) } catch { failed(error) }
            return
        }
        let root = sessions.first { $0.id == session.rootID }
        if session.clientType == "APP" || (session.isSubagent && root?.clientType == "APP") {
            openSession(session.isSubagent ? session.rootID : session.id)
            return
        }
        NotificationCenter.default.post(name: .agentJumpStarted, object: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try Shell.run(session.source.commandURL().path, ["--jump", session.nativeID], timeout: 15)
            } catch {
                DispatchQueue.main.async { failed(error) }
            }
        }
    }

    func jumpToLiveWorkspace() {
        if let session = selected, session.isLive { jump(session) }
    }

    func archiveSelected() {
        guard let session = selected, session.canArchive, providerHealth[.codex] == .ok else { return }
        let requestID = UUID().uuidString
        archiveRequest = (session.id, session.archived, session.path, requestID)
        providers[SessionEndpoint(source: .codex)]?.refresh(requestID: requestID)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.archiveRequest?.requestID == requestID else { return }
            self.archiveRequest = nil
            self.errorMessage = "Archive cancelled: the provider did not confirm that the session is inactive."
        }
    }

    func copySessionID() {
        guard let selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.nativeID, forType: .string)
    }

    func copyWorkingDirectory() {
        guard let selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.cwd, forType: .string)
    }

    func copyLastRequest() {
        guard let selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.lastRequest, forType: .string)
    }

    func revealRollout() {
        guard let selected else { return }
        NSWorkspace.shared.activateFileViewerSelecting([selected.path])
    }

    func openFolder() {
        guard let selected, !selected.isRemote else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: selected.cwd))
    }

    func openTerminal() {
        guard let selected else { return }
        if selected.isRemote {
            do { try openSSH(selected) } catch { errorMessage = error.localizedDescription }
            return
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        try? Shell.launch("/usr/bin/open", GhosttyLaunch.arguments(directory: selected.cwd, command: "exec \(quote(shell)) -i", shell: shell))
    }

    func clearTranscriptSearch() {
        isSearchingTranscript = false
        transcriptQuery = ""
    }

    var transcriptMatches: [TranscriptMessage] {
        let needle = SessionSearchText.fold(transcriptQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        messageTexts.removeLast(max(0, messageTexts.count - messages.count))
        return messages.enumerated().filter { index, message in
            if index == messageTexts.count { messageTexts.append(SessionSearchText([message.text])) }
            else if messageTexts[index].fields[0] != message.text { messageTexts[index] = SessionSearchText([message.text]) }
            return messageTexts[index].contains(needle)
        }.map(\.element)
    }

    /// Read further back. Records are only complete with what came before them, so this reads
    /// from the new start again; each step is four times longer, which keeps the repeats cheap.
    func loadEarlierMessages() {
        guard hasEarlierMessages, longerReading == nil else { return }
        transcriptWindow = transcriptQuery.isEmpty ? transcriptWindow * 4 : .max
        longerReading = []
        restartTranscript()
        loadTranscript(reset: false)
    }

    // Search covers the whole conversation, and a view needs a turn's start and enough to fill it.
    private func loadEarlierIfNeeded() {
        guard hasEarlierMessages, !transcriptQuery.isEmpty || messages.count < 30
                || !activity.contains(where: { $0.kind == .taskStarted }) else { return }
        loadEarlierMessages()
    }

    private func restartTranscript() {
        transcriptGeneration &+= 1
        transcriptActivity = TimelineBuilder()
        if let selection { offsets[selection] = nil }
    }

    /// Keeps what was read of the conversation shown, unless a longer reading of it is under way.
    private func leaveTranscript() {
        guard let id = transcriptID, let offset = offsets[id], longerReading == nil else { return }
        leftTranscripts.removeAll { $0.id == id }
        leftTranscripts.append(ReadTranscript(id: id, offset: offset, window: transcriptWindow, start: transcriptStart,
                                              messages: messages, activity: transcriptActivity))
        if leftTranscripts.count > 5 { leftTranscripts.removeFirst() }
    }

    private func resumeTranscript(_ id: String) {
        guard let index = leftTranscripts.firstIndex(where: { $0.id == id }) else { return }
        let left = leftTranscripts.remove(at: index)
        transcriptID = id
        offsets[id] = left.offset
        transcriptWindow = left.window
        transcriptStart = left.start
        transcriptActivity = left.activity
        messages = left.messages
        activity = left.activity.events
        publish(\.hasEarlierMessages, left.start > 0)
    }

    private func loadTranscript(reset: Bool, resuming: Bool = false) {
        guard browserVisible else { return }
        guard let session = selected else {
            transcriptGeneration &+= 1
            transcriptReloadPending = false
            clearTranscript()
            return
        }
        if reset {
            clearTranscript()
            restartTranscript()
            if resuming { resumeTranscript(session.id) }
        }
        if isLoadingTranscript {
            transcriptReloadPending = true
            return
        }
        isLoadingTranscript = true
        let generation = transcriptGeneration
        let sessionID = session.id
        let path = session.path
        let known = offsets[sessionID]
        let window = session.isRemote ? .max : transcriptWindow
        let previousActivity = transcriptActivity
        let read: (Result<RemoteTranscriptUpdate, Error>) -> Void = { [weak self] result in
            DispatchQueue.global(qos: .userInitiated).async {
            let update = try? result.get()
            var builder = previousActivity
            let offset = known ?? CodexData.tailOffset(path, bytes: window)
            let start = update?.reset == true ? 0 : offset
            let chunk = update == nil ? TranscriptChunk(messages: [], nextOffset: offset) : (session.source == .claude
                ? ClaudeData.readTranscript(path, from: start, activity: &builder)
                : CodexData.readTranscript(path, from: start, activity: &builder))
            let updatedActivity = builder
            DispatchQueue.main.async {
                guard let self else { return }
                self.isLoadingTranscript = false
                if self.selected?.id == sessionID && self.transcriptGeneration == generation {
                    if case .failure(let error) = result { self.transcriptError = error.localizedDescription }
                    else { self.transcriptError = nil }
                    let hasMore = chunk.hasMore || update?.hasMore == true
                    let restarted = chunk.didReset || update?.reset == true
                    if known == nil || restarted { self.transcriptStart = restarted ? 0 : offset }
                    if restarted { self.longerReading = nil }
                    var newActivity = restarted || updatedActivity.revision != self.transcriptActivity.revision
                    self.transcriptActivity = updatedActivity
                    if self.longerReading != nil {
                        self.longerReading?.append(contentsOf: chunk.messages)
                        newActivity = !hasMore
                        if !hasMore, let longer = self.longerReading {
                            self.messages = longer
                            self.longerReading = nil
                        }
                    } else if restarted {
                        self.messages = chunk.messages
                    } else if !chunk.messages.isEmpty {
                        self.messages.append(contentsOf: chunk.messages)
                    }
                    if newActivity {
                        self.activity = updatedActivity.events
                        self.activityRevision += 1
                    }
                    self.offsets[sessionID] = chunk.nextOffset
                    self.transcriptID = sessionID
                    self.unread[sessionID] = 0
                    if hasMore { self.transcriptReloadPending = true }
                    else {
                        self.publish(\.hasEarlierMessages, self.transcriptStart > 0)
                        self.loadEarlierIfNeeded()
                    }
                }
                guard self.transcriptReloadPending else { return }
                self.transcriptReloadPending = false
                self.loadTranscript(reset: false)
            }
            }
        }
        if session.isRemote, let provider = providers[session.endpoint] {
            provider.syncTranscript(session, complete: read)
        } else if session.isRemote { read(.failure(ProviderError("\(session.sshHost) is disconnected"))) }
        else { read(.success(RemoteTranscriptUpdate())) }
    }

    private func clearTranscript() {
        transcriptWindow = transcriptQuery.isEmpty ? Self.transcriptTail : .max
        longerReading = nil
        transcriptID = nil
        publish(\.hasEarlierMessages, false)
        messages = []
        transcriptActivity = TimelineBuilder()
        activity = []
        activityRevision += 1
    }

    private func notifyTransition(_ session: CodexSession, from old: SessionLifecycle, to new: SessionLifecycle) {
        guard defaults.bool(forKey: "CodexSessions.notifications") else { return }
        let title: String
        switch new {
        case .waiting: title = "\(session.source.rawValue) needs input"
        case .interrupted: title = "\(session.source.rawValue) session interrupted"
        case .closed where old == .busy, .idle where old == .busy: title = "\(session.source.rawValue) finished"
        default: return
        }
        if let onNotify { onNotify(session, title) }
        else { NotificationManager.shared.send(title: title, body: session.title, sessionID: session.id) }
    }

    private func openSSH(_ session: CodexSession, resume: Bool = false) throws {
        let command = try RemoteSessions.terminalCommand(session, resume: resume)
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        try Shell.launch("/usr/bin/open", GhosttyLaunch.arguments(directory: NSHomeDirectory(), command: command, shell: shell))
    }

    private func launchResume(_ session: CodexSession, target: ResumeTarget) throws {
        if session.isRemote { try openSSH(session, resume: true); return }
        guard UUID(uuidString: session.nativeID) != nil else {
            throw NSError(domain: "CodexSessions", code: 2, userInfo: [NSLocalizedDescriptionKey: "Session ID is not a valid UUID."])
        }
        guard FileManager.default.fileExists(atPath: session.cwd) else {
            throw NSError(domain: "CodexSessions", code: 3, userInfo: [NSLocalizedDescriptionKey: "Working directory is unavailable: \(session.cwd)"])
        }
        guard let executable = Shell.executable(session.source.executable) else {
            throw NSError(domain: "CodexSessions", code: 4, userInfo: [NSLocalizedDescriptionKey: "\(session.source.executable) is not installed or not on PATH."])
        }

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let command = (session.source == .claude ? ["/usr/bin/env", "CLAUDE_CONFIG_DIR=" + ClaudeData.home.path] : []) + [executable] + session.resumeArguments
        let resume = "exec " + command.map(quote).joined(separator: " ")

        switch target {
        case .ghostty:
            try Shell.launch("/usr/bin/open", GhosttyLaunch.arguments(directory: session.cwd, command: resume, shell: shell))
        case .tmux:
            guard let tmux = Shell.executable("tmux") else {
                throw NSError(domain: "CodexSessions", code: 5, userInfo: [NSLocalizedDescriptionKey: "tmux is not installed."])
            }
            let name = session.source.executable + "-" + String(session.nativeID.prefix(8))
            let command = [
                quote(tmux), "new-session", "-A", "-s", quote(name),
                "-c", quote(session.cwd), quote(shell), "-lc", quote(resume)
            ].joined(separator: " ")
            try Shell.launch("/usr/bin/open", GhosttyLaunch.arguments(directory: session.cwd, command: "exec \(command)", shell: shell))
        case .herdr:
            guard let herdr = Shell.executable("herdr") else {
                throw NSError(domain: "CodexSessions", code: 6, userInfo: [NSLocalizedDescriptionKey: "Herdr is not installed."])
            }
            // A new Herdr workspace answers with JSON that names its pane, which then runs the session.
            let create = [quote(herdr), "workspace", "create", "--cwd", quote(session.cwd), "--focus"].joined(separator: " ")
            let script = """
            pane=$(\(create) | /usr/bin/grep -o '"pane_id":"[^"]*"' | /usr/bin/head -n 1 | /usr/bin/cut -d '"' -f 4)
            [ -n "$pane" ] && exec \(quote(herdr)) pane run "$pane" \(quote(command.map(quote).joined(separator: " ")))
            """
            try Shell.launch("/bin/sh", ["-c", script])
        }
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    var onSession: ((String) -> Void)?

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func send(title: String, body: String, sessionID: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = UserDefaults.standard.object(forKey: "CodexSessions.notificationSound") == nil || UserDefaults.standard.bool(forKey: "CodexSessions.notificationSound") ? .default : nil
        content.userInfo = ["sessionID": sessionID]
        let request = UNNotificationRequest(
            identifier: "codex-session-\(sessionID)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let id = response.notification.request.content.userInfo["sessionID"] as? String {
            onSession?(id)
        }
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
