import Foundation

/// N3 — the pure half of "Cài hook": how XFinder's command hook is merged into, found in and removed from an
/// agent's hook file without touching anything else in it. Claude Code (`~/.claude/settings.json`) and, since P5,
/// Codex (`~/.codex/hooks.json`) share one shape for the `hooks` value:
/// `{ "<Event>": [ { "matcher": "...", "hooks": [ { "type": "command", "command": "...", "timeout": N } ] } ] }`;
/// several tools may register entries for one event, so XFinder APPENDS its own entry and identifies it later by
/// the hook command's path — never by position, never by clearing the array.
///
/// Appending matters twice for Codex: it records hook TRUST against a hook's position
/// (`[hooks.state."<file>:<event>:<group>:<handler>"]`, measured in ~/.codex/config.toml), so an entry inserted
/// before another tool's would shift that tool's position and cost it its trust. Removing ours can still shift
/// the entries after it — the settings page says so.
///
/// `AgentSessionMonitor` reads and writes the file (and only when the person presses the button: a hook runs a
/// shell script inside every Claude Code session, so it is installed on request, never on a switch).
enum AgentHookInstaller {
    /// Events XFinder subscribes to. `PermissionRequest` gets the long timeout: the hook blocks until the notch
    /// answers (or XFinder is gone), and Claude Code kills a hook that outlives its timeout.
    static let events: [(name: String, timeout: Int)] = [
        ("SessionStart", 10), ("SessionEnd", 10), ("UserPromptSubmit", 10),
        ("PreToolUse", 10), ("PostToolUse", 10), ("PostToolUseFailure", 10), ("Notification", 10),
        ("Stop", 10), ("SubagentStop", 10), ("PreCompact", 10), ("PostCompact", 10),
        ("PermissionRequest", 3600), ("PermissionDenied", 10),
        // P12.3 — runs INSTEAD of Stop when a turn ends on an API error (`error: rate_limit` = a usage limit). Appended
        // LAST: a list position must never change for an existing entry.
        ("StopFailure", 10),
    ]
    /// P5 — Codex's documented events (learn.chatgpt.com/docs/hooks, 2026-10-14). `SessionEnd` and `Interrupt` default
    /// to 1 s and accept at most 3 s; appending one JSON line takes milliseconds. Codex has no `Notification`
    /// event: `Stop` / `Interrupt` say it is the person's turn.
    static let codexEvents: [(name: String, timeout: Int)] = [
        ("SessionStart", 10), ("SessionEnd", 3), ("UserPromptSubmit", 10),
        ("PreToolUse", 10), ("PostToolUse", 10), ("PermissionRequest", 3600),
        ("Stop", 10), ("Interrupt", 3),
    ]
    /// Antigravity hooks (`~/.gemini/config/hooks.json`, measured 2026-12-01): lives under its own top-level
    /// group key `"xfinder-status"` alongside `"orca-status"` so other tools' hooks are never touched.
    static let antigravityGroupKey = "xfinder-status"
    static let antigravityEvents: [(name: String, timeout: Int)] = [
        ("PreInvocation", 10), ("PostInvocation", 10), ("Stop", 10),
        ("PreToolUse", 10), ("PostToolUse", 10),
    ]
    /// Gemini CLI (`~/.gemini/settings.json`, measured 2026-12-04): uses milliseconds for `timeout` (10_000 = 10 s)
    /// and invokes `SessionStart`, `SessionEnd`, `BeforeAgent`, `AfterAgent`, `BeforeTool`, `AfterTool`, `Notification`.
    static let geminiEvents: [(name: String, timeout: Int)] = [
        ("SessionStart", 10_000), ("SessionEnd", 10_000),
        ("BeforeAgent", 10_000), ("AfterAgent", 10_000),
        ("BeforeTool", 10_000), ("AfterTool", 10_000),
        ("Notification", 10_000),
    ]
    static func events(for agent: AgentKind) -> [(name: String, timeout: Int)] {
        switch agent {
        case .claude: return events
        case .codex: return codexEvents
        case .antigravity: return antigravityEvents
        case .gemini: return geminiEvents
        case .opencode, .cursor, .ollama: return []
        }
    }
    static let marker = "Managed by XFinder"

    /// The command the agent runs: the script path, single-quoted so a space in the home folder survives. Claude's
    /// command stays the bare path (the script defaults to `claude`), so a hook installed before P5 still matches;
    /// every other agent passes its name as the first argument.
    static func command(forHookAt path: String, agent: AgentKind = .claude, eventName: String? = nil) -> String {
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        if agent == .claude { return quoted }
        if agent == .antigravity, let eventName {
            return "XFINDER_AGENT_EVENT='\(eventName)' \(quoted) antigravity"
        }
        return quoted + " " + agent.rawValue
    }

    /// Is XFinder's hook registered for every event it needs? (Partial = "cần sửa", like OneNotch's "hooks need repair".)
    enum Status: Equatable { case installed, partial(missing: [String]), notInstalled }

    static func status(of settings: [String: Any], hookPath: String, agent: AgentKind = .claude) -> Status {
        let list = events(for: agent)
        guard !list.isEmpty else { return .notInstalled }
        if agent == .antigravity {
            let group = settings[antigravityGroupKey] as? [String: Any] ?? [:]
            let missing = list.map(\.name).filter { !containsAntigravity(group[$0], hookPath: hookPath) }
            if missing.count == list.count { return .notInstalled }
            return missing.isEmpty ? .installed : .partial(missing: missing)
        }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        let missing = list.map(\.name).filter { !contains(hooks[$0], hookPath: hookPath) }
        if missing.count == list.count { return .notInstalled }
        return missing.isEmpty ? .installed : .partial(missing: missing)
    }

    /// `settings` with XFinder's entry present once for every event — existing entries (ours or others') are kept.
    static func merged(_ settings: [String: Any], hookPath: String, agent: AgentKind = .claude) -> [String: Any] {
        var out = settings
        if agent == .antigravity {
            var group: [String: Any] = [:]
            for (name, timeout) in antigravityEvents {
                let cmd = command(forHookAt: hookPath, agent: .antigravity, eventName: name)
                let handler: [String: Any] = ["type": "command", "command": cmd, "timeout": timeout]
                if name == "PreToolUse" || name == "PostToolUse" {
                    group[name] = [["matcher": "*", "hooks": [handler]]]
                } else {
                    group[name] = [handler]
                }
            }
            out[antigravityGroupKey] = group
            return out
        }
        var hooks = out["hooks"] as? [String: Any] ?? [:]
        for (name, timeout) in events(for: agent) {
            var list = hooks[name] as? [[String: Any]] ?? []
            if !contains(list, hookPath: hookPath) {
                var handler: [String: Any] = [
                    "type": "command",
                    "command": command(forHookAt: hookPath, agent: agent),
                    "timeout": timeout,
                ]
                if agent != .gemini {
                    handler["statusMessage"] = marker
                }
                let entry: [String: Any] = agent == .gemini
                    ? ["hooks": [handler]]
                    : ["matcher": "", "hooks": [handler]]
                list.append(entry)
            }
            hooks[name] = list
        }
        out["hooks"] = hooks
        return out
    }

    /// `settings` without any entry whose command points at XFinder's hook; an event left with no entries is
    /// dropped from `hooks`, and an empty `hooks` object is dropped from the settings.
    static func removed(_ settings: [String: Any], hookPath: String) -> [String: Any] {
        var out = settings
        if let group = out[antigravityGroupKey] as? [String: Any],
           group.values.contains(where: { containsAntigravity($0, hookPath: hookPath) }) {
            out.removeValue(forKey: antigravityGroupKey)
        }
        guard var hooks = out["hooks"] as? [String: Any] else { return out }
        for (name, value) in hooks {
            guard let list = value as? [[String: Any]] else { continue }
            let kept = list.compactMap { entry -> [String: Any]? in
                var e = entry
                let inner = (e["hooks"] as? [[String: Any]] ?? []).filter { !isOurs($0, hookPath: hookPath) }
                if inner.isEmpty { return nil }
                e["hooks"] = inner
                return e
            }
            if kept.isEmpty { hooks.removeValue(forKey: name) } else { hooks[name] = kept }
        }
        if hooks.isEmpty { out.removeValue(forKey: "hooks") } else { out["hooks"] = hooks }
        return out
    }

    private static func containsAntigravity(_ value: Any?, hookPath: String) -> Bool {
        guard let list = value as? [[String: Any]] else { return false }
        return list.contains { entry in
            if isOurs(entry, hookPath: hookPath) { return true }
            return (entry["hooks"] as? [[String: Any]] ?? []).contains { isOurs($0, hookPath: hookPath) }
        }
    }

    /// How many OTHER tools' PermissionRequest handlers sit in the same file. Claude Code runs matching hooks in
    /// parallel and Codex runs them all ("any deny wins"); neither documents what happens when one answers and
    /// another still blocks — so the settings page names the count rather than promising the notch answer wins.
    static func otherPermissionHooks(in settings: [String: Any], hookPath: String) -> Int {
        let groups = (settings["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]] ?? []
        return groups.reduce(0) { n, g in
            n + (g["hooks"] as? [[String: Any]] ?? []).filter { ($0["command"] as? String) != nil && !isOurs($0, hookPath: hookPath) }.count
        }
    }

    private static func contains(_ value: Any?, hookPath: String) -> Bool {
        guard let list = value as? [[String: Any]] else { return false }
        return list.contains { entry in
            (entry["hooks"] as? [[String: Any]] ?? []).contains { isOurs($0, hookPath: hookPath) }
        }
    }

    private static func isOurs(_ hook: [String: Any], hookPath: String) -> Bool {
        guard let c = hook["command"] as? String else { return false }
        return c.contains(hookPath)
    }

    /// Serialise for writing: pretty, sorted keys, slashes unescaped — stable across runs so a diff of the
    /// file shows only what changed.
    static func data(for settings: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}

/// N3 — the decision a `PermissionRequest` hook prints on stdout when the notch answers. Written to
/// `decisions/<session>-<request>.json`; the hook reads, deletes and prints it. The JSON shape is Claude Code's
/// documented PermissionRequest hook output (`hookSpecificOutput.decision.behavior`) — and Codex documents the
/// same shape (P5), so one payload serves both.
enum AgentDecision {
    /// nil unless both ids are safe file-name parts (P5 review: a forged `session_id` of `../…` escaped the folder).
    static func fileName(sessionID: String, requestID: String) -> String? {
        guard AgentEvents.isSafeSessionID(sessionID), AgentEvents.isSafeSessionID(requestID) else { return nil }
        return "\(sessionID)-\(requestID).json"
    }

    static func payload(allow: Bool, alwaysAllowTool: String? = nil) -> String {
        var decision: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if allow, let tool = alwaysAllowTool?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty {
            decision["updatedPermissions"] = [[
                "type": "addRules",
                "rules": [["toolName": tool]],
                "behavior": "allow",
                "destination": "session",
            ]]
        }
        let obj: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Read-only, privacy-safe inspector for installed MCP server names and local skill directories.
/// Never reads environment variables, headers, tokens, or command arguments — only top-level server identifiers
/// and directory counts.
enum AgentConfigInspector {
    struct Summary: Equatable, Sendable {
        var claudeMCP: [String] = []
        var codexMCP: [String] = []
        var geminiMCP: [String] = []
        var antigravityMCP: [String] = []
        var userSkillsCount: Int = 0
        var geminiSkillsCount: Int = 0

        var totalMCPCount: Int {
            Set(claudeMCP + codexMCP + geminiMCP + antigravityMCP).count
        }
    }

    static func parseJSONMCPServerNames(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any] else { return [] }
        return servers.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Parses `[mcp_servers.<name>]` table headers in `~/.codex/config.toml` without touching values/tokens.
    static func parseCodexTOMLMCPServerNames(_ text: String) -> [String] {
        var names: Set<String> = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[mcp_servers."), let closeIdx = line.firstIndex(of: "]") else { continue }
            let inner = line[line.index(line.startIndex, offsetBy: "[mcp_servers.".count)..<closeIdx]
            let firstSegment = inner.split(separator: ".").first.map(String.init) ?? ""
            let cleaned = firstSegment.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if !cleaned.isEmpty { names.insert(cleaned) }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func countSkillFolders(in directory: URL, fileManager: FileManager = .default) -> Int {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return items.filter { url in
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
            return fileManager.fileExists(atPath: url.appendingPathComponent("SKILL.md").path)
        }.count
    }
}
