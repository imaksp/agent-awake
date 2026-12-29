import Foundation

// Plain assertions, no XCTest, so it runs with only the command line tools.
// `./build.sh test`

var failures = 0
@MainActor func check(_ condition: Bool, _ name: String, line: UInt = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(name)")
    }
}

/// Entries given oldest first, as they appear in the file.
func state(_ source: any AgentSource, _ lines: [String]) -> TurnState? {
    let entries = lines.reversed().map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    return source.state(newestFirst: entries)
}

// MARK: Claude Code

let claude = ClaudeCode()
let prompt = #"{"type":"user","cwd":"/work/api","message":{"content":"fix the bug"}}"#
let toolUse = #"{"type":"assistant","cwd":"/work/api","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#
let toolResult = #"{"type":"user","cwd":"/work/api","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#
let endTurn = #"{"type":"assistant","cwd":"/work/api","message":{"stop_reason":"end_turn"}}"#
let handBack = #"{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"SubagentHandback"}]}}"#

check(state(claude, [prompt, endTurn]) == .idle, "reply finished")
check(state(claude, [prompt, toolUse]) == .working, "tool running")
check(state(claude, [prompt, toolUse, toolResult]) == .working, "tool result waiting for the model")
check(state(claude, [prompt, toolUse, toolUse, toolResult, toolResult]) == .working, "parallel tool results")
check(state(claude, [prompt]) == .working, "prompt sent")
check(
    state(claude, [#"{"type":"user","message":{"content":[{"type":"text","text":"fix it"}]}}"#]) == .working,
    "prompt sent as blocks")
check(
    state(claude, [#"{"type":"assistant","message":{"stop_reason":null}}"#]) == .working, "still streaming")
check(
    state(claude, [prompt, #"{"type":"assistant","isApiErrorMessage":true,"message":{"stop_reason":"stop_sequence"}}"#])
        == .idle, "API error ended the turn")
check(
    state(claude, [prompt, toolUse, #"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#])
        == .idle, "Esc at a permission prompt")
check(
    state(claude, [prompt, #"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#])
        == .idle, "Esc")
check(
    state(claude, [endTurn, #"{"type":"user","message":{"content":"<command-name>/compact</command-name>"}}"#,
        #"{"type":"user","message":{"content":"<local-command-stdout>Compacted</local-command-stdout>"}}"#]) == .idle,
    "local slash command")
check(
    state(claude, [endTurn, #"{"type":"user","message":{"content":"<command-name>/model</command-name>"}}"#]) == .idle,
    "local slash command with no output logged")
check(
    state(claude, [prompt, toolUse, toolResult, #"{"type":"user","isMeta":true,"message":{"content":"[Image: 800x600]"}}"#])
        == .working, "a mid-turn meta note doesn't end the turn")
check(
    state(claude, [endTurn, #"{"type":"user","isMeta":true,"message":{"content":"Another Claude session sent a message"}}"#])
        == .working, "a meta entry that starts a turn")
check(
    state(claude, [endTurn, #"{"type":"user","isMeta":true,"message":{"content":"<local-command-caveat>…"}}"#,
        #"{"type":"user","message":{"content":"<command-name>/model</command-name>"}}"#]) == .idle,
    "an older meta entry is skipped")
check(
    state(claude, [prompt, toolUse, #"{"type":"user","message":{"content":[{"type":"tool_result","content":"[Request interrupted by user]"}]}}"#])
        == .working, "a tool result quoting an interrupt is still a tool result")
check(state(claude, [prompt, handBack, toolResult]) == .idle, "subagent handed its report back")
check(state(claude, [toolResult]) == .working, "tool result whose call is out of the window")
check(state(claude, [#"{"type":"attachment"}"#, #"{"type":"system"}"#]) == nil, "bookkeeping only")
check(claude.project(newestFirst: [["type": "x"], ["cwd": "/work/api"]]) == "api", "project from cwd")

// MARK: Scanning a folder

let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-awake-tests-\(getpid())")

@MainActor func write(_ path: String, _ lines: [String], age: TimeInterval) {
    let url = root.appendingPathComponent(path)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
}

write("claude/-work-api/long-tool.jsonl", [prompt, toolUse, #"{"type":"attachment"}"#], age: 5 * 60)
write("claude/-work-api/finished.jsonl", [prompt, endTurn, #"{"type":"system"}"#], age: 10)
write("claude/-work-old/stale.jsonl", [prompt, toolUse], age: 31 * 60)
write("claude/-work-api/finished/subagents/running.jsonl", [prompt, toolUse], age: 10 * 60)
write("claude/-work-api/finished/subagents/done.jsonl", [prompt, handBack, toolResult], age: 20)
write("claude/-work-odd/unreadable-fresh.jsonl", ["not json", #"{"type":"mystery"}"#], age: 30)
write("claude/-work-odd/unreadable-old.jsonl", ["not json"], age: 4 * 60)
// A last entry bigger than the first read window must still be found.
let huge = #"{"type":"assistant","cwd":"/w/big","message":{"stop_reason":"end_turn","content":""#
    + String(repeating: "x", count: 600 * 1024) + #""}}"#
write("claude/-w-big/huge.jsonl", [prompt, huge], age: 10)

// Saved tool output can look like a session log.
write("claude/-work-api/finished/tool-results/saved.jsonl", [prompt, toolUse], age: 5)
write("claude/-work-api/memory/notes.jsonl", [prompt, toolUse], age: 5)

// Subagent folders are skipped only once both the folder and the session's log are a
// day old. Each log inside is fresh, so what is found shows which folders were read.
let day: TimeInterval = 24 * 60 * 60
for (session, logAge, folderAge) in [
    ("quiet", 2 * day, 2 * day), ("resumed", 60, 2 * day), ("new-agent", 2 * day, 60),
] {
    write("claude-old/-work-api/\(session).jsonl", [prompt, endTurn], age: logAge)
    write("claude-old/-work-api/\(session)/subagents/\(session)-agent.jsonl", [prompt, toolUse], age: 60)
    try! FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-folderAge)],
        ofItemAtPath: root.appendingPathComponent("claude-old/-work-api/\(session)/subagents").path)
}
let oldFound = AgentActivity.workingSessions(
    of: ClaudeCode(root: root.appendingPathComponent("claude-old"), openOutputs: { [] }))
check(
    names(oldFound) == ["new-agent-agent.jsonl", "resumed-agent.jsonl"],
    "subagents of long-quiet sessions are skipped, got \(names(oldFound))")

// Replies that ended to wait for a background task, which is still running for
// all but the last. The subagent waits too, but its session's main log stands for it.
write("claude/-work-bg/waiting.jsonl", [prompt, toolUse, toolResult, endTurn], age: 40 * 60)
write("claude/-work-bg/waiting/subagents/agent-1.jsonl", [prompt, endTurn], age: 40 * 60)
write("claude/-work-bg/waited-too-long.jsonl", [prompt, endTurn], age: 3 * 60 * 60)
write("claude/-work-bg/task-ended.jsonl", [prompt, endTurn], age: 40 * 60)
let tasks = "/private/tmp/claude-501/-work-bg"

// Reopening a session appends undated bookkeeping, so the file is newer than its turn.
func dated(_ line: String, age: TimeInterval) -> String {
    let date = Date().addingTimeInterval(-age).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    return line.replacingOccurrences(of: #"{"type":"#, with: #"{"timestamp":"\#(date)","type":"#, options: .anchored)
}
let bookkeeping = [#"{"type":"cost-state"}"#, #"{"type":"tools-used"}"#, #"{"type":"api-request-route"}"#]
write(
    "claude/-work-re/reopened-cut-off.jsonl",
    [dated(toolUse, age: 14 * 60 * 60), dated(toolResult, age: 14 * 60 * 60)] + bookkeeping, age: 10)
write(
    "claude/-work-re/reopened-resumed.jsonl",
    [dated(toolResult, age: 14 * 60 * 60)] + bookkeeping + [dated(prompt, age: 5)], age: 5)
write(
    "claude/-work-re/reopened-long-wait.jsonl",
    [dated(prompt, age: 3 * 60 * 60), dated(endTurn, age: 3 * 60 * 60)] + bookkeeping, age: 10)
write("claude/-work-re/dated-wait.jsonl", [dated(endTurn, age: 40 * 60)], age: 40 * 60)
let taskOutputs: Set = [
    "\(tasks)/reopened-long-wait/tasks/b5.output",
    "\(tasks)/dated-wait/tasks/b6.output",
    "\(tasks)/waiting/tasks/b1.output",
    "\(tasks)/waited-too-long/tasks/b2.output",
    "\(tasks)/not-a-task/b3.output",
    "/Users/me/claude-notes/x/task-ended/tasks/b4.txt",
]

func names(_ sessions: [AgentSession]) -> [String] { sessions.map(\.log.lastPathComponent).sorted() }

let claudeFound = AgentActivity.workingSessions(
    of: ClaudeCode(root: root.appendingPathComponent("claude"), openOutputs: { taskOutputs }))
check(
    names(claudeFound) == [
        "dated-wait.jsonl", "long-tool.jsonl", "reopened-resumed.jsonl", "running.jsonl", "unreadable-fresh.jsonl",
        "waiting.jsonl",
    ],
    "claude sessions, got \(names(claudeFound))")
check(
    claudeFound.map { $0.project ?? "-" }.sorted() == ["-", "api", "api", "api", "api", "api"],
    "claude projects, got \(claudeFound.map { $0.project ?? "-" })")
check(
    names(AgentActivity.workingSessions(of: ClaudeCode(root: root.appendingPathComponent("claude"), openOutputs: { [] })))
        == ["long-tool.jsonl", "reopened-resumed.jsonl", "running.jsonl", "unreadable-fresh.jsonl"],
    "without a running task the wait is idle")

// A real process writing to a task file is found.
let taskFile = root.appendingPathComponent("claude-501/-work-live/live-session/tasks/b9.output")
try! FileManager.default.createDirectory(at: taskFile.deletingLastPathComponent(), withIntermediateDirectories: true)
FileManager.default.createFile(atPath: taskFile.path, contents: nil)
let sleeper = Process()
sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
sleeper.arguments = ["30"]
sleeper.standardOutput = try! FileHandle(forWritingTo: taskFile)
try! sleeper.run()
check(ClaudeCode().sessionsWithBackgroundTasks().contains("live-session"), "a running background shell is found")
sleeper.terminate()
sleeper.waitUntilExit()
check(!ClaudeCode().sessionsWithBackgroundTasks().contains("live-session"), "an ended background shell is not")

write("gemini/abc123/chats/session-1.json", ["{}"], age: 30)
write("gemini/abc123/chats/session-2.json", ["{}"], age: 4 * 60)
write("gemini/abc123/logs.json", ["{}"], age: 5)
let geminiFound = AgentActivity.workingSessions(of: GeminiCLI(root: root.appendingPathComponent("gemini")))
check(names(geminiFound) == ["session-1.json"], "gemini sessions, got \(names(geminiFound))")

write("antigravity/conversations/c1.pb", ["x"], age: 20)
write("antigravity/brain/c2/task.md", ["x"], age: 40)
write("antigravity/brain/c3/plan.md", ["x"], age: 5 * 60)
write("antigravity/code_tracker/active/proj/file.ts", ["x"], age: 5)
write("antigravity/log/cli.log", ["x"], age: 5)
write("antigravity/cli.log", ["x"], age: 5)
write("antigravity/conversation_summaries.db-wal", ["x"], age: 50)
write("antigravity/conversation_summaries.db-shm", ["x"], age: 5)
let antigravityFound = AgentActivity.workingSessions(of: Antigravity(root: root.appendingPathComponent("antigravity")))
check(
    names(antigravityFound) == ["c1.pb", "conversation_summaries.db-wal", "task.md"],
    "antigravity sessions, got \(names(antigravityFound))")

check(AgentActivity.workingSessions(of: ClaudeCode(root: root.appendingPathComponent("missing"))).isEmpty, "no folder")

let link = root.appendingPathComponent("linked-antigravity")
try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("antigravity"))
check(
    names(AgentActivity.workingSessions(of: Antigravity(root: link))) == names(antigravityFound),
    "a symlinked root is followed")

try? FileManager.default.removeItem(at: root)
print(failures == 0 ? "all tests passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
