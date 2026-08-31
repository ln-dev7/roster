import Foundation

// MARK: - Multi-provider wiring
//
// Every tool feeds the SAME spool file, each line tagged with its
// provider ("roster_provider":"gemini"|"cursor"|"codex") so the parser
// (ClaudeEvent.swift) can namespace session keys and pick a payload
// dialect. Claude Code keeps its original inline hooks (HookInstaller);
// the three tools below go through one shared helper script instead,
// because unlike Claude Code, none of them documents that hook commands
// run through a shell — a plain argv exec must work too.
//
// The verified facts these installers encode (see docs/providers.md for
// sources, all checked August 2026):
//
//   • Gemini CLI: hooks in ~/.gemini/settings.json under
//     hooks.<Event>[].hooks[] with {type:"command", command}; payload on
//     stdin with snake_case session_id/cwd/transcript_path; stdout must
//     be nothing but a final JSON object (the script prints "{}").
//   • Cursor IDE: ~/.cursor/hooks.json, {"version":1, "hooks":{event:
//     [{"command": ...}]}}; payload on stdin with conversation_id /
//     session_id and workspace_roots; sessionStart/beforeSubmitPrompt/
//     stop/sessionEnd. stdout is fail-open JSON (the script prints "{}").
//     The CLI (cursor-agent) is a separate surface — not wired here.
//   • Codex: `notify = [argv...]` in ~/.codex/config.toml — ONE program,
//     called with the event JSON as the final ARGUMENT (not stdin),
//     single event type "agent-turn-complete".
//
// All of this is fresh territory: each installer is deliberately timid —
// backup first, additive merges, refuse rather than guess.

// MARK: The shared helper script

/// Writes `~/.roster/roster-hook.sh`, the one program every non-Claude
/// tool calls. Deliberately in a path with NO SPACES ("Application
/// Support" would break naive argv splitting in tools that don't use a
/// shell). The script tags the event with its provider and appends it to
/// the spool — stdin for hooks (Gemini, Cursor), $2 for Codex's notify.
enum HelperScript {

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".roster/roster-hook.sh")
    }

    static var contents: String {
        """
        #!/bin/sh
        # Roster's event relay (installed by Roster.app — safe to delete;
        # Roster reinstalls it on the next Connect).
        # $1 = provider tag. The event JSON arrives on stdin (hooks) or as
        # $2 (Codex notify). One JSON line is appended to Roster's spool.
        dir="$HOME/Library/Application Support/Roster"
        mkdir -p "$dir"
        if [ -n "$2" ]; then
          payload="$2"
        else
          # $( ) strips trailing newlines. That's the point: Gemini CLI
          # writes its payload WITHOUT one (verified live), and a missing
          # newline would glue two events onto a single spool line.
          payload=$(cat)
        fi
        [ -z "$payload" ] && { printf '{}\\n'; exit 0; }
        tagged=$(printf '%s' "$payload" | /usr/bin/sed -e "s/^{/{\\"roster_provider\\":\\"$1\\",/")
        # Portable exclusive lock (macOS has no flock). Cursor IDE often
        # runs this script in parallel with Claude Code's Roster cat hook;
        # without a lock the two appends can interleave on one line.
        lock="$dir/events.jsonl.lock"
        i=0
        while ! mkdir "$lock" 2>/dev/null; do
          i=$((i + 1))
          [ "$i" -gt 200 ] && break
          sleep 0.05
        done
        printf '%s\\n' "$tagged" >> "$dir/events.jsonl"
        rmdir "$lock" 2>/dev/null
        # Gemini requires hook stdout to be nothing but JSON; Cursor IDE's
        # beforeSubmitPrompt accepts continue. An empty object is fail-open
        # for both (and for Codex notify, which ignores stdout).
        printf '{}\\n'
        """
    }

    static var isInstalled: Bool {
        (try? String(contentsOf: url, encoding: .utf8)) == contents
    }

    /// Idempotent: rewrites only when missing or outdated, always 0755.
    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != contents {
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The command string configs point at, e.g. "…/roster-hook.sh gemini".
    static func command(provider: String) -> String {
        "\(url.path) \(provider)"
    }
}

// MARK: - Gemini CLI

/// Hooks into `~/.gemini/settings.json` — same spirit as Claude Code's
/// HookInstaller, adapted to Gemini's schema (entries carry a nested
/// `hooks` array and a millisecond timeout).
enum GeminiInstaller {

    static let events = [
        "SessionStart", "BeforeAgent", "AfterAgent", "Notification", "SessionEnd",
    ]

    /// Our entries are recognized by the helper-script path they call.
    static let marker = ".roster/roster-hook.sh"

    static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".gemini/settings.json")
    }

    /// The tool is "present" when its config folder exists.
    static var toolDetected: Bool {
        FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".gemini").path
        )
    }

    // Pure merge logic (unit-tested), mirroring HookInstaller.

    static func isInstalled(in root: [String: Any]) -> Bool {
        let hooks = root["hooks"] as? [String: Any] ?? [:]
        for event in events {
            let entries = hooks[event] as? [[String: Any]] ?? []
            let commands = entries.flatMap { entry in
                (entry["hooks"] as? [[String: Any]] ?? []).compactMap {
                    $0["command"] as? String
                }
            }
            guard commands.contains(where: { $0.contains(marker) }) else {
                return false
            }
        }
        return true
    }

    static func merged(_ root: [String: Any]) -> [String: Any] {
        var result = root
        var hooks = root["hooks"] as? [String: Any] ?? [:]

        // Strip our previous entries, keep everything foreign.
        for (event, value) in hooks {
            guard var entries = value as? [[String: Any]] else { continue }
            entries = entries.compactMap { entry in
                var entry = entry
                let kept = (entry["hooks"] as? [[String: Any]] ?? []).filter {
                    !(($0["command"] as? String)?.contains(marker) ?? false)
                }
                if kept.isEmpty { return nil }
                entry["hooks"] = kept
                return entry
            }
            hooks[event] = entries.isEmpty ? nil : entries
        }

        for event in events {
            var entries = hooks[event] as? [[String: Any]] ?? []
            entries.append([
                "hooks": [[
                    "name": "roster",
                    "type": "command",
                    "command": HelperScript.command(provider: "gemini"),
                    "timeout": 10000,
                ]],
            ])
            hooks[event] = entries
        }
        result["hooks"] = hooks
        return result
    }

    static func isInstalled(at url: URL = defaultSettingsURL) -> Bool {
        guard HelperScript.isInstalled,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return isInstalled(in: root)
    }

    static func install(at url: URL = defaultSettingsURL) throws {
        try HelperScript.install()
        let root = try loadJSONObject(at: url, toolName: "Gemini CLI")
        guard !isInstalled(in: root) else { return }
        try backup(url)
        let data = try JSONSerialization.data(
            withJSONObject: merged(root), options: [.prettyPrinted, .sortedKeys]
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Cursor

/// Hooks into `~/.cursor/hooks.json` for **Cursor IDE** (Agent Chat /
/// Cmd+K). Lifecycle + prompt/stop only — gating hooks
/// (beforeShellExecution & co) are deliberately left alone, because a
/// wrong answer there would break the user's Cursor. The CLI
/// (`cursor-agent`) is a separate surface and out of scope here.
enum CursorInstaller {

    static let events = ["sessionStart", "beforeSubmitPrompt", "stop", "sessionEnd"]
    static let marker = ".roster/roster-hook.sh"

    static var defaultHooksURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".cursor/hooks.json")
    }

    static var toolDetected: Bool {
        FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".cursor").path
        )
    }

    static func isInstalled(in root: [String: Any]) -> Bool {
        let hooks = root["hooks"] as? [String: Any] ?? [:]
        for event in events {
            let entries = hooks[event] as? [[String: Any]] ?? []
            let commands = entries.compactMap { $0["command"] as? String }
            guard commands.contains(where: { $0.contains(marker) }) else {
                return false
            }
        }
        return true
    }

    static func merged(_ root: [String: Any]) -> [String: Any] {
        var result = root
        result["version"] = result["version"] ?? 1
        var hooks = root["hooks"] as? [String: Any] ?? [:]

        for (event, value) in hooks {
            guard var entries = value as? [[String: Any]] else { continue }
            entries = entries.filter {
                !(($0["command"] as? String)?.contains(marker) ?? false)
            }
            hooks[event] = entries.isEmpty ? nil : entries
        }
        for event in events {
            var entries = hooks[event] as? [[String: Any]] ?? []
            entries.append(["command": HelperScript.command(provider: "cursor")])
            hooks[event] = entries
        }
        result["hooks"] = hooks
        return result
    }

    static func isInstalled(at url: URL = defaultHooksURL) -> Bool {
        guard HelperScript.isInstalled,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return isInstalled(in: root)
    }

    static func install(at url: URL = defaultHooksURL) throws {
        try HelperScript.install()
        let root = try loadJSONObject(at: url, toolName: "Cursor")
        guard !isInstalled(in: root) else { return }
        try backup(url)
        let data = try JSONSerialization.data(
            withJSONObject: merged(root), options: [.prettyPrinted, .sortedKeys]
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Codex

/// Wires `notify` in `~/.codex/config.toml`. TOML is not JSON: rewriting
/// someone's config with a serializer we don't have would be reckless,
/// so this installer only ever APPENDS a clearly-marked block — and if a
/// foreign `notify` already exists it refuses with an explanation,
/// because Codex accepts exactly one notify program.
enum CodexInstaller {

    static let marker = ".roster/roster-hook.sh"

    static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".codex/config.toml")
    }

    static var toolDetected: Bool {
        FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".codex").path
        )
    }

    static func isInstalled(at url: URL = defaultConfigURL) -> Bool {
        guard HelperScript.isInstalled,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return false }
        return text.contains(marker)
    }

    /// True when the config already carries someone else's notify.
    static func hasForeignNotify(in text: String) -> Bool {
        guard !text.contains(marker) else { return false }
        return text.split(separator: "\n").contains { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("notify")
                && line.contains("=")
        }
    }

    /// Places `block` as a document-root TOML entry. A bare key written after a
    /// `[table]` header belongs to that table, so appending at end-of-file would
    /// scope our `notify` into the file's last table (commonly an
    /// `[mcp_servers.*]` block) and Codex would never see it. The block is
    /// inserted just above the first table header instead; a file with no tables
    /// (or an empty file) simply gets the block appended.
    static func insertingAtRoot(_ block: String, into text: String) -> String {
        if text.isEmpty { return block + "\n" }
        let lines = text.components(separatedBy: "\n")
        guard let idx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("[")
        }) else {
            return text + "\n\n" + block + "\n"
        }
        var head = Array(lines[..<idx])
        if head.last?.trimmingCharacters(in: .whitespaces).isEmpty == false {
            head.append("")
        }
        return (head + [block, ""] + Array(lines[idx...])).joined(separator: "\n")
    }

    static func install(at url: URL = defaultConfigURL) throws {
        try HelperScript.install()
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard !text.contains(marker) else { return }
        guard !hasForeignNotify(in: text) else {
            throw ProviderInstallError.codexNotifyTaken
        }
        try backup(url)
        let block = """
        # Added by Roster.app — appends turn events to Roster's spool.
        # Safe to remove; Roster re-adds it on the next Connect.
        notify = ["\(HelperScript.url.path)", "codex"]
        """
        let updated = insertingAtRoot(block, into: text)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try updated.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Shared bits

enum ProviderInstallError: Error, LocalizedError {
    case notJSON(String)
    case codexNotifyTaken

    var errorDescription: String? {
        switch self {
        case .notJSON(let name):
            return "\(name)'s config exists but is not valid JSON — not touching it."
        case .codexNotifyTaken:
            return "~/.codex/config.toml already has a notify program. Codex allows only one — chain \(HelperScript.url.path) codex from yours, or remove it and Connect again."
        }
    }
}

/// Missing file = empty object; present-but-not-JSON = hands off.
private func loadJSONObject(at url: URL, toolName: String) throws -> [String: Any] {
    guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [:] }
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw ProviderInstallError.notJSON(toolName)
    }
    return root
}

/// One timestamped backup next to the file, never overwritten.
private func backup(_ url: URL) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return }
    let stamp = ISO8601DateFormatter().string(from: Date())
        .replacingOccurrences(of: ":", with: "-")
    let backupURL = url.deletingLastPathComponent()
        .appending(path: url.lastPathComponent + ".roster-backup-\(stamp)")
    try? fm.copyItem(at: url, to: backupURL)
}
