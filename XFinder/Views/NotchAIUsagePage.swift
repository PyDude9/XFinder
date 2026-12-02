import SwiftUI

/// P2 — "Hạn mức AI" toolbar page. Two tabs over the same `AgentUsageMonitor.shared.snapshot` the controller keeps
/// scanning while this page is open: **Hạn mức** (Claude's real 5h/7d % once the opt-in statusLine is installed and
/// has reported, Codex's own rate-limit windows) and **Token** (what was actually burned — today / 7 days, out +
/// in). Never draws a ring the data does not back: no 0 %-looking ring before a quota exists, no "Hôm nay" built
/// from the 5-hour window, no stale % once a window's reset time has passed.
struct NotchAIUsagePage: View {
    var model: NotchSurfaceModel
    @State private var tab: Tab = .quota
    @Environment(\.notchAccent) private var accent

    private typealias N = XFinderTokens.Notch
    private static let m = NotchSurfaceLayout.Metrics.standard

    private enum Tab: Equatable { case quota, tokens }

    private var snapshot: AgentUsageMonitor.Snapshot { AgentUsageMonitor.shared.snapshot }
    private var comma: Bool { !L10n.isEnglish }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.m.usageHeaderGap) {
            header
            providerCards
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 0) {
            tabSwitch
            Spacer(minLength: XFinderTokens.Space.tight)
            if let at = snapshot.scannedAt {
                Text("\(L10n.t("Cập nhật "))\(Self.timeLabel(at))")
                    .font(XFinderTokens.Font.caption).opacity(0.6).lineLimit(1)
            }
            Button {
                AgentUsageMonitor.shared.refresh()
            } label: {
                Image(systemName: "arrow.clockwise").frame(width: 24, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n.t("Làm mới"))
            .accessibilityLabel(L10n.t("Làm mới"))
        }
        .frame(height: Self.m.usageHeaderHeight)
    }

    private var tabSwitch: some View {
        HStack(spacing: 2) {
            tabButton(L10n.t("Hạn mức"), selected: tab == .quota) { tab = .quota }
            tabButton(L10n.t("Token"), selected: tab == .tokens) { tab = .tokens }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(N.capsule))
    }

    private func tabButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(XFinderTokens.Font.caption).fontWeight(selected ? .semibold : .medium)
                .foregroundStyle(selected ? Color.white : N.toolbarIcon)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(selected ? 0.18 : 0)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Columns

    private var providerCards: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 8
            let count = CGFloat(Provider.allCases.count)
            let cardWidth = max(156, (geometry.size.width - spacing * max(0, count - 1)) / count)
            HStack(alignment: .top, spacing: spacing) {
                ForEach(Provider.allCases, id: \.self) { provider in
                    column(provider: provider, width: cardWidth)
                }
            }
        }
        .frame(height: Self.m.usageColumnsHeight)
    }

    private enum Provider: CaseIterable {
        case claude, codex, antigravity

        var agentKind: AgentKind {
            switch self {
            case .claude: .claude
            case .codex: .codex
            case .antigravity: .antigravity
            }
        }

        var header: (name: String, symbol: String) {
            switch self {
            case .claude: ("Claude Code", "terminal")
            case .codex: ("Codex", "cpu")
            case .antigravity: ("Antigravity", "paperplane")
            }
        }
    }

    private func column(provider: Provider, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            columnHeader(provider)
            switch (tab, provider) {
            case (.quota, .claude): claudeQuotaBody
            case (.quota, .codex): codexQuotaBody
            case (.tokens, .claude): claudeTokensBody
            case (.tokens, .codex): codexTokensBody
            case (.tokens, .antigravity): googleTokens(today: snapshot.antigravityToday, week: snapshot.antigravity7d)
            case (.quota, .antigravity): antigravityQuotaBody
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: width, height: Self.m.usageColumnsHeight, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.045))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.09), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func columnHeader(_ provider: Provider) -> some View {
        HStack(spacing: XFinderTokens.Space.tight) {
            AgentBrandTile(kind: provider.agentKind, size: 13)
            Text(provider.header.name).font(XFinderTokens.Font.row).foregroundStyle(.white.opacity(0.95)).lineLimit(1)
        }
    }

    private func googleQuota(command: String, week: AgentUsage.Totals) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(L10n.t("Xem hạn mức tài khoản trong CLI"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(command)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.78))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.white.opacity(0.08)))
                    .textSelection(.enabled)
                    .fixedSize()
            }
            if week.messages > 0 { tokenStat(title: L10n.t("7 ngày"), totals: week) }
        }
    }

    @ViewBuilder private func googleTokens(today: AgentUsage.Totals, week: AgentUsage.Totals) -> some View {
        if week.messages > 0 {
            if today.messages > 0 { tokenStat(title: L10n.t("Hôm nay"), totals: today) }
            tokenStat(title: L10n.t("7 ngày"), totals: week)
        } else {
            Text(L10n.t("Chưa có dữ liệu token cục bộ trong 7 ngày."))
                .font(XFinderTokens.Font.caption).opacity(0.6)
        }
    }

    // MARK: - Quota tab — Antigravity

    @ViewBuilder private var antigravityQuotaBody: some View {
        let windows = AgentUsage.antigravityWindows(snapshot.antigravityQuota)
        let hasActive = windows.fiveHour != nil || windows.sevenDay != nil
        if hasActive || snapshot.antigravityQuotaExpired || snapshot.antigravityStatusLineInstalled {
            HStack(spacing: XFinderTokens.Space.row) {
                antigravityRing(label: L10n.t("5 giờ"), bucket: windows.fiveHour, expired: snapshot.antigravityQuotaExpired)
                antigravityRing(label: L10n.t("7 ngày"), bucket: windows.sevenDay, expired: snapshot.antigravityQuotaExpired)
            }
            antigravityFooterLine
        } else {
            HStack(spacing: XFinderTokens.Space.row) {
                antigravityRing(label: L10n.t("5 giờ"), bucket: nil, expired: false)
                antigravityRing(label: L10n.t("7 ngày"), bucket: nil, expired: false)
            }
            HStack(spacing: 6) {
                Button(L10n.t("Bật trong Cài đặt")) { NotchSurfaceController.shared.openAgentSettings() }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
                    .accessibilityLabel(L10n.t("Bật trong Cài đặt"))
                if snapshot.antigravity7d.messages > 0 {
                    Text("\(L10n.t("7 ngày: "))\(AgentUsage.compact(snapshot.antigravity7d.output, decimalComma: comma))")
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.50)).monospacedDigit().lineLimit(1)
                }
            }
        }
    }

    private func antigravityRing(label: String, bucket: AgentUsage.AntigravityQuota?, expired: Bool) -> some View {
        VStack(spacing: 2) {
            if let bucket, bucket.resetsAt > Date() {
                usageRing(percent: bucket.usedPercent)
                Text(Self.resetLine(bucket.resetsAt))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.62))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: 72, height: 13)
            } else if expired {
                inactiveRing(symbol: "clock.arrow.circlepath")
                Text(L10n.t("đã qua giờ reset"))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: 72, height: 13)
            } else {
                inactiveRing(symbol: nil)
                Color.clear.frame(width: 72, height: 13)
            }
            Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
        }
        .help(antigravityRingTooltip)
    }

    private var antigravityRingTooltip: String {
        guard !snapshot.antigravityQuota.isEmpty else {
            return L10n.t("Xem hạn mức tài khoản trong CLI") + " (/usage)"
        }
        return snapshot.antigravityQuota.map { b in
            let pct = Int(b.usedPercent.rounded())
            return "\(b.id): \(pct)% · \(Self.resetLine(b.resetsAt))"
        }.joined(separator: "\n")
    }

    @ViewBuilder private var antigravityFooterLine: some View {
        if let at = snapshot.antigravityQuotaAt, !snapshot.antigravityQuota.isEmpty {
            if snapshot.antigravity7d.messages > 0 {
                Text("\(L10n.t("lúc "))\(Self.timeLabel(at))\(L10n.t(" · 7 ngày: "))\(AgentUsage.compact(snapshot.antigravity7d.output, decimalComma: comma))")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.50)).monospacedDigit().lineLimit(1)
            } else {
                Text("\(L10n.t("lúc "))\(Self.timeLabel(at))")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.48)).monospacedDigit().lineLimit(1)
            }
        } else if snapshot.antigravity7d.messages > 0 {
            Text("\(L10n.t("Hôm nay: "))\(AgentUsage.compact(snapshot.antigravityToday.output, decimalComma: comma))\(L10n.t(" · 7 ngày: "))\(AgentUsage.compact(snapshot.antigravity7d.output, decimalComma: comma))")
                .font(XFinderTokens.Font.caption).opacity(0.55).monospacedDigit().lineLimit(1)
        }
    }

    // MARK: - Quota tab — Claude

    @ViewBuilder private var claudeQuotaBody: some View {
        if let quota = snapshot.claudeQuota {
            HStack(spacing: XFinderTokens.Space.row) {
                quotaRing(label: L10n.t("5 giờ"), window: quota.fiveHour)
                quotaRing(label: L10n.t("7 ngày"), window: quota.sevenDay)
            }
            claudeTokenFallbackLine
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if !snapshot.statusLineInstalled {
                    Text(L10n.t("Chưa đọc % hạn mức Claude.")).font(XFinderTokens.Font.caption).opacity(0.7)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.t("Bật trong Cài đặt")) { NotchSurfaceController.shared.openAgentSettings() }
                        .buttonStyle(NotchPillButtonStyle(primary: false))
                        .accessibilityLabel(L10n.t("Bật trong Cài đặt"))
                } else {
                    Text(L10n.t("Chưa nhận được % — Claude Code chỉ gửi nó cho phiên claude trong terminal, tài khoản Pro/Max, sau câu trả lời đầu."))
                        .font(XFinderTokens.Font.caption).opacity(0.65)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            claudeTokenFallbackLine
        }
    }

    /// The honest fallback, shown alongside the rings too (not only before the opt-in): Claude Code's statusLine
    /// gives a %, never a token count, so the two facts are complementary, not alternatives.
    @ViewBuilder private var claudeTokenFallbackLine: some View {
        if snapshot.claude7d.messages > 0 {
            Text("\(L10n.t("5 giờ: "))\(AgentUsage.compact(snapshot.claude5h.output, decimalComma: comma))\(L10n.t(" token"))\(L10n.t(" · 7 ngày: "))\(AgentUsage.compact(snapshot.claude7d.output, decimalComma: comma))")
                .font(XFinderTokens.Font.caption).opacity(0.55).lineLimit(1)
        }
    }

    private func quotaRing(label: String, window: ClaudeStatusLine.Window?) -> some View {
        VStack(spacing: 2) {
            if let window, ClaudeStatusLine.isCurrent(window, now: Date()) {
                usageRing(percent: window.usedPercent)
                Text(Self.resetLine(window.resetsAt))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.62))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: 72, height: 13)
            } else if window != nil {
                inactiveRing(symbol: "clock.arrow.circlepath")
                Text(L10n.t("đã qua giờ reset"))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: 72, height: 13)
            } else {
                inactiveRing(symbol: nil)
                Color.clear.frame(width: 72, height: 13)
            }
            Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
        }
    }

    // MARK: - Quota tab — Codex

    @ViewBuilder private var codexQuotaBody: some View {
        if let c = snapshot.codex {
            HStack(spacing: XFinderTokens.Space.row) {
                // Codex says how long each window is (window_minutes): label it from that, not from a guess.
                codexRing(label: Self.windowLabel(c.primary?.windowMinutes, fallback: L10n.t("5 giờ")), window: c.primary)
                codexRing(label: Self.windowLabel(c.secondary?.windowMinutes, fallback: L10n.t("tuần")), window: c.secondary)
            }
            Text("\(L10n.t("lúc "))\(Self.timeLabel(c.observedAt))")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.48)).monospacedDigit().lineLimit(1)
        } else {
            Text(L10n.t("Chưa có dữ liệu Codex trên máy này.")).font(XFinderTokens.Font.caption).opacity(0.65)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "5 giờ", "7 ngày", "90 phút" from a window length in minutes; the fallback only when Codex gave no length.
    static func windowLabel(_ minutes: Int?, fallback: String) -> String {
        guard let m = minutes, m > 0 else { return fallback }
        if m % 1440 == 0 { return "\(m / 1440) \(L10n.t("ngày"))" }
        if m % 60 == 0 { return "\(m / 60) \(L10n.t("giờ"))" }
        return "\(m) \(L10n.t("phút"))"
    }

    private func codexRing(label: String, window: AgentUsage.CodexWindow?) -> some View {
        VStack(spacing: 2) {
            if let window, AgentUsage.isCurrent(window, now: Date()) {
                usageRing(percent: window.usedPercent)
                Text(Self.resetLine(window.resetsAt))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.62))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: 72, height: 13)
            } else if window != nil {
                inactiveRing(symbol: "clock.arrow.circlepath")
                Text(L10n.t("đã qua giờ reset"))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: 72, height: 13)
            } else {
                inactiveRing(symbol: nil)
                Color.clear.frame(width: 72, height: 13)
            }
            Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
        }
    }

    // MARK: - Ring (no Gauge, per CLAUDE.md — a Path on a track, like StatBarView)

    private func usageRing(percent: Double) -> some View {
        let clamped = min(100, max(0, percent))
        return ZStack {
            Circle().stroke(N.progressTrack, lineWidth: 3.5)
            Circle()
                .trim(from: 0, to: clamped / 100)
                .stroke(accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(clamped.rounded()))%")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
        }
        .frame(width: 38, height: 38)
    }

    private func inactiveRing(symbol: String?) -> some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.08), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
            } else {
                Text("—")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.32))
            }
        }
        .frame(width: 38, height: 38)
    }

    // MARK: - Tokens tab

    @ViewBuilder private var claudeTokensBody: some View {
        if snapshot.claude7d.messages > 0 {
            tokenStat(title: L10n.t("Hôm nay"), totals: snapshot.claudeToday)
            tokenStat(title: L10n.t("7 ngày"), totals: snapshot.claude7d)
        } else {
            Text(L10n.t("Không có hoạt động trong 7 ngày.")).font(XFinderTokens.Font.caption).opacity(0.6)
        }
    }

    @ViewBuilder private var codexTokensBody: some View {
        if snapshot.codex7d.messages > 0 {
            tokenStat(title: L10n.t("Hôm nay"), totals: snapshot.codexToday)
            tokenStat(title: L10n.t("7 ngày"), totals: snapshot.codex7d)
        } else {
            Text(L10n.t("Không có hoạt động trong 7 ngày.")).font(XFinderTokens.Font.caption).opacity(0.6)
        }
    }

    private func tokenStat(title: String, totals: AgentUsage.Totals) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(AgentUsage.compact(totals.output, decimalComma: comma))
                    .font(.system(size: 17, weight: .semibold))
                    .monospacedDigit()
                Text(L10n.t(" token ra")).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.60))
            }
            Text("\(L10n.t("vào "))\(AgentUsage.compact(totals.input, decimalComma: comma))")
                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.white.opacity(0.48))
        }
    }

    // MARK: - Pure formatting helpers

    private static func timeLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// "Đặt lại sau 4 giờ" / "Đặt lại sau 2 ngày" — a short, rounded duration until reset. nil (no reset time known)
    /// renders nothing rather than guessing.
    private static func resetLine(_ resetsAt: Date?) -> String {
        guard let resetsAt else { return "" }
        let seconds = max(0, resetsAt.timeIntervalSinceNow)
        let hours = Int((seconds / 3600).rounded(.up))
        if hours < 1 {
            let minutes = max(1, Int((seconds / 60).rounded(.up)))
            return "\(L10n.t("Đặt lại sau "))\(minutes)\(L10n.t(" phút nữa"))"
        } else if hours < 24 {
            return "\(L10n.t("Đặt lại sau "))\(hours)\(L10n.t(" giờ nữa"))"
        } else {
            let days = Int((Double(hours) / 24).rounded(.up))
            return "\(L10n.t("Đặt lại sau "))\(days)\(L10n.t(" ngày nữa"))"
        }
    }
}

struct AntigravityQuotaRows: View {
    let buckets: [AgentUsage.AntigravityQuota]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(buckets) { bucket in
                HStack(spacing: 4) {
                    Text(Self.title(bucket.id)).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(bucket.remaining, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .accessibilityLabel("\(L10n.t("Còn lại")) \(bucket.remaining.formatted(.percent))")
                }
                .font(.caption)
                .help(bucket.resetsAt.formatted(date: .abbreviated, time: .shortened))
            }
        }
        .accessibilityLabel(L10n.t("Hạn mức còn lại"))
    }

    private static func title(_ id: String) -> String {
        switch id {
        case "gemini-5h": "Gemini · " + L10n.t("5 giờ")
        case "gemini-weekly": "Gemini · " + L10n.t("7 ngày")
        case "3p-5h": "Claude/GPT · " + L10n.t("5 giờ")
        case "3p-weekly": "Claude/GPT · " + L10n.t("7 ngày")
        default: id
        }
    }
}
