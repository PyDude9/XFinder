import Foundation

/// P5 (2026-10-14) — which coding agent a session belongs to. Pure (symlinked into the test package).
///
/// Claude Code and Codex both run a command hook per event, with the SAME stdin fields (`session_id`, `cwd`,
/// `hook_event_name`, `tool_name`, `tool_input`…) and the SAME PermissionRequest output
/// (`hookSpecificOutput.decision.behavior`) — measured against both tools' docs — so one hook script serves both,
/// told which agent it runs for by its first argument. OpenCode has no command hooks; it is read through its own
/// CLI (`opencode api …`, see `OpenCodeBridge`).
enum AgentKind: String, CaseIterable, Codable, Sendable {
    case claude, codex, opencode, antigravity, cursor, gemini, ollama

    /// Product names — identical in both languages (allowlisted), so callers show them unwrapped.
    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .gemini: return "Gemini CLI"
        case .ollama: return "Ollama"
        }
    }

    /// How the agent is recognised at a glance — a coloured tile with a glyph, the way OneNotch and Notch Crew show it
    /// (measured 2026-10-14: OneNotch keys each provider to its own symbol + tint, Claude (0.85, 0.47, 0.26); Notch Crew
    /// shows an orange tile for Claude and a white tile with a square-in-square for OpenCode). XFinder draws its own tile
    /// from SF Symbols — no logo artwork is copied from either app.
    struct Brand: Equatable, Sendable {
        var glyph: String           // SF Symbol name (checked to exist by a test)
        var tile: (Double, Double, Double)
        var glyphIsDark: Bool        // dark glyph on a light tile
        static func == (a: Brand, b: Brand) -> Bool {
            a.glyph == b.glyph && a.tile == b.tile && a.glyphIsDark == b.glyphIsDark
        }
    }

    var brand: Brand {
        switch self {
        case .claude: return Brand(glyph: "asterisk", tile: (0.85, 0.47, 0.26), glyphIsDark: false)
        case .codex: return Brand(glyph: "hexagon", tile: (0.93, 0.93, 0.94), glyphIsDark: true)
        case .opencode: return Brand(glyph: "square.inset.filled", tile: (0.24, 0.34, 0.56), glyphIsDark: false)
        case .antigravity: return Brand(glyph: "sparkles", tile: (0.22, 0.56, 0.96), glyphIsDark: false)
        case .cursor: return Brand(glyph: "cursorarrow.rays", tile: (0.16, 0.16, 0.19), glyphIsDark: false)
        case .gemini: return Brand(glyph: "diamond.fill", tile: (0.26, 0.52, 0.96), glyphIsDark: false)
        case .ollama: return Brand(glyph: "cube.fill", tile: (0.18, 0.18, 0.21), glyphIsDark: false)
        }
    }

    /// Candidate macOS desktop bundle identifiers used by the UI layer to display the real installed
    /// application icon (falling back to `brand` when only the CLI is installed).
    var appBundleIdentifiers: [String] {
        switch self {
        case .claude: return ["com.anthropic.claudefordesktop"]
        case .codex: return ["com.openai.codex", "com.openai.chat"]
        case .opencode: return ["ai.opencode.desktop"]
        case .antigravity: return ["com.google.antigravity"]
        case .cursor: return ["com.todesktop.230313mzl4w4u92"]
        case .gemini: return []
        case .ollama: return ["com.electron.ollama"]
        }
    }

    /// Agents that install their own XFinder hook script (Cursor shares Claude's `~/.claude/settings.json` hook;
    /// OpenCode is read through `opencode api`; Ollama is read on demand from its local `/api/ps`).
    var usesHookScript: Bool {
        switch self {
        case .claude, .codex, .antigravity, .gemini: return true
        case .opencode, .cursor, .ollama: return false
        }
    }

    /// The executable names the hook walks up its parent chain looking for. The agent process — not the shell it
    /// may have used to start the hook — is what liveness is measured on (a `sh -c` exits with the hook).
    var processNames: Set<String> {
        switch self {
        case .claude: return ["claude"]
        case .codex: return ["codex"]
        case .opencode: return ["opencode"]
        case .antigravity: return ["Antigravity", "antigravity", "language_server", "agy"]
        case .cursor: return ["Cursor", "cursor", "cursor-agent"]
        case .gemini: return ["gemini", "node"]
        case .ollama: return ["ollama", "Ollama"]
        }
    }

    /// The shell command that reopens a session where it ran: `cd '<dir>' && claude --resume '<id>'`. Single-quoted
    /// so a space or a quote in a folder name survives a paste into any POSIX shell.
    func resumeCommand(sessionID: String, cwd: String?) -> String {
        let id = Self.shellQuoted(sessionID)
        let run: String
        switch self {
        case .claude: run = "claude --resume \(id)"
        case .codex: run = "codex resume \(id)"
        case .opencode: run = "opencode --session \(id)"
        case .antigravity: run = "agy --resume \(id)"
        case .cursor: run = "cursor-agent --resume \(id)"
        case .gemini: run = "gemini --resume \(id)"
        case .ollama: run = "ollama run \(id)"
        }
        guard let cwd, !cwd.isEmpty else { return run }
        return "cd \(Self.shellQuoted(cwd)) && \(run)"
    }

    static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
