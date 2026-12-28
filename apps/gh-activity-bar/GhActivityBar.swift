// GitHub Activity - a menu bar feed of locally cloned GitHub repositories.
// Built, installed, and launched by dotfiles/.bin/gh-activity-bar. The
// ghactivity shell function in dotfiles/functions/github.zsh uses the same
// event descriptions; keep that wording in step.

import AppKit
import Charts
import Combine
import SwiftUI

// Not @State: from the macOS 27 SDK on, that is a macro only Xcode can expand.
private typealias ViewState = SwiftUI.State

// MARK: - Data

struct LocalRepository {
    let name: String
    var checkouts: [URL]
}

enum LocalRepositories {
    static var root: String {
        let env = ProcessInfo.processInfo.environment
        return UserDefaults.standard.string(forKey: "repositoryRoot")
            ?? env["GH_ACTIVITY_BAR_ROOT"] ?? env["WORKTREE_MANAGER_ROOT"]
            ?? env["TW_PROJECT_ROOT"] ?? "\(NSHomeDirectory())/dev"
    }

    // Match Agent Workspace's immediate children of the project directory.
    // Reading origin works for normal clones, bare clones, and linked worktrees.
    static func scan(root: String) async throws -> [LocalRepository] {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let children = try fm.contentsOfDirectory(atPath: root).sorted()
            let paths = children.filter { !$0.hasPrefix(".") }.map { "\(root)/\($0)" }.filter { path in
                fm.fileExists(atPath: "\(path)/.git")
                    || (fm.fileExists(atPath: "\(path)/HEAD") && fm.fileExists(atPath: "\(path)/objects"))
            }
            var hosts: [String: String] = [:]
            var repos: [String: LocalRepository] = [:]
            for (path, remote) in zip(paths, origins(of: paths)) {
                guard let remote,
                      let repo = name(remote: remote, resolveHost: { host in
                          if let cached = hosts[host] { return cached }
                          let resolved = output("/usr/bin/ssh", ["-G", host])?
                              .split(separator: "\n").first { $0.hasPrefix("hostname ") }
                              .map { String($0.dropFirst(9)) } ?? host
                          hosts[host] = resolved
                          return resolved
                      }) else { continue }
                repos[repo.lowercased(), default: LocalRepository(name: repo, checkouts: [])]
                    .checkouts.append(URL(fileURLWithPath: path, isDirectory: true))
            }
            return repos.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }.value
    }

    // Up to eight at a time.
    private static func origins(of paths: [String]) -> [String?] {
        var origins = [String?](repeating: nil, count: paths.count)
        let workers = min(8, paths.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: paths.count, by: workers) {
                let origin = output(GitProgram.path, ["-C", paths[index], "remote", "get-url", "origin"])
                lock.withLock { origins[index] = origin }
            }
        }
        return origins
    }

    static func name(remote: String, resolveHost: (String) -> String = { $0 }) -> String? {
        let host: String
        var path: String
        let ssh: Bool
        if remote.contains("://"), let url = URLComponents(string: remote), let hostname = url.host {
            guard ["https", "http", "ssh", "git"].contains(url.scheme ?? "") else { return nil }
            host = hostname
            path = url.path
            ssh = url.scheme == "ssh"
        } else {
            let parts = remote.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, !parts[0].contains("/") else { return nil }
            host = String(parts[0].split(separator: "@").last ?? "")
            path = String(parts[1])
            ssh = true
        }
        guard (ssh ? resolveHost(host) : host).lowercased() == "github.com" else { return nil }
        path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        guard path.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        else { return nil }
        return path
    }

    private static func output(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        guard let exited = try? process.runSignalingExit() else { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        timeout.cancel()
        let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !result.isEmpty ? result : nil
    }
}

enum PullState: String, Codable {
    case open = "Open", draft = "Draft", merged = "Merged", closed = "Closed", queued = "Queued"

    var symbol: String {
        switch self {
        case .open: "git-pull-request"
        case .draft: "git-pull-request-draft"
        case .merged: "git-merge"
        case .closed: "git-pull-request-closed"
        case .queued: "git-merge-queue"
        }
    }

    // Transition actions are authoritative. Other events need explicit
    // fields: a closed payload without merged cannot distinguish a merge.
    static func recorded(action: String, pull: [String: Any]?) -> Self? {
        switch action {
        case "merged": return .merged
        case "converted_to_draft": return .draft
        case "ready_for_review": return .open
        case "enqueued": return .queued
        default: break
        }
        if pull?["merged"] as? Bool == true { return .merged }
        if action == "closed" || pull?["state"] as? String == "closed" {
            return pull?["merged"] as? Bool == false ? .closed : nil
        }
        if pull?["draft"] as? Bool == true { return .draft }
        if action == "opened" || action == "reopened" || pull?["state"] as? String == "open" {
            return pull?["draft"] as? Bool == false ? .open : nil
        }
        return nil
    }

    var color: Color {
        switch self {
        case .open: Color(light: 0x1F883D, dark: 0x238636)
        case .draft: Color(light: 0x59636E, dark: 0x656C76)
        case .merged: Color(light: 0x8250DF, dark: 0x8957E5)
        case .closed: Color(light: 0xCF222E, dark: 0xDA3633)
        case .queued: Color(light: 0x9A6700, dark: 0x9E6A03)
        }
    }
}

enum SymbolTone: String, Codable {
    case neutral, success, danger, done, attention

    var color: Color {
        switch self {
        case .neutral: Color(light: 0x59636E, dark: 0x9198A1)
        case .success: Color(light: 0x1A7F37, dark: 0x3FB950)
        case .danger: Color(light: 0xCF222E, dark: 0xF85149)
        case .done: Color(light: 0x8250DF, dark: 0xAB7DF8)
        case .attention: Color(light: 0x9A6700, dark: 0xD29922)
        }
    }
}

struct ActivityEvent: Identifiable, Codable {
    let id: String
    let type: String
    var actor: String
    var actorURL: URL
    var isBot: Bool
    var avatarURL: URL?
    let repo: String
    let createdAt: Date
    // What happened after the actor's name, such as "approved PR #12".
    let action: String
    // Event payloads no longer carry PR titles, so those arrive from a search
    // keyed by pullKey ("owner/repo#12", lower case) after the feed loads.
    var title: String?
    let pullKey: String?
    // The branch, tag, or fork shown beside the repo. Comments on a PR come
    // without branches and borrow them from the PR's other events.
    var ref: String?
    let refSymbol: String
    let url: URL
    let symbol: String
    var pullState: PullState? = nil
    var symbolTone: SymbolTone = .neutral
    var pullNumber: Int? = nil
    var mergeActorVerified = true
    var actorLabel: String { mergeActorVerified ? actor : "Merge actor unavailable" }

    var needsMergeActor: Bool { type == "PullRequestEvent" && pullState == .merged && !mergeActorVerified }

    mutating func apply(merger: MergeActor) {
        actor = merger.login
        actorURL = merger.url
        isBot = merger.isBot
        avatarURL = merger.avatarURL
        mergeActorVerified = true
    }

    var repoName: String { repo.split(separator: "/", maxSplits: 1).last.map(String.init) ?? repo }
    var typeName: String { type.hasSuffix("Event") ? String(type.dropLast(5)) : type }
    var headline: String { action + (title.map { ": \(Self.untagged($0))" } ?? "") }
    var titleAction: String {
        guard title != nil, let pullNumber else { return action }
        if type == "PullRequest" { return "" }
        return action.replacingOccurrences(of: "PR #\(pullNumber)", with: "PR")
            .trimmingCharacters(in: .whitespaces)
    }
    var badgeAction: String {
        guard let pullState else { return titleAction }
        let verb = action.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        let repeatsState: Bool
        switch pullState {
        case .merged: repeatsState = ["merged", "closed"].contains(verb)
        case .open: repeatsState = ["opened", "reopened", "ready_for_review", "dequeued"].contains(verb)
        case .draft: repeatsState = ["opened", "converted_to_draft"].contains(verb)
        case .closed: repeatsState = verb == "closed"
        case .queued: repeatsState = verb == "enqueued"
        }
        guard type == "PullRequest" || (type == "PullRequestEvent" && repeatsState) else { return titleAction }
        // Keep the number visible when a historical event has no title.
        return title == nil ? pullNumber.map { "#\($0)" } ?? "" : ""
    }

    // "[https://bugs.example.com/123][fix] Restore X" reads as "Restore X"; the full
    // title stays in the row's tooltip.
    static func untagged(_ title: String) -> String {
        let text = title.replacingOccurrences(of: #"^(\s*\[[^\]]*\])+[\s:-]*"#, with: "", options: .regularExpression)
        return text.isEmpty ? title : text
    }
}

struct FetchError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// What went wrong with each repository. A problem that several have is one line.
struct RepositoryFailures: LocalizedError {
    let messages: [String: String]

    var errorDescription: String? {
        Dictionary(grouping: messages.sorted { $0.key < $1.key }, by: \.value).values.sorted { $0[0].key < $1[0].key }
            .map { $0.count == 1 ? "\($0[0].key): \($0[0].value)" : "\($0[0].value) · \($0.count) repositories" }
            .joined(separator: "\n")
    }
    var details: String { messages.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n") }
}

struct MergeActor {
    let login: String
    let url: URL
    let avatarURL: URL?
    let isBot: Bool

    init?(json: [String: Any]) {
        guard let login = json["login"] as? String, !login.isEmpty,
              let url = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        self.login = clean(login)
        self.url = url
        avatarURL = (json["avatar_url"] as? String).flatMap(URL.init(string:))
        isBot = login.hasSuffix("[bot]") || json["type"] as? String == "Bot"
    }

    static func verified(fromPR data: Data, eventDate: Date) -> Self? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["merged"] as? Bool == true else { return nil }
        return merged(at: json["merged_at"], by: json["merged_by"], eventDate: eventDate)
    }

    static func merged(at date: Any?, by actor: Any?, eventDate: Date) -> Self? {
        guard let date = (date as? String).flatMap({ try? Date($0, strategy: .iso8601) }),
              abs(date.timeIntervalSince(eventDate)) < 2, let actor = actor as? [String: Any] else { return nil }
        return Self(json: actor)
    }
}

private func clean(_ text: String) -> String {
    text.split(whereSeparator: { $0 == "\t" || $0 == "\n" || $0 == "\r" }).joined(separator: " ")
}

struct OpenPullRequest: Identifiable {
    let event: ActivityEvent
    var id: String { event.id }

    init?(json: [String: Any]) {
        guard json["state"] as? String == "open", json["pull_request"] is [String: Any],
              let number = json["number"] as? Int, let title = json["title"] as? String,
              let api = json["repository_url"] as? String,
              let url = (json["html_url"] as? String).flatMap(URL.init(string:)),
              let updated = (json["updated_at"] as? String).flatMap({ try? Date($0, strategy: .iso8601) })
        else { return nil }
        let repo = api.split(separator: "/").suffix(2).joined(separator: "/")
        let user = json["user"] as? [String: Any] ?? [:]
        let actor = user["login"] as? String ?? "?"
        let draft = json["draft"] as? Bool ?? false
        event = ActivityEvent(
            id: "\(repo)#\(number)".lowercased(), type: "PullRequest", actor: actor,
            actorURL: (user["html_url"] as? String).flatMap(URL.init(string:)) ?? url,
            isBot: actor.hasSuffix("[bot]"),
            avatarURL: (user["avatar_url"] as? String).flatMap(URL.init(string:)),
            repo: repo, createdAt: updated, action: "PR #\(number)",
            title: clean(title), pullKey: nil, ref: nil, refSymbol: "git-branch",
            url: url, symbol: draft ? "git-pull-request-draft" : "git-pull-request",
            pullState: draft ? .draft : .open, pullNumber: number)
    }
}

struct PullSearchResult {
    let pulls: [OpenPullRequest]
    let total: Int
    let incomplete: Bool
    var failures: [String: String] = [:]
    var searched = false

    init(pulls: [OpenPullRequest], total: Int, incomplete: Bool, failures: [String: String] = [:], searched: Bool = false) {
        self.pulls = pulls
        self.total = total
        self.incomplete = incomplete
        self.failures = failures
        self.searched = searched
    }

    init(data: Data) throws {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["items"] as? [[String: Any]], let total = json["total_count"] as? Int
        else { throw FetchError("GitHub sent an unexpected PR search response") }
        pulls = items.compactMap(OpenPullRequest.init(json:))
        self.total = total
        incomplete = json["incomplete_results"] as? Bool ?? false
    }
}

extension ActivityEvent {
    // Mirrors ghactivity's describe() so the app and the terminal read alike.
    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let type = json["type"] as? String,
              let created = (json["created_at"] as? String).flatMap({ try? Date($0, strategy: .iso8601) })
        else { return nil }
        let actor = json["actor"] as? [String: Any] ?? [:]
        let login = actor["login"] as? String ?? "?"
        let repo = (json["repo"] as? [String: Any])?["name"] as? String ?? "?"
        let payload = json["payload"] as? [String: Any] ?? [:]
        let verb = payload["action"] as? String ?? ""
        let pullRequest = payload["pull_request"] as? [String: Any]
        let issue = payload["issue"] as? [String: Any]
        let repoURL = "https://github.com/\(repo)"
        // PR payloads still name their branches.
        let branches = ((pullRequest?["head"] as? [String: Any])?["ref"] as? String).flatMap { head in
            ((pullRequest?["base"] as? [String: Any])?["ref"] as? String).map { "\(head) → \($0)" }
        }

        var action: String
        var title: String?
        var pullKey: String?
        var pullNumber: Int?
        var ref: String?
        var refSymbol = "git-branch"
        var link = repoURL
        var symbol: String
        var pullState: PullState?
        var symbolTone = SymbolTone.neutral
        switch type {
        case "PushEvent":
            var branch = payload["ref"] as? String ?? ""
            if branch.hasPrefix("refs/heads/") { branch.removeFirst("refs/heads/".count) }
            action = "pushed"
            ref = branch
            if let head = payload["head"] as? String { link = "\(repoURL)/commit/\(head)" }
            symbol = "repo-push"
        case "PullRequestEvent", "PullRequestReviewEvent", "PullRequestReviewCommentEvent":
            let number = (payload["number"] ?? pullRequest?["number"]) as? Int
            pullNumber = number
            let label = "PR #\(number.map(String.init) ?? "?")"
            // Use the state recorded in this event, never a later search's
            // current state. Older payloads can omit state and draft fields.
            pullState = PullState.recorded(action: type == "PullRequestEvent" ? verb : "", pull: pullRequest)
            switch type {
            case "PullRequestEvent":
                action = "\(verb) \(label)"
                symbol = pullState?.symbol ?? "git-pull-request"
            case "PullRequestReviewEvent":
                let state = (payload["review"] as? [String: Any])?["state"] as? String
                action = (state == "approved" ? "approved" : state == "changes_requested" ? "requested changes on" : "reviewed")
                    + " \(label)"
                symbol = state == "approved" ? "check" : state == "changes_requested" ? "x" : "comment"
                symbolTone = state == "approved" ? .success : state == "changes_requested" ? .danger : .neutral
            default:
                action = "commented on \(label)"
                symbol = "comment"
            }
            title = pullRequest?["title"] as? String
            ref = branches
            if let number {
                link = "\(repoURL)/pull/\(number)"
                pullKey = "\(repo)#\(number)".lowercased()
            }
        case "IssuesEvent", "IssueCommentEvent":
            let number = (issue?["number"] as? Int).map(String.init) ?? "?"
            if type == "IssuesEvent" {
                action = "\(verb) issue #\(number)"
                symbol = "issue-opened"
                if ["opened", "reopened"].contains(verb) || issue?["state"] as? String == "open" {
                    symbolTone = .success
                }
                if verb == "reopened" { symbol = "issue-reopened" }
                if verb == "closed" || issue?["state"] as? String == "closed" {
                    symbolTone = issue?["state_reason"] as? String == "not_planned" ? .neutral : .done
                    symbol = symbolTone == .done ? "issue-closed" : "skip"
                }
            } else {
                let onPR = issue?["pull_request"] != nil
                action = "commented on \(onPR ? "PR" : "issue") #\(number)"
                symbol = "comment"
                if onPR {
                    pullKey = "\(repo)#\(number)".lowercased()
                    pullNumber = Int(number)
                }
            }
            title = issue?["title"] as? String
            if let html = issue?["html_url"] as? String { link = html }
        case "CreateEvent", "DeleteEvent":
            let refType = payload["ref_type"] as? String ?? ""
            action = "\(type == "CreateEvent" ? "created" : "deleted") \(refType)"
            ref = payload["ref"] as? String
            if refType == "tag" { refSymbol = "tag" }
            if type == "CreateEvent", let ref {
                link = refType == "tag" ? "\(repoURL)/releases/tag/\(ref)" : refType == "branch" ? "\(repoURL)/tree/\(ref)" : repoURL
            }
            symbol = refType == "tag" ? "tag" : refType == "branch" ? "git-branch"
                : type == "DeleteEvent" ? "trash" : "repo"
        case "ReleaseEvent":
            let release = payload["release"] as? [String: Any]
            action = "\(verb) release"
            ref = release?["tag_name"] as? String
            refSymbol = "tag"
            if let html = release?["html_url"] as? String { link = html }
            symbol = "tag"
        case "ForkEvent":
            let fork = (payload["forkee"] as? [String: Any])?["full_name"] as? String ?? "?"
            action = "forked"
            ref = fork
            refSymbol = "repo-forked"
            link = "https://github.com/\(fork)"
            symbol = "repo-forked"
        case "WatchEvent":
            action = "starred"
            symbol = "star"
        case "MemberEvent":
            action = "\(verb) member \((payload["member"] as? [String: Any])?["login"] as? String ?? "?")"
            symbol = "person"
        case "PublicEvent":
            action = "made public"
            symbol = "globe"
        case "GollumEvent":
            action = "edited wiki"
            link = "\(repoURL)/wiki"
            symbol = "book"
        case "CommitCommentEvent":
            let comment = payload["comment"] as? [String: Any]
            action = "commented on commit \(String((comment?["commit_id"] as? String ?? "").prefix(7)))"
            if let html = comment?["html_url"] as? String { link = html }
            symbol = "comment"
        default:
            action = type.hasSuffix("Event") ? String(type.dropLast(5)) : type
            symbol = "dot"
        }

        // Apps log in as "name[bot]"; their profile pages live under /apps.
        let isBot = login.hasSuffix("[bot]")
        let display = clean(actor["display_login"] as? String ?? login)
        self.init(
            id: id, type: type, actor: display,
            actorURL: URL(string: isBot ? "https://github.com/apps/\(display)" : "https://github.com/\(login)")
                ?? URL(string: "https://github.com")!,
            isBot: isBot,
            avatarURL: (actor["avatar_url"] as? String).flatMap { URL(string: $0 + ($0.contains("?") ? "&" : "?") + "s=48") },
            repo: repo, createdAt: created, action: clean(action), title: title.map(clean), pullKey: pullKey,
            ref: ref.map(clean), refSymbol: refSymbol,
            url: URL(string: link) ?? URL(string: repoURL) ?? URL(string: "https://github.com")!,
            symbol: symbol, pullState: pullState, symbolTone: symbolTone, pullNumber: pullNumber)
        if type == "PullRequestEvent", pullState == .merged {
            mergeActorVerified = false
            if let json = pullRequest?["merged_by"] as? [String: Any], let merger = MergeActor(json: json) {
                apply(merger: merger)
            }
        }
    }
}

// MARK: - GitHub client

private struct RateLimited: LocalizedError {
    let resetsAt: Date?
    var authenticated = false
    var primary = true

    var message: String {
        guard authenticated else { return GitHubClient.signInMessage }
        return "GitHub's login requests are paused"
            + (resetsAt.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
    }

    var errorDescription: String? { message }
}

struct RepositoryFeed {
    // Retain each repo's page so filtering can show quieter repositories
    // even when busier repos occupy all 50 rows in the combined feed.
    let repositoryEvents: [ActivityEvent]
    let failures: [String: String]
    var events: [ActivityEvent] { GitHubClient.latest(repositoryEvents) }
}

struct RepositorySelection: Equatable {
    // nil includes newly discovered clones; an empty set selects none.
    private(set) var names: Set<String>?
    var saved: [String]? { names?.sorted() }

    init(saved: [String]? = nil) { names = saved.map { Set($0.map { $0.lowercased() }) } }

    func includes(_ repo: String) -> Bool { names?.contains(repo.lowercased()) ?? true }

    mutating func set(_ repo: String, included: Bool, available: [String]) {
        var selected = names ?? Set(available.map { $0.lowercased() })
        if included { selected.insert(repo.lowercased()) }
        else { selected.remove(repo.lowercased()) }
        names = selected
    }
}

final class GitHubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Renamed repositories redirect to /repositories/ID. URLSession drops
        // Authorization on that hop; retain it only within GitHub's HTTPS API.
        guard request.url?.scheme == "https", request.url?.host == "api.github.com",
              request.url?.port == nil || request.url?.port == 443 else {
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Authorization"),
                            forHTTPHeaderField: "Authorization")
        completionHandler(redirected)
    }
}

// Use the saved gh login for private clones and the larger authenticated quota.
// A personal repository can use its owner's saved account without switching gh.
@MainActor
final class GitHubClient {
    static let pageSize = 100
    static let pullLimit = 1_000
    nonisolated static let eventLimit = 50
    /// Agent Workspace says the same (apps/lib/worktrees/PullRequests.swift).
    nonisolated static let signInMessage = "gh isn't signed in; run gh auth login"
    private var cache: [String: (etag: String, events: [ActivityEvent])] = [:]
    private var mergers: [String: MergeActor] = [:]
    // Each repository's open PRs, and where the pages of its last complete list began.
    private var pullLists: [String: (loaded: Date, cursors: [String], pulls: [OpenPullRequest])] = [:]
    private var retryAfter: [String: Date] = [:]
    private var backoff: [String: TimeInterval] = [:]
    private let now: () -> Date
    private let token: (String?) async -> String?
    private var credentials: [String: (loaded: Date, token: Task<String?, Never>)] = [:]
    private var renamed: [String: String] = [:]
    /// Whether a request since the last `fetch` began could not reach GitHub.
    private(set) var gotNoAnswer = false

    init(now: @escaping () -> Date = Date.init,
         token: @escaping (String?) async -> String? = GitHubClient.ghToken) {
        self.now = now
        self.token = token
    }

    // Core, search, and GraphQL quotas are separate, as are anonymous and login quotas.
    // Check every request so page fetches and optional lookups share backoff.
    private func data(for request: URLRequest, repo: String) async throws -> (Data, HTTPURLResponse) {
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        let authenticated = authorization != nil
        let path = request.url!.path
        let resource = path.hasPrefix("/search/") ? "search" : path == "/graphql" ? path : "core"
        let key = "\(authorization.map { String($0.hashValue) } ?? "anonymous") \(resource)"
        for scope in ["secondary", key] {
            if let until = retryAfter[scope], until > now() {
                throw RateLimited(resetsAt: until, authenticated: authenticated, primary: scope != "secondary")
            }
        }
        let result: (Data, URLResponse)
        do {
            result = try await URLSession.shared.data(for: request, delegate: GitHubRedirects())
        } catch {
            gotNoAnswer = true
            throw FetchError("Could not reach GitHub: \(error.localizedDescription)")
        }
        guard let http = result.1 as? HTTPURLResponse else { throw FetchError("GitHub sent an invalid response") }
        let exhausted = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
        let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        let message = [403, 429].contains(http.statusCode)
            ? ((try? JSONSerialization.jsonObject(with: result.0) as? [String: Any])?["message"] as? String ?? "")
            : ""
        let limited = [403, 429].contains(http.statusCode)
            && (exhausted || retry != nil || http.statusCode == 429 || message.localizedCaseInsensitiveContains("rate limit"))
        // GitHub refused this login, or the few requests it allows without one are used up: gh may have another by now.
        if limited ? !authenticated : [401, 403, 404].contains(http.statusCode) {
            credentials[owner(of: repo)] = nil
            credentials["active"] = nil
        }
        if exhausted || limited {
            let scope = exhausted ? key : "secondary"
            let reset = exhausted ? http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init) : nil
            let delay = min((backoff[scope] ?? 30) * 2, 3_600)
            let until = max(reset.map { Date(timeIntervalSince1970: $0 + 1) } ?? .distantPast,
                            now().addingTimeInterval(retry.map { $0 + 1 } ?? (reset == nil ? delay : 1)))
            retryAfter[scope] = max(retryAfter[scope] ?? .distantPast, until)
            backoff[scope] = delay
            if limited { throw RateLimited(resetsAt: retryAfter[scope], authenticated: authenticated, primary: exhausted) }
        } else if (200...399).contains(http.statusCode) {
            backoff[key] = nil
            backoff["secondary"] = nil
        }
        return (result.0, http)
    }

    // Kept for hours, "no login" included, because each lookup starts gh. In memory only.
    private func credential(user: String?) async -> String? {
        let key = user ?? "active"
        if let cached = credentials[key], now().timeIntervalSince(cached.loaded) < 6 * 3_600 { return await cached.token.value }
        // Requests running at once share this lookup.
        let lookup = Task { [token] in await token(user) }
        credentials[key] = (now(), lookup)
        return await lookup.value
    }

    private func owner(of repo: String) -> String { String(repo.prefix { $0 != "/" }) }

    private func request(url: URL, repo: String) async -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let personal = await credential(user: owner(of: repo))
        let value = personal != nil ? personal : await credential(user: nil)
        if let value {
            request.setValue("Bearer \(value)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // Sixteen repositories or result pages at a time, with results in the given order.
    private func batched<Item: Sendable, Value: Sendable>(
        _ items: [Item], _ work: @escaping @MainActor (Item) async throws -> Value
    ) async -> [(Item, Result<Value, Error>)] {
        var results: [(Item, Result<Value, Error>)?] = Array(repeating: nil, count: items.count)
        var next = 0
        // Keep explicit task handles alive until every request finishes.
        // Task-group completion crashes in the optimized build.
        let workers = (0..<min(16, items.count)).map { _ in
            Task { @MainActor in
                while next < items.count {
                    let index = next
                    next += 1
                    do { results[index] = (items[index], .success(try await work(items[index]))) }
                    catch { results[index] = (items[index], .failure(error)) }
                }
            }
        }
        for worker in workers { await worker.value }
        return results.compactMap { $0 }
    }

    // GitHub events can credit the PR author for an automated
    // merge. Only the PR record's merged_by is authoritative for this row.
    // Cache by event ID (immutable), with four concurrent requests and at
    // most four lookups per refresh. Later refreshes continue uncached rows.
    func verifiedMergers(for events: [ActivityEvent]) async -> [String: MergeActor] {
        let pending = Array(events.filter { $0.needsMergeActor && mergers[$0.id] == nil }.prefix(4))
        let tasks = pending.map { event in
            Task { @MainActor in (event.id, await self.fetchMerger(for: event)) }
        }
        for task in tasks {
            let (id, actor) = await task.value
            if let actor { mergers[id] = actor }
        }
        return mergers
    }

    private func fetchMerger(for event: ActivityEvent) async -> MergeActor? {
        guard let number = event.pullNumber,
              let url = URL(string: "https://api.github.com/repos/\(event.repo)/pulls/\(number)") else { return nil }
        let request = await request(url: url, repo: event.repo)
        guard let result = try? await data(for: request, repo: event.repo), result.1.statusCode == 200 else { return nil }
        return MergeActor.verified(fromPR: result.0, eventDate: event.createdAt)
    }

    // Each feed needs only its newest 50. With Hide bots on, a repository whose newest 50 are all by bots shows none.
    func fetch(repos: [String]) async throws -> RepositoryFeed {
        gotNoAnswer = false
        // Someone who wasn't signed in to gh may be by now.
        if let active = credentials["active"], await active.token.value == nil { credentials = [:] }
        let repos = canonicalRepositories(repos)
        var events: [ActivityEvent] = []
        var failures: [String: String] = [:]
        let feeds = await batched(repos) { repo in
            let url = URL(string: "https://api.github.com/repos/\(repo)/events?per_page=\(Self.eventLimit)")!
            return try await self.page(await self.request(url: url, repo: repo), repo: repo)
        }
        for (repo, result) in feeds {
            switch result {
            case .success(let fetched): events += fetched
            case .failure(let error): failures[repo] = error.localizedDescription
            }
        }
        if !repos.isEmpty, failures.count == repos.count { throw RepositoryFailures(messages: failures) }
        return RepositoryFeed(repositoryEvents: events, failures: failures)
    }

    func canonicalRepositories(_ repos: [String]) -> [String] {
        var unique: [String: String] = [:]
        for repo in repos {
            let name = renamed[repo.lowercased()] ?? repo
            unique[name.lowercased()] = name
        }
        return unique.values.sorted()
    }

    nonisolated static func latest(_ events: [ActivityEvent], selection: RepositorySelection = RepositorySelection()) -> [ActivityEvent] {
        var seen = Set<String>()
        return Array(events.filter { selection.includes($0.repo) }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }.filter { seen.insert($0.id).inserted }.prefix(eventLimit))
    }

    private func page(_ original: URLRequest, repo: String) async throws -> [ActivityEvent] {
        let key = "\(original.value(forHTTPHeaderField: "Authorization")?.hashValue ?? 0) \(original.url!)"
        var request = original
        if let etag = cache[key]?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, http) = try await data(for: request, repo: repo)
        switch http.statusCode {
        case 200:
            guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FetchError("GitHub sent an unexpected response")
            }
            let parsed = array.compactMap(ActivityEvent.init(json:))
            var canonical = repo
            if http.url?.host == "api.github.com", http.url?.path.hasPrefix("/repositories/") == true,
               let name = parsed.first?.repo, Set(parsed.map(\.repo)).count == 1 {
                canonical = name
                renamed[repo.lowercased()] = name
            }
            let events = parsed.filter { $0.repo.caseInsensitiveCompare(canonical) == .orderedSame }
            if let etag = http.value(forHTTPHeaderField: "ETag") { cache[key] = (etag, events) }
            else { cache[key] = nil }
            return events
        case 304:
            return cache[key]?.events ?? []
        default:
            throw responseError(data, http, to: request)
        }
    }

    private func responseError(_ data: Data, _ http: HTTPURLResponse, to request: URLRequest) -> FetchError {
        // Searches answer 422 for a private repository.
        if request.value(forHTTPHeaderField: "Authorization") == nil, [404, 422].contains(http.statusCode) {
            return FetchError(Self.signInMessage)
        }
        if http.statusCode == 404 { return FetchError("Not found or inaccessible with the saved gh login") }
        let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
        return FetchError("GitHub returned HTTP \(http.statusCode)" + (message.map { ": \($0)" } ?? ""))
    }

    // `firstPage` gets each repository's newest PRs as they arrive; hundreds more can take several seconds.
    func openPulls(repos: [String], firstPage: @escaping ([OpenPullRequest]) -> Void = { _ in }) async throws -> PullSearchResult {
        var pulls: [OpenPullRequest] = []
        var total = 0
        var incomplete = false
        var searched = false
        var failures: [String: String] = [:]
        let repos = canonicalRepositories(repos)
        for (repo, result) in await batched(repos, { try await self.openPulls(repo: $0, firstPage: firstPage) }) {
            switch result {
            case .success(let found):
                pulls += found.pulls
                total += found.total
                incomplete = incomplete || found.incomplete
                searched = searched || found.searched
            case .failure(let error): failures[repo] = error.localizedDescription
            }
        }
        if !repos.isEmpty, failures.count == repos.count { throw RepositoryFailures(messages: failures) }
        let sorted = pulls.sorted { $0.event.createdAt > $1.event.createdAt }
        return PullSearchResult(pulls: sorted, total: total, incomplete: incomplete, failures: failures, searched: searched)
    }

    private func openPulls(repo: String, firstPage: ([OpenPullRequest]) -> Void) async throws -> PullSearchResult {
        if let found = try? await refreshedPulls(repo: repo, firstPage: firstPage) { return found }
        if let found = try await listOpenPulls(repo: repo, firstPage: firstPage) { return found }
        // The first page says how many there are; GitHub serves at most 1,000 results.
        var pages = [try await openPulls(repo: repo, page: 1)]
        let last = (min(pages[0].total, Self.pullLimit) + Self.pageSize - 1) / Self.pageSize
        for (_, page) in await batched(Array(stride(from: 2, through: last, by: 1)), { try await self.openPulls(repo: repo, page: $0) }) {
            pages.append(try page.get())
        }
        var pulls = pages.flatMap(\.pulls)
        let total = pages.last!.total
        let incomplete = pages.contains(where: \.incomplete)
        var seen = Set<String>()
        pulls = pulls.filter { seen.insert($0.id).inserted }
        return PullSearchResult(pulls: pulls, total: total, incomplete: incomplete || pulls.count < total, searched: true)
    }

    // One repo qualifier per search keeps every tab within the discovered set,
    // includes private PRs, and avoids GitHub's query-length limit.
    private func openPulls(repo: String, page: Int) async throws -> PullSearchResult {
        let url = URL(string: "https://api.github.com/search/issues?q=repo:\(repo)+is:pr+is:open&sort=updated&order=desc&per_page=\(Self.pageSize)&page=\(page)")!
        let request = await request(url: url, repo: repo)
        let (data, http) = try await data(for: request, repo: repo)
        guard http.statusCode == 200 else { throw responseError(data, http, to: request) }
        let result = try PullSearchResult(data: data)
        return PullSearchResult(pulls: result.pulls.filter { $0.event.repo.caseInsensitiveCompare(repo) == .orderedSame },
                                total: result.total, incomplete: result.incomplete)
    }

    func pullTitles(repos: [String]) async -> [String: String] {
        var titles: [String: String] = [:]
        let searches = await batched(repos) { repo in
            let url = URL(string: "https://api.github.com/search/issues?q=repo:\(repo)+is:pr&sort=updated&order=desc&per_page=100")!
            let (data, response) = try await self.data(for: await self.request(url: url, repo: repo), repo: repo)
            return response.statusCode == 200 ? Self.titles(fromSearch: data) : [:]
        }
        for (_, result) in searches {
            if let found = try? result.get() { titles.merge(found) { _, new in new } }
        }
        return titles
    }

    // MARK: GraphQL
    //
    // GitHub answers these only for a login, so without one the searches above stand in. A search counts
    // against 30 a minute, which a dozen busy repositories use up; these count against 5,000 points an hour.

    private static let actorFields = "{ __typename login html_url: url avatar_url: avatarUrl(size: 48) }"

    // The fields asked for, renamed to match the REST API's JSON; nil without a login.
    private func query(_ selection: String, repo: String) async throws -> [String: Any]? {
        var request = await request(url: URL(string: "https://api.github.com/graphql")!, repo: repo)
        guard request.value(forHTTPHeaderField: "Authorization") != nil else { return nil }
        let name = repo.split(separator: "/", maxSplits: 1).map(String.init)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { \(selection) } }",
            "variables": ["owner": name[0], "name": name[1]]
        ])
        let (data, http) = try await data(for: request, repo: repo)
        guard http.statusCode == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw responseError(data, http, to: request)
        }
        guard let repository = (json["data"] as? [String: Any])?["repository"] as? [String: Any] else {
            let error = (json["errors"] as? [[String: Any]])?.first
            throw FetchError(error?["type"] as? String == "NOT_FOUND" ? "Not found or inaccessible with the saved gh login"
                : "GitHub: \(error?["message"] as? String ?? "unexpected response")")
        }
        return repository
    }

    // The REST API marks an app by its login's ending.
    private static func actor(_ value: Any?) -> [String: Any]? {
        guard var actor = value as? [String: Any], let login = actor["login"] as? String else { return nil }
        if actor["__typename"] as? String == "Bot" { actor["login"] = login + "[bot]" }
        return actor
    }

    private static let pullFields = "state number title draft: isDraft html_url: url updated_at: updatedAt user: author \(actorFields)"

    private static func pullPage(after cursor: String?, _ fields: String) -> String {
        """
        pullRequests(states: OPEN, first: \(pageSize)\(cursor.map { ", after: \"\($0)\"" } ?? ""), orderBy: {field: UPDATED_AT, direction: DESC}) {
          totalCount pageInfo { hasNextPage startCursor endCursor } nodes { \(fields) }
        }
        """
    }

    private static func openPull(_ node: [String: Any], repo: String) -> OpenPullRequest? {
        var node = node
        node["user"] = actor(node["user"])
        node["state"] = (node["state"] as? String)?.lowercased()
        node["pull_request"] = [String: Any]()
        node["repository_url"] = "https://api.github.com/repos/\(repo)"
        return OpenPullRequest(json: node)
    }

    private func listOpenPulls(repo: String, firstPage: ([OpenPullRequest]) -> Void) async throws -> PullSearchResult? {
        var pulls: [OpenPullRequest] = []
        var seen = Set<String>()
        var cursors: [String] = []
        while true {
            guard let answer = try await query(Self.pullPage(after: cursors.last, Self.pullFields), repo: repo) else { return nil }
            guard let page = answer["pullRequests"] as? [String: Any], let nodes = page["nodes"] as? [[String: Any]],
                  let total = page["totalCount"] as? Int, let next = page["pageInfo"] as? [String: Any]
            else { throw FetchError("GitHub sent an unexpected PR list") }
            pulls += nodes.compactMap { Self.openPull($0, repo: repo) }.filter { seen.insert($0.id).inserted }
            if cursors.isEmpty { firstPage(pulls) }
            guard next["hasNextPage"] as? Bool == true, let start = next["startCursor"] as? String,
                  let end = next["endCursor"] as? String, pulls.count < Self.pullLimit else {
                pullLists[repo] = (now(), cursors, pulls)
                return PullSearchResult(pulls: pulls, total: total, incomplete: total > Self.pullLimit)
            }
            cursors += cursors.isEmpty ? [start, end] : [end]
        }
    }

    // After a complete list, one request names every open PR with its time, and a second gets those that differ.
    // Asking only for the newest changes would miss some: GitHub sorts by a time that a few comments don't move,
    // and the REST API's `since` skips the same PRs. nil asks for a complete list: once a day, because new avatars
    // and logins don't change a PR's time, and whenever PRs are missing here.
    private func refreshedPulls(repo: String, firstPage: ([OpenPullRequest]) -> Void) async throws -> PullSearchResult? {
        guard let last = pullLists[repo], now().timeIntervalSince(last.loaded) < 86_400 else { return nil }
        let known = Dictionary(uniqueKeysWithValues: last.pulls.map { ($0.event.pullNumber!, $0) })
        func details(_ numbers: [Int]) -> String {
            numbers.map { "p\($0): pullRequest(number: \($0)) { \(Self.pullFields) }" }.joined(separator: " ")
        }
        // The newest one can have changed again within the same second, so it is always asked for.
        let newest = last.pulls.map(\.event.createdAt).max()
        let again = details(last.pulls.filter { $0.event.createdAt == newest }.map { $0.event.pullNumber! })
        let cursors = [nil] + last.cursors
        let list = cursors.indices.map { "page\($0): " + Self.pullPage(after: cursors[$0], "number updated_at: updatedAt") }
        guard var answer = try await query("\(again) \(list.joined(separator: " "))", repo: repo) else { return nil }
        let pages: [[(number: Int, updated: Date)]] = cursors.indices.map {
            ((answer["page\($0)"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).compactMap { node in
                guard let number = node["number"] as? Int, let time = node["updated_at"] as? String,
                      let updated = try? Date(time, strategy: .iso8601) else { return nil }
                return (number, updated)
            }
        }
        var seen = Set<Int>()
        let listed = pages.joined().filter { seen.insert($0.number).inserted }.prefix(Self.pullLimit)
        // Changed PRs come before the complete list's newest one, where the second page starts. The first page must
        // reach that far, or some are in neither.
        guard let total = (answer["page0"] as? [String: Any])?["totalCount"] as? Int, listed.count == min(total, Self.pullLimit),
              pages.count == 1 || pages[1].contains(where: { $0.number == pages[0].last?.number }) else { return nil }
        let changed = listed.filter { known[$0.number]?.event.createdAt != $0.updated }.map(\.number)
        if !changed.isEmpty {
            guard let found = try await query(details(changed), repo: repo),
                  changed.allSatisfy({ found["p\($0)"] is [String: Any] }) else { return nil }
            answer.merge(found) { $1 }
        }
        func pull(_ number: Int) -> OpenPullRequest? {
            guard let node = answer["p\(number)"] as? [String: Any] else { return known[number] }
            return Self.openPull(node, repo: repo)
        }
        if !changed.isEmpty { firstPage(changed.compactMap(pull)) }
        let pulls = listed.compactMap { pull($0.number) }
        pullLists[repo]?.pulls = pulls
        return PullSearchResult(pulls: pulls, total: total, incomplete: total > Self.pullLimit)
    }

    // What events leave out of the PRs they name: titles by pullKey, and who merged them by event ID.
    func pullDetails(for events: [ActivityEvent]) async -> (titles: [String: String], mergers: [String: MergeActor]) {
        let ids = Set(events.map(\.id))
        mergers = mergers.filter { ids.contains($0.key) }
        let wanted = Dictionary(grouping: events.filter {
            $0.pullNumber != nil && ($0.title == nil || ($0.needsMergeActor && mergers[$0.id] == nil))
        }, by: \.repo)
        var titles: [String: String] = [:]
        var anonymous: Set<String> = []
        let answers = await batched(wanted.keys.sorted()) { repo in
            try await self.query(Set(wanted[repo]!.compactMap(\.pullNumber)).sorted().map {
                "p\($0): pullRequest(number: \($0)) { title merged_at: mergedAt merged_by: mergedBy \(Self.actorFields) }"
            }.joined(separator: " "), repo: repo)
        }
        for (repo, result) in answers {
            guard case .success(let answer) = result else { continue }
            guard let answer else { anonymous.insert(repo); continue }
            for event in wanted[repo]! {
                guard let key = event.pullKey, let pull = answer["p\(event.pullNumber!)"] as? [String: Any] else { continue }
                titles[key] = (pull["title"] as? String).map(clean)
                if event.needsMergeActor, let actor = MergeActor.merged(at: pull["merged_at"], by: Self.actor(pull["merged_by"]),
                                                                        eventDate: event.createdAt) {
                    mergers[event.id] = actor
                }
            }
        }
        if !anonymous.isEmpty {
            let rest = events.filter { anonymous.contains($0.repo) }
            async let searched = pullTitles(repos: Set(rest.filter { $0.pullKey != nil && $0.title == nil }.map(\.repo)).sorted())
            _ = await verifiedMergers(for: Self.latest(rest))
            titles.merge(await searched) { $1 }
        }
        return (titles, mergers)
    }

    // Keys match ActivityEvent.pullKey: "owner/repo#12" in lower case.
    nonisolated static func titles(fromSearch data: Data) -> [String: String] {
        let items = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var titles: [String: String] = [:]
        for item in items {
            guard let number = item["number"] as? Int, let title = item["title"] as? String,
                  let api = item["repository_url"] as? String else { continue }
            let repo = api.split(separator: "/").suffix(2).joined(separator: "/")
            titles["\(repo)#\(number)".lowercased()] = clean(title)
        }
        return titles
    }

    nonisolated static func ghToken(user: String? = nil) async -> String? {
        await Task.detached { readToken(user: user) }.value
    }

    // The login agent's PATH is minimal, so look where Homebrew installs gh.
    private nonisolated static func readToken(user: String?) -> String? {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/gh" }
        guard let gh = (path + ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"])
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["auth", "token", "--hostname", "github.com"] + (user.map { ["--user", $0] } ?? [])
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard let exited = try? process.runSignalingExit() else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !token.isEmpty ? token : nil
    }
}

// MARK: - Model

struct RefreshCooldown {
    let interval: TimeInterval
    private var lastAttempt = Date.distantPast
    var nextAttempt: Date { lastAttempt.addingTimeInterval(interval) }

    init(interval: TimeInterval = 900) { self.interval = interval }

    /// Allows an attempt once the last one is `age` seconds old, or the whole interval without one.
    mutating func begin(at now: Date = Date(), age: TimeInterval? = nil) -> Bool {
        guard now >= lastAttempt.addingTimeInterval(age ?? interval) else { return false }
        lastAttempt = now
        return true
    }

    mutating func reset() { lastAttempt = .distantPast }
}

/// The last feed that was loaded, shown at launch until the first refresh is done.
struct SavedActivity: Codable {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Caches/local.gh-activity-bar/activity.json")
    let repositoryRoot: String
    let repos: [String]
    let events: [ActivityEvent]
    let fetchedAt: Date

    init(repositoryRoot: String, repos: [String], events: [ActivityEvent], fetchedAt: Date) {
        self.repositoryRoot = repositoryRoot
        self.repos = repos
        self.events = events
        self.fetchedAt = fetchedAt
    }

    init?(from url: URL) {
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = saved
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

@MainActor
final class ActivityModel: ObservableObject {
    let repositoryRoot: String
    @Published private(set) var repos: [String] = []
    @Published private var localRepositories: [LocalRepository] = []
    @Published private var repositoryEvents: [ActivityEvent] = [] { didSet { sortEvents() } }
    @Published var repositorySelection: RepositorySelection {
        didSet {
            sortEvents()
            let key = "repositorySelection:\(repositoryRoot)"
            if let saved = repositorySelection.saved { defaults.set(saved, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
    }
    @Published private(set) var fetchedAt: Date?
    @Published private(set) var feedError: (any Error)?
    @Published private(set) var isRefreshing = false
    @Published private(set) var pulls: [OpenPullRequest] = []
    @Published private(set) var pullsFetchedAt: Date?
    @Published private(set) var pullsError: (any Error)?
    @Published private(set) var pullsNotice: String?
    @Published private(set) var isRefreshingPulls = false
    @Published private(set) var lastSeen: Date?
    @Published var hideBots: Bool {
        didSet {
            sortEvents()
            defaults.set(hideBots, forKey: "hideBots")
        }
    }

    /// Open PRs load once a refresh cycle. Without a login that takes searches, which GitHub limits, so then they
    /// load once an hour unless their tab is on screen.
    /// Opening the panel also checks for new activity, unless the last check was under a minute ago.
    var panelIsOpen = false { didSet { if panelIsOpen { refresh(age: 60) }; refreshPulls() } }
    var pullsAreSelected = false { didSet { refreshPulls() } }
    private var pullsAreStale = true
    private var pullsAreSearched = false

    private let defaults: UserDefaults
    private let client: GitHubClient
    private let now: () -> Date
    private let savedURL: URL?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var networkReturn: NetworkReturn?
    private var refreshing: Task<Void, Never>?
    private var feedCooldown = RefreshCooldown()
    private var titles: [String: String] = [:]
    private var discoveredRepos: [String] = []

    init(repositoryRoot: String = LocalRepositories.root, defaults: UserDefaults = .standard,
         client: GitHubClient? = nil, now: @escaping () -> Date = Date.init, savedURL: URL? = nil) {
        self.repositoryRoot = repositoryRoot
        self.defaults = defaults
        self.client = client ?? GitHubClient()
        self.now = now
        self.savedURL = savedURL
        let environment = ProcessInfo.processInfo.environment
        repositorySelection = RepositorySelection(saved: defaults.stringArray(forKey: "repositorySelection:\(repositoryRoot)"))
        hideBots = defaults.bool(forKey: "hideBots")
        lastSeen = (defaults.dictionary(forKey: "clonedLastSeen")?[repositoryRoot] as? Double)
            .map(Date.init(timeIntervalSince1970:))

        let configured = environment["GH_ACTIVITY_BAR_INTERVAL"].flatMap(TimeInterval.init)
        let interval = max(60, configured ?? 900)
        feedCooldown = RefreshCooldown(interval: interval)
        if let saved = savedURL.flatMap(SavedActivity.init(from:)), saved.repositoryRoot == repositoryRoot {
            repos = saved.repos
            repositoryEvents = saved.events
            titles = Dictionary(saved.events.compactMap { event in
                event.pullKey.flatMap { key in event.title.map { (key, $0) } }
            }) { first, _ in first }
            fetchedAt = saved.fetchedAt
            sortEvents()
        }
        refresh()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        networkReturn = NetworkReturn { [weak self] in self?.networkIsBack() }
    }

    /// Kept, because sorting hundreds takes 3 ms and each redraw reads them several times.
    private(set) var events: [ActivityEvent] = []
    /// The newest 50 to show. Bots go first, or 50 newer events of theirs would leave none.
    private(set) var visibleEvents: [ActivityEvent] = []
    private func sortEvents() {
        events = GitHubClient.latest(repositoryEvents, selection: repositorySelection)
        visibleEvents = hideBots ? GitHubClient.latest(repositoryEvents.filter { !$0.isBot }, selection: repositorySelection) : events
    }
    var selectedPulls: [ActivityEvent] { pulls.map(\.event).filter { repositorySelection.includes($0.repo) } }
    var visiblePulls: [ActivityEvent] { selectedPulls.filter { !hideBots || !$0.isBot } }
    var selectedRepoCount: Int { repos.filter(repositorySelection.includes).count }

    func checkoutURLs(for repo: String) -> [URL] {
        let checkouts = localRepositories.filter {
            client.canonicalRepositories([$0.name]).first?.caseInsensitiveCompare(repo) == .orderedSame
        }.flatMap(\.checkouts)
        return Array(Set(checkouts)).sorted { $0.path < $1.path }
    }

    private func refreshPulls() {
        guard pullsAreStale, !repos.isEmpty, !isRefreshingPulls,
              !pullsAreSearched || panelIsOpen && pullsAreSelected
                || now().timeIntervalSince(pullsFetchedAt ?? .distantPast) >= 3_600 else { return }
        isRefreshingPulls = true
        pullsAreStale = false
        let requested = repos
        Task {
            do {
                let result = try await client.openPulls(repos: requested) { newest in
                    // Closed ones stay in the list until the full one replaces it.
                    guard requested == self.repos else { return }
                    let arrived = Set(newest.map(\.id))
                    self.pulls = (self.pulls.filter { !arrived.contains($0.id) } + newest).sorted { $0.event.createdAt > $1.event.createdAt }
                }
                if requested == repos {
                    pulls = result.pulls
                    pullsAreSearched = result.searched
                    pullsFetchedAt = now()
                    pullsError = result.failures.isEmpty ? nil : RepositoryFailures(messages: result.failures)
                    pullsNotice = result.incomplete
                        ? "Showing \(result.pulls.count) of \(result.total) PRs."
                        : nil
                }
            } catch {
                if requested == repos { pullsError = error }
            }
            isRefreshingPulls = false
            if requested != repos { pullsAreStale = true; refreshPulls() }
        }
    }

    var newCount: Int {
        guard let lastSeen else { return 0 }
        return visibleEvents.lazy.filter { $0.createdAt > lastSeen }.count
    }

    func refresh(age: TimeInterval? = nil) {
        guard !isRefreshing, feedCooldown.begin(at: now(), age: age) else { return }
        timer?.invalidate()
        isRefreshing = true
        pullsAreStale = true
        refreshing = Task {
            do {
                localRepositories = try await LocalRepositories.scan(root: repositoryRoot)
                let found = localRepositories.map(\.name)
                if found != discoveredRepos {
                    discoveredRepos = found
                    repos = client.canonicalRepositories(found)
                    let allowed = Set(repos.map { $0.lowercased() })
                    repositoryEvents.removeAll { !allowed.contains($0.repo.lowercased()) }
                    pulls.removeAll { !allowed.contains($0.event.repo.lowercased()) }
                    pullsFetchedAt = nil
                    pullsError = nil
                    pullsNotice = nil
                    pullsAreStale = true
                }
                let result = try await client.fetch(repos: repos)
                let canonical = client.canonicalRepositories(found)
                if canonical != repos {
                    repos = canonical
                }
                if let selected = repositorySelection.saved {
                    let canonicalSelection = RepositorySelection(saved: client.canonicalRepositories(selected))
                    if canonicalSelection != repositorySelection { repositorySelection = canonicalSelection }
                }
                refreshPulls()
                // Keep previously fetched rows for temporarily unavailable repos.
                let unavailable = Set(result.failures.keys.map { $0.lowercased() })
                let retained = repositoryEvents.filter { unavailable.contains($0.repo.lowercased()) }
                repositoryEvents = Self.filled(result.repositoryEvents + retained, titles: titles)
                fetchedAt = Date()
                feedError = result.failures.isEmpty ? nil : RepositoryFailures(messages: result.failures)
                if lastSeen == nil { markSeen() }
                let details = await client.pullDetails(for: repositoryEvents)
                let keys = Set(repositoryEvents.compactMap(\.pullKey))
                titles = titles.merging(details.titles) { $1 }.filter { keys.contains($0.key) }
                repositoryEvents = Self.filled(repositoryEvents, titles: titles).map { event in
                    var event = event
                    if event.needsMergeActor, let merger = details.mergers[event.id] { event.apply(merger: merger) }
                    return event
                }
                if let savedURL, let fetchedAt {
                    let saved = SavedActivity(repositoryRoot: repositoryRoot, repos: repos, events: repositoryEvents, fetchedAt: fetchedAt)
                    await Task.detached(priority: .utility) { try? saved.save(to: savedURL) }.value
                }
            } catch {
                feedError = error
                refreshPulls()
            }
            isRefreshing = false
            // Schedule from this cycle's start, not from a repeating timer that
            // can fire before the cooldown expires and skip an entire interval.
            let delay = max(1, feedCooldown.nextAttempt.timeIntervalSince(now()))
            timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            timer?.tolerance = min(delay / 10, 30)
        }
    }

    /// Repeats a refresh that could not reach GitHub, whatever its age. One under way may have begun without the network.
    func networkIsBack() {
        Task {
            await refreshing?.value
            if client.gotNoAnswer { refresh(age: 0) }
        }
    }

    func markSeen() {
        guard let newest = events.first?.createdAt, newest > (lastSeen ?? .distantPast) else { return }
        lastSeen = newest
        var seen = defaults.dictionary(forKey: "clonedLastSeen") as? [String: Double] ?? [:]
        seen[repositoryRoot] = newest.timeIntervalSince1970
        defaults.set(seen, forKey: "clonedLastSeen")
    }

    // Gives PR events their searched titles, and comments on a PR, which
    // arrive without branches, the branches of the PR's other events.
    nonisolated static func filled(_ events: [ActivityEvent], titles: [String: String]) -> [ActivityEvent] {
        var branches: [String: String] = [:]
        for event in events {
            if let key = event.pullKey, let ref = event.ref { branches[key] = ref }
        }
        return events.map { event in
            guard let key = event.pullKey else { return event }
            var event = event
            if event.title == nil { event.title = titles[key] }
            if event.ref == nil { event.ref = branches[key] }
            return event
        }
    }
}

// MARK: - Styling

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                           green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: 1)
        })
    }
}

enum Palette {
    static let accent = Color(light: 0x2A78D6, dark: 0x3987E5)
    static let warning = Color(light: 0xFAB219, dark: 0xFAB219)
}

func relativeTime(_ date: Date, now: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.dateTimeStyle = .named
    return formatter.localizedString(for: date, relativeTo: now)
}

// "now", "42m", "5h", "3d": short enough for a feed row.
func shortAge(_ date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    switch seconds {
    case ..<60: return "now"
    case ..<3_600: return "\(seconds / 60)m"
    case ..<86_400: return "\(seconds / 3_600)h"
    default: return "\(seconds / 86_400)d"
    }
}

// MARK: - Menu bar label

// Draws "[pulse] GitHub +12" as one template image so macOS tints it for light
// and dark menu bars. The count is events newer than the last panel visit.
@MainActor
func menuBarImage(model: ActivityModel) -> NSImage {
    let logo = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .medium)) ?? NSImage()
    let count = model.newCount
    let label = "GitHub" + (count > 0 ? " +\(count)" : "")
    let text = NSAttributedString(string: label, attributes: [
        .font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: NSColor.black,
    ])
    let gap: CGFloat = 4
    let height: CGFloat = 18
    let textSize = text.size()
    let width = logo.size.width + gap + ceil(textSize.width)
    let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
        logo.draw(in: NSRect(x: 0, y: (height - logo.size.height) / 2, width: logo.size.width, height: logo.size.height))
        text.draw(at: NSPoint(x: logo.size.width + gap, y: (height - textSize.height) / 2))
        return true
    }
    image.isTemplate = true
    return image
}

// The same in words, for the tooltip and VoiceOver, with why the activity may be old.
@MainActor
func menuBarDescription(model: ActivityModel) -> String {
    let count = model.newCount
    return "GitHub Activity: " + (count == 0 ? "nothing new" : count == 1 ? "1 new event" : "\(count) new events")
        + (model.feedError.map { "\n" + $0.localizedDescription } ?? "")
}

// MARK: - Panel

enum Tab: String, CaseIterable, Identifiable {
    case feed = "Feed"
    case summary = "Summary"
    case pulls = "PRs"

    var id: Self { self }
}

struct ActivityPanel: View {
    @ObservedObject var model: ActivityModel
    @AppStorage("selectedTab") private var tab: Tab = .feed
    @ViewState private var showsRepositoryFilter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if tab != .pulls, let error = model.feedError, !model.events.isEmpty {
                errorLabel(error)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 420, height: 560)
        .background { tabShortcuts }
        .background(SwipeMonitor { direction in
            let tabs = Tab.allCases
            let index = tabs.firstIndex(of: tab) ?? 0
            tab = tabs[min(max(index + (direction == .summary ? 1 : -1), 0), tabs.count - 1)]
        })
        .onAppear { model.pullsAreSelected = tab == .pulls }
        .onChange(of: tab) { model.pullsAreSelected = tab == .pulls }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(spacing: 8) {
                Menu {
                    Text(model.repositoryRoot)
                    Divider()
                    ForEach(model.repos, id: \.self) { repo in
                        Menu(repo) {
                            Button("Open in GitHub", systemImage: "arrow.up.right.square") {
                                NSWorkspace.shared.open(URL(string: "https://github.com/\(repo)")!)
                            }
                            Button("Reveal in Finder", systemImage: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting(model.checkoutURLs(for: repo))
                            }
                        }
                    }
                    Divider()
                    Button("Open clone folder") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: model.repositoryRoot))
                    }
                } label: {
                    Text(model.repos.isEmpty && model.isRefreshing ? "Cloned repos"
                         : "\(model.repos.count) cloned repo\(model.repos.count == 1 ? "" : "s")")
                }
                .menuStyle(.borderlessButton)
                .help("Following GitHub origins cloned in \(model.repositoryRoot)")
                Spacer()
                repositoryFilter
                if tab == .pulls ? model.isRefreshingPulls : model.isRefreshing {
                    ProgressView().controlSize(.small).frame(width: 16)
                } else {
                    Button {
                        model.refresh(age: 60)
                    } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Check for updates, at most once a minute")
                        .accessibilityLabel("Refresh")
                        .keyboardShortcut("r")
                        .frame(width: 16)
                }
            }
        }
    }

    private var repositoryFilter: some View {
        Button { showsRepositoryFilter.toggle() } label: {
            HStack(spacing: 4) {
                Label(model.selectedRepoCount == model.repos.count ? "All repos" : "\(model.selectedRepoCount) of \(model.repos.count) repos",
                      systemImage: "line.3.horizontal.decrease.circle")
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .disabled(model.repos.isEmpty)
        .accessibilityLabel("Filter repositories")
        .help("Select which repositories to show in Feed, Summary, and PRs")
        .popover(isPresented: $showsRepositoryFilter, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Repositories").font(.headline)
                    Spacer()
                    Button("Done") { showsRepositoryFilter = false }
                }
                HStack {
                    Button("Select All") { model.repositorySelection = RepositorySelection() }
                    Button("Clear All") { model.repositorySelection = RepositorySelection(saved: []) }
                }
                .buttonStyle(.link)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.repos, id: \.self) { repo in
                            Toggle(repo, isOn: Binding(
                                get: { model.repositorySelection.includes(repo) },
                                set: { model.repositorySelection.set(repo, included: $0, available: model.repos) }
                            ))
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(CGFloat(model.repos.count) * 28, 280))
            }
            .padding(12)
            .frame(width: 340)
        }
    }

    @ViewBuilder private var content: some View {
        let events = model.visibleEvents
        if model.repos.isEmpty, let error = model.feedError {
            errorLabel(error)
        } else if model.repos.isEmpty, model.isRefreshing {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if model.repos.isEmpty {
            message("No cloned GitHub repositories",
                    detail: "Looking for GitHub origins directly inside \(model.repositoryRoot).")
        } else if model.selectedRepoCount == 0 {
            message("No repositories selected", detail: "Choose one or more repositories from the filter above.")
        } else if tab == .pulls {
            pullContent
        } else if events.isEmpty, let error = model.feedError {
            errorLabel(error)
        } else if model.fetchedAt == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if events.isEmpty {
            message(model.events.isEmpty ? "No recent activity" : "Only bot activity",
                    detail: model.events.isEmpty
                        ? "No recent events are available for the selected repositories."
                        : "Turn off Hide bots to see the \(model.events.count == 1 ? "bot event" : "\(model.events.count) bot events").")
        } else {
            TimelineView(.everyMinute) { context in
                switch tab {
                case .feed:
                    FeedList(events: events, lastSeen: model.lastSeen, now: context.date)
                case .summary:
                    SummaryView(events: events, now: context.date)
                case .pulls:
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder private var pullContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.pullsError { errorLabel(error) }
            if let notice = model.pullsNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if model.pullsFetchedAt == nil && model.visiblePulls.isEmpty {
                if model.pullsError == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
            } else if model.visiblePulls.isEmpty {
                message(model.selectedPulls.isEmpty ? "No open PRs" : "Only bot PRs",
                        detail: model.selectedPulls.isEmpty
                            ? "The selected repositories have no open pull requests, including drafts."
                            : "Turn off Hide bots to see open PRs authored by bots.")
            } else {
                Text(model.pullsFetchedAt == nil && model.isRefreshingPulls ? "Newest open PRs · loading the rest…"
                     : "\(model.visiblePulls.count) open \(model.visiblePulls.count == 1 ? "PR" : "PRs") · includes drafts")
                    .font(.caption).foregroundStyle(.secondary)
                TimelineView(.everyMinute) { context in
                    FeedList(events: model.visiblePulls, lastSeen: nil, now: context.date)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Toggle("Hide bots", isOn: $model.hideBots)
                .toggleStyle(.checkbox)
                .font(.caption)
            Spacer(minLength: 6)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let fetchedAt = tab == .pulls ? model.pullsFetchedAt : model.fetchedAt {
                    Text("Updated \(relativeTime(fetchedAt, now: max(context.date, fetchedAt)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.caption)
                .keyboardShortcut("q")
        }
    }

    private func message(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Never so tall that it pushes the activity off the panel.
    private func errorLabel(_ error: any Error) -> some View {
        Label {
            Text(error.localizedDescription).foregroundStyle(.secondary).lineLimit(5).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
        }
        .font(.callout)
        .help((error as? RepositoryFailures)?.details ?? error.localizedDescription)
    }

    // ⌘1 / ⌘2 / ⌘3 jump straight to a tab.
    private var tabShortcuts: some View {
        ZStack {
            Button("Feed") { tab = .feed }.keyboardShortcut("1")
            Button("Summary") { tab = .summary }.keyboardShortcut("2")
            Button("PRs") { tab = .pulls }.keyboardShortcut("3")
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

// A two-finger trackpad swipe switches tabs the way Safari swipes between
// pages: fingers left advance a tab, fingers right go back. A gesture
// switches at most once, and one that starts out vertical is left to scroll.
struct SwipeTracker {
    static let distance: CGFloat = 40
    private var dx: CGFloat = 0
    private var dy: CGFloat = 0
    private var decided = false

    // fingerDX is positive when the fingers move right.
    mutating func track(phase: NSEvent.Phase, fingerDX: CGFloat, dy deltaY: CGFloat) -> Tab? {
        if phase == .began {
            (dx, dy, decided) = (0, 0, false)
        } else if phase != .changed {
            return nil // ended, cancelled, momentum, or a mouse wheel
        }
        guard !decided else { return nil }
        dx += fingerDX
        dy += deltaY
        guard max(abs(dx), abs(dy)) >= Self.distance else { return nil }
        decided = true
        return abs(dx) > 2 * abs(dy) ? (dx < 0 ? .summary : .feed) : nil
    }
}

struct SwipeMonitor: NSViewRepresentable {
    let onSwipe: (Tab) -> Void

    func makeNSView(context: Context) -> SwipeMonitorView { SwipeMonitorView() }
    func updateNSView(_ view: SwipeMonitorView, context: Context) { view.onSwipe = onSwipe }
}

// Observe scrolling and outside-field clicks without consuming either event.
final class SwipeMonitorView: NSView {
    var onSwipe: ((Tab) -> Void)?
    private var tracker = SwipeTracker()
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    private func handle(_ event: NSEvent) {
        guard event.window === window else { return }
        if event.type == .leftMouseDown {
            if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
               let field = editor.delegate as? NSTextField,
               !field.convert(field.bounds, to: nil).contains(event.locationInWindow) {
                window?.makeFirstResponder(nil)
            }
            return
        }
        guard event.hasPreciseScrollingDeltas else { return }
        // With natural scrolling the delta already follows the fingers.
        let fingerDX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        if let tab = tracker.track(phase: event.phase, fingerDX: fingerDX, dy: event.scrollingDeltaY) {
            onSwipe?(tab)
        }
    }
}

struct FeedList: View {
    let events: [ActivityEvent]
    let lastSeen: Date?
    let now: Date

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(events) { event in
                    EventRow(event: event, isNew: lastSeen.map { event.createdAt > $0 } ?? false, now: now)
                }
            }
        }
        .scrollIndicators(.automatic)
    }
}

// GitHub Primer's small StateLabel: white Octicon and text in a colored pill.
struct PullStateBadge: View {
    let state: PullState

    var body: some View {
        HStack(spacing: 4) {
            Octicons.swiftUIImage(state.symbol).frame(width: 16, height: 16)
            Text(state.rawValue)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(state.color, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(state.rawValue) pull request")
    }
}

struct EventRow: View {
    let event: ActivityEvent
    let isNew: Bool
    let now: Date
    @ViewState private var hovering = false

    private var titleText: Text {
        let title = Text(ActivityEvent.untagged(event.title ?? ""))
        guard let number = event.pullNumber else { return title }
        return title + Text(" #\(number)").foregroundStyle(SymbolTone.neutral.color)
    }

    private var headlineText: Text {
        let action = Text(event.actorLabel).fontWeight(.semibold) + Text(" \(event.titleAction)")
        return event.title == nil ? action : action + Text(": ") + titleText
    }

    var body: some View {
        Button { NSWorkspace.shared.open(event.url) } label: {
            HStack(alignment: .top, spacing: 9) {
                AsyncImage(url: event.mergeActorVerified ? event.avatarURL : nil) { image in
                    image.resizable()
                } placeholder: {
                    Color.secondary.opacity(0.2)
                }
                .frame(width: 22, height: 22)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    if let state = event.pullState {
                        HStack(spacing: 6) {
                            PullStateBadge(state: state)
                            if event.symbolTone != .neutral {
                                Octicons.swiftUIImage(event.symbol).foregroundStyle(event.symbolTone.color)
                            }
                            Text([event.badgeAction, event.actorLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if event.title != nil {
                            titleText
                                .font(.callout).lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("\(Text(Octicons.swiftUIImage(event.symbol)).foregroundStyle(event.symbolTone.color)) \(headlineText)")
                        .font(.callout)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    // The repo keeps its whole name; a long branch gives way in the middle.
                    HStack(spacing: 10) {
                        Text("\(Octicons.swiftUIImage("repo")) \(event.repoName)")
                            .layoutPriority(1)
                        if let ref = event.ref {
                            Text("\(Octicons.swiftUIImage(event.refSymbol)) \(ref)")
                                .truncationMode(.middle)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(SymbolTone.neutral.color)
                    .lineLimit(1)
                }
                Spacer(minLength: 6)
                HStack(spacing: 5) {
                    if isNew {
                        Circle().fill(Palette.accent).frame(width: 7, height: 7).accessibilityLabel("New")
                    }
                    Text(shortAge(event.createdAt, now: now)).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help((event.title.map { "\($0)\n" } ?? "")
            + "\(event.createdAt.formatted(date: .abbreviated, time: .shortened)) · open on GitHub")
    }
}

struct SummaryView: View {
    let events: [ActivityEvent]
    let now: Date

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let oldest = events.last?.createdAt {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(events.count)").font(.system(size: 40, weight: .semibold)).monospacedDigit()
                            Text(events.count == 1 ? "recent event" : "recent events").font(.title3).foregroundStyle(.secondary)
                        }
                        Text("Since \(oldest.formatted(date: .abbreviated, time: .shortened)), \(relativeTime(oldest, now: now))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ActivityChart(events: events)
                RankList(title: "Repositories", rows: ranked(events.map { ($0.repoName, URL(string: "https://github.com/\($0.repo)")) }))
                RankList(title: "People", rows: ranked(events.map { ($0.actorLabel, $0.mergeActorVerified ? $0.actorURL : nil) }))
                RankList(title: "Event types", rows: ranked(events.map { ($0.typeName, nil) }))
            }
            .padding(.trailing, 4)
        }
    }

    private func ranked(_ items: [(String, URL?)]) -> [RankList.Row] {
        var counts: [String: (count: Int, url: URL?)] = [:]
        for (name, url) in items { counts[name, default: (0, url)].count += 1 }
        return counts.map { RankList.Row(name: $0.key, count: $0.value.count, url: $0.value.url) }
            .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
            .prefix(5).map { $0 }
    }
}

struct ActivityChart: View {
    let unit: Calendar.Component
    let buckets: [(start: Date, count: Int)]

    // The feed can carry a stray event from weeks back, so the newest 95%
    // set the time span: hourly bars for a busy org's few hours, daily or
    // weekly for a quiet org whose events reach back weeks.
    init(events: [ActivityEvent]) {
        let charted = events.prefix(max(1, Int((Double(events.count) * 0.95).rounded(.up))))
        let span = charted.first.map { $0.createdAt.timeIntervalSince(charted.last!.createdAt) } ?? 0
        unit = span <= 2 * 86_400 ? .hour : span <= 45 * 86_400 ? .day : .weekOfYear
        let calendar = Calendar.current
        var counts: [Date: Int] = [:]
        for event in charted {
            if let start = calendar.dateInterval(of: unit, for: event.createdAt)?.start { counts[start, default: 0] += 1 }
        }
        buckets = counts.map { ($0.key, $0.value) }.sorted { $0.start < $1.start }
    }

    var body: some View {
        let unitName = unit == .hour ? "hour" : unit == .day ? "day" : "week"
        VStack(alignment: .leading, spacing: 6) {
            Text("Events per \(unitName)").font(.subheadline.weight(.medium))
            Chart(buckets, id: \.start) { bucket in
                BarMark(x: .value("Time", bucket.start, unit: unit), y: .value("Events", bucket.count))
                    .cornerRadius(2)
                    .foregroundStyle(Palette.accent)
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel()
                }
            }
            .frame(height: 90)
        }
    }
}

struct RankList: View {
    struct Row: Identifiable {
        let name: String
        let count: Int
        let url: URL?
        var id: String { name }
    }

    let title: String
    let rows: [Row]

    var body: some View {
        let top = max(1, rows.first?.count ?? 1)
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    if let url = row.url {
                        Link(row.name, destination: url).foregroundStyle(.primary)
                    } else {
                        Text(row.name)
                    }
                    Spacer(minLength: 8)
                    Text("\(row.count)").foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.callout)
                .lineLimit(1)
                .background(alignment: .leading) {
                    GeometryReader { geometry in
                        Capsule().fill(Palette.accent.opacity(0.14))
                            .frame(width: geometry.size.width * CGFloat(row.count) / CGFloat(top))
                    }
                    .padding(.horizontal, -4)
                }
            }
        }
    }
}

// MARK: - App

@MainActor
final class ActivityDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = ActivityModel(savedURL: SavedActivity.url)
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var outsideClickMonitor: Any?
    private var modelUpdates: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateStatusItem()
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 420, height: 560)
        popover.contentViewController = NSHostingController(rootView: ActivityPanel(model: model))

        modelUpdates = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusItem() }
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            // Activate the menu bar app so keyboard shortcuts reach the panel.
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            model.panelIsOpen = true
            popover.contentViewController?.view.window?.makeKey()
            popover.contentViewController?.view.window?.makeFirstResponder(nil)
            // Clicks in other apps, such as another menu bar item, never reach
            // this one, so the transient popover would stay open without this.
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.popover.performClose(nil) }
            }
        }
    }

    // New-event dots stay visible while the panel is open and clear on close.
    func popoverDidClose(_ notification: Notification) {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        model.panelIsOpen = false
        model.markSeen()
    }

    private func updateStatusItem() {
        // Everything the image shows is in the description too.
        let description = menuBarDescription(model: model)
        guard let button = statusItem?.button, button.toolTip != description else { return }
        button.image = menuBarImage(model: model)
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }
}

@main
struct GitHubActivityApp: App {
    @NSApplicationDelegateAdaptor(ActivityDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}
