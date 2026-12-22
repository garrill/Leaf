import Foundation

struct GitBranch: Identifiable, Hashable {
    let name: String
    let isCurrent: Bool

    var id: String { name }
}

/// A branch that exists on a remote but has no local branch of the same name yet. `name` is the
/// bare branch name (`craft-4/production`); `upstreamRef` is the remote-tracking ref it would
/// track (`origin/craft-4/production`).
struct GitRemoteBranch: Identifiable, Hashable {
    let name: String
    let upstreamRef: String

    var id: String { upstreamRef }
}

struct GitTag: Identifiable, Hashable {
    let name: String
    let sha: String

    var id: String { name }
}

enum FileChangeStatus: String {
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case untracked = "?"
    case conflicted = "U"
    case unknown

    var label: String {
        switch self {
        case .modified: return "Modified"
        case .added: return "Added"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        case .untracked: return "Untracked"
        case .conflicted: return "Conflicted"
        case .unknown: return "Changed"
        }
    }
}

nonisolated struct ChangedFile: Identifiable, Hashable {
    let path: String
    let status: FileChangeStatus
    /// The pre-rename path, set only when `status == .renamed`.
    var oldPath: String? = nil

    var id: String { path }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp"
    ]

    var isLikelyImage: Bool {
        Self.imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}

struct GitCommit: Identifiable, Hashable {
    let sha: String
    let shortSha: String
    let summary: String
    let date: Date
    let author: String
    /// The message body below the subject line (`%b`), trimmed — empty for a one-line commit.
    var body: String = ""

    var id: String { sha }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var relativeDate: String {
        Self.relativeDate(for: date)
    }

    static func relativeDate(for date: Date) -> String {
        if abs(date.timeIntervalSinceNow) < 60 {
            return "Just now"
        }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

enum ChangeSource: Hashable {
    case workingChanges
    /// Only ever addresses the top of the stack (`stash@{0}`) — the app shows a single
    /// aggregate "Stashed Changes" entry rather than browsing individual stash entries.
    case stash
    case commit(GitCommit)
}

enum GitError: Error, LocalizedError {
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let message): return message
        }
    }
}

/// Splits a live process's stderr into lines as chunks arrive so a caller can render git's progress
/// meter (e.g. `push`'s "Writing objects: 42% (5/12)") as it updates rather than only after the
/// process exits. git repaints that meter in place via `\r`, not `\n`, so lines are split on either.
/// `append(_:)` is called from the stderr drain thread only, but `@unchecked Sendable` + the lock
/// keep it safe even if that ever changes; the raw bytes are collected separately by the caller.
private nonisolated final class ProgressLineAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var lineBuffer = Data()
    private let handler: @Sendable (String) -> Void

    init(handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func append(_ chunk: Data) {
        lock.lock()
        lineBuffer.append(chunk)
        var lines: [String] = []
        while let index = lineBuffer.firstIndex(where: { $0 == 0x0d || $0 == 0x0a }) {
            let lineData = lineBuffer[..<index]
            lineBuffer.removeSubrange(...index)
            if let line = String(data: lineData, encoding: .utf8) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
        }
        lock.unlock()
        for line in lines { handler(line) }
    }
}

/// Explicitly `nonisolated` — the project's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` setting
/// would otherwise make every method here MainActor-isolated, which is exactly wrong for a type
/// whose whole job is shelling out to `/usr/bin/git` synchronously and getting called from
/// `Task.detached` closures all over `AppState` to keep that off the main thread. `rootURL: URL`
/// is the only stored state and is `Sendable`, so there's no actor-isolated state to protect.
nonisolated struct GitRepository {
    let rootURL: URL

    @discardableResult
    private func run(_ arguments: [String], input: Data? = nil, progress: (@Sendable (String) -> Void)? = nil) throws -> String {
        let (output, errorOutput, exitCode) = try runRaw(arguments, input: input, progress: progress)
        if exitCode != 0 {
            // git writes its actual fatal/error text to stderr, not stdout — stdout is usually
            // empty on failure, which previously made every `GitError.commandFailed` message
            // blank and broke callers (like `push`) that pattern-match on the message text.
            let message = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitError.commandFailed(message.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines) : message)
        }
        return output
    }

    /// Runs git without treating a non-zero exit as an error, for commands
    /// (like `diff --no-index`) that use the exit code to report "differences found".
    ///
    /// When `progress` is supplied, stderr is streamed line-by-line as the process runs (instead of
    /// read in one shot at the end) so callers like `push(branch:progress:)` can surface git's own
    /// progress meter live. git repaints that meter via `\r`, not `\n`, so `ProgressLineAccumulator`
    /// splits on either.
    private func runRaw(_ arguments: [String], input: Data? = nil, progress: (@Sendable (String) -> Void)? = nil) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = rootURL
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        // `input` feeds git's stdin — used by the `--pathspec-from-file=-` callers to pass a
        // huge path list that would overflow `ARG_MAX` on the command line. It's written on a
        // dedicated thread (like the drain threads below) because the payload can be well over
        // the ~64KB pipe buffer, so a blocking write from the calling thread could deadlock
        // against git before it has fully drained stdin.
        let stdinPipe: Pipe? = input.map { _ in Pipe() }
        if let stdinPipe { process.standardInput = stdinPipe }

        let accumulator = progress.map { ProgressLineAccumulator(handler: $0) }

        try process.run()

        if let stdinPipe, let input {
            let stdinThread = Thread {
                let handle = stdinPipe.fileHandleForWriting
                if !input.isEmpty { try? handle.write(contentsOf: input) }
                try? handle.close()
            }
            stdinThread.qualityOfService = .userInitiated
            stdinThread.stackSize = 1 << 20
            stdinThread.start()
        }

        // Drain both pipes on dedicated background threads concurrently — reading either pipe
        // fully before touching the other can deadlock: if the unread pipe's OS buffer (~64KB)
        // fills up, git blocks trying to write to it, the process never exits/closes its pipes,
        // and the read on the other pipe never sees EOF. A verbose command with large output on
        // both streams (e.g. a noisy merge/push) could hang the app indefinitely without this.
        //
        // These are raw `Thread`s, not `DispatchQueue.global`. `runRaw` is called synchronously
        // from `Task.detached` closures, which run on the Swift concurrency cooperative pool —
        // the same capped workqueue that backs `DispatchQueue.global`. If enough of those tasks
        // are parked here in a blocking wait at once, the workqueue is at its thread ceiling and
        // never schedules the drain blocks, so they never run and every caller wedges. (Swift
        // Testing's parallel suites hit exactly this.) A dedicated `Thread` is always scheduled
        // regardless of pool pressure. QoS is pinned to match the (typically `.userInitiated`)
        // caller blocking on the semaphores below, so the Thread Performance Checker doesn't
        // flag the wait as a priority inversion.
        //
        // stderr is drained the same way whether or not `progress` is set (rather than via a
        // `FileHandle.readabilityHandler`): a readability handler fires on a private GCD queue
        // that races the teardown read on the calling thread, and clearing it doesn't wait for
        // an in-flight block — so the handler could read git's final "fatal: …" chunk off the
        // pipe (making the teardown read see only EOF) but not yet have appended it to the
        // accumulator when `finalData` is read, surfacing as a bogus `commandFailed("")`.
        var outData = Data()
        var errData = Data()
        let stdoutDone = DispatchSemaphore(value: 0)
        let stderrDone = DispatchSemaphore(value: 0)

        let stdoutThread = Thread {
            outData = stdout.fileHandleForReading.readDataToEndOfFile()
            stdoutDone.signal()
        }
        let stderrThread = Thread {
            let handle = stderr.fileHandleForReading
            while case let chunk = handle.availableData, !chunk.isEmpty {
                errData.append(chunk)
                accumulator?.append(chunk)
            }
            stderrDone.signal()
        }
        for thread in [stdoutThread, stderrThread] {
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }

        process.waitUntilExit()
        stdoutDone.wait()
        stderrDone.wait()

        let output = String(data: outData, encoding: .utf8) ?? ""
        let errorOutput = String(data: errData, encoding: .utf8) ?? ""
        return (output, errorOutput, process.terminationStatus)
    }

    /// Runs a git subcommand that supports `--pathspec-from-file`, passing `paths` as a
    /// NUL-separated list on **stdin** instead of as command-line arguments.
    ///
    /// A command-line pathspec list for a large selection (tens of thousands of files)
    /// overflows the kernel's argv/environment size limit; `Process.run()` reports that as an
    /// uncaught `NSInvalidArgumentException`, which aborts the whole app rather than throwing.
    /// Stdin has no comparable limit, so the whole list goes in one invocation. `fixedArguments`
    /// is everything up to the pathspec source, e.g. `["add", "-f"]` →
    /// `git add -f --pathspec-from-file=- --pathspec-file-nul`. A no-op that spawns nothing when
    /// `paths` is empty; the first non-zero exit propagates as `GitError`.
    private func runPathspec(_ fixedArguments: [String], paths: [String]) throws {
        guard !paths.isEmpty else { return }
        try run(
            fixedArguments + ["--pathspec-from-file=-", "--pathspec-file-nul"],
            input: Self.nulPathspecInput(paths)
        )
    }

    /// NUL-separated `--pathspec-from-file` payload. Each path is given the `:(literal)` magic
    /// prefix so a leading `:` or `*` in a filename is taken verbatim — the same guarantee the
    /// trailing `--` used to give when these lists went on the command line.
    private static func nulPathspecInput<S: Sequence>(_ paths: S) -> Data where S.Element == String {
        Data(paths.map { ":(literal)" + $0 }.joined(separator: "\u{0}").utf8)
    }

    /// The GitHub "owner" (user or org) for this repo's `origin` remote, parsed locally from the
    /// remote URL — no network call, so it works offline and for private repos without needing a
    /// GitHub token. Returns `nil` if there's no `origin` or it isn't a github.com URL.
    func githubOwner() -> String? {
        originRemoteURL().flatMap(Self.githubOwner(fromRemoteURL:))
    }

    /// `origin`'s URL with any credentials removed (see `redactedRemoteURL`), or `nil` with no
    /// `origin` remote. Everything in the app that shows or copies the remote goes through this,
    /// so a token embedded in the URL is never put on screen, read by VoiceOver, or copied.
    func originRemoteURL() -> String? {
        guard let url = try? run(["remote", "get-url", "origin"]) else { return nil }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Self.redactedRemoteURL(trimmed)
    }

    /// Strips credentials from a URL-form remote: the password always, and for http(s) the
    /// user too — "https://TOKEN@github.com/…" puts a token in the user slot. An ssh user
    /// ("ssh://git@host/…") and scp-style remotes ("git@host:path") carry no secret and are
    /// left as they are.
    static func redactedRemoteURL(_ url: String) -> String {
        guard url.contains("://"), var components = URLComponents(string: url) else { return url }
        guard components.user != nil || components.password != nil else { return url }
        components.password = nil
        if let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            components.user = nil
        }
        return components.string ?? url
    }

    /// The path segments after the host of a github.com remote, in any of git's URL forms —
    /// "git@github.com:owner/repo.git", "https://github.com/owner/repo(.git)",
    /// "ssh://git@github.com:22/owner/repo.git" — or `nil` for any other host. The host must be
    /// exactly github.com (or www.), not merely end with it. The single parser behind both
    /// `githubOwner(fromRemoteURL:)` and `githubWebURL(fromRemoteURL:)`.
    static func githubPathComponents(fromRemoteURL url: String) -> [String]? {
        let host: String
        let path: String
        if url.contains("://") {
            guard let components = URLComponents(string: url), let componentHost = components.host else { return nil }
            host = componentHost
            path = components.path
        } else {
            // scp-style "[user@]host:path".
            guard let colon = url.firstIndex(of: ":") else { return nil }
            let authority = url[..<colon]
            guard !authority.contains("/") else { return nil }
            host = String(authority.split(separator: "@").last ?? authority)
            path = String(url[url.index(after: colon)...])
        }
        let normalizedHost = host.lowercased()
        guard normalizedHost == "github.com" || normalizedHost == "www.github.com" else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard let owner = parts.first, !owner.isEmpty else { return nil }
        return parts
    }

    /// "…github.com…/owner/repo(.git)" -> https://github.com/owner/repo. `nil` for anything
    /// not on github.com, or without both an owner and a repo.
    static func githubWebURL(fromRemoteURL url: String) -> URL? {
        guard let parts = githubPathComponents(fromRemoteURL: url), parts.count >= 2 else { return nil }
        var name = parts[1]
        if name.hasSuffix(".git") { name = String(name.dropLast(4)) }
        guard !name.isEmpty else { return nil }
        return URL(string: "https://github.com/\(parts[0])/\(name)")
    }

    /// "git@github.com:owner/repo.git" or "https://github.com/owner/repo.git" -> "owner".
    static func githubOwner(fromRemoteURL url: String) -> String? {
        githubPathComponents(fromRemoteURL: url)?.first
    }

    /// The remote and branch name `localBranch` tracks — "fix" tracking origin/feature/fix is
    /// ("origin", "feature/fix") — from its `branch.<name>.remote`/`.merge` config. `nil` when
    /// it has no upstream.
    func upstream(ofBranch localBranch: String) -> (remote: String, branch: String)? {
        guard let remote = try? run(["config", "--get", "branch.\(localBranch).remote"]).trimmingCharacters(in: .whitespacesAndNewlines),
              let merge = try? run(["config", "--get", "branch.\(localBranch).merge"]).trimmingCharacters(in: .whitespacesAndNewlines),
              !remote.isEmpty, !merge.isEmpty else { return nil }
        let prefix = "refs/heads/"
        let branch = merge.hasPrefix(prefix) ? String(merge.dropFirst(prefix.count)) : merge
        return (remote, branch)
    }

    /// Derives the folder name git itself would use for a clone destination, e.g.
    /// "https://github.com/user/repo.git" -> "repo".
    static func repoName(fromURLString urlString: String) -> String {
        var name = (urlString as NSString).lastPathComponent
        if name.hasSuffix(".git") {
            name = String(name.dropLast(4))
        }
        return name.isEmpty ? "repository" : name
    }

    /// Whether `url` is a git repository's working tree root — i.e. it has a `.git` entry.
    /// Covers both a plain repo (`.git` directory) and a worktree/submodule (`.git` file
    /// pointing elsewhere), same as `git rev-parse` would accept, without shelling out.
    static func isGitRepository(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
    }

    /// Whether `/usr/bin/git` actually works. On a Mac without Xcode or the Command Line Tools
    /// installed, `/usr/bin/git` still exists as a stub that pops up the system "install Command
    /// Line Tools" dialog and exits non-zero rather than failing to launch — so a `try? Process()`
    /// existence check isn't enough; this has to actually run it and check the result.
    static func isGitAvailable() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--version"]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return false
        }

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        _ = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else { return false }
        let output = String(data: outData, encoding: .utf8) ?? ""
        return output.hasPrefix("git version")
    }

    /// Runs `git clone` directly (not via the instance `run`/`runRaw` helpers, which pin
    /// `currentDirectoryURL` to an already-existing `rootURL` — the clone destination doesn't
    /// exist yet). `--progress` plus the same live-stderr-streaming setup as `runRaw(_:progress:)`
    /// lets a caller (`AppState.cloneRepo`) surface git's own "Receiving objects: 42% (5/12)"-style
    /// meter while the clone is still in flight.
    static func clone(from urlString: String, into destination: URL, progress: (@Sendable (String) -> Void)? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = destination.deletingLastPathComponent()
        process.arguments = ["clone", "--progress", urlString, destination.path]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let accumulator = progress.map { ProgressLineAccumulator(handler: $0) }

        try process.run()

        // Drain both pipes on dedicated background threads — see `runRaw(_:progress:)` for the
        // full rationale: reading one pipe fully before the other can deadlock a chatty clone,
        // a raw `Thread` (not `DispatchQueue.global`) stays clear of cooperative-pool starvation,
        // and looping `availableData` into the accumulator avoids the readability-handler race
        // where git's final stderr chunk is read off the pipe but not yet appended when the
        // result is inspected.
        var errData = Data()
        let stdoutDone = DispatchSemaphore(value: 0)
        let stderrDone = DispatchSemaphore(value: 0)

        let stdoutThread = Thread {
            _ = stdout.fileHandleForReading.readDataToEndOfFile()
            stdoutDone.signal()
        }
        let stderrThread = Thread {
            let handle = stderr.fileHandleForReading
            while case let chunk = handle.availableData, !chunk.isEmpty {
                errData.append(chunk)
                accumulator?.append(chunk)
            }
            stderrDone.signal()
        }
        for thread in [stdoutThread, stderrThread] {
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }

        process.waitUntilExit()
        stdoutDone.wait()
        stderrDone.wait()

        if process.terminationStatus != 0 {
            let errorOutput = String(data: errData, encoding: .utf8) ?? ""
            throw GitError.commandFailed(errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func branches() throws -> [GitBranch] {
        let output = try run(["for-each-ref", "--format=%(refname:short)|%(HEAD)", "refs/heads/"])
        return output
            .split(separator: "\n")
            .map { line -> GitBranch in
                let parts = line.split(separator: "|", maxSplits: 1)
                let name = String(parts[0])
                let isCurrent = parts.count > 1 && parts[1] == "*"
                return GitBranch(name: name, isCurrent: isCurrent)
            }
    }

    /// Remote branches that don't have a matching local branch yet — the candidates for "check out
    /// a branch that only exists on the remote". `lstrip=2` drops the `refs/remotes/` prefix,
    /// leaving `origin/craft-4/production`; the first path component is the remote name, the rest is
    /// the branch name. `origin/HEAD` (the remote's default-branch symref) is skipped. Sorted by
    /// branch name for a stable menu order.
    func remoteBranchesWithoutLocalCounterpart() throws -> [GitRemoteBranch] {
        let localNames = Set(try branches().map(\.name))
        let output = try run(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/remotes/"])
        var seen = Set<String>()
        return output
            .split(separator: "\n")
            .compactMap { line -> GitRemoteBranch? in
                let ref = String(line)
                let parts = ref.split(separator: "/", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                let name = String(parts[1])
                guard name != "HEAD", !localNames.contains(name), seen.insert(name).inserted else { return nil }
                return GitRemoteBranch(name: name, upstreamRef: ref)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Creates a local branch tracking a remote-tracking ref and switches to it in one step
    /// (`git checkout -b <name> --track <upstreamRef>`) — the "check out a remote-only branch"
    /// path. `--track` is git's default when branching off a remote-tracking ref, but stating it
    /// keeps the intent explicit and independent of `branch.autoSetupMerge` config.
    func checkoutRemoteBranch(_ branch: GitRemoteBranch, progress: (@Sendable (String) -> Void)? = nil) throws {
        try run(["checkout", "--progress", "-b", branch.name, "--track", branch.upstreamRef], progress: progress)
    }

    /// Local branches whose configured upstream no longer exists on the remote — the remote branch
    /// was deleted, or renamed (which git can't tell apart from a delete). `git fetch --prune`
    /// clears the stale `origin/*` tracking ref; the local branch that pointed at it stays behind
    /// until removed explicitly. `nobracket` makes `%(upstream:track)` emit `gone` rather than
    /// `[gone]`. The current branch is included if it qualifies — the caller decides what to do
    /// with it (it can't be deleted while checked out).
    func branchesWithGoneUpstream() throws -> [String] {
        let output = try run([
            "for-each-ref",
            "--format=%(refname:short)|%(upstream:track,nobracket)",
            "refs/heads/",
        ])
        return output
            .split(separator: "\n")
            .compactMap { line -> String? in
                let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1] == "gone" else { return nil }
                return String(parts[0])
            }
    }

    func tags() throws -> [GitTag] {
        let output = try run(["for-each-ref", "--format=%(refname:short)|%(objectname)", "refs/tags/"])
        return output
            .split(separator: "\n")
            .compactMap { line -> GitTag? in
                let parts = line.split(separator: "|", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return GitTag(name: String(parts[0]), sha: String(parts[1]))
            }
    }

    func createTag(named name: String, at sha: String) throws {
        try run(["tag", name, sha])
    }

    func deleteTag(named name: String) throws {
        try run(["tag", "-d", name])
    }

    /// Two-letter porcelain codes git uses for unmerged (conflicted) paths — these don't fit the
    /// normal "prefer worktree char over index char" scheme since e.g. `AA`/`DD` have no `U` at all.
    private static let conflictStatusCodes: Set<String> = ["UU", "AA", "DD", "AU", "UA", "DU", "UD"]

    func statusEntries() throws -> [ChangedFile] {
        // `--no-optional-locks` stops git from refreshing/rewriting `.git/index`'s stat cache as
        // a side effect of `status` — without it, every status call bumps the index's mtime,
        // which `RepoWatcher`'s FSEvents stream (watching the whole repo, `.git` included) picks
        // up as an external change and reacts to by calling `handleExternalChange()`, which in
        // turn calls `statusEntries()` again while `.workingChanges` is selected — a self-sustaining
        // refresh loop that starves in-flight diff loads (their cache-generation guard keeps
        // getting invalidated before the git process returns) and, once the user selects a commit
        // or stash, zeroes the sidebar's uncommitted-changes count via a stray leftover firing.
        let output = try run(["--no-optional-locks", "status", "--porcelain=v1", "--untracked-files=all"])
        return output
            .split(separator: "\n")
            .compactMap { line -> ChangedFile? in
                guard line.count > 3 else { return nil }
                let indexStatus = line[line.startIndex]
                let workTreeStatus = line[line.index(after: line.startIndex)]
                var rawPath = String(line.dropFirst(3))

                let status: FileChangeStatus
                if Self.conflictStatusCodes.contains(String(indexStatus) + String(workTreeStatus)) {
                    status = .conflicted
                } else if indexStatus == "R" || workTreeStatus == "R" {
                    // A rename can only be reported in the index column ("R "/"RM"/"RD") — never
                    // let a worktree-column edit on top of it (e.g. "RM") fall through to
                    // `.modified` below and lose the rename/oldPath split.
                    status = .renamed
                } else {
                    let statusChar = workTreeStatus != " " ? workTreeStatus : indexStatus
                    status = FileChangeStatus(rawValue: String(statusChar)) ?? .unknown
                }
                // Renamed entries are formatted as "old -> new" — only the destination path is
                // the file's current path.
                var oldPath: String?
                if status == .renamed, let arrowRange = rawPath.range(of: " -> ") {
                    oldPath = Self.unquoteGitPath(String(rawPath[..<arrowRange.lowerBound]))
                    rawPath = String(rawPath[arrowRange.upperBound...])
                }
                let path = Self.unquoteGitPath(rawPath)
                return ChangedFile(path: path, status: status, oldPath: oldPath)
            }
    }

    /// Latest filesystem modification date across the given working-tree-relative paths.
    /// Deleted files have nothing on disk to stat, so they're skipped rather than counted.
    func lastModifiedDate(for paths: [String]) -> Date? {
        let fileManager = FileManager.default
        return paths.compactMap { path -> Date? in
            let attributes = try? fileManager.attributesOfItem(atPath: rootURL.appendingPathComponent(path).path)
            return attributes?[.modificationDate] as? Date
        }.max()
    }

    /// Git quotes a pathname as a C-style double-quoted string (escaping spaces-adjacent
    /// quote/backslash characters and any non-ASCII bytes as octal escapes) whenever the raw
    /// path would otherwise be ambiguous in porcelain/name-status output. Left unquoted, a path
    /// like `"foo bar.txt"` gets passed to later git commands (checkout/clean/add) as if the
    /// file were literally named with quote characters, so those commands silently fail to find it.
    static func unquoteGitPath(_ raw: String) -> String {
        guard raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 else { return raw }
        let inner = raw.dropFirst().dropLast()
        var bytes: [UInt8] = []
        let chars = Array(inner)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                switch next {
                case "\"": bytes.append(0x22); i += 2
                case "\\": bytes.append(0x5C); i += 2
                case "n": bytes.append(0x0A); i += 2
                case "t": bytes.append(0x09); i += 2
                case "r": bytes.append(0x0D); i += 2
                case "a": bytes.append(0x07); i += 2
                case "b": bytes.append(0x08); i += 2
                case "f": bytes.append(0x0C); i += 2
                case "v": bytes.append(0x0B); i += 2
                default:
                    if next.isNumber {
                        var digits = ""
                        var j = i + 1
                        while j < chars.count, digits.count < 3, chars[j].isNumber {
                            digits.append(chars[j])
                            j += 1
                        }
                        if let value = UInt8(digits, radix: 8) {
                            bytes.append(value)
                            i = j
                        } else {
                            bytes.append(contentsOf: Array(String(c).utf8))
                            i += 1
                        }
                    } else {
                        bytes.append(contentsOf: Array(String(next).utf8))
                        i += 2
                    }
                }
            } else {
                bytes.append(contentsOf: Array(String(c).utf8))
                i += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8) ?? raw
    }

    func diff(for file: ChangedFile, ignoreWhitespace: Bool = false) throws -> String {
        let whitespaceFlags = ignoreWhitespace ? ["-w"] : []
        if file.status == .untracked {
            // `--no-index` exits 1 when a diff is found (not an error) and 2 on a real failure.
            let (stdout, stderr, exitCode) = try runRaw(["diff", "--no-index"] + whitespaceFlags + ["--", "/dev/null", file.path])
            if exitCode == 2 {
                throw GitError.commandFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return stdout
        }
        // Against `HEAD`, not a plain `git diff` (which is index-vs-working-tree only) — the
        // "Uncommitted Changes" row is meant to show *everything* not yet committed, staged or
        // not. A file that's fully staged with no further edits has an empty index/working-tree
        // delta, so a plain `git diff` came back empty and the pane showed nothing even though
        // `statusEntries()` (which diffs against `HEAD` via porcelain status) correctly still
        // listed the file as changed.
        return try run(["diff", "HEAD"] + whitespaceFlags + ["--", file.path])
    }

    /// Like `runRaw`, but returns raw `Data` instead of decoding as UTF-8 — needed for binary
    /// blob contents (images) where `git show` output isn't valid text.
    private func runRawData(_ arguments: [String]) throws -> (stdout: Data, exitCode: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = rootURL
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        _ = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (outData, process.terminationStatus)
    }

    private func blobData(_ spec: String) -> Data? {
        guard let result = try? runRawData(["show", spec]) else { return nil }
        return result.exitCode == 0 ? result.stdout : nil
    }

    /// Returns the "before"/"after" raw bytes of a file for image diffing. A `nil` side means
    /// the file doesn't exist on that side (newly added, or deleted).
    func imageContents(for file: ChangedFile, in source: ChangeSource) -> (old: Data?, new: Data?) {
        switch source {
        case .workingChanges:
            let newData: Data? = file.status == .deleted
                ? nil
                : try? Data(contentsOf: rootURL.appendingPathComponent(file.path))
            let oldData: Data? = (file.status == .untracked || file.status == .added)
                ? nil
                : blobData("HEAD:\(file.path)")
            return (oldData, newData)
        case .stash:
            // An untracked file's blob lives under `stash@{0}^3` (the separate untracked-files
            // commit `-u` creates), not the main stash tree — `stash@{0}:path` fails outright for
            // it (confirmed empirically), so this needs its own branch rather than reusing the
            // tracked-file logic below.
            if file.status == .untracked {
                return (nil, blobData("stash@{0}^3:\(file.path)"))
            }
            let newData = file.status == .deleted ? nil : blobData("stash@{0}:\(file.path)")
            let oldData = file.status == .added ? nil : blobData("stash@{0}^1:\(file.path)")
            return (oldData, newData)
        case .commit(let commit):
            let newData = file.status == .deleted ? nil : blobData("\(commit.sha):\(file.path)")
            let oldData = file.status == .added ? nil : blobData("\(commit.sha)^:\(file.path)")
            return (oldData, newData)
        }
    }

    /// `--progress` forces git's "Updating files: 45% (1234/2741)" meter even though stderr is a
    /// pipe, so `AppState.selectBranch` can show how far a big switch has got. git only starts
    /// printing it once the switch has run for a moment, so a quick checkout reports nothing.
    func checkout(branch: String, progress: (@Sendable (String) -> Void)? = nil) throws {
        try run(["checkout", "--progress", branch], progress: progress)
    }

    /// How disruptive switching to `branch` would be, measured before touching the working tree —
    /// lets `AppState.selectBranch` warn before a switch to some long-forgotten branch rewrites
    /// tens of thousands of files. `--name-only` is a pure tree-to-tree comparison (no blob
    /// contents read), so it stays cheap even when the answer is huge.
    struct CheckoutImpact {
        var changedFileCount: Int
        /// Commits on the current HEAD that `branch` doesn't have — i.e. how far behind it is.
        var commitsBehind: Int
        /// Commits on `branch` that the current HEAD doesn't have.
        var commitsAhead: Int
        var lastCommitDate: Date?
    }

    func checkoutImpact(to branch: String) -> CheckoutImpact? {
        let ref = "refs/heads/\(branch)"
        guard let names = try? run(["diff", "--no-renames", "--name-only", "-z", "HEAD", ref, "--"]) else {
            return nil
        }
        let changedFileCount = names.split(separator: "\0").count
        var behind = 0
        var ahead = 0
        if let counts = try? run(["rev-list", "--left-right", "--count", "HEAD...\(ref)"]) {
            let parts = counts.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            if parts.count == 2 {
                behind = parts[0]
                ahead = parts[1]
            }
        }
        let lastCommitDate = (try? run(["log", "-1", "--format=%ct", ref]))
            .flatMap { TimeInterval($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .map { Date(timeIntervalSince1970: $0) }
        return CheckoutImpact(
            changedFileCount: changedFileCount,
            commitsBehind: behind,
            commitsAhead: ahead,
            lastCommitDate: lastCommitDate
        )
    }

    /// How `current` and `other` relate to each other for the merge modal: whether one is a
    /// straight continuation of the other (fast-forward possible) or they've both moved on
    /// (a real merge commit is unavoidable).
    struct MergePreview {
        enum AheadSide { case current, other }
        enum Relationship: Equatable {
            case identical
            case ancestor(aheadSide: AheadSide)
            case diverged

            static func == (lhs: Relationship, rhs: Relationship) -> Bool {
                switch (lhs, rhs) {
                case (.identical, .identical), (.diverged, .diverged): return true
                case let (.ancestor(l), .ancestor(r)): return l == r
                default: return false
                }
            }
        }
        var relationship: Relationship
        /// Commits reachable from `current` but not `other`, newest first, capped at the preview's
        /// `uniqueCommitCap`.
        var currentUniqueCommits: [GitCommit]
        var currentUniqueTotalCount: Int
        /// Commits reachable from `other` but not `current`.
        var otherUniqueCommits: [GitCommit]
        var otherUniqueTotalCount: Int
        /// Shared ancestry, walked back from the merge-base.
        var sharedCommits: [GitCommit]
        var sharedTotalCount: Int
    }

    /// The best common ancestor of two branches — where their histories last agreed before
    /// diverging. Used both to size the "changes on both branches" list and, by the merge modal,
    /// as the base for a conflict dry-run.
    func mergeBase(_ a: String, _ b: String) throws -> String {
        try run(["merge-base", a, b]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Everything the merge modal needs to show for a `current`/`other` branch pair, computed
    /// without touching the working tree or the index. `current`/`other` are branch names (not
    /// refs) — the current branch is always HEAD's own branch.
    func mergePreview(current: String, other: String, uniqueCommitCap: Int = 5) throws -> MergePreview {
        let counts = try run(["rev-list", "--left-right", "--count", "\(other)...\(current)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .compactMap { Int($0) }
        guard counts.count == 2 else {
            throw GitError.commandFailed("Could not determine the relationship between \(current) and \(other).")
        }
        let otherUniqueTotalCount = counts[0]
        let currentUniqueTotalCount = counts[1]

        let relationship: MergePreview.Relationship
        switch (currentUniqueTotalCount, otherUniqueTotalCount) {
        case (0, 0): relationship = .identical
        case (0, _): relationship = .ancestor(aheadSide: .other)
        case (_, 0): relationship = .ancestor(aheadSide: .current)
        default: relationship = .diverged
        }

        let currentUniqueCommits = currentUniqueTotalCount > 0
            ? try commitLog(range: "\(other)..\(current)", limit: uniqueCommitCap)
            : []
        let otherUniqueCommits = otherUniqueTotalCount > 0
            ? try commitLog(range: "\(current)..\(other)", limit: uniqueCommitCap)
            : []

        let base = try mergeBase(current, other)
        let sharedTotalCount = (try? run(["rev-list", "--count", base])
            .trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap(Int.init) ?? 0
        let sharedCommits = try commitLog(range: base, limit: uniqueCommitCap)

        return MergePreview(
            relationship: relationship,
            currentUniqueCommits: currentUniqueCommits,
            currentUniqueTotalCount: currentUniqueTotalCount,
            otherUniqueCommits: otherUniqueCommits,
            otherUniqueTotalCount: otherUniqueTotalCount,
            sharedCommits: sharedCommits,
            sharedTotalCount: sharedTotalCount
        )
    }

    /// Everything the branch compare sheet shows about a local branch, gathered without checking
    /// it out. See `compareBranch(_:base:isDefaultBranch:)`.
    struct BranchComparison {
        enum Verdict: Equatable {
            /// Every commit is in the base branch.
            case merged
            /// The commits aren't in the base's history, but their changes are (squash merge,
            /// rebase, cherry-pick).
            case contentIncluded
            /// Nothing would be lost by deleting it (it's `merged` or `contentIncluded`), but it was
            /// used within `recentUseInterval`, so it's probably still wanted.
            case recentlyUsed
            /// Not in the base, but every commit is on a remote (or in the base).
            case backedUpOnRemote
            /// `localOnlyCount` commits are neither in the base nor on any remote.
            case unmerged(localOnlyCount: Int)
            /// The default branch itself — compared for information only.
            case notApplicable
        }

        enum Upstream: Equatable {
            case none
            case inSync(String)
            /// `track` is git's own "ahead 1, behind 2".
            case outOfSync(String, track: String)
            case gone(String)
        }

        var baseName: String
        var isDefaultBranch: Bool
        /// Commits on the branch that aren't in the base.
        var aheadCount: Int
        /// Commits in the base that the branch doesn't have.
        var behindCount: Int
        var isContentIncluded: Bool
        /// Commits that are neither in the base nor on any remote-tracking ref.
        var localOnlyCount: Int
        var upstream: Upstream
        /// Set when the branch is checked out in a worktree, where git refuses to delete it.
        var worktreePath: String?
        var lastCommit: GitCommit?
        /// Newest of the `aheadCount` commits.
        var uniqueCommits: [GitCommit]
        var lastFetchDate: Date?
        /// Latest of the tip commit, the branch's own reflog (commits, creation, pulls) and
        /// checkouts to or from it in this worktree.
        var lastUsedDate: Date?

        static let recentUseInterval: TimeInterval = 14 * 24 * 60 * 60

        func verdict(asOf now: Date = Date()) -> Verdict {
            if isDefaultBranch { return .notApplicable }
            if aheadCount == 0 || isContentIncluded {
                let isInUse = worktreePath != nil
                let isRecent = lastUsedDate.map { now.timeIntervalSince($0) < Self.recentUseInterval } ?? false
                if isInUse || isRecent { return .recentlyUsed }
                return aheadCount == 0 ? .merged : .contentIncluded
            }
            return localOnlyCount == 0 ? .backedUpOnRemote : .unmerged(localOnlyCount: localOnlyCount)
        }
    }

    /// What a branch should be compared with: the remote's default branch, else a local
    /// `main`/`master`, else the current branch. The default branch itself is compared with the
    /// current one. `nil` when there's nothing to compare with.
    static func comparisonBase(
        for branch: String, defaultBranch: String?, localBranches: [String], current: String?
    ) -> (name: String, isDefaultBranch: Bool)? {
        let mainline = defaultBranch ?? ["main", "master"].first { localBranches.contains($0) }
        if let mainline, mainline != branch { return (mainline, false) }
        guard let current, current != branch else { return nil }
        return (current, mainline == branch)
    }

    /// Compares local `branch` with `base`, touching no refs, index or working tree. Both
    /// `origin/<base>` and the local `<base>` count: the local one can be behind a merge made on
    /// the server, or hold a merge that isn't pushed yet. Full ref names throughout, so a tag with
    /// the same name is never picked up instead.
    func compareBranch(
        _ branch: String, base: String, isDefaultBranch: Bool, commitCap: Int = 20
    ) throws -> BranchComparison {
        let ref = "refs/heads/\(branch)"
        let baseRefs = ["refs/remotes/origin/\(base)", "refs/heads/\(base)"].filter {
            (try? run(["rev-parse", "--verify", "--quiet", "\($0)^{commit}"])) != nil
        }
        guard let primaryBase = baseRefs.first else {
            throw GitError.commandFailed("The branch \u{201C}\(base)\u{201D} could not be found.")
        }

        let aheadCount = try commitCount([ref, "--not"] + baseRefs)
        let behindCount = try commitCount([primaryBase, "--not", ref])
        let localOnlyCount = aheadCount == 0 ? 0 : try commitCount([ref, "--not"] + baseRefs + ["--remotes"])
        let isContentIncluded = aheadCount > 0 && baseRefs.contains { isContent(of: ref, includedIn: $0) }

        let info = try run([
            "for-each-ref",
            "--format=%(upstream:short)%1f%(upstream:track,nobracket)%1f%(worktreepath)",
            ref,
        ])
        .trimmingCharacters(in: .newlines)
        .components(separatedBy: Self.fieldSeparator)
        let upstreamName = info.first ?? ""
        let track = info.count > 1 ? info[1] : ""
        let worktreePath = info.count > 2 ? info[2] : ""

        let upstream: BranchComparison.Upstream
        if upstreamName.isEmpty {
            upstream = .none
        } else if track == "gone" {
            upstream = .gone(upstreamName)
        } else {
            upstream = track.isEmpty ? .inSync(upstreamName) : .outOfSync(upstreamName, track: track)
        }

        let lastCommit = try commitLog(revisions: [ref], limit: 1).first
        return BranchComparison(
            baseName: base,
            isDefaultBranch: isDefaultBranch,
            aheadCount: aheadCount,
            behindCount: behindCount,
            isContentIncluded: isContentIncluded,
            localOnlyCount: localOnlyCount,
            upstream: upstream,
            worktreePath: worktreePath.isEmpty ? nil : worktreePath,
            lastCommit: lastCommit,
            uniqueCommits: aheadCount > 0
                ? try commitLog(revisions: [ref, "--not"] + baseRefs, limit: commitCap) : [],
            lastFetchDate: lastFetchDate(),
            lastUsedDate: [lastCommit?.date, lastReflogDate(ofBranch: branch)].compactMap { $0 }.max()
        )
    }

    private func commitCount(_ revisions: [String]) throws -> Int {
        let output = try run(["rev-list", "--count"] + revisions + ["--"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(output) else {
            throw GitError.commandFailed("Could not count the commits on this branch.")
        }
        return count
    }

    /// Whether `base` already has `ref`'s changes even though it lacks its commits. Any failure
    /// (conflicts, unrelated histories, a git too old for `--write-tree`) answers false, so
    /// uncertainty never reads as "safe to delete".
    private func isContent(of ref: String, includedIn base: String) -> Bool {
        // Squash merge: merging the branch now would leave base's files exactly as they are.
        if let merged = try? runRaw(["merge-tree", "--write-tree", base, ref]), merged.exitCode == 0,
           let baseTree = try? run(["rev-parse", "\(base)^{tree}"]) {
            let mergedTree = merged.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !mergedTree.isEmpty, mergedTree == baseTree.trimmingCharacters(in: .whitespacesAndNewlines) {
                return true
            }
        }
        // Rebase/cherry-pick: each commit has an equivalent in base. `git cherry` skips merge
        // commits, so it proves nothing about a range containing one.
        guard let merges = try? commitCount(["--merges", ref, "--not", base]), merges == 0,
              let cherry = try? run(["cherry", base, ref]) else { return false }
        let lines = cherry.split(separator: "\n")
        return !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("-") }
    }

    /// When `branch` was last updated or checked out here, from the reflogs. A plain checkout only
    /// appears in HEAD's ("checkout: moving from a to b"). `nil` when reflogs are off or expired.
    private func lastReflogDate(ofBranch branch: String) -> Date? {
        func entries(_ ref: String, limit: Int) -> [(date: Date, message: String)] {
            let output = (try? run([
                "log", "-g", "-n", String(limit), "--date=unix", "--format=%gd%x1f%gs", ref, "--",
            ])) ?? ""
            return output.split(separator: "\n").compactMap { line in
                // `%gd` is "HEAD@{1700000000}" here.
                let parts = line.components(separatedBy: Self.fieldSeparator)
                guard parts.count == 2, let brace = parts[0].range(of: "@{", options: .backwards),
                      let seconds = TimeInterval(parts[0][brace.upperBound...].dropLast()) else { return nil }
                return (Date(timeIntervalSince1970: seconds), parts[1])
            }
        }
        let updated = entries("refs/heads/\(branch)", limit: 1).first?.date
        let checkedOut = entries("HEAD", limit: 2000).first { entry in
            let prefix = "checkout: moving from "
            guard entry.message.hasPrefix(prefix) else { return false }
            // Branch names can't contain spaces, so " to " is unambiguous.
            return entry.message.dropFirst(prefix.count).components(separatedBy: " to ").contains(branch)
        }?.date
        return [updated, checkedOut].compactMap { $0 }.max()
    }

    /// When this repo last fetched, from `FETCH_HEAD`'s modification date.
    private func lastFetchDate() -> Date? {
        guard let path = try? run(["rev-parse", "--git-path", "FETCH_HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // Relative to the repo normally, absolute in a linked worktree.
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : rootURL.appendingPathComponent(path)
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Creates a new branch off HEAD and switches to it in one step (`git checkout -b`).
    func createBranch(named name: String) throws {
        try run(["checkout", "-b", name])
    }

    /// Deletes a local branch (`git branch -D`) — a force delete rather than `-d` since the
    /// caller already shows its own "cannot be undone" confirmation, so there's no need for git's
    /// separate "not fully merged" safety check to block it with a second, less clear error.
    func deleteBranch(named name: String) throws {
        try run(["branch", "-D", name])
    }

    /// Force-deletes several local branches in one `git branch -D`. Backs the prune-gone-branches
    /// flow, which shows its own confirmation listing every name first. `git branch -D` reports a
    /// per-branch error but carries on for the rest, then exits non-zero — so a partial failure
    /// still throws, with the failing branch named in the message.
    func deleteBranches(named names: [String]) throws {
        guard !names.isEmpty else { return }
        try run(["branch", "-D"] + names)
    }

    /// Short SHA of HEAD, used to label a detached-HEAD state since there's no branch name to show.
    func currentHEADShortSHA() -> String? {
        (try? run(["rev-parse", "--short", "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `--prune`: drop remote-tracking refs (`origin/*`) for branches that no longer exist on the
    /// remote, so a branch deleted or renamed on the server stops lingering in Leaf's lists. Local
    /// branches that were tracking a now-pruned ref are left alone (git never deletes those on a
    /// fetch) — `branchesWithGoneUpstream()` surfaces them for the prune-branches menu action.
    func fetch() throws {
        try run(["fetch", "--prune"])
        // Refresh `origin/HEAD` (the remote's default-branch pointer) — a plain fetch never
        // corrects it once it's set, so a default-branch change on the server would otherwise go
        // unnoticed. Best effort: needs its own network round trip and silently no-ops on a
        // remote that doesn't advertise HEAD.
        _ = try? runRaw(["remote", "set-head", "origin", "--auto"])
    }

    /// The remote's default branch, read from the local `origin/HEAD` symref. This is git's own
    /// host-agnostic mechanism: `git clone` seeds `origin/HEAD` from whatever the remote advertises
    /// as its HEAD, and GitHub, GitLab, Bitbucket, Gitea and a plain bare repo all expose that.
    /// `fetch()` runs `git remote set-head origin --auto` to keep it current. Returns the short
    /// branch name (`main`), or nil when `origin/HEAD` isn't set (no `origin`, or never resolved).
    func defaultBranch() -> String? {
        guard let ref = try? run(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]) else {
            return nil
        }
        let prefix = "refs/remotes/origin/"
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        return String(trimmed.dropFirst(prefix.count))
    }

    /// `--no-rebase`: a plain `git pull` on a repo/user with no `pull.rebase`/`pull.ff` config set
    /// (git 2.27+) refuses outright with "fatal: Need to specify how to reconcile divergent
    /// branches" instead of pulling — Leaf has no rebase UI, so it always resolves divergence the
    /// traditional way (a merge commit) regardless of what's configured globally, rather than
    /// surfacing that fatal error and asking the user to go set a config value themselves.
    func pull() throws {
        try run(["pull", "--no-rebase"])
    }

    /// Pushes the current branch, setting up its upstream on the first push if none exists yet.
    /// `--progress` forces git to emit its normal progress meter even though stderr here is a pipe,
    /// not a tty (git otherwise suppresses it), which `progress` receives one line at a time.
    func push(branch: String, includeTags: Bool = false, progress: (@Sendable (String) -> Void)? = nil) throws {
        do {
            try run(["push", "--progress"], progress: progress)
        } catch let GitError.commandFailed(message) where message.contains("has no upstream branch") {
            try run(["push", "--progress", "--set-upstream", "origin", branch], progress: progress)
        }
        // Tags are a separate push: Leaf makes *lightweight* tags, which `--follow-tags` skips,
        // so the only way to carry them is an explicit `--tags`. Run it after the branch push
        // (a no-op "Everything up-to-date" when nothing's new) and only when local tags exist,
        // to skip a pointless second round-trip on repos that don't use tags.
        guard includeTags, let tags = try? tags(), !tags.isEmpty else { return }
        try run(["push", "--progress", "origin", "--tags"], progress: progress)
    }

    /// Combined status for the sidebar's per-repo status icon — count of files with uncommitted
    /// changes, plus ahead/behind vs. the upstream branch. Two separate git calls, same as
    /// `statusEntries()`/`aheadBehind()` are already used individually elsewhere; bundled into one
    /// struct so `RepoRowView` has a single value to poll for and store.
    ///
    /// `currentBranch`/`lastCommitDate` feed the command palette's rich repo rows (branch name
    /// plus "2h ago"); `RepoRowView` ignores them. `currentBranch` is the short SHA on a
    /// detached HEAD.
    struct SidebarSyncStatus: Equatable {
        var uncommittedChangeCount: Int
        var hasUpstream: Bool
        var aheadCount: Int
        var behindCount: Int
        var currentBranch: String? = nil
        var lastCommitDate: Date? = nil
    }

    func sidebarSyncStatus() -> SidebarSyncStatus {
        let uncommittedChangeCount = (try? statusEntries().count) ?? 0
        let head = headSummary()
        var status = SidebarSyncStatus(
            uncommittedChangeCount: uncommittedChangeCount,
            hasUpstream: false,
            aheadCount: 0,
            behindCount: 0,
            currentBranch: head.branch,
            lastCommitDate: head.lastCommitDate
        )
        if let counts = aheadBehind() {
            status.hasUpstream = true
            status.aheadCount = counts.ahead
            status.behindCount = counts.behind
        }
        return status
    }

    /// Current branch name (short SHA when detached) and HEAD's commit date, from a single
    /// `git log -1` — `%D`'s decoration list carries `HEAD -> <branch>` when on a branch and a
    /// bare `HEAD` when detached. Branch names can't contain spaces, so splitting on `", "` is
    /// safe. An unborn branch (no commits yet) has no log at all, so falls back to `symbolic-ref`.
    func headSummary() -> (branch: String?, lastCommitDate: Date?) {
        if let output = try? run(["log", "-1", "--format=%ct%x1f%h%x1f%D"]) {
            let fields = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\u{1F}")
            if fields.count == 3 {
                let date = TimeInterval(fields[0]).map { Date(timeIntervalSince1970: $0) }
                let decorations = fields[2].components(separatedBy: ", ")
                let branch = decorations
                    .first { $0.hasPrefix("HEAD -> ") }
                    .map { String($0.dropFirst("HEAD -> ".count)) }
                return (branch ?? fields[1], date)
            }
        }
        let branch = (try? run(["symbolic-ref", "--short", "-q", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (branch?.isEmpty == false ? branch : nil, nil)
    }

    /// Ahead/behind counts of the current branch relative to its upstream, or `nil` if it has none.
    func aheadBehind() -> (ahead: Int, behind: Int)? {
        guard let output = try? run(["rev-list", "--left-right", "--count", "@{upstream}...HEAD"]) else {
            return nil
        }
        let counts = output
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == "\t" || $0 == " " })
            .compactMap { Int($0) }
        guard counts.count == 2 else { return nil }
        return (ahead: counts[1], behind: counts[0])
    }

    private static let fieldSeparator = "\u{1F}"
    private static let recordSeparator = "\u{1E}"

    func commitLog(branch: String, limit: Int = 200) throws -> [GitCommit] {
        try commitLog(range: branch, limit: limit)
    }

    /// Same as `commitLog(branch:limit:)` but accepts any revspec git's `log` understands —
    /// in particular a two-dot range like `other..current` (commits reachable from `current`
    /// but not `other`), which `mergePreview(current:other:)` uses to list each side's unique
    /// commits.
    private func commitLog(range: String, limit: Int) throws -> [GitCommit] {
        try commitLog(revisions: [range], limit: limit)
    }

    private func commitLog(revisions: [String], limit: Int) throws -> [GitCommit] {
        // `%b` (the body) spans multiple lines, so records are delimited by an explicit record
        // separator rather than by newline.
        let format = ["%H", "%h", "%s", "%at", "%an", "%b"].joined(separator: Self.fieldSeparator) + Self.recordSeparator
        let output = try run(["log", "-n", String(limit), "--format=\(format)"] + revisions + ["--"])
        return output
            .components(separatedBy: Self.recordSeparator)
            .compactMap { record -> GitCommit? in
                // git puts a newline between entries, which lands at the start of each record.
                let parts = record.trimmingCharacters(in: .newlines).components(separatedBy: Self.fieldSeparator)
                guard parts.count == 6, let epochSeconds = TimeInterval(parts[3]) else { return nil }
                let date = Date(timeIntervalSince1970: epochSeconds)
                return GitCommit(
                    sha: parts[0], shortSha: parts[1], summary: parts[2], date: date, author: parts[4],
                    body: parts[5].trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
    }

    /// Parses `--name-status` output shared by both the commit and stash paths.
    private static func parseNameStatus(_ output: String) -> [ChangedFile] {
        output
            .split(separator: "\n")
            .compactMap { line -> ChangedFile? in
                let parts = line.split(separator: "\t")
                guard let first = parts.first, let last = parts.last, parts.count >= 2 else { return nil }
                let statusChar = first.first.map(String.init) ?? "?"
                let status = FileChangeStatus(rawValue: statusChar) ?? .unknown
                // Rename lines are "R100\told\tnew" — the middle field is the pre-rename path.
                let oldPath = (status == .renamed && parts.count >= 3) ? Self.unquoteGitPath(String(parts[1])) : nil
                return ChangedFile(path: Self.unquoteGitPath(String(last)), status: status, oldPath: oldPath)
            }
    }

    /// Cap on git's inexact (content-similarity) rename detection — the O(adds×deletes) pass
    /// that makes `--name-status` take seconds on a huge commit. Past this many rename
    /// candidates git skips it; exact renames are still detected, an inexact one just shows as
    /// a delete + add pair. Applied to every commit, not gated on size.
    private static let renameDetectionLimit = 400

    func filesChanged(in commit: GitCommit) throws -> [ChangedFile] {
        // `-l<limit>`: cap git's inexact (content-similarity) rename detection — the
        // O(adds×deletes) pass that makes `--name-status` take seconds on a huge commit. Stays
        // on `git show` rather than `diff-tree` plumbing so merge commits keep their default
        // combined (`--cc`) file list; the plumbing form shows nothing for a merge.
        Self.parseNameStatus(try run([
            "show", "--format=", "-M", "-l\(Self.renameDetectionLimit)", "--name-status", commit.sha,
        ]))
    }

    /// True if `ref` (a commit-ish) has a parent at the given index — used to detect whether a
    /// stash entry has an untracked-files commit (`^3`), which only exists when the stash was
    /// created with `-u`/`--include-untracked`.
    private func hasParent(_ ref: String) -> Bool {
        (try? run(["rev-parse", "--verify", "--quiet", ref])) != nil
    }

    /// Files touched by a stash entry. `git show <ref>` can't be used here the way it is for
    /// ordinary commits — a stash entry created with `-u` is a 3-parent commit, and `git show`'s
    /// default combined-diff format for merge commits only lists paths that differ from *every*
    /// parent, which silently drops untracked-only files (confirmed empirically: a stash holding
    /// only a new untracked file shows an empty `--name-status`, and `stash@{0}:path` fails
    /// outright for it since the untracked file lives in a separate `^3` tree, not the main one).
    /// Tracked changes are found via a plain 2-way diff against the base commit (`^1`) instead,
    /// which avoids the combined-diff format entirely; untracked files (if a `^3` parent exists)
    /// are enumerated directly from that parent's tree, since every path in it is untracked by
    /// definition — no diffing needed.
    func filesChanged(inStash ref: String = "stash@{0}") throws -> [ChangedFile] {
        var files = Self.parseNameStatus(try run([
            "diff", "-M", "-l\(Self.renameDetectionLimit)", "--name-status", "\(ref)^1", ref,
        ]))
        if hasParent("\(ref)^3") {
            let untrackedOutput = try run(["ls-tree", "-r", "--name-only", "\(ref)^3"])
            files += untrackedOutput
                .split(separator: "\n")
                .map { ChangedFile(path: Self.unquoteGitPath(String($0)), status: .untracked) }
        }
        return files
    }

    func diff(for file: ChangedFile, in commit: GitCommit, ignoreWhitespace: Bool = false) throws -> String {
        let whitespaceFlags = ignoreWhitespace ? ["-w"] : []
        return try run(["show"] + whitespaceFlags + [commit.sha, "--", file.path])
    }

    /// See `filesChanged(inStash:)` for why a stash's tracked/untracked files need different
    /// bases: tracked changes diff against the base commit (`^1`); untracked files only exist
    /// under the separate `^3` parent, so they diff against that instead (base commit vs. `^3`
    /// reads as "file newly added," matching how untracked files show up everywhere else).
    func diff(for file: ChangedFile, inStash ref: String = "stash@{0}", ignoreWhitespace: Bool = false) throws -> String {
        let target = file.status == .untracked ? "\(ref)^3" : ref
        let whitespaceFlags = ignoreWhitespace ? ["-w"] : []
        return try run(["diff", "\(ref)^1", target] + whitespaceFlags + ["--", file.path])
    }

    /// Whether an `origin` remote is configured at all — distinct from `hasUpstream`/`aheadBehind`
    /// (which are about the *current branch*'s tracking relationship), since a fresh local branch
    /// with no upstream yet can still have somewhere to push to.
    func hasOriginRemote() -> Bool {
        (try? run(["remote", "get-url", "origin"])) != nil
    }

    /// Undoes the most recent commit while leaving the working tree and index exactly as they
    /// were right before it — `--soft` only moves HEAD back to the parent commit, so whatever was
    /// staged/unstaged going into the commit reappears exactly the same way against the new HEAD.
    func undoLastCommit() throws {
        try run(["reset", "--soft", "HEAD~1"])
    }

    func commit(message: String, paths: [String], unstagePaths: [String]) throws {
        // `git commit -- <pathspec>` fails on untracked files ("did not match any files"),
        // so stage the chosen paths explicitly first, then commit whatever is staged.
        // Unchecked files may already be staged from outside the app, so unstage them
        // first — otherwise a plain `git commit` (no pathspec) would sweep them in too.
        //
        // The path lists go to git on stdin via `--pathspec-from-file` rather than as argv:
        // a checked-file list in the tens of thousands overflows the kernel's argv/env size
        // limit, which `Process.run()` surfaces as an uncaught ObjC exception that aborts the
        // app (the crash committing a ~33k-file deletion). Stdin has no such limit.
        if !unstagePaths.isEmpty {
            try runPathspec(["reset"], paths: unstagePaths)
        }
        // A path that's already fully staged with nothing left in the working tree — most often
        // a deletion staged outside Leaf, or left staged by an earlier aborted commit — exists
        // in neither the working tree nor the index, so `git add <path>` aborts the whole commit
        // with "pathspec '…' did not match any files". It's already staged exactly as the diff
        // shows, and the pathspec-less `git commit` below sweeps in the whole index, so the fix
        // is simply not to re-add it.
        //
        // The same goes for a staged deletion whose file is still on disk (`git rm --cached`):
        // re-adding it would put it straight back in the index, silently cancelling the removal.
        //
        // Other paths still on disk are safe to `add`. For the rest, `git ls-files --deleted`
        // lists exactly those gone from the working tree but still in the index (a `git rm`
        // that wasn't staged — worth adding to record the removal); any other missing path is
        // already fully staged and must be skipped. One `ls-files` call, bounded by how many
        // files are actually deleted, replaces the old per-path `ls-files --error-unmatch`
        // probe that spawned one git process for every checked path.
        let stagedDeletions = Set(
            try run(["diff", "--cached", "--name-only", "-z", "--diff-filter=D"])
                .split(separator: "\u{0}", omittingEmptySubsequences: true).map(String.init)
        )
        var pathsToStage: [String] = []
        var missingFromWorktree = false
        for path in paths where !stagedDeletions.contains(path) {
            if FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(path).path) {
                pathsToStage.append(path)
            } else {
                missingFromWorktree = true
            }
        }
        if missingFromWorktree {
            // `-z`: paths verbatim (no C-style quoting), matching the already-unquoted paths
            // from `statusEntries()` that callers pass in, so a plain set-membership test works.
            let deletedButTracked = Set(
                try run(["ls-files", "-z", "--deleted"])
                    .split(separator: "\u{0}", omittingEmptySubsequences: true).map(String.init)
            )
            pathsToStage.append(contentsOf: paths.filter { deletedButTracked.contains($0) })
        }
        // `-f`: `paths` only ever comes from `statusEntries()`, which never surfaces ignored
        // *untracked* files (no `--ignored` flag) — so any path here that also matches a
        // `.gitignore` pattern is necessarily already tracked (e.g. committed before the
        // pattern existed). Plain `git add` refuses those with a nonzero exit even though the
        // file is already tracked, which would otherwise abort the whole commit before
        // `git commit` ever runs, leaving the file staged but nothing committed.
        if !pathsToStage.isEmpty {
            try runPathspec(["add", "-f"], paths: pathsToStage)
        }
        try run(["commit", "-m", message])
    }

    enum MergeResult {
        case upToDate
        case fastForward
        case merged
        case conflicts
    }

    /// True while a merge is stopped partway through (conflicts, or an explicit `--no-commit`),
    /// i.e. `.git/MERGE_HEAD` exists — git's own ground truth for "a merge is in progress".
    func isMergeInProgress() -> Bool {
        FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(".git/MERGE_HEAD").path)
    }

    /// Git's suggested merge commit message (`.git/MERGE_MSG`), used to prefill the commit box
    /// when finishing a merge.
    func mergeMessage() -> String? {
        try? String(contentsOf: rootURL.appendingPathComponent(".git/MERGE_MSG"), encoding: .utf8)
    }

    /// Merges `branch` into the current branch. A merge that stops on conflicts exits 1 by
    /// git's own design, not as a process failure, so exit code alone can't distinguish
    /// "conflicts" from a real error (dirty worktree, unrelated histories, etc. also exit 1) —
    /// `MERGE_HEAD` presence after a non-zero exit is the reliable signal that git stopped
    /// mid-merge rather than failing outright.
    func merge(branch: String) throws -> MergeResult {
        let (stdout, stderr, exitCode) = try runRaw(["merge", "--no-edit", branch])
        if exitCode == 0 {
            if stdout.contains("Already up to date") { return .upToDate }
            if stdout.contains("Fast-forward") { return .fastForward }
            return .merged
        }
        if isMergeInProgress() { return .conflicts }
        throw GitError.commandFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func mergeAbort() throws {
        try run(["merge", "--abort"])
    }

    enum MergeConflictCheck {
        case clean
        case conflicts(paths: [String])
        /// The installed git is older than 2.38 and doesn't support the three-arg `merge-tree`
        /// form this check relies on — the caller should just skip showing a conflict warning.
        case unavailable
    }

    /// Dry-runs a merge of `theirs` into `ours` (based at `base`) without touching the index or
    /// HEAD, so the merge modal can warn about conflicts before the user commits to a real merge.
    /// Relies on git ≥ 2.38's three-arg `merge-tree <base> <branch1> <branch2>`, which performs a
    /// virtual merge and reports conflicts via a non-zero exit code — older git only understands a
    /// two-arg plumbing form that behaves completely differently, so an unrecognized-option error
    /// here is read as "unavailable" rather than a real failure.
    func mergeConflictPreview(base: String, ours: String, theirs: String) throws -> MergeConflictCheck {
        let (stdout, stderr, exitCode) = try runRaw(["merge-tree", base, ours, theirs])
        if exitCode == 0 { return .clean }
        if stderr.localizedCaseInsensitiveContains("usage:") || stderr.localizedCaseInsensitiveContains("unknown option") {
            return .unavailable
        }
        let conflictPaths = stdout
            .split(separator: "\n")
            .compactMap { line -> String? in
                guard let range = line.range(of: "Merge conflict in ") else { return nil }
                return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        return .conflicts(paths: conflictPaths)
    }

    /// Completes an in-progress merge: stages the given (now-resolved) paths and commits with
    /// the given message. Unlike `commit(message:paths:unstagePaths:)`, this never unstages
    /// anything — a merge commit must include the full merge, not a partial selection.
    func completeMerge(message: String, resolvedPaths: [String]) throws {
        if !resolvedPaths.isEmpty {
            try runPathspec(["add"], paths: resolvedPaths)
        }
        // `-m` alone defaults to `--cleanup=whitespace`, not `strip` — without this, the
        // `# Conflicts:` comment lines from MERGE_MSG (prefilled into the commit box) would be
        // baked into the actual commit message verbatim instead of being dropped as advisory text.
        try run(["commit", "-m", message, "--cleanup=strip"])
    }

    /// Stages a conflicted file once the user has hand-edited it to remove the conflict markers —
    /// `git status` only stops reporting a path as unmerged (`UU`) once it's staged, so this is
    /// the actual "mark as resolved" action, not just bookkeeping.
    func markResolved(_ file: ChangedFile) throws {
        try run(["add", "--", file.path])
    }

    /// Raw working-tree contents of a conflicted file, which already contains git's
    /// `<<<<<<<`/`=======`/`>>>>>>>` markers — shown as-is in the diff pane rather than as a
    /// real diff, since `git diff` of a conflicted path isn't the useful thing to show here.
    func conflictedFileContents(_ file: ChangedFile) throws -> String {
        try String(contentsOf: rootURL.appendingPathComponent(file.path), encoding: .utf8)
    }

    func stashList() -> [String] {
        (try? run(["stash", "list"]))?
            .split(separator: "\n")
            .map(String.init) ?? []
    }

    func stashCount() -> Int {
        stashList().count
    }

    /// Stashes dirty paths. Empty `paths` stashes everything dirty (used for the
    /// auto-stash-on-checkout-failure path in `AppState.selectBranch`); non-empty `paths`
    /// stashes only those files, matching the per-file precedent set by `discardChanges`/`ignoreFiles`.
    func stashChanges(paths: [String], includeUntracked: Bool) throws {
        var arguments = ["stash", "push"]
        if includeUntracked {
            arguments.append("-u")
        }
        // `stash push` can't be chunked (each chunk would be a separate stash entry), so the
        // path list goes in on stdin as one `--pathspec-from-file` payload — no `ARG_MAX` limit,
        // still a single stash.
        if paths.isEmpty {
            try run(arguments)
        } else {
            try run(
                arguments + ["--pathspec-from-file=-", "--pathspec-file-nul"],
                input: Self.nulPathspecInput(paths)
            )
        }
    }

    enum StashApplyOutcome {
        case success
        /// Paths git reported conflicted (`UU`/etc. — see `FileChangeStatus.conflicted`) after
        /// the apply.
        case conflicts(paths: [String])
    }

    /// Applies the top-of-stack stash *without* deciding whether to drop it — that's left to the
    /// caller via `dropStash()`/`undoStashApply(conflictedPaths:)`, so an interactive caller can
    /// ask the user what to do about a conflicting apply before committing to anything, rather
    /// than a non-interactive caller's blanket "drop regardless" (`restoreStash()`, below).
    /// A conflicting apply exits nonzero but, unlike a conflicting merge, leaves no
    /// `.git/MERGE_HEAD` marker — the only ground truth available afterward is `git status`
    /// itself reporting conflicted paths, which is what distinguishes a real conflict (working
    /// tree gets conflict markers) from a plain pre-check failure (nothing on disk changed).
    func applyStash() throws -> StashApplyOutcome {
        let (_, stderr, exitCode) = try runRaw(["stash", "apply"])
        if exitCode == 0 { return .success }
        let conflictedPaths = (try? statusEntries())?.filter { $0.status == .conflicted }.map(\.path) ?? []
        guard !conflictedPaths.isEmpty else {
            throw GitError.commandFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .conflicts(paths: conflictedPaths)
    }

    /// Drops the top-of-stack stash without applying it — also the "keep the conflict I just
    /// applied, but remove the now-redundant stash entry" half of resolving `applyStash()`.
    func dropStash() throws {
        try run(["stash", "drop"])
    }

    /// Reverts a conflicting `applyStash()` attempt without dropping the stash: restores the
    /// given paths to their pre-apply `HEAD` contents, discarding the conflict markers
    /// `applyStash()` just wrote, so the working tree ends up exactly as if `applyStash()` had
    /// never been called — the "cancel this restore" half of resolving `applyStash()`.
    func undoStashApply(conflictedPaths: [String]) throws {
        try runPathspec(["checkout", "HEAD"], paths: conflictedPaths)
    }

    /// Applies the top-of-stack stash and drops it regardless of outcome (`applyStash()` +
    /// always `dropStash()`) — for a non-interactive caller (the auto-stash-before-checkout path
    /// in `AppState.selectBranch`) that has nowhere to surface `applyStash()`'s three-way
    /// keep/drop/undo choice and just needs *a* answer: by the time a conflict happens, its
    /// content is already materialized into the working tree as `<<<<<<<`/`>>>>>>>` markers (the
    /// same place `Uncommitted Changes`' own "Mark Resolved" flow expects to find it), so leaving
    /// a stale copy behind in `Stashed Changes` too would just double up the same change with
    /// nothing left to "try again" from.
    func restoreStash() throws -> StashApplyOutcome {
        let outcome = try applyStash()
        try dropStash()
        return outcome
    }

    func discardChanges(for file: ChangedFile) throws {
        try discardChanges(for: [file])
    }

    /// Discards a batch of files in one pass, splitting into an untracked group (`clean`) and a
    /// tracked group (`checkout`) since the two need different git subcommands. Rather than
    /// deleting/overwriting the pre-discard working-tree contents outright, each affected path's
    /// current on-disk version (if any — a `.deleted` file has none) is first moved to the Trash,
    /// so a discard is recoverable there instead of being unrecoverably gone.
    func discardChanges(for files: [ChangedFile]) throws {
        for file in files {
            let url = rootURL.appendingPathComponent(file.path)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }
        // Untracked files needed no further action: they're already gone from disk, moved to
        // the Trash above, with nothing in git's index to restore.
        //
        // `.added`/`.renamed` paths are staged but have no HEAD entry to check out from (a new
        // path a plain `checkout HEAD --` would reject as unknown to git at HEAD) — `reset`
        // unstages them, leaving them fully gone since the on-disk copy was already trashed above.
        //
        // Everything else needs restoring from HEAD, not just the index: a file can be modified
        // *and* already staged (e.g. `git add`d outside Leaf, or left staged by a previous action
        // in Leaf) — a plain `checkout -- path` only restores the worktree from the index, which
        // is a no-op when the two already match, silently failing to discard the staged change.
        let staged = files.filter { $0.status == .added || $0.status == .renamed }.map(\.path)
        if !staged.isEmpty {
            try runPathspec(["reset"], paths: staged)
        }
        let tracked = files.filter { $0.status != .untracked && $0.status != .added && $0.status != .renamed }.map(\.path)
        if !tracked.isEmpty {
            try runPathspec(["checkout", "HEAD"], paths: tracked)
        }
    }

    /// Appends the path to the repo's top-level `.gitignore`, creating it if needed.
    func ignoreFile(_ file: ChangedFile) throws {
        try ignoreFiles([file])
    }

    /// Appends multiple paths to the repo's top-level `.gitignore` in one write, creating it if needed.
    func ignoreFiles(_ files: [ChangedFile]) throws {
        try appendToGitignore(files.map(\.path))
    }

    /// Appends raw `.gitignore` patterns (e.g. `*.log`, `/path/to/folder/`) rather than exact file
    /// paths — used for the "ignore all .ext files"/"ignore folder" context menu options.
    func ignorePatterns(_ patterns: [String]) throws {
        try appendToGitignore(patterns)
    }

    private func appendToGitignore(_ paths: [String]) throws {
        let gitignoreURL = rootURL.appendingPathComponent(".gitignore")
        var existing = (try? String(contentsOf: gitignoreURL, encoding: .utf8)) ?? ""
        if !existing.isEmpty && !existing.hasSuffix("\n") {
            existing += "\n"
        }
        existing += paths.joined(separator: "\n") + "\n"
        try existing.write(to: gitignoreURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Convenience wrappers for selection-driven loads

    /// Plain synchronous throwing calls — the caller (`AppState`) is responsible for running
    /// these via `Task.detached` to get off the main thread. Marking these `async`+`nonisolated`
    /// does **not** achieve that on its own: this project's build enables Swift's
    /// `NonisolatedNonsendingByDefault` upcoming feature, under which a `nonisolated async`
    /// function runs on the *caller's* actor by default rather than hopping to a background
    /// executor — so an `await` from `@MainActor`-isolated `AppState` would still block the main
    /// thread here, which is exactly what caused a `SIGSEGV` crashing inside
    /// `-[NSConcreteTask waitUntilExit]` reentered from the main run loop.
    func changedFilesWithStatus(for source: ChangeSource) throws -> (files: [ChangedFile], statusEntries: [ChangedFile]) {
        switch source {
        case .workingChanges:
            let entries = try statusEntries()
            return (entries, entries)
        case .stash:
            let files = try filesChanged(inStash: "stash@{0}")
            // The working-tree summary is independent of the stash selection. Fetching it here
            // made every click on Stashed Changes launch a second git process for no benefit.
            return (files, [])
        case .commit(let commit):
            let files = try filesChanged(in: commit)
            // Ditto for history navigation: a commit's file list needs `git show`, not a fresh
            // working-tree status query. The summary is refreshed on repository snapshots and
            // filesystem notifications instead.
            return (files, [])
        }
    }

    /// Above this size, `diffText(for:in:)` skips generating a diff entirely. Actually running
    /// `git diff`/`git show` is fast even on a huge file, but the result then gets fed to
    /// `DiffCodeTextView` (a real `NSTextView`) plus word-diff/syntax-highlight passes on the main
    /// thread — laying out hundreds of MB of text there is what actually freezes the UI, confirmed
    /// against a >100MB SQL dump accidentally committed into a repo.
    static let maxDiffableFileSize: Int64 = 5 * 1024 * 1024

    /// Cheap upper-bound size check (a `stat` or `git cat-file -s`, never the full diff) for
    /// whether `file` is too large to diff — called before `diffText(for:in:)` invokes any real
    /// diff/show command. Images are exempted since they're rendered as images, not diff text.
    func isFileTooLargeToDiff(_ file: ChangedFile, in source: ChangeSource) -> Bool {
        guard file.status != .conflicted, !file.isLikelyImage else { return false }
        let size = fileSize(for: file, in: source)
        return size > Self.maxDiffableFileSize
    }

    /// The larger of the "old"/"new" sides' sizes (whichever exist), so a huge file is caught
    /// whether it was added, deleted, or modified. A side that can't be determined (e.g. a
    /// deleted file with no reachable blob) contributes 0 rather than failing the whole check.
    private func fileSize(for file: ChangedFile, in source: ChangeSource) -> Int64 {
        func onDiskSize() -> Int64 {
            let attrs = try? FileManager.default.attributesOfItem(atPath: rootURL.appendingPathComponent(file.path).path)
            return (attrs?[.size] as? Int64) ?? Int64((attrs?[.size] as? Int) ?? 0)
        }
        switch source {
        case .workingChanges:
            let newSize = file.status == .deleted ? 0 : onDiskSize()
            let oldSize = (file.status == .untracked || file.status == .added) ? 0 : blobSize("HEAD:\(file.path)")
            return max(newSize, oldSize)
        case .stash:
            let ref = "stash@{0}"
            if file.status == .untracked {
                return blobSize("\(ref)^3:\(file.path)")
            }
            let newSize = file.status == .deleted ? 0 : blobSize("\(ref):\(file.path)")
            let oldSize = file.status == .added ? 0 : blobSize("\(ref)^1:\(file.path)")
            return max(newSize, oldSize)
        case .commit(let commit):
            let newSize = file.status == .deleted ? 0 : blobSize("\(commit.sha):\(file.path)")
            let oldSize = file.status == .added ? 0 : blobSize("\(commit.sha)^:\(file.path)")
            return max(newSize, oldSize)
        }
    }

    private func blobSize(_ spec: String) -> Int64 {
        guard let output = try? run(["cat-file", "-s", spec]) else { return 0 }
        return Int64(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// See `changedFilesWithStatus(for:)`.
    func diffText(for file: ChangedFile, in source: ChangeSource, ignoreWhitespace: Bool = false) throws -> String {
        if file.status == .conflicted {
            // Raw working-tree contents (with git's own conflict markers), not a real diff —
            // `git diff` of a conflicted path isn't the useful thing to show here.
            return try conflictedFileContents(file)
        }
        switch source {
        case .workingChanges:
            return try diff(for: file, ignoreWhitespace: ignoreWhitespace)
        case .stash:
            return try diff(for: file, inStash: "stash@{0}", ignoreWhitespace: ignoreWhitespace)
        case .commit(let commit):
            return try diff(for: file, in: commit, ignoreWhitespace: ignoreWhitespace)
        }
    }
}
