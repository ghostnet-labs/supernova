#!/usr/bin/env bash
# setup-test: GitHub Activity menu bar app
# Offline checks for the gh-activity-bar command and the app's event parsing.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
COMMAND="$REPO_DIR/dotfiles/.bin/gh-activity-bar"
APP_SOURCE="$REPO_DIR/apps/gh-activity-bar/GhActivityBar.swift"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gh-activity-bar-test.XXXXXX")"

cleanup() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/assert.sh"

help_output="$("$COMMAND" --help)" || fail_test "--help failed"
remaining="$help_output"
for section in "Usage:" "Description:" "Options:" "Examples:" "Environment:"; do
  [[ "$remaining" == *"$section"* ]] || fail_test "help is missing or misorders $section"
  remaining="${remaining#*"$section"}"
done

expect_usage_error() {
  local expected="$1" output status=0
  shift
  output="$("$COMMAND" "$@" 2>&1)" || status=$?
  [[ "$status" == 2 ]] || fail_test "gh-activity-bar $* returned $status"
  assert_contains "$output" "$expected"
}
expect_usage_error "unknown option: --unknown" --unknown
expect_usage_error "--root needs a directory" --root
expect_usage_error "Clone directory not found:" --root "$TMP_ROOT/missing"
expect_usage_error "unknown option: --org" --org
expect_usage_error "wrong number of arguments" --install --start

# The app is macOS only; Linux Swift cannot typecheck AppKit code, and
# gh-activity-bar refuses to run off macOS.
if [[ "$(uname -s)" != Darwin ]] || ! command -v swiftc >/dev/null 2>&1; then
  printf '[SKIP] app checks need macOS and swiftc\n'
  exit 0
fi

# Build the app's code without its @main entry point, plus a small driver that
# prints how it reads fixture events, so the parsing is checked offline.
# Match the installed release build: the repository task-group regression
# only reproduces with optimization enabled.
sed '/^@main$/d' "$APP_SOURCE" >"$TMP_ROOT/App.swift"
printf '%s\n' 'import AppKit
import Combine

final class EventPages: URLProtocol {
    typealias Reply = (status: Int, headers: [String: String], data: Data)
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Reply)?
    private static var requests: [URLRequest] = []
    static var count: Int { lock.withLock { requests.count } }
    static var anonymousCount: Int {
        lock.withLock { requests.filter { $0.value(forHTTPHeaderField: "Authorization") == nil }.count }
    }
    static func stub(_ handler: @escaping (URLRequest) -> Reply) {
        lock.withLock { self.handler = handler; requests = [] }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock { Self.requests.append(request); return Self.handler?(request) }
        if let reply { finish(reply); return }
        preconditionFailure("Unexpected network request: \(request.url!)")
    }
    private func finish(_ reply: Reply) {
        // Status 0 stands for no network.
        if reply.status == 0 { client!.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let finalURL = reply.headers["Test-Redirect"].flatMap(URL.init(string:)) ?? request.url!
        let response = HTTPURLResponse(url: finalURL, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: reply.data)
        client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension Data {
    // URLSession hands a request body to URLProtocol as a stream.
    init(reading stream: InputStream) {
        self.init()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { append(buffer, count: count) }
    }
}

/// GitHub'"'"'s answers about the PRs of one repository. It lists them by `place`, a time that some comments leave behind.
final class PullServer: @unchecked Sendable {
    struct Pull { var title = "Fixture", draft = false, updated = 0, place = 0 }
    private(set) var pulls: [Int: Pull] = [:]
    private var clock = 0
    var avatar = "old", isDown = false

    func change(_ numbers: some Sequence<Int>, moves: Bool = true, _ edit: (inout Pull) -> Void = { _ in }) {
        for number in numbers {
            clock += 1
            var pull = pulls[number] ?? Pull()
            pull.updated = clock
            if moves { pull.place = clock }
            edit(&pull)
            pulls[number] = pull
        }
    }
    func editWithinSameSecond(_ number: Int, title: String) { pulls[number]!.title = title }
    func close(_ numbers: some Sequence<Int>) { numbers.forEach { pulls[$0] = nil } }

    private var listed: [Int] { pulls.keys.sorted { pulls[$0]!.place > pulls[$1]!.place } }
    private func time(_ pull: Pull) -> String { Date(timeIntervalSince1970: 1_790_000_000 + Double(pull.updated)).ISO8601Format() }
    /// What the app must show.
    var rows: [String] {
        listed.prefix(1_000).sorted { pulls[$0]!.updated > pulls[$1]!.updated }.map {
            "\($0) \(pulls[$0]!.title) \(pulls[$0]!.draft) \(time(pulls[$0]!)) \(avatar)"
        }
    }
    static func rows(_ pulls: [OpenPullRequest]) -> [String] {
        pulls.map(\.event).map {
            "\($0.pullNumber!) \($0.title!) \($0.pullState == .draft) \($0.createdAt.ISO8601Format()) \($0.avatarURL!.lastPathComponent)"
        }
    }

    private func node(_ number: Int, brief: Bool = false) -> Any {
        guard let pull = pulls[number] else { return NSNull() }
        if brief { return ["number": number, "updated_at": time(pull)] }
        return ["state": "OPEN", "number": number, "title": pull.title, "draft": pull.draft, "updated_at": time(pull),
                "html_url": "https://github.com/acme/rocket/pull/\(number)",
                "user": ["login": "alice", "avatar_url": "https://avatars.example.com/\(avatar)"]]
    }
    func answer(_ request: URLRequest) -> EventPages.Reply {
        guard request.url!.path == "/graphql" else { return (200, [:], Data("[]".utf8)) }
        if isDown { return (502, [:], Data("{}".utf8)) }
        let sent = try! JSONSerialization.jsonObject(with: Data(reading: request.httpBodyStream!)) as! [String: Any]
        let query = sent["query"] as! String
        var repository: [String: Any] = [:]
        for match in query.matches(of: #/(\w+): pullRequest\(number: (\d+)\)/#) { repository[String(match.1)] = node(Int(match.2)!) }
        for match in query.matches(of: #/(?:(\w+): )?pullRequests\(states: OPEN, first: 100(?:, after: "(\d+)")?,/#) {
            let rest = listed.filter { pulls[$0]!.place < match.2.flatMap { Int($0) } ?? .max }, page = rest.prefix(100)
            repository[match.1.map(String.init) ?? "pullRequests"] = ["totalCount": pulls.count, "nodes": page.map { node($0, brief: match.1 != nil) },
                "pageInfo": ["hasNextPage": rest.count > 100, "startCursor": page.first.map { "\(pulls[$0]!.place)" } as Any,
                             "endCursor": page.last.map { "\(pulls[$0]!.place)" } as Any]]
        }
        return (200, [:], try! JSONSerialization.data(withJSONObject: ["data": ["repository": repository]]))
    }
}

@main
struct Check {
    static func main() async throws {
        URLProtocol.registerClass(EventPages.self)
        defer { URLProtocol.unregisterClass(EventPages.self) }
        try await checkRepositories()
        try await checkFeeds()
        try await checkPullChanges()
        try await checkPolling()
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let array = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        // PR titles come from a search, and PR comments borrow branches, as the app fills them.
        let titles = GitHubClient.titles(fromSearch: try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        print("titles:" + titles.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))
        let parsed = array.map(ActivityEvent.init(json:))
        var filled = ActivityModel.filled(parsed.compactMap { $0 }, titles: titles).makeIterator()
        for json in parsed {
            guard json != nil, let event = filled.next() else { print("unparsed"); continue }
            let symbols = [event.symbol, event.refSymbol, "repo"]
                .allSatisfy { Octicons.image($0) != nil } ? "symbols" : "missing-symbol"
            print([event.actor, event.repoName, event.headline, event.ref ?? "-", event.url.absoluteString,
                   event.actorURL.absoluteString, event.isBot ? "bot" : "person", symbols].joined(separator: "|"))
        }
        for title in ["[https://bugs.example.com/1][fix] Restore X", "[None][feat]: Add Y", "[only]", "Plain [not a prefix]"] {
            print("untagged:\(title)=\(ActivityEvent.untagged(title))")
        }
        // The PR tab must include drafts and exclude closed PRs and issues.
        func searchPull(_ number: Int, draft: Bool) -> [String: Any] {
            ["state": "open", "pull_request": [:], "number": number, "draft": draft,
             "title": "[fix] Retry uploads", "repository_url": "https://api.github.com/repos/acme/rocket",
             "html_url": "https://github.com/acme/rocket/pull/\(number)",
             "updated_at": "2026-10-04T12:00:00Z", "user": ["login": "alice"]]
        }
        var closed = searchPull(3, draft: false)
        closed["state"] = "closed"
        var issue = searchPull(4, draft: false)
        issue.removeValue(forKey: "pull_request")
        let search = try JSONSerialization.data(withJSONObject: ["total_count": 2, "incomplete_results": true,
            "items": [searchPull(1, draft: false), searchPull(2, draft: true), closed, issue]])
        let pulls = try PullSearchResult(data: search)
        precondition(pulls.total == 2 && pulls.incomplete && pulls.pulls.count == 2)
        precondition(pulls.pulls.map { $0.event.pullState } == [.open, .draft])
        precondition(pulls.pulls.map { $0.event.pullNumber } == [1, 2])
        precondition(pulls.pulls.allSatisfy { $0.event.badgeAction.isEmpty })
        precondition(OpenPullRequest(json: [:]) == nil)
        // Historical states must not be guessed from incomplete event data.
        for (action, pull, expected) in [
            ("opened", ["draft": false], PullState.open),
            ("opened", ["draft": true], .draft),
            ("closed", ["merged": true], .merged),
            ("closed", ["merged": false], .closed),
            ("merged", [:], .merged),
            ("converted_to_draft", ["draft": false], .draft),
            ("ready_for_review", ["draft": true], .open),
            ("enqueued", [:], .queued)
        ] {
            precondition(PullState.recorded(action: action, pull: pull) == expected)
            precondition(Octicons.image(expected.symbol)?.size == NSSize(width: 16, height: 16))
        }
        precondition(PullState.recorded(action: "opened", pull: nil) == nil)
        precondition(PullState.recorded(action: "closed", pull: [:]) == nil)
        precondition(PullState.recorded(action: "labeled", pull: nil) == nil)
        // Exercise actual event mapping as well as the status resolver.
        func fixture(_ type: String, _ payload: [String: Any]) -> ActivityEvent {
            ActivityEvent(json: ["id": "fixture", "type": type, "created_at": "2026-10-04T12:00:00Z",
                "actor": ["login": "alice"], "repo": ["name": "acme/rocket"], "payload": payload])!
        }
        for (type, payload, icon, tone) in [
            ("PushEvent", [:], "repo-push", SymbolTone.neutral),
            ("ForkEvent", [:], "repo-forked", .neutral),
            ("CreateEvent", ["ref_type": "branch"], "git-branch", .neutral),
            ("DeleteEvent", ["ref_type": "tag"], "tag", .neutral),
            ("ReleaseEvent", ["action": "published"], "tag", .neutral),
            ("WatchEvent", [:], "star", .neutral),
            ("PullRequestReviewEvent", ["review": ["state": "approved"]], "check", .success),
            ("PullRequestReviewEvent", ["review": ["state": "changes_requested"]], "x", .danger),
            ("IssuesEvent", ["action": "reopened"], "issue-reopened", .success),
            ("IssuesEvent", ["action": "closed"], "issue-closed", .done),
            ("IssuesEvent", ["action": "closed", "issue": ["state_reason": "not_planned"]], "skip", .neutral)
        ] {
            let event = fixture(type, payload)
            precondition(event.symbol == icon && event.symbolTone == tone)
            precondition(Octicons.image(icon) != nil)
        }
        // Regression: protobufs PR #3 credits its author in the org event,
        // but the PR record and timeline credit github-actions[bot].
        var merge = fixture("PullRequestEvent", ["action": "merged", "number": 3])
        precondition(merge.actor == "alice" && merge.actorLabel == "Merge actor unavailable")
        let pr = Data(#"{"merged":true,"merged_at":"2026-10-04T12:00:00Z","merged_by":{"login":"github-actions[bot]","type":"Bot","html_url":"https://github.com/apps/github-actions","avatar_url":"https://avatars.githubusercontent.com/in/15368?v=4"}}"#.utf8)
        let merger = MergeActor.verified(fromPR: pr, eventDate: merge.createdAt)!
        merge.apply(merger: merger)
        precondition(merge.actorLabel == "github-actions[bot]" && merge.isBot && merge.mergeActorVerified)
        precondition(merge.actorURL.absoluteString == "https://github.com/apps/github-actions")
        precondition(merge.avatarURL?.absoluteString == "https://avatars.githubusercontent.com/in/15368?v=4")
        precondition(MergeActor.verified(fromPR: pr, eventDate: merge.createdAt.addingTimeInterval(60)) == nil)
        precondition(MergeActor.verified(fromPR: Data("{}".utf8), eventDate: merge.createdAt) == nil)
        precondition(fixture("PullRequestEvent", ["action": "opened"]).actorLabel == "alice")
        precondition(fixture("PullRequestEvent", ["action": "merged"]).pullState == .merged)
        precondition(fixture("PullRequestEvent", ["action": "closed"]).pullState == nil)
        // Each gesture is a list of (phase, finger dx, dy) scroll events.
        let gestures: [(String, [(NSEvent.Phase, CGFloat, CGFloat)])] = [
            ("left", [(.began, -5, 0), (.changed, -20, 2), (.changed, -20, 1), (.changed, -30, 0)]),
            ("right", [(.began, 10, 0), (.changed, 35, -3)]),
            ("vertical", [(.began, 0, 10), (.changed, -5, 40)]),
            ("diagonal", [(.began, -25, 15), (.changed, -20, 10)]),
            ("short", [(.began, -10, 0), (.changed, -20, 0), (.ended, -30, 0)]),
            ("momentum", [([], -80, 0)]),
        ]
        for (name, events) in gestures {
            var tracker = SwipeTracker()
            let tabs = events.compactMap { tracker.track(phase: $0.0, fingerDX: $0.1, dy: $0.2)?.rawValue }
            print("swipe:\(name)=\(tabs.joined(separator: ","))")
        }
    }
}

func checkRepositories() async throws {
    for remote in ["https://github.com/acme/rocket.git", "git@github.com:acme/rocket.git",
                   "ssh://git@github.com/acme/rocket", "https://github.com/acme/rocket/"] {
        precondition(LocalRepositories.name(remote: remote) == "acme/rocket")
    }
    precondition(LocalRepositories.name(remote: "git@work:acme/rocket.git", resolveHost: { _ in "github.com" }) == "acme/rocket")
    for remote in ["git@gitlab.com:acme/rocket.git", "/tmp/rocket", "file:///tmp/repo",
                   "https://github.com/acme", "https://github.com/acme/repo/extra", "https://github.com.evil/acme/repo"] {
        precondition(LocalRepositories.name(remote: remote) == nil)
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0, "Git fixture failed: \(arguments)")
    }
    let clone = root.appendingPathComponent("clone with spaces").path
    try git(["init", clone])
    try git(["-C", clone, "remote", "add", "origin", "git@github.com:acme/rocket.git"])
    try git(["-C", clone, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false",
             "commit", "--allow-empty", "-m", "fixture"])
    try git(["-C", clone, "worktree", "add", "-b", "fixture", root.appendingPathComponent("worktree").path])
    let duplicate = root.appendingPathComponent("duplicate").path
    try git(["init", duplicate])
    try git(["-C", duplicate, "remote", "add", "origin", "https://github.com/ACME/ROCKET.git"])
    let bare = root.appendingPathComponent("bare.git").path
    try git(["init", "--bare", bare])
    try git(["-C", bare, "remote", "add", "origin", "https://github.com/acme/bare.git"])
    let other = root.appendingPathComponent("other").path
    try git(["init", other])
    try git(["-C", other, "remote", "add", "origin", "git@gitlab.com:acme/unrelated.git"])
    let nested = root.appendingPathComponent("folder/nested").path
    try git(["init", nested])
    try git(["-C", nested, "remote", "add", "origin", "https://github.com/acme/not-direct.git"])
    let repositories = try await LocalRepositories.scan(root: root.path)
    let repos = repositories.map { $0.name.lowercased() }
    precondition(repos == ["acme/bare", "acme/rocket"], "Deduplicate clones and worktrees: \(repos)")
    let rocket = repositories.first { $0.name.lowercased() == "acme/rocket" }!
    precondition(Set(rocket.checkouts.map(\.path)) == Set([clone, duplicate, root.appendingPathComponent("worktree").path]),
                 "Finder must retain every checkout, including spaces and linked worktrees")
    precondition(repositories.first { $0.name == "acme/bare" }?.checkouts.map(\.path) == [bare])
    try FileManager.default.removeItem(atPath: bare)
    let rescanned = try await LocalRepositories.scan(root: root.path)
    precondition(rescanned.count == 1, "Deleted clones must leave the feed scope")
    try await checkBackgroundPulls(root: root.path)
    do { _ = try await LocalRepositories.scan(root: root.appendingPathComponent("missing").path); preconditionFailure() }
    catch { /* An unreadable root is an error, not a successful empty scan. */ }
}

@MainActor
func checkBackgroundPulls(root: String) async throws {
    // A full path keeps the settings in the folder of this test, not in ~/Library/Preferences.
    let suite = root + "/settings"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    func stub(number: Int, feedStatus: Int = 200) {
        EventPages.stub { request in
            if request.url!.path.hasSuffix("/events") {
                return (feedStatus, [:], Data((feedStatus == 200 ? "[]" : "{}").utf8))
            }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(request.url!.path == "/search/issues")
            precondition(query.first { $0.name == "q" }!.value!.contains("is:open"))
            let item: [String: Any] = ["state": "open", "pull_request": [:], "number": number,
                "title": "Background PR", "repository_url": "https://api.github.com/repos/acme/rocket",
                "html_url": "https://github.com/acme/rocket/pull/\(number)", "updated_at": "2026-10-04T12:00:00Z"]
            return (200, [:], try! JSONSerialization.data(withJSONObject: ["total_count": 1, "items": [item]]))
        }
    }
    func settled(_ model: ActivityModel) async throws {
        for _ in 0..<500 {
            if !model.isRefreshing && !model.isRefreshingPulls { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Background refresh did not finish")
    }
    var now = Date()
    stub(number: 1)
    // Construct only the model: no panel or PR tab is opened yet.
    let model = ActivityModel(repositoryRoot: root, defaults: defaults,
                              client: GitHubClient(token: { _ in nil }), now: { now })
    try await settled(model)
    precondition(model.fetchedAt != nil && model.pulls.map { $0.event.pullNumber } == [1] && EventPages.count == 2, "Startup must load both lists")
    model.pullsAreSelected = true
    model.panelIsOpen = true
    model.panelIsOpen = false; model.panelIsOpen = true
    model.pullsAreSelected = false; model.pullsAreSelected = true
    model.refresh()
    now = now.addingTimeInterval(899)
    model.refresh()
    precondition(!model.isRefreshing && !model.isRefreshingPulls && EventPages.count == 2, "Opening again must respect the shared cooldown")
    now = now.addingTimeInterval(1)
    stub(number: 2)
    model.refresh()
    try await settled(model)
    precondition(model.pulls.map { $0.event.pullNumber } == [2] && EventPages.count == 2, "A PRs tab left open must refresh with each cycle")
    now = now.addingTimeInterval(900)
    stub(number: 3, feedStatus: 500)
    model.panelIsOpen = false
    model.refresh()
    try await settled(model)
    precondition(model.pulls.map { $0.event.pullNumber } == [2] && EventPages.count == 1, "A closed panel must not refresh PRs with each cycle")
    model.panelIsOpen = true
    try await settled(model)
    precondition(model.feedError != nil && model.pullsError == nil)
    precondition(model.pulls.map { $0.event.pullNumber } == [3] && EventPages.count == 2,
                 "A failed activity feed must not prevent the PR refresh")
    model.panelIsOpen = false
    now = now.addingTimeInterval(59)
    model.panelIsOpen = true
    precondition(!model.isRefreshing && !model.isRefreshingPulls, "Opening again within a minute must not check again")
    model.panelIsOpen = false
    now = now.addingTimeInterval(1)
    stub(number: 4)
    model.panelIsOpen = true
    try await settled(model)
    precondition(model.feedError == nil && model.pulls.map { $0.event.pullNumber } == [4] && EventPages.count == 2,
                 "Opening the panel must refresh what is over a minute old")
    model.panelIsOpen = false
    now = now.addingTimeInterval(3_600)
    stub(number: 5)
    model.refresh()
    try await settled(model)
    precondition(model.pulls.map { $0.event.pullNumber } == [5] && EventPages.count == 2, "A closed panel must refresh PRs once an hour")

    // With a login, so without searches, a closed panel refreshes PRs with each cycle.
    let server = PullServer()
    server.change([9, 1])
    EventPages.stub(server.answer)
    let listing = ActivityModel(repositoryRoot: root, defaults: defaults, client: GitHubClient(token: { _ in "fixture" }), now: { now })
    try await settled(listing)
    var lists: [[Int?]] = []
    let updates = listing.$pulls.dropFirst().sink { lists.append($0.map { $0.event.pullNumber }) }
    server.change([2])
    server.close([1])
    now = now.addingTimeInterval(900)
    listing.refresh()
    try await settled(listing)
    precondition(lists == [[2, 1, 9], [2, 9]], "New PRs must join the last list at once, then the full list replaces it: \(lists)")
    server.isDown = true
    server.change([3])
    now = now.addingTimeInterval(900)
    listing.refresh()
    try await settled(listing)
    precondition(lists.count == 2 && listing.pullsError?.localizedDescription.contains("HTTP 502") == true, "A failed refresh must keep the list and say why")
    server.isDown = false
    now = now.addingTimeInterval(900)
    listing.refresh()
    try await settled(listing)
    updates.cancel()
    precondition(PullServer.rows(listing.pulls) == server.rows && listing.pullsError == nil, "The next refresh must catch up")

    EventPages.stub { request in
        guard request.url!.path.hasSuffix("/events") else { return (200, [:], Data(#"{"total_count":0,"items":[]}"#.utf8)) }
        return (200, [:], Data(#"""
        [{"id":"1","type":"PullRequestEvent","created_at":"2026-10-02T12:00:00Z","actor":{"login":"bob"},"repo":{"name":"acme/rocket"},
          "payload":{"action":"opened","number":7,"pull_request":{"number":7,"title":"Retry uploads","draft":false,"state":"open","head":{"ref":"fix/retry"},"base":{"ref":"main"}}}}]
        """#.utf8))
    }
    let savedURL = URL(fileURLWithPath: root).appendingPathComponent(".saved/activity.json")
    func launch(_ folder: String) -> ActivityModel {
        ActivityModel(repositoryRoot: folder, defaults: defaults, client: GitHubClient(token: { _ in nil }), now: { now }, savedURL: savedURL)
    }
    let first = launch(root)
    precondition(first.events.isEmpty)
    try await settled(first)
    let next = launch(root), elsewhere = launch(root + "/folder")
    precondition(first.events.count == 1 && next.events.map(\.headline) == first.events.map(\.headline)
                 && next.events.map(\.ref) == first.events.map(\.ref) && next.repos == first.repos && next.fetchedAt == first.fetchedAt,
                 "A launch must show the last feed at once")
    precondition(elsewhere.events.isEmpty && elsewhere.fetchedAt == nil, "Another clone folder must not show the feed of this one")
    try await settled(next)
    try await settled(elsewhere)

    // Hidden bots must not take the 50 places of the feed from people.
    let events: [[String: Any]] = (0..<70).map { index in
        ["id": "\(index)", "type": "PushEvent", "created_at": Date(timeIntervalSince1970: 1_800_000_000 - Double(index)).ISO8601Format(),
         "actor": ["login": index < 50 ? "helper[bot]" : "alice"], "repo": ["name": "acme/rocket"], "payload": [:]]
    }
    EventPages.stub { request in
        guard request.url!.path.hasSuffix("/events") else { return (200, [:], Data(#"{"total_count":0,"items":[]}"#.utf8)) }
        return (200, [:], try! JSONSerialization.data(withJSONObject: events))
    }
    defaults.set(true, forKey: "hideBots")
    let busy = launch(root)
    try await settled(busy)
    for _ in 0..<2 {
        precondition(busy.visibleEvents.map(\.actor) == Array(repeating: "alice", count: 20) && busy.newCount == 20 && busy.events.count == 50,
                     "People below 50 newer bot events must show, and count as new: \(busy.visibleEvents.count), \(busy.newCount)")
        busy.hideBots = false
        precondition(busy.visibleEvents.map(\.id) == busy.events.map(\.id) && busy.newCount == 50, "Showing bots must take effect at once")
        busy.hideBots = true
    }
    busy.markSeen()
    precondition(busy.newCount == 0 && EventPages.count == 2, "Seen events are not new, and the setting needs no request")

    // Without a login, GitHub answers for a private repository as if there were none.
    EventPages.stub { ($0.url!.path == "/search/issues" ? 422 : 404, [:], Data("{}".utf8)) }
    let signedOut = launch(root)
    try await settled(signedOut)
    for error in [signedOut.feedError, signedOut.pullsError] {
        precondition(error?.localizedDescription == "acme/rocket: gh isn'"'"'t signed in; run gh auth login", "Say what to do without a login: \(error as Any)")
    }

    // A refresh without a network is repeated when it comes back, also when that is while the refresh runs.
    var requests = 0, failures = 2, reply = 200
    EventPages.stub { request in
        requests += 1
        if requests <= failures { return (0, [:], Data()) }
        return (reply, ["X-RateLimit-Remaining": reply == 403 ? "0" : "9"],
                Data((request.url!.path.hasSuffix("/events") ? "[]" : #"{"total_count":0,"items":[]}"#).utf8))
    }
    /// Waits for what the network'"'"'s return starts, and longer than it takes to start.
    func returned(_ model: ActivityModel, requests expected: Int, _ message: String) async throws {
        model.networkIsBack()
        for _ in 0..<500 where EventPages.count < expected { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        try await settled(model)
        precondition(EventPages.count == expected, "\(message): \(EventPages.count) requests, not \(expected)")
    }
    now = now.addingTimeInterval(3_600)
    let away = ActivityModel(repositoryRoot: root, defaults: defaults, client: GitHubClient(now: { now }, token: { _ in nil }), now: { now })
    try await returned(away, requests: 4, "Repeat a refresh that began without the network")
    precondition(away.fetchedAt != nil && away.feedError == nil && away.pullsError == nil)
    try await returned(away, requests: 4, "Repeat nothing that worked")
    now = now.addingTimeInterval(3_600)
    failures = 8
    away.refresh()
    try await settled(away)
    precondition(EventPages.count == 6 && away.feedError != nil && away.pullsError != nil)
    try await returned(away, requests: 8, "Repeat a failed refresh once, whatever its age")
    try await returned(away, requests: 10, "Repeat it again at the next return")
    precondition(away.feedError == nil && away.pullsError == nil)
    for refusal in [500, 403] {
        now = now.addingTimeInterval(3_600)
        reply = refusal
        away.refresh()
        try await settled(away)
        precondition(away.feedError != nil)
        try await returned(away, requests: EventPages.count, "Repeat nothing that GitHub answered with \(refusal)")
    }
    var returns = 0
    let network = NetworkReturn { returns += 1 }
    for isUp in [true, true, false, false, true, true, false, true] { network.changed(isUp: isUp) }
    precondition(returns == 2, "Only a network that was away can come back: \(returns)")
}

@MainActor
func checkFeeds() async throws {
    // Keep credentials on GitHub rename redirects, never on another origin.
    var original = URLRequest(url: URL(string: "https://api.github.com/repos/acme/old/events")!)
    original.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
    let task = URLSession.shared.dataTask(with: original)
    defer { task.cancel() }
    let response = HTTPURLResponse(url: original.url!, statusCode: 301, httpVersion: nil, headerFields: [:])!
    let redirect = GitHubRedirects()
    for target in ["https://api.github.com/repositories/1/events", "https://outside.example/events", "http://api.github.com/events"] {
        redirect.urlSession(.shared, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: target)!)) { result in
                if target.hasPrefix("https://api.github.com/") {
                    precondition(result?.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                } else { precondition(result == nil) }
            }
    }
    func data(_ ids: [Int], repo: String) -> Data {
        let events: [[String: Any]] = ids.map { id in
            ["id": String(id), "type": "PushEvent", "actor": ["login": "alice"],
             "repo": ["name": repo], "payload": [:],
             "created_at": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(id))) ]
        }
        return try! JSONSerialization.data(withJSONObject: events)
    }
    EventPages.stub { request in
        let url = request.url!
        precondition(url.path.hasPrefix("/repos/") && url.path.hasSuffix("/events"))
        precondition(url.query == "per_page=50")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let repo = url.path.split(separator: "/").dropFirst().prefix(2).joined(separator: "/")
        if repo == "acme/missing" { return (404, [:], Data("{}".utf8)) }
        if ["acme/empty", "acme/quiet"].contains(repo) { return (200, [:], Data("[]".utf8)) }
        if request.value(forHTTPHeaderField: "If-None-Match") == "fixture-etag" { return (304, [:], Data()) }
        let ids = repo == "acme/rocket" ? Array(1...50) : Array(26...75) + [75]
        return (200, ["ETag": "fixture-etag"], data(ids, repo: repo))
    }
    let client = GitHubClient(token: { _ in "fixture" })
    // Five distinct repos exercise a full batch and its trailing batch.
    let repos = ["acme/rocket", "acme/website", "acme/missing", "acme/empty", "acme/quiet", "acme/rocket"]
    let result = try await client.fetch(repos: repos)
    precondition(result.events.map(\.id) == (26...75).reversed().map(String.init), "Sort and cap the combined feed at 50")
    precondition(result.failures == ["acme/missing": "Not found or inaccessible with the saved gh login"])
    let offline = RepositoryFailures(messages: ["acme/c": "Offline", "acme/a": "Offline", "acme/b": "Not found"])
    precondition(offline.localizedDescription == "Offline · 2 repositories\nacme/b: Not found", "A problem that several repositories have is one line")
    precondition(EventPages.count == 5, "One request per unique repository")
    // Filter before the 50-row cap: a quiet repo must retain its full page.
    let available = ["acme/rocket", "acme/website"]
    var selection = RepositorySelection()
    precondition(selection.saved == nil && selection.includes("acme/new-clone"))
    selection.set("ACME/WEBSITE", included: false, available: available)
    precondition(selection.includes("ACME/ROCKET") && !selection.includes("acme/website"))
    precondition(!selection.includes("acme/new-clone"), "A custom selection only includes chosen repos")
    let quiet = GitHubClient.latest(result.repositoryEvents, selection: selection)
    precondition(quiet.map(\.id) == (1...50).reversed().map(String.init), "Filtering must retain older events from selected repos")
    precondition(quiet.allSatisfy { $0.repo == "acme/rocket" })
    let restored = RepositorySelection(saved: selection.saved)
    precondition(restored == selection && restored.includes("acme/rocket"))
    selection.set("acme/website", included: true, available: available)
    precondition(selection.includes("acme/rocket") && selection.includes("acme/website"), "Support multiple selected repositories")
    precondition(GitHubClient.latest(result.repositoryEvents, selection: selection).map(\.id) == result.events.map(\.id))
    selection = RepositorySelection(saved: [])
    precondition(GitHubClient.latest(result.repositoryEvents, selection: selection).isEmpty)
    precondition(RepositorySelection(saved: selection.saved).saved == [], "Persist none separately from all")
    selection = RepositorySelection()
    precondition(selection.saved == nil && selection.includes("acme/new-clone"))
    precondition(EventPages.count == 5, "Changing selections must not fetch from GitHub")
    let cached = try await client.fetch(repos: repos)
    precondition(cached.events.map(\.id) == result.events.map(\.id), "ETag responses must retain rows")
    let empty = try await client.fetch(repos: ["acme/empty"])
    precondition(empty.events.isEmpty && empty.failures.isEmpty, "Empty feeds do not imply an SSO failure")
    let before = EventPages.count
    let none = try await client.fetch(repos: [])
    precondition(none.events.isEmpty && EventPages.count == before)

    // A differently named repo in a response must never escape the clone scope.
    EventPages.stub { _ in (200, [:], data([99], repo: "outside/uncloned")) }
    let filtered = try await client.fetch(repos: ["acme/rocket"])
    precondition(filtered.events.isEmpty)

    EventPages.stub { _ in
        (200, ["Test-Redirect": "https://api.github.com/repositories/1/events?per_page=50"],
         data([100], repo: "acme/renamed"))
    }
    let renamed = try await client.fetch(repos: ["acme/old"])
    precondition(renamed.events.first?.repo == "acme/renamed")
    precondition(client.canonicalRepositories(["acme/old", "acme/renamed"]) == ["acme/renamed"])
    let renamedSelection = RepositorySelection(saved: client.canonicalRepositories(["ACME/OLD"]))
    precondition(renamedSelection.includes("acme/renamed"), "Keep a selected repo after a GitHub rename")

    EventPages.stub { request in
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        let search = query.first { $0.name == "q" }!.value!
        precondition(search.contains("repo:acme/rocket") && !search.contains("org:") && !search.contains("is:public"))
        let page = query.first { $0.name == "page" }!.value!
        let number = page == "1" ? 1 : 2
        let item: [String: Any] = ["state": "open", "pull_request": [:], "number": number, "draft": number == 2,
            "title": "Fixture", "repository_url": "https://api.github.com/repos/acme/rocket",
            "html_url": "https://github.com/acme/rocket/pull/\(number)", "updated_at": "2026-10-04T12:00:00Z"]
        return (200, [:], try! JSONSerialization.data(withJSONObject: ["total_count": 101, "items": [item]]))
    }
    let pulls = try await GitHubClient(token: { _ in nil }).openPulls(repos: ["acme/rocket"])
    precondition(pulls.pulls.count == 2 && pulls.incomplete && EventPages.count == 2)
    precondition(Set(pulls.pulls.map { $0.event.pullState }) == [.open, .draft])

    // With a login, one GraphQL query per page or repository replaces the searches.
    EventPages.stub { request in
        precondition(request.url!.path == "/graphql" && request.httpMethod == "POST")
        let sent = try! JSONSerialization.jsonObject(with: Data(reading: request.httpBodyStream!)) as! [String: Any]
        let query = sent["query"] as! String, variables = sent["variables"] as! [String: String]
        precondition(variables["owner"] == "acme" && variables["name"] == "rocket")
        let bot: [String: Any] = ["__typename": "Bot", "login": "helper", "html_url": "https://github.com/apps/helper"]
        let repository: [String: Any]
        if query.contains("p7: pullRequest(number: 7)") {
            repository = ["p7": ["title": "Retry uploads", "merged_at": "2026-10-04T12:00:00Z", "merged_by": bot]]
        } else {
            let first = !query.contains("after:")
            precondition(first || query.contains(#"after: "page-2""#))
            repository = ["pullRequests": ["totalCount": 2,
                "pageInfo": ["hasNextPage": first, "startCursor": "start", "endCursor": first ? "page-2" : "end"],
                "nodes": [["state": "OPEN", "number": first ? 1 : 2, "title": "Fixture", "draft": !first, "user": first ? bot : NSNull(),
                           "html_url": "https://github.com/acme/rocket/pull/1", "updated_at": "2026-10-04T12:00:00Z"] as [String: Any]]]]
        }
        return (200, [:], try! JSONSerialization.data(withJSONObject: ["data": ["repository": repository]]))
    }
    var firstPages: [[Int?]] = []
    let listed = try await client.openPulls(repos: ["acme/rocket"]) { firstPages.append($0.map { $0.event.pullNumber }) }
    precondition(firstPages == [[1]] && EventPages.count == 2 && listed.total == 2 && !listed.incomplete)
    precondition(Set(listed.pulls.map { $0.event.pullState }) == [.open, .draft])
    precondition(listed.pulls.filter { $0.event.isBot }.map { $0.event.pullNumber } == [1], "Apps must still count as bots")
    let merge = ActivityEvent(json: ["id": "1", "type": "PullRequestEvent", "created_at": "2026-10-04T12:00:00Z",
        "actor": ["login": "alice"], "repo": ["name": "acme/rocket"], "payload": ["action": "merged", "number": 7]])!
    let details = await client.pullDetails(for: [merge])
    precondition(details.titles == ["acme/rocket#7": "Retry uploads"] && details.mergers["1"]?.login == "helper[bot]")
    let known = await client.pullDetails(for: ActivityModel.filled([merge], titles: details.titles))
    precondition(known.mergers["1"] != nil && EventPages.count == 3, "Known titles and mergers need no new request")
    EventPages.stub { _ in (200, [:], Data(#"{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","message":"x"}]}"#.utf8)) }
    do { _ = try await client.openPulls(repos: ["acme/rocket"]); preconditionFailure("Expected an error") }
    catch { precondition(error.localizedDescription.contains("inaccessible")) }

    // Personal and active-account quotas must remain independent.
    EventPages.stub { request in
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer personal" {
            return (200, [:], Data("[]".utf8))
        }
        return (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000060"], Data("{}".utf8))
    }
    let accounts = GitHubClient(now: { Date(timeIntervalSince1970: 1_700_000_000) },
        token: { user in user == "alice" ? "personal" : user == nil ? "work" : nil })
    let mixed = try await accounts.fetch(repos: ["acme/rocket", "alice/private"])
    precondition(Array(mixed.failures.keys) == ["acme/rocket"] && EventPages.count == 2)
    _ = try await accounts.fetch(repos: ["alice/private"])
    precondition(EventPages.count == 3)

    // Each login lookup starts gh, so its answer is kept until GitHub refuses it.
    var time = Date(), asked: [String] = [], status = 200
    EventPages.stub { _ in (status, [:], Data("[]".utf8)) }
    let logins = GitHubClient(now: { time }, token: { user in asked.append(user ?? "active"); return user == nil ? "work" : nil })
    for _ in 0..<2 {
        _ = try await logins.fetch(repos: ["acme/rocket", "acme/website"])
        time = time.addingTimeInterval(3_600)
    }
    precondition(asked == ["acme", "active"], "Keep logins between refreshes, also the answer that there is none: \(asked)")
    for refused in [401, 403, 404] {
        status = refused
        _ = try? await logins.fetch(repos: ["acme/rocket"])
        (status, asked) = (200, [])
        _ = try await logins.fetch(repos: ["acme/rocket"])
        precondition(asked == ["acme", "active"], "Ask gh again after HTTP \(refused): \(asked)")
    }
    var login: String?
    EventPages.stub { request in
        request.value(forHTTPHeaderField: "Authorization") == nil
            ? (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "4000000000"], Data("{}".utf8)) : (200, [:], Data("[]".utf8))
    }
    let late = GitHubClient(token: { _ in login })
    for _ in 0..<2 { _ = try? await late.fetch(repos: ["acme/rocket"]) }
    login = "fixture"
    let loggedIn = try? await late.fetch(repos: ["acme/rocket"])
    precondition(loggedIn != nil, "A login saved once the requests without one are used up must be found")
}

// Every refresh must give the list that GitHub has, and ask only for what changed when that is enough.
@MainActor
func checkPullChanges() async throws {
    let server = PullServer()
    var now = Date()
    let client = GitHubClient(now: { now }, token: { _ in "fixture" })
    EventPages.stub(server.answer)
    func check(_ change: String, requests: Int) async throws {
        let before = EventPages.count
        let found = try await client.openPulls(repos: ["acme/rocket"])
        precondition(PullServer.rows(found.pulls) == server.rows && found.total == server.pulls.count
                     && found.incomplete == (server.pulls.count > 1_000), "\(change): the list must match GitHub")
        precondition(EventPages.count - before == requests, "\(change): \(EventPages.count - before) requests, not \(requests)")
    }
    server.change(1...250)
    try await check("First load", requests: 3)
    try await check("Nothing", requests: 1)
    server.change([20, 251]) { $0.title = "Changed"; $0.draft.toggle() }
    server.close([30, 250])
    try await check("An update, a new PR, and two closed ones", requests: 2)
    server.change([10], moves: false)
    try await check("A comment that leaves the PR in its place", requests: 2)
    server.editWithinSameSecond(10, title: "Changed again")
    try await check("A second change in the same second", requests: 1)
    server.change(1...120)
    try await check("More changes than a page has", requests: 1 + 3)
    server.avatar = "new"
    now = now.addingTimeInterval(86_400)
    try await check("A day, for new avatars", requests: 3)

    server.change(300...1_299)
    try await check("More PRs than the app shows", requests: 1 + 10)
    server.change([5])
    try await check("One from below the limit", requests: 2)
    server.close([1_000, 1_001])
    try await check("One below the limit moves up", requests: 1 + 10)
    server.change(6...120)
    try await check("More from below the limit than a page has", requests: 1 + 10)
    server.close(Array(server.pulls.keys))
    try await check("No open PRs", requests: 1 + 1)
    server.change([1])
    try await check("The first PR", requests: 2)
}

@MainActor
func checkPolling() async throws {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    var cooldown = RefreshCooldown()
    precondition(cooldown.begin(at: start))
    precondition(!cooldown.begin(at: start.addingTimeInterval(899)))
    precondition(cooldown.begin(at: start.addingTimeInterval(900)))
    cooldown.reset()
    precondition(cooldown.begin(at: start.addingTimeInterval(901)))

    func paused(_ client: GitHubClient, says: String = "gh isn'"'"'t signed in; run gh auth login") async {
        do { _ = try await client.fetch(repos: ["acme/rocket"]); preconditionFailure("Expected rate limit") }
        catch { precondition(error.localizedDescription.contains(says), error.localizedDescription) }
    }
    var now = start
    let exhausted = ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000060"]
    EventPages.stub { _ in (403, exhausted, Data("{}".utf8)) }
    let core = GitHubClient(now: { now }, token: { _ in nil })
    await paused(core)
    let firstCount = EventPages.count
    await paused(core)
    precondition(EventPages.count == firstCount, "Core requests must pause until reset")
    _ = await core.pullTitles(repos: ["acme/rocket"])
    precondition(EventPages.count == firstCount + 1, "Search has a separate primary quota")
    now = start.addingTimeInterval(61)
    await paused(core)
    precondition(EventPages.count > firstCount + 1, "Core requests must resume after reset")

    now = start
    EventPages.stub { _ in (200, exhausted, Data("{\"items\":[]}".utf8)) }
    let lastAllowed = GitHubClient(now: { now }, token: { _ in nil })
    _ = await lastAllowed.pullTitles(repos: ["acme/rocket"])
    _ = await lastAllowed.pullTitles(repos: ["acme/rocket"])
    precondition(EventPages.count == 1, "A successful response can exhaust the quota")

    EventPages.stub { _ in (429, ["Retry-After": "120"], Data("{}".utf8)) }
    let secondary = GitHubClient(now: { now }, token: { _ in "fixture" })
    _ = await secondary.pullTitles(repos: ["acme/rocket"])
    _ = await secondary.pullTitles(repos: ["acme/rocket"])
    await paused(secondary, says: "GitHub'"'"'s login requests are paused until")
    precondition(EventPages.count == 1, "Secondary limits pause core and search requests")
    now = start.addingTimeInterval(121)
    _ = await secondary.pullTitles(repos: ["acme/rocket"])
    precondition(EventPages.count == 2, "Honor Retry-After before retrying")

    now = start
    EventPages.stub { _ in (429, [:], Data("{}".utf8)) }
    let repeated = GitHubClient(now: { now }, token: { _ in nil })
    _ = await repeated.pullTitles(repos: ["acme/rocket"])
    now = start.addingTimeInterval(60)
    _ = await repeated.pullTitles(repos: ["acme/rocket"])
    now = start.addingTimeInterval(179)
    _ = await repeated.pullTitles(repos: ["acme/rocket"])
    precondition(EventPages.count == 2, "Repeated secondary limits increase the delay")
    now = start.addingTimeInterval(180)
    _ = await repeated.pullTitles(repos: ["acme/rocket"])
    precondition(EventPages.count == 3)

    EventPages.stub { _ in (200, [:], Data(#"{"merged":true,"merged_at":"2026-10-04T12:00:00Z","merged_by":{"login":"alice","html_url":"https://github.com/alice"}}"#.utf8)) }
    let merges = (1...8).map { number in
        ActivityEvent(json: ["id": String(number), "type": "PullRequestEvent", "created_at": "2026-10-04T12:00:00Z",
            "actor": ["login": "alice"], "repo": ["name": "acme/rocket"],
            "payload": ["action": "merged", "number": number]])!
    }
    let client = GitHubClient(token: { _ in nil })
    let firstMergers = await client.verifiedMergers(for: merges)
    precondition(firstMergers.count == 4 && EventPages.count == 4)
    let nextMergers = await client.verifiedMergers(for: merges)
    precondition(nextMergers.count == 8 && EventPages.count == 8)
    _ = await client.verifiedMergers(for: merges)
    precondition(EventPages.count == 8, "Cached mergers need no new requests")
}' >"$TMP_ROOT/Check.swift"
printf '%s\n' '[
  {"id":"1","type":"PushEvent","created_at":"2026-10-02T10:00:00Z","actor":{"login":"alice","display_login":"alice"},"repo":{"name":"acme/rocket"},"payload":{"ref":"refs/heads/main","head":"abc123"}},
  {"id":"2","type":"PullRequestEvent","created_at":"2026-10-02T12:00:00Z","actor":{"login":"bob"},"repo":{"name":"acme/rocket"},"payload":{"action":"opened","number":7,"pull_request":{"number":7,"head":{"ref":"fix/upload-retry"},"base":{"ref":"main"}}}},
  {"id":"3","type":"IssueCommentEvent","created_at":"2026-10-02T11:00:00Z","actor":{"login":"helper[bot]","display_login":"helper"},"repo":{"name":"acme/website"},"payload":{"issue":{"number":3,"title":"Broken\tlink","pull_request":{},"html_url":"https://github.com/acme/website/pull/3"}}},
  {"id":"4","type":"PullRequestReviewEvent","created_at":"2026-10-01T09:00:00Z","actor":{"login":"bob"},"repo":{"name":"acme/rocket"},"payload":{"review":{"state":"approved"},"pull_request":{"number":7}}},
  {"id":"5","type":"CreateEvent","created_at":"2026-10-01T08:00:00Z","actor":{"login":"alice"},"repo":{"name":"acme/rocket"},"payload":{"ref_type":"tag","ref":"v1.0"}},
  {"id":"6","type":"ReleaseEvent","created_at":"2026-10-01T07:30:00Z","actor":{"login":"alice"},"repo":{"name":"acme/rocket"},"payload":{"action":"published","release":{"tag_name":"v1.0","html_url":"https://github.com/acme/rocket/releases/tag/v1.0"}}},
  {"id":"7","type":"ForkEvent","created_at":"2026-10-01T07:20:00Z","actor":{"login":"erin"},"repo":{"name":"acme/rocket"},"payload":{"forkee":{"full_name":"erin/rocket"}}},
  {"id":"8","type":"WatchEvent","created_at":"2026-10-01T07:00:00Z","actor":{"login":"dave"},"repo":{"name":"acme/website"},"payload":{"action":"started"}},
  {"id":"9","type":"IssuesEvent","created_at":"2026-10-01T06:30:00Z","actor":{"login":"carol"},"repo":{"name":"acme/website"},"payload":{"action":"closed","issue":{"number":4,"title":"Typo","html_url":"https://github.com/acme/website/issues/4"}}},
  {"id":"11","type":"IssueCommentEvent","created_at":"2026-10-02T12:30:00Z","actor":{"login":"carol"},"repo":{"name":"acme/rocket"},"payload":{"issue":{"number":7,"title":"Retry failed uploads","pull_request":{},"html_url":"https://github.com/acme/rocket/pull/7"}}},
  {"id":"10","type":"SponsorshipEvent","created_at":"2026-10-01T06:00:00Z","actor":{"login":"erin"},"repo":{"name":"acme/rocket"},"payload":{}},
  {"type":"PushEvent"}
]' >"$TMP_ROOT/events.json"
swiftc -j4 -O -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -o "$TMP_ROOT/check-gh-activity-bar" "$TMP_ROOT/App.swift" "$REPO_DIR/apps/lib/"{GitStatus,NetworkReturn}.swift "$REPO_DIR/apps/lib/octicons/Octicons.swift" "$TMP_ROOT/Check.swift" 2>"$TMP_ROOT/build.log" ||
  fail_test "GitHub Activity app does not build: $(cat "$TMP_ROOT/build.log")"
# Repository case differs on purpose: search and events name repos alike, but keys ignore case.
printf '%s\n' '{"total_count":3,"items":[
  {"number":7,"title":"[BUG-12][fix] Retry\tfailed uploads","repository_url":"https://api.github.com/repos/Acme/Rocket"},
  {"number":9,"title":"Unrelated","repository_url":"https://api.github.com/repos/acme/website"},
  {"title":"No number","repository_url":"https://api.github.com/repos/acme/rocket"}
]}' >"$TMP_ROOT/search.json"
parsed="$("$TMP_ROOT/check-gh-activity-bar" "$TMP_ROOT/events.json" "$TMP_ROOT/search.json")" || fail_test "event parsing check failed"

expected="titles:acme/rocket#7=[BUG-12][fix] Retry failed uploads,acme/website#9=Unrelated
alice|rocket|pushed|main|https://github.com/acme/rocket/commit/abc123|https://github.com/alice|person|symbols
bob|rocket|opened PR #7: Retry failed uploads|fix/upload-retry → main|https://github.com/acme/rocket/pull/7|https://github.com/bob|person|symbols
helper|website|commented on PR #3: Broken link|-|https://github.com/acme/website/pull/3|https://github.com/apps/helper|bot|symbols
bob|rocket|approved PR #7: Retry failed uploads|fix/upload-retry → main|https://github.com/acme/rocket/pull/7|https://github.com/bob|person|symbols
alice|rocket|created tag|v1.0|https://github.com/acme/rocket/releases/tag/v1.0|https://github.com/alice|person|symbols
alice|rocket|published release|v1.0|https://github.com/acme/rocket/releases/tag/v1.0|https://github.com/alice|person|symbols
erin|rocket|forked|erin/rocket|https://github.com/erin/rocket|https://github.com/erin|person|symbols
dave|website|starred|-|https://github.com/acme/website|https://github.com/dave|person|symbols
carol|website|closed issue #4: Typo|-|https://github.com/acme/website/issues/4|https://github.com/carol|person|symbols
carol|rocket|commented on PR #7: Retry failed uploads|fix/upload-retry → main|https://github.com/acme/rocket/pull/7|https://github.com/carol|person|symbols
erin|rocket|Sponsorship|-|https://github.com/acme/rocket|https://github.com/erin|person|symbols
unparsed
untagged:[https://bugs.example.com/1][fix] Restore X=Restore X
untagged:[None][feat]: Add Y=Add Y
untagged:[only]=[only]
untagged:Plain [not a prefix]=Plain [not a prefix]
swipe:left=Summary
swipe:right=Feed
swipe:vertical=
swipe:diagonal=
swipe:short=
swipe:momentum="
[[ "$parsed" == "$expected" ]] || fail_test "event parsing differs:
$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$parsed"))"

printf '[PASS] GitHub Activity app checks\n'
