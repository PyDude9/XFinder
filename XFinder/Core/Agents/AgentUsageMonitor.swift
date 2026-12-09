import Foundation
import Darwin

/// §3b #37 — the live half of the usage strip on the notch Agents page. Reads only what the agents write on this Mac
/// (`AgentUsage` explains what each file holds and why Claude Code gets tokens, not a percentage), PLUS live loopback
/// RPC discovery of the local Antigravity Language Server hub (ported from `briannguyen86/antigravity-pulse`).
/// Nothing runs unless the Agents / AI Usage page is on screen: a scan when it appears, then one every 60 s while it stays.
@MainActor
@Observable
final class AgentUsageMonitor {
    static let shared = AgentUsageMonitor()
    private init() {}

    struct Snapshot: Equatable, Sendable {
        var claude5h = AgentUsage.Totals()
        var claude7d = AgentUsage.Totals()
        var claudeToday = AgentUsage.Totals()
        var claudeQuota: ClaudeStatusLine.Quota?
        var statusLineInstalled = false
        var codex: AgentUsage.CodexLimits?
        var codexToday = AgentUsage.Totals()
        var codex7d = AgentUsage.Totals()
        var geminiToday = AgentUsage.Totals()
        var gemini7d = AgentUsage.Totals()
        var antigravityToday = AgentUsage.Totals()
        var antigravity7d = AgentUsage.Totals()
        var antigravityQuota: [AgentUsage.AntigravityQuota] = []
        var antigravityQuotaAt: Date?
        var antigravityQuotaExpired = false
        var antigravityStatusLineInstalled = false
        var antigravityPulse: AgentUsage.AntigravityPulseReport?
        var antigravityForecasts: [String: AgentUsage.AntigravityPulseForecast] = [:]
        var geminiLastEvent: Date?
        var antigravityLastEvent: Date?
        var scannedAt: Date?
    }

    private(set) var snapshot = Snapshot()
    private(set) var isRefreshing = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var scanning = false

    /// The Agents / AI Usage page came on screen / went away.
    func setPageOpen(_ open: Bool) {
        if open {
            guard timer == nil else { return }
            refresh(force: false)
            let t = Timer(timeInterval: 60, repeats: true) { _ in Task { @MainActor in AgentUsageMonitor.shared.refresh(force: false) } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            timer?.invalidate(); timer = nil
        }
    }

    func refresh(force: Bool = true) {
        guard !scanning else { return }
        scanning = true
        isRefreshing = true
        let now = Date()
        Task.detached(priority: .utility) {
            let snap = await UsageLogReader.shared.scan(now: now, forceRefresh: force)
            await MainActor.run {
                let s = AgentUsageMonitor.shared
                s.scanning = false
                s.isRefreshing = false
                if snap != s.snapshot { s.snapshot = snap }
            }
        }
    }
}

/// Loopback-only URLSession delegate that permits the local Antigravity Language Server's self-signed TLS cert
/// strictly on `127.0.0.1`, `localhost`, or `::1` — matching `postLoopbackHttps` in `antigravity-pulse/ls-client.mjs`.
private final class LoopbackSelfSignedDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host.lowercased()
        let isLoopback = (host == "127.0.0.1" || host == "localhost" || host == "::1")
        if isLoopback,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Discovers live Antigravity Language Server daemons from `~/.gemini/{antigravity,antigravity-cli,antigravity-ide}/daemon/hub_*.json`
/// and queries `GetUserStatus` + `RetrieveUserQuotaSummary` over loopback RPC.
enum AntigravityPulseClient {
    private static let loopbackSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 4.0
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: LoopbackSelfSignedDelegate(), delegateQueue: nil)
    }()

    private static func isPidAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func discoverLiveCandidates(home: URL) -> [AgentUsage.AntigravityHubCandidate] {
        let fm = FileManager.default
        let geminiRoot: URL = {
            if let custom = ProcessInfo.processInfo.environment["ANTIGRAVITY_GEMINI_DIR"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty {
                return URL(fileURLWithPath: custom)
            }
            return home.appendingPathComponent(".gemini")
        }()
        let dirs: [(URL, String)] = [
            (geminiRoot.appendingPathComponent("antigravity/daemon"), "desktop_daemon"),
            (geminiRoot.appendingPathComponent("antigravity-ide/daemon"), "ide_daemon"),
            (geminiRoot.appendingPathComponent("antigravity-cli/daemon"), "cli_daemon"),
        ]
        var candidates: [AgentUsage.AntigravityHubCandidate] = []
        for (dir, source) in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for file in files {
                let name = file.lastPathComponent.lowercased()
                guard name.hasPrefix("hub_"), name.hasSuffix(".json"),
                      let data = try? Data(contentsOf: file) else { continue }
                let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if let cand = AgentUsage.parseHubCandidate(data, mtime: mtime, source: source),
                   isPidAlive(cand.pid) {
                    candidates.append(cand)
                }
            }
        }
        return candidates.sorted {
            if $0.mtime != $1.mtime { return $0.mtime > $1.mtime }
            return $0.pid > $1.pid
        }
    }

    private static func postRPC(baseURL: URL, csrfToken: String, method: String, body: [String: Any]) async -> Data? {
        guard AgentUsage.isLoopbackURL(baseURL) else { return nil }
        let endpoint = baseURL.appendingPathComponent("exa.language_server_pb.LanguageServerService/\(method)")
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !csrfToken.isEmpty {
            req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await loopbackSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= 4 * 1024 * 1024 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    static func fetchLiveReport(home: URL, forceRefresh: Bool, now: Date) async -> AgentUsage.AntigravityPulseReport? {
        var candidates = discoverLiveCandidates(home: home)
        let env = ProcessInfo.processInfo.environment
        if let rawAddr = env["ANTIGRAVITY_LS_ADDRESS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let rawCsrf = env["ANTIGRAVITY_CSRF_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAddr.isEmpty, !rawCsrf.isEmpty {
            let addrStr = rawAddr.contains("://") ? rawAddr : "http://\(rawAddr)"
            if let url = URL(string: addrStr), AgentUsage.isLoopbackURL(url) {
                candidates.insert(AgentUsage.AntigravityHubCandidate(
                    pid: 0, csrfToken: rawCsrf, urls: [url], mtime: .distantFuture, source: "env"
                ), at: 0)
            }
        }

        for cand in candidates.prefix(6) {
            for baseURL in cand.urls {
                async let usData = postRPC(baseURL: baseURL, csrfToken: cand.csrfToken, method: "GetUserStatus", body: [:])
                async let qsData = postRPC(baseURL: baseURL, csrfToken: cand.csrfToken, method: "RetrieveUserQuotaSummary", body: ["forceRefresh": forceRefresh])
                let (userStatus, quotaSummary) = await (usData, qsData)
                if let report = AgentUsage.buildAntigravityPulseReport(
                    userStatusData: userStatus,
                    quotaSummaryData: quotaSummary,
                    source: cand.source,
                    now: now
                ), !report.pools.isEmpty || !report.modelQuotas.isEmpty || !report.emailMasked.isEmpty {
                    return report
                }
            }
        }
        return nil
    }
}

/// The usage scan, keeping what it has already read: per file, where it stopped and what it parsed. A scan reads only the
/// bytes appended since the previous one, 4 MB at a time, and turns only lines carrying the marker into Strings.
actor UsageLogReader {
    static let shared = UsageLogReader()

    private struct ClaudeFile { var tail = AgentUsage.LogTail(); var lines: [AgentUsage.ClaudeLine] = [] }
    private struct CodexFile { var tail = AgentUsage.LogTail(); var limits: AgentUsage.CodexLimits?; var points: [AgentUsage.CodexTokenPoint] = [] }
    private var claude: [URL: ClaudeFile] = [:]
    private var codex: [URL: CodexFile] = [:]
    private struct GeminiFile {
        let modified: Date
        let bytes: Int
        let lines: [AgentUsage.ClaudeLine]
    }
    private var gemini: [URL: GeminiFile] = [:]
    private var antigravity: [URL: ClaudeFile] = [:]
    private var pulseSamples: [String: [AgentUsage.AntigravityQuotaSample]] = [:]
    private static let chunk = 4 << 20
    private static let maxGoogleLogBytes = 16 << 20

    private static func logInfo(_ url: URL, since: Date) -> (Date, Int)? {
        guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let date = info.contentModificationDate, date >= since,
              let bytes = info.fileSize, (1...maxGoogleLogBytes).contains(bytes) else { return nil }
        return (date, bytes)
    }

    private func googleLogs(home: URL, since: Date) -> (gemini: [AgentUsage.ClaudeLine], antigravity: [AgentUsage.ClaudeLine]) {
        let fm = FileManager.default
        let root = home.appendingPathComponent(".gemini")
        let geminiRoot = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0).appendingPathComponent(".gemini") : nil } ?? root
        func list(_ directory: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
        let geminiFiles = list(geminiRoot.appendingPathComponent("tmp")).flatMap { project in
            list(project.appendingPathComponent("chats")).filter {
                $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "json"
            }
        }.compactMap { url in Self.logInfo(url, since: since).map { (url, $0.0, $0.1) } }
        var nextGemini: [URL: GeminiFile] = [:]
        for (url, modified, bytes) in geminiFiles.sorted(by: { $0.1 > $1.1 }).prefix(100) {
            if let entry = gemini[url], entry.modified == modified, entry.bytes == bytes {
                nextGemini[url] = entry
            } else if let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                if let data = try? handle.read(upToCount: bytes + 1), data.count == bytes {
                    let lines = AgentUsage.parseGeminiSession(data).filter { $0.time >= since }
                    if !lines.isEmpty {
                        nextGemini[url] = GeminiFile(modified: modified, bytes: bytes, lines: lines)
                    }
                }
            }
        }
        gemini = nextGemini

        let antigravityFiles = ["antigravity-cli", "antigravity"].flatMap { product in
            list(root.appendingPathComponent("\(product)/brain")).compactMap { folder in
                let id = folder.lastPathComponent
                guard UUID(uuidString: id) != nil else { return nil as (URL, String, Date)? }
                let url = folder.appendingPathComponent(".system_generated/logs/transcript_full.jsonl")
                return Self.logInfo(url, since: since).map { (url, id.lowercased(), $0.0) }
            }
        }
        var nextAntigravity: [URL: ClaudeFile] = [:]
        for (url, conversation, _) in antigravityFiles.sorted(by: { $0.2 > $1.2 }).prefix(100) {
            var entry = antigravity[url] ?? ClaudeFile()
            var tail = entry.tail, fresh: [AgentUsage.ClaudeLine] = []
            Self.forEachNewLine(url, tail: &tail) { line in
                if AgentUsage.contains(line, "\"output_tokens\""),
                   let point = AgentUsage.parseAntigravityStep(line, conversation: conversation),
                   point.time >= since {
                    fresh.append(point)
                }
            }
            entry.tail = tail
            entry.lines += fresh
            entry.lines.removeAll { $0.time < since }
            nextAntigravity[url] = entry
        }
        antigravity = nextAntigravity
        return (gemini.values.flatMap(\.lines), antigravity.values.flatMap(\.lines))
    }

    /// Hands every new complete line of `url` since `tail` to `body`, one chunk at a time. The read sits INSIDE the
    /// autoreleasepool and each line is handled before the next chunk is read: measured 2026-10-22 on 279 MB of this Mac's
    /// transcripts, collecting the lines first peaked at 693 MB, reading outside the pool at 337 MB (FileHandle's
    /// autoreleased buffers live until the loop ends), and this at 49 MB.
    private static func forEachNewLine(_ url: URL, tail: inout AgentUsage.LogTail, _ body: (Data) -> Void) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) } ?? 0
        if AgentUsage.mustRestart(tail, fileSize: size) { tail = AgentUsage.LogTail() }
        guard size > tail.offset, let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        do { try h.seek(toOffset: tail.offset) } catch { return }
        var more = true
        while more {
            more = autoreleasepool { () -> Bool in
                guard let data = try? h.read(upToCount: chunk), !data.isEmpty else { return false }
                for line in AgentUsage.lines(in: data, tail: &tail) { body(line) }
                return true
            }
        }
    }

    private static func recent(_ urls: [URL], now: Date) -> [URL] {
        urls.filter { f in
            f.pathExtension == "jsonl"
                && (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    .map { now.timeIntervalSince($0) < 7 * 86_400 } == true
        }
    }

    private static func listCodexFiles(home: URL) -> [URL] {
        var out: [URL] = []
        if let e = FileManager.default.enumerator(
            at: home.appendingPathComponent(".codex/sessions"),
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            for case let f as URL in e { out.append(f) }
        }
        return out
    }

    func scan(now: Date, forceRefresh: Bool = false) async -> AgentUsageMonitor.Snapshot {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let weekAgo = now.addingTimeInterval(-7 * 86_400)

        let projects = home.appendingPathComponent(".claude/projects")
        var claudeFiles: [URL] = []
        for dir in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            claudeFiles += Self.recent((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [], now: now)
        }
        claude = claude.filter { claudeFiles.contains($0.key) }        // files that left the week are forgotten
        var lines: [AgentUsage.ClaudeLine] = []
        for f in claudeFiles {
            var entry = claude[f] ?? ClaudeFile()
            var tail = entry.tail, fresh: [AgentUsage.ClaudeLine] = []
            Self.forEachNewLine(f, tail: &tail) { l in
                guard AgentUsage.contains(l, "\"usage\""),
                      let u = AgentUsage.parseClaudeLine(String(decoding: l, as: UTF8.self)) else { return }
                fresh.append(u)
            }
            entry.tail = tail
            entry.lines += fresh
            entry.lines.removeAll { $0.time < weekAgo }
            claude[f] = entry
            lines += entry.lines
        }
        var snap = AgentUsageMonitor.Snapshot(claude5h: AgentUsage.totals(lines, since: now.addingTimeInterval(-5 * 3600)),
                                              claude7d: AgentUsage.totals(lines, since: weekAgo),
                                              claudeToday: AgentUsage.totals(lines, since: Calendar.current.startOfDay(for: now)),
                                              codex: nil, scannedAt: now)

        // Codex: every session file modified within 7 days, for the newest rate-limit window and the token totals.
        let codexFiles = Self.recent(Self.listCodexFiles(home: home), now: now)
        codex = codex.filter { codexFiles.contains($0.key) }
        var limits: [AgentUsage.CodexLimits] = []
        var sessions: [[AgentUsage.CodexTokenPoint]] = []
        for f in codexFiles {
            var entry = codex[f] ?? CodexFile()
            var tail = entry.tail, latest = entry.limits, points: [AgentUsage.CodexTokenPoint] = []
            Self.forEachNewLine(f, tail: &tail) { l in
                if AgentUsage.contains(l, "rate_limits"), let r = AgentUsage.parseCodexLine(String(decoding: l, as: UTF8.self)) {
                    latest = AgentUsage.latest([latest, r].compactMap { $0 })
                }
                if AgentUsage.contains(l, "\"token_count\""), let p = AgentUsage.parseCodexTokens(String(decoding: l, as: UTF8.self)) {
                    points.append(p)
                }
            }
            entry.tail = tail
            entry.limits = latest
            entry.points += points
            codex[f] = entry
            if let lim = entry.limits { limits.append(lim) }
            if !entry.points.isEmpty { sessions.append(entry.points) }
        }
        snap.codex = AgentUsage.latest(limits)
        snap.codexToday = AgentUsage.codexWindowTotals(sessions, since: Calendar.current.startOfDay(for: now))
        snap.codex7d = AgentUsage.codexWindowTotals(sessions, since: weekAgo)
        let google = googleLogs(home: home, since: weekAgo)
        let today = Calendar.current.startOfDay(for: now)
        snap.geminiToday = AgentUsage.totals(google.gemini, since: today)
        snap.gemini7d = AgentUsage.totals(google.gemini, since: weekAgo)
        snap.antigravityToday = AgentUsage.totals(google.antigravity, since: today)
        snap.antigravity7d = AgentUsage.totals(google.antigravity, since: weekAgo)
        snap.geminiLastEvent = google.gemini.map(\.time).max()
        snap.antigravityLastEvent = google.antigravity.map(\.time).max()
        // Live Antigravity Pulse loopback RPC (ported from briannguyen86/antigravity-pulse)
        if let pulseReport = await AntigravityPulseClient.fetchLiveReport(home: home, forceRefresh: forceRefresh, now: now) {
            snap.antigravityPulse = pulseReport
            let projected = AgentUsage.legacyAntigravityBuckets(from: pulseReport, now: now)
            if !projected.isEmpty {
                snap.antigravityQuota = projected
                snap.antigravityQuotaAt = pulseReport.fetchedAt
                snap.antigravityQuotaExpired = false
            }
            var forecasts: [String: AgentUsage.AntigravityPulseForecast] = [:]
            for pool in pulseReport.pools {
                for bucket in [pool.bucket5h, pool.bucketWeekly].compactMap({ $0 }) {
                    let key = "\(pool.poolKey):\(bucket.window)"
                    var list = (pulseSamples[key] ?? []).filter {
                        now.timeIntervalSince($0.timestamp) <= (bucket.window == "weekly" ? 7 * 86_400 : 6 * 3600)
                    }
                    let shouldAppend: Bool = {
                        guard let last = list.last else { return true }
                        return abs(last.remainingPct - bucket.remainingPct) >= 0.05
                            || now.timeIntervalSince(last.timestamp) >= 60
                    }()
                    if shouldAppend {
                        list.append(AgentUsage.AntigravityQuotaSample(
                            timestamp: now,
                            remainingPct: bucket.remainingPct,
                            resetAt: bucket.resetsAt
                        ))
                        if list.count > 60 { list.removeFirst(list.count - 60) }
                        pulseSamples[key] = list
                    }
                    forecasts[key] = AgentUsage.computeBurnForecast(samples: list, bucket: bucket, now: now)
                }
            }
            snap.antigravityForecasts = forecasts
        } else {
            // Fallback to legacy statusLine cache file when Antigravity LS hub is not running.
            let quotaURL = home.appendingPathComponent("Library/Application Support/XFinder/AI Usage/antigravity-quota.json")
            if let (capturedAt, size) = Self.logInfo(quotaURL, since: weekAgo),
               size <= 32_768, let data = try? Data(contentsOf: quotaURL) {
                let records = AgentUsage.parseAntigravityQuotaRecords(data)
                let active = records.filter { $0.resetsAt > now }
                if !active.isEmpty {
                    snap.antigravityQuota = active
                    snap.antigravityQuotaAt = capturedAt
                } else if !records.isEmpty {
                    snap.antigravityQuotaExpired = true
                    snap.antigravityQuotaAt = capturedAt
                }
            }
        }
        let agySettingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if let agyData = try? Data(contentsOf: agySettingsURL) {
            snap.antigravityStatusLineInstalled = AgentUsage.isAntigravityStatusLineInstalled(settingsData: agyData)
        }

        // Claude's statusLine cache: whatever the shell script last wrote, captured when the file was written.
        let cacheURL = ClaudeStatusLine.cacheURL(home: home)
        if let data = try? Data(contentsOf: cacheURL),
           let capturedAt = (try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            snap.claudeQuota = ClaudeStatusLine.parseQuota(data, capturedAt: capturedAt)
        }

        // settings.json's statusLine: read ONLY that one value, never the rest of the file (it can hold env vars).
        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            snap.statusLineInstalled = ClaudeStatusLine.isOurs(obj["statusLine"], scriptPath: ClaudeStatusLine.scriptURL(home: home).path)
        }
        return snap
    }
}
