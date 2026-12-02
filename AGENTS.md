# AGENTS.md

Notes for coding agents working in this repo. The README covers what the app does
for its users. This file covers how to change it.

## What it is

A macOS menu bar app (Swift 6, AppKit, macOS 14+). It keeps the Mac awake while a
coding agent is working. It works this out by reading the logs each agent already
writes. It has no Xcode project and no Swift package: `build.sh` calls `swiftc`
directly.

## Layout

| File | Role |
|---|---|
| `Sources/AgentAwake/AgentActivity.swift` | `AgentSource` protocol, and the scan that decides which sessions are working. Also holds the time limits (`staleAfter`, `freshFor`, `backgroundTaskLimit`). |
| `Sources/AgentAwake/Agents.swift` | One `AgentSource` per agent: Claude Code (reads JSONL entries), Gemini CLI and Antigravity (write times only). |
| `Sources/AgentAwake/OpenFiles.swift` | Uses libproc to find the files that your processes write stdout/stderr to. This is how Claude Code's background shells are detected. |
| `Sources/AgentAwake/Power.swift` | The idle-sleep assertion, lid-closed `pmset disablesleep` via a sudoers rule, and battery. |
| `Sources/AgentAwake/AppDelegate.swift` | Menu, icon, 10-second poll, grace period. |
| `Sources/AgentAwake/main.swift` | Entry point, plus the `--scan` debug flag. |
| `Tests/main.swift` | Tests as plain assertions, no XCTest, so they run with only the command line tools. |

## Commands

```sh
./build.sh test     # run the tests: do this after every change to detection
./build.sh          # build, ad-hoc sign, install to ~/Applications and relaunch
~/Applications/AgentAwake.app/Contents/MacOS/AgentAwake --scan   # what it sees now
```

`./build.sh` replaces and relaunches the copy the user has installed. Run it only
when they want the change installed. Never run `./build.sh publish`. It commits,
tags and pushes a release, so it's for the user to run.

The test build compiles only `AgentActivity.swift`, `Agents.swift`, `OpenFiles.swift`
and `Tests/main.swift`. A new file the detection code needs must be added to the
`test)` line in `build.sh`.

## Working on detection

- The agents' log formats are internal and change without notice. Before changing a
  rule, look at real logs under `~/.claude/projects`, `~/.gemini/tmp` or
  `~/.gemini/antigravity`. Don't rely on memory of the format.
- A wrong "working" holds the Mac awake (and with the lid closed, a laptop in a bag
  runs hot). A wrong "idle" lets it sleep mid-task. Every way of counting as
  working needs a limit, and a dead or forgotten session must stop counting.
- Never read a tool result's content when deciding state. A tool can return
  anything, including another session's transcript.
- Add a test for each new case, built from the shape of a real log entry. Scan
  tests write files under a temp root with a set age. Inject anything that reads
  live system state, as `ClaudeCode(openOutputs:)` does.
- When a rule changes, update the "How it decides" table and its limits in
  `README.md`.

## Style

- Comments say why, in plain sentences. Doc comments on every type and on any
  non-obvious member.
- No dependencies. Use Foundation, AppKit, ServiceManagement and Darwin only.
- Commits use Conventional Commit prefixes (`feat:`, `fix:`, `build:`, `ci:`).
