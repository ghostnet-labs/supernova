import CoreServices
import Foundation

/// What the last scan learned about each repository, kept until macOS reports a change in one of its folders, so a
/// refresh runs git only where something happened. Removals and rebases never read it: they look again themselves.
final class RepositoryCache: @unchecked Sendable {
    struct Repository {
        var root: String
        var records: [WorktreeRecord]
        var branches: [BranchRecord]
        /// Copies share it, so what a lookup finds is kept exactly as long as the repository.
        let origin = Origin()
    }

    final class Origin: @unchecked Sendable {
        fileprivate var found: (address: String, defaultBranch: String?)?
    }

    private let lock = NSLock()
    /// Each folder's shared Git dir; empty for a folder that isn't in a repository.
    private var commonDirs: [String: String] = [:]
    private var repositories: [String: Repository] = [:]
    private var projectRoot = ""
    private var changedWhileScanning: Set<String> = []
    private var scanStart = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private let queue = DispatchQueue(label: "local.agent-workspace.repository-changes", qos: .utility)
    /// Called off the main thread after a change that the next scan will show.
    var onChange: (@Sendable () -> Void)?

    func commonDir(_ folder: String) -> String? { locked { commonDirs[folder] } }

    /// Nil when the repository changed, or one of its worktree folders is gone.
    func repository(_ common: String) -> Repository? {
        locked { repositories[common] }.flatMap { repository in
            repository.records.allSatisfy { $0.missing || FileManager.default.fileExists(atPath: $0.path) } ? repository : nil
        }
    }

    /// The address and default branch of the repository's origin; `read` runs only when a change may have altered them.
    func origin(of root: String, read: () -> (address: String, defaultBranch: String?)?) -> (address: String, defaultBranch: String?)? {
        let origin = locked { repositories.values.first { $0.root == root }?.origin }
        if let found = locked({ origin?.found }) { return found }
        // A change while Git reads makes the cache let go of this origin, so an outdated answer isn't kept.
        let found = read()
        locked { origin?.found = found }
        return found
    }

    /// Git may read a file before a change that arrives during the scan, so `finish` forgets what changed since here.
    func begin() { locked { changedWhileScanning = []; scanStart = FSEventsGetCurrentEventId() } }

    func finish(projectRoot: String, commonDirs: [String: String], repositories: [String: Repository]) {
        let folders = locked { () -> [String] in
            (self.projectRoot, self.commonDirs, self.repositories) = (projectRoot, commonDirs, repositories)
            for path in changedWhileScanning { forget(path) }
            return Self.outermost([projectRoot] + repositories.keys + repositories.values.flatMap { $0.records.map(\.path) })
        }
        if onChange != nil, folders != watched { watch(folders) }
    }

    /// Makes the next scan read everything again.
    func forgetAll() { changed("/") }

    /// Forgets what the changed folder belongs to; false when nothing shown depends on it.
    @discardableResult
    func changed(_ path: String) -> Bool { locked { changedWhileScanning.insert(path); return forget(path) } }

    @discardableResult
    private func forget(_ path: String) -> Bool {
        if path == "/" { commonDirs = [:]; repositories = [:]; return true }
        // A build or test run rewrites these constantly, and the scan leaves them out.
        if path.split(separator: "/").contains(where: { FolderStatus.caches.contains(String($0)) }) { return false }
        func holds(_ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        // New Git objects show nothing by themselves; the branch or index that uses them changes too.
        let changed = repositories.filter { common, repository in
            !path.hasPrefix(common + "/objects") && (holds(common) || repository.records.contains { holds($0.path) })
        }.keys
        for common in changed { repositories[common] = nil }
        // A folder can become a repository, or stop being one.
        let folders = commonDirs.filter { holds($0.key) && ($0.value.isEmpty || path == $0.key) }.keys
        for folder in folders { commonDirs[folder] = nil }
        return !changed.isEmpty || !folders.isEmpty || path == projectRoot
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// Leaves out folders inside another one, which its watch already covers.
    static func outermost(_ paths: [String]) -> [String] {
        Set(paths).sorted { $0.count < $1.count }.reduce(into: []) { kept, path in
            if !kept.contains(where: { path.hasPrefix($0 + "/") }) { kept.append(path) }
        }.sorted()
    }

    /// Reports changes since the scan began, so none is missed while the watch starts, and
    /// those that the watch before it still held back.
    private func watch(_ folders: [String]) {
        var since = scanStart
        if let stream {
            since = min(since, FSEventStreamGetLatestEventId(stream))
            FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        }
        watched = folders
        // The stream holds the cache until it's released, so a late event never finds it gone.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(self).toOpaque(), retain: nil,
                                           release: { Unmanaged<RepositoryCache>.fromOpaque($0!).release() }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            let cache = Unmanaged<RepositoryCache>.fromOpaque(info!).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as! [String]
            var shown = false
            for (path, flag) in zip(paths, UnsafeBufferPointer(start: flags, count: count)) {
                if Int(flag) & kFSEventStreamEventFlagHistoryDone != 0 { continue }
                // macOS lost track of what changed, so anything may have.
                let lost = Int(flag) & kFSEventStreamEventFlagMustScanSubDirs != 0
                if cache.changed(lost ? "/" : path.hasSuffix("/") && path != "/" ? String(path.dropLast()) : path) { shown = true }
            }
            if shown { cache.onChange?() }
        }, &context, folders as CFArray, since, 1,
           FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }
}
