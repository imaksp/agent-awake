import Foundation

private let home = FileManager.default.homeDirectoryForCurrentUser

private func lastPathComponent(_ path: String?) -> String? {
    path.map { URL(fileURLWithPath: $0).lastPathComponent }
}

/// Claude Code: the VS Code extension and the terminal CLI both write
/// `~/.claude/projects/<project>/<session>.jsonl`, and their subagents write
/// `<session>/subagents/*.jsonl`. This is Claude Code's internal format, not a
/// public API.
struct ClaudeCode: AgentSource {
    let id = "claude-code"
    let name = "Claude Code"
    var root = home.appendingPathComponent(".claude/projects", isDirectory: true)
    /// Files that running processes write their output to. Replaceable in tests.
    var openOutputs: @Sendable () -> Set<String> = { OpenFiles.standardOutputs() }

    func isSessionLog(_ url: URL) -> Bool { url.pathExtension == "jsonl" }

    /// `<session>/tool-results` holds saved tool output, which can be anything, and
    /// `<project>/memory` holds notes. Between them, thousands of files. Most of the
    /// rest are the subagent logs of old sessions, so those are skipped too.
    func shouldDescend(into folder: URL) -> Bool {
        switch folder.lastPathComponent {
        case "tool-results", "memory": false
        case "subagents": !isLongQuiet(subagents: folder)
        default: true
        }
    }

    /// How long a session must be quiet before its subagent logs are no longer looked at.
    private static let subagentsSkippedAfter: TimeInterval = 24 * 60 * 60

    /// Whether neither `<session>/subagents` nor `<session>.jsonl` has changed for that
    /// long. Starting a subagent adds a file to the folder, and resuming one writes to
    /// the session's log, so a subagent at work shows in one of them. The folder alone
    /// isn't enough: writing to a log already in it doesn't change its date.
    private func isLongQuiet(subagents folder: URL) -> Bool {
        let log = folder.deletingLastPathComponent().appendingPathExtension("jsonl")
        let changes = [folder, log].compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        guard let latest = changes.max() else { return false }
        return Date().timeIntervalSince(latest) > Self.subagentsSkippedAfter
    }

    /// A background shell writes to `<tmp>/claude-<uid>/<project>/<session>/tasks/<id>.output`
    /// until it exits. (A background subagent's task file links to its own log,
    /// which is read like any other.)
    func sessionsWithBackgroundTasks() -> Set<String> {
        Set(openOutputs().compactMap { path in
            let parts = path.split(separator: "/")
            guard
                parts.count >= 5, parts[parts.count - 1].hasSuffix(".output"),
                parts[parts.count - 2] == "tasks", parts[parts.count - 5].hasPrefix("claude-")
            else { return nil }
            return String(parts[parts.count - 3])
        })
    }

    /// `<project>/<session>.jsonl`; subagent logs sit deeper.
    func mainSession(of log: URL) -> String? {
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard log.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == resolvedRoot
        else { return nil }
        return log.deletingPathExtension().lastPathComponent
    }

    func state(newestFirst entries: [[String: Any]]) -> TurnState? {
        var answersTool = false
        var newest = true
        for entry in entries {
            let type = entry["type"] as? String
            // Titles, attachments and hook summaries don't show the state.
            guard type == "user" || type == "assistant" else { continue }
            defer { newest = false }
            // isMeta entries are notes Claude Code adds: mostly mid-turn (an image's
            // size, a skill's text), and some that start a turn (a message from
            // another session, the resume after a subagent hands back). The newest
            // one means a turn is under way; older ones say nothing, and the
            // local-command caveat always has its command entry after it.
            if entry["isMeta"] as? Bool == true {
                if newest { return .working }
                continue
            }
            let message = entry["message"] as? [String: Any]
            let blocks = message?["content"] as? [[String: Any]] ?? []

            if type == "assistant" {
                // A subagent ends by handing its report back through a tool call;
                // the result of that call is the last thing it writes.
                if answersTool {
                    let handsBack = blocks.contains { $0["type"] as? String == "tool_use" && $0["name"] as? String == "SubagentHandback" }
                    return handsBack ? .idle : .working
                }
                // tool_use: a tool is running or waiting for permission.
                // stop_sequence: what Claude Code writes for an API error that ended the turn.
                let stop = message?["stop_reason"] as? String ?? ""
                return ["end_turn", "stop_sequence", "refusal"].contains(stop) ? .idle : .working
            }

            // Only the entry's own text is read, never a tool_result's content: a tool
            // can return anything, transcripts included.
            let texts =
                (message?["content"] as? String).map { [$0] }
                ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            if texts.contains(where: { text in Self.localOnlyPrefixes.contains { text.hasPrefix($0) } }) {
                return .idle
            }
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
                answersTool = true  // which tool it answered decides; read the call before it
                continue
            }
            return .working  // a prompt
        }
        return answersTool ? .working : nil
    }

    /// The date of the newest message. Reopening a session, as VS Code does for its
    /// open tabs when it starts, appends undated bookkeeping entries (`cost-state`,
    /// `api-request-route`, ...), which make a turn cut off days ago look just written.
    func lastActive(newestFirst entries: [[String: Any]]) -> Date? {
        let newest = entries.first { ["user", "assistant"].contains($0["type"] as? String) }
        return (newest?["timestamp"] as? String).flatMap {
            try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
    }

    /// User entries that never start a model turn: Esc, and local slash commands
    /// (/compact, /model, ...), which log their output with no reply after it.
    private static let localOnlyPrefixes = [
        "[Request interrupted by user",
        "<command-name>",
        "<local-command-stdout>",
        "<local-command-stderr>",
    ]

    func project(newestFirst entries: [[String: Any]]) -> String? {
        lastPathComponent(entries.lazy.compactMap { $0["cwd"] as? String }.first)
    }
}

/// Gemini CLI: `~/.gemini/tmp/<project hash>/chats/session-*.json`, one JSON
/// document rewritten as the chat goes. It isn't JSONL, so only write times count.
struct GeminiCLI: AgentSource {
    let id = "gemini-cli"
    let name = "Gemini CLI"
    var root = home.appendingPathComponent(".gemini/tmp", isDirectory: true)
    let readsEntries = false

    func isSessionLog(_ url: URL) -> Bool {
        url.pathExtension == "json" && url.deletingLastPathComponent().lastPathComponent == "chats"
    }

    func state(newestFirst entries: [[String: Any]]) -> TurnState? { nil }
    func project(newestFirst entries: [[String: Any]]) -> String? { nil }
}

/// Antigravity, the app and its VS Code extension (`agy --app_data_dir=antigravity`):
/// conversations go to `~/.gemini/antigravity/conversations` (protobuf) and a
/// `conversation_summaries.db`, the agent's notes and plans to
/// `brain/<conversation>/`, so only write times count. Left out: `cli.log`, written
/// every minute even when idle, and `code_tracker`, which the editor updates for
/// your own edits too.
struct Antigravity: AgentSource {
    let id = "antigravity"
    let name = "Antigravity"
    var root = home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
    let readsEntries = false
    private static let folders: Set = ["conversations", "brain"]

    func isSessionLog(_ url: URL) -> Bool {
        let inside = pathInside(url)
        guard let first = inside.first else { return false }
        // Not the -shm file: SQLite touches it on reads too, so an idle but open
        // Antigravity would look busy.
        return Self.folders.contains(first)
            || (inside.count == 1 && ["conversation_summaries.db", "conversation_summaries.db-wal"].contains(first))
    }

    func shouldDescend(into folder: URL) -> Bool {
        let inside = pathInside(folder)
        return inside.first.map(Self.folders.contains) ?? true
    }

    private func pathInside(_ url: URL) -> ArraySlice<String> {
        url.standardizedFileURL.pathComponents.dropFirst(root.resolvingSymlinksInPath().pathComponents.count)
    }

    func state(newestFirst entries: [[String: Any]]) -> TurnState? { nil }
    func project(newestFirst entries: [[String: Any]]) -> String? { nil }
}
