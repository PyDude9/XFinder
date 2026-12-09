import SwiftUI

/// BuildNotch-grade AI Usage sub-view (`[← Back] AI usage [Quota | Tokens] [Refresh] [Manage]`):
/// - Centered circular provider switcher (`Antigravity`, `Codex`, `Claude Code`, `Gemini`).
/// - Live Antigravity Pulse multi-pool horizontal progress bars (`5-hour limit` & `Weekly limit`),
///   Proto3 exhaustion awareness, burn-rate ETA alerts, tier badge & model availability.
/// - Codex rate-limit windows (`primary` & `secondary`), Claude 5h/7d statusLine quota + tokens, Gemini tokens.
/// - `Manage` toggle sheet to show/hide tracked AI providers.
struct NotchAIUsagePage: View {
    var model: NotchSurfaceModel
    @State private var tab: Tab = .quota
    @State private var selectedProvider: Provider = .antigravity
    @State private var managingProviders = false
    @State private var hiddenProvidersRaw: String = UserDefaults.standard.string(forKey: Self.hiddenProvidersKey) ?? ""
    @Environment(\.notchAccent) private var accent

    private typealias N = XFinderTokens.Notch
    private static let hiddenProvidersKey = "notch.aiUsage.hiddenProviders.v1"
    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)
    private static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)
    private static let coral = Color(red: 0.937, green: 0.267, blue: 0.267)

    private enum Tab: Equatable { case quota, tokens }

    enum Provider: String, CaseIterable, Identifiable {
        case antigravity, codex, claude, gemini

        var id: String { rawValue }

        var agentKind: AgentKind {
            switch self {
            case .antigravity: .antigravity
            case .codex: .codex
            case .claude: .claude
            case .gemini: .gemini
            }
        }

        var displayName: String {
            switch self {
            case .antigravity: "Antigravity"
            case .codex: "Codex"
            case .claude: "Claude"
            case .gemini: "Gemini"
            }
        }
    }

    private var snapshot: AgentUsageMonitor.Snapshot { AgentUsageMonitor.shared.snapshot }
    private var comma: Bool { !L10n.isEnglish }

    private var hiddenSet: Set<String> {
        Set(hiddenProvidersRaw.split(separator: ",").map(String.init))
    }

    private var visibleProviders: [Provider] {
        let filtered = Provider.allCases.filter { !hiddenSet.contains($0.rawValue) }
        return filtered.isEmpty ? Provider.allCases : filtered
    }

    private var activeProvider: Provider {
        visibleProviders.contains(selectedProvider) ? selectedProvider : (visibleProviders.first ?? .antigravity)
    }

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            topBar
            if managingProviders {
                manageProvidersList
            } else {
                providerCircleSwitcher
                selectedProviderDetailCard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            AgentUsageMonitor.shared.setPageOpen(true)
        }
        .onDisappear {
            AgentUsageMonitor.shared.setPageOpen(false)
        }
    }

    // MARK: - Top Bar ([Back] AI usage ... [Quota|Tokens] [Refresh] [Manage])

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                NotchSurfaceController.shared.selectPrimaryShellTab(.home)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(L10n.t("Quay lại"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)

            Text(L10n.t("Hạn mức AI"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)

            Spacer(minLength: 4)

            if !managingProviders {
                HStack(spacing: 2) {
                    modePill(L10n.t("Hạn mức"), active: tab == .quota) { tab = .quota }
                    modePill(L10n.t("Token"), active: tab == .tokens) { tab = .tokens }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
            }

            Button {
                AgentUsageMonitor.shared.refresh(force: true)
            } label: {
                HStack(spacing: 4) {
                    if AgentUsageMonitor.shared.isRefreshing {
                        ProgressView().controlSize(.mini).scaleEffect(0.55)
                    } else {
                        Image(systemName: "arrow.clockwise").font(.system(size: 9.5, weight: .semibold))
                    }
                    Text(L10n.t("Làm mới"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)

            Button {
                managingProviders.toggle()
            } label: {
                Text(managingProviders ? L10n.t("Xong") : L10n.t("Quản lý"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(managingProviders ? .black : .white.opacity(0.84))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(managingProviders ? Self.emerald : Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
        }
        .frame(height: 24)
    }

    private func modePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.55))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(active ? Color.white.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Centered Circular Provider Switcher (BuildNotch Style)

    private var providerCircleSwitcher: some View {
        HStack(spacing: 12) {
            ForEach(visibleProviders) { provider in
                let selected = provider == activeProvider
                let remPct = remainingPercentSummary(for: provider)
                Button {
                    selectedProvider = provider
                } label: {
                    VStack(spacing: 2) {
                        ZStack {
                            Circle()
                                .fill(Color(red: 0.11, green: 0.11, blue: 0.13))
                                .frame(width: 34, height: 34)
                            if let remPct {
                                Circle()
                                    .stroke(Color.white.opacity(0.10), lineWidth: 2)
                                    .frame(width: 34, height: 34)
                                Circle()
                                    .trim(from: 0, to: CGFloat(min(1, max(0, remPct / 100))))
                                    .stroke(ringTint(remainingPct: remPct), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .frame(width: 34, height: 34)
                            }
                            AgentBrandTile(kind: provider.agentKind, size: 16)
                        }
                        .overlay {
                            if selected {
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.75), lineWidth: 1.5)
                                    .frame(width: 38, height: 38)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("\(provider.displayName)\(remPct.map { " — \(Int($0.rounded()))% \(L10n.t("còn lại"))" } ?? "")")
            }
        }
        .frame(height: 38)
    }

    private func remainingPercentSummary(for provider: Provider) -> Double? {
        let now = Date()
        switch provider {
        case .antigravity:
            if let pulse = snapshot.antigravityPulse, !pulse.pools.isEmpty {
                return pulse.pools.map(\.tightestRemainingPct).min()
            }
            let wins = AgentUsage.antigravityWindows(snapshot.antigravityQuota)
            if let b = wins.fiveHour ?? wins.sevenDay, b.resetsAt > now {
                return max(0, 100 - b.usedPercent)
            }
            return nil
        case .codex:
            guard let c = snapshot.codex else { return nil }
            if let p = c.primary, AgentUsage.isCurrent(p, now: now) { return max(0, 100 - p.usedPercent) }
            if let s = c.secondary, AgentUsage.isCurrent(s, now: now) { return max(0, 100 - s.usedPercent) }
            return nil
        case .claude:
            guard let q = snapshot.claudeQuota else { return nil }
            if let w = q.fiveHour, ClaudeStatusLine.isCurrent(w, now: now) { return max(0, 100 - w.usedPercent) }
            if let w = q.sevenDay, ClaudeStatusLine.isCurrent(w, now: now) { return max(0, 100 - w.usedPercent) }
            return nil
        case .gemini:
            return nil
        }
    }

    private func ringTint(remainingPct: Double) -> Color {
        if remainingPct <= 10 { return Self.coral }
        if remainingPct <= 25 { return Self.amber }
        return Self.emerald
    }

    // MARK: - Selected Provider Usage Card (Horizontal Bars)

    private var selectedProviderDetailCard: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 9) {
                detailCardHeader(activeProvider)
                if tab == .quota {
                    switch activeProvider {
                    case .antigravity: antigravityQuotaDetail
                    case .codex: codexQuotaDetail
                    case .claude: claudeQuotaDetail
                    case .gemini: geminiQuotaDetail
                    }
                } else {
                    tokensDetail(activeProvider)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: 460, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(red: 0.082, green: 0.082, blue: 0.094))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func detailCardHeader(_ provider: Provider) -> some View {
        HStack(spacing: 6) {
            AgentBrandTile(kind: provider.agentKind, size: 14)
            Text("\(provider.displayName) \(L10n.t("hạn mức"))")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            if provider == .antigravity, let pulse = snapshot.antigravityPulse {
                if !pulse.tierName.isEmpty {
                    Text(pulse.tierName)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Self.emerald)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Self.emerald.opacity(0.14)))
                }
                Spacer(minLength: 4)
                if !pulse.emailMasked.isEmpty {
                    Text(pulse.emailMasked)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }
            } else if provider == .codex, let plan = snapshot.codex?.plan, !plan.isEmpty {
                Text(plan.capitalized)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                Spacer(minLength: 4)
            } else {
                Spacer(minLength: 4)
            }
            if let at = snapshot.scannedAt {
                Text(Self.timeLabel(at))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.38))
            }
        }
    }

    // MARK: - Antigravity Pulse Multi-Pool Quota

    @ViewBuilder private var antigravityQuotaDetail: some View {
        if let pulse = snapshot.antigravityPulse, !pulse.pools.isEmpty {
            ForEach(pulse.pools) { pool in
                VStack(alignment: .leading, spacing: 6) {
                    if pulse.pools.count > 1 {
                        Text(pool.poolLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.76))
                    }
                    if let b5 = pool.bucket5h {
                        let fc = snapshot.antigravityForecasts["\(pool.poolKey):5h"]
                        limitBarRow(
                            title: L10n.t("Giới hạn 5 giờ"),
                            usedPct: b5.usedPct,
                            resetsAt: b5.resetsAt,
                            forecast: fc
                        )
                    }
                    if let bw = pool.bucketWeekly {
                        let fc = snapshot.antigravityForecasts["\(pool.poolKey):weekly"]
                        limitBarRow(
                            title: L10n.t("Giới hạn tuần"),
                            usedPct: bw.usedPct,
                            resetsAt: bw.resetsAt,
                            forecast: fc
                        )
                    }
                }
                .padding(.bottom, 2)
            }
            if !pulse.modelQuotas.isEmpty {
                let activeModels = pulse.modelQuotas.filter { $0.available || $0.exhausted }.prefix(6)
                if !activeModels.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(Array(activeModels)) { m in
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(m.exhausted ? Self.coral : Self.emerald)
                                        .frame(width: 5, height: 5)
                                    Text(m.label)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.75))
                                        .lineLimit(1)
                                    if let rem = m.remainingPct {
                                        Text("\(Int(rem.rounded()))%")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(m.exhausted ? Self.coral : .white.opacity(0.55))
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.06)))
                            }
                        }
                    }
                }
            }
        } else if !snapshot.antigravityQuota.isEmpty {
            let wins = AgentUsage.antigravityWindows(snapshot.antigravityQuota)
            if let b5 = wins.fiveHour {
                limitBarRow(title: L10n.t("Giới hạn 5 giờ"), usedPct: b5.usedPercent, resetsAt: b5.resetsAt, forecast: nil)
            }
            if let b7 = wins.sevenDay {
                limitBarRow(title: L10n.t("Giới hạn tuần"), usedPct: b7.usedPercent, resetsAt: b7.resetsAt, forecast: nil)
            }
        } else {
            Text(L10n.t("Mở Antigravity trên máy để tự động đồng bộ hạn mức trực tiếp (Pulse RPC), hoặc bật statusLine trong Cài đặt."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            if snapshot.antigravity7d.messages > 0 {
                tokenSummaryLine(today: snapshot.antigravityToday, week: snapshot.antigravity7d)
            }
        }
    }

    @ViewBuilder private var codexQuotaDetail: some View {
        let now = Date()
        if let c = snapshot.codex {
            if let p = c.primary {
                limitBarRow(
                    title: Self.windowLabel(p.windowMinutes, fallback: L10n.t("Giới hạn 5 giờ")),
                    usedPct: AgentUsage.isCurrent(p, now: now) ? p.usedPercent : 0,
                    resetsAt: AgentUsage.isCurrent(p, now: now) ? p.resetsAt : nil,
                    expired: !AgentUsage.isCurrent(p, now: now),
                    forecast: nil
                )
            }
            if let s = c.secondary {
                limitBarRow(
                    title: Self.windowLabel(s.windowMinutes, fallback: L10n.t("Giới hạn tuần")),
                    usedPct: AgentUsage.isCurrent(s, now: now) ? s.usedPercent : 0,
                    resetsAt: AgentUsage.isCurrent(s, now: now) ? s.resetsAt : nil,
                    expired: !AgentUsage.isCurrent(s, now: now),
                    forecast: nil
                )
            }
        } else {
            Text(L10n.t("Chưa có dữ liệu Codex trên máy này."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    @ViewBuilder private var claudeQuotaDetail: some View {
        let now = Date()
        if let q = snapshot.claudeQuota {
            if let w5 = q.fiveHour {
                limitBarRow(
                    title: L10n.t("Giới hạn 5 giờ"),
                    usedPct: ClaudeStatusLine.isCurrent(w5, now: now) ? w5.usedPercent : 0,
                    resetsAt: ClaudeStatusLine.isCurrent(w5, now: now) ? w5.resetsAt : nil,
                    expired: !ClaudeStatusLine.isCurrent(w5, now: now),
                    forecast: nil
                )
            }
            if let w7 = q.sevenDay {
                limitBarRow(
                    title: L10n.t("Giới hạn tuần"),
                    usedPct: ClaudeStatusLine.isCurrent(w7, now: now) ? w7.usedPercent : 0,
                    resetsAt: ClaudeStatusLine.isCurrent(w7, now: now) ? w7.resetsAt : nil,
                    expired: !ClaudeStatusLine.isCurrent(w7, now: now),
                    forecast: nil
                )
            }
        } else {
            Text(snapshot.statusLineInstalled
                 ? L10n.t("Chưa nhận được % — Claude Code chỉ gửi nó cho phiên claude trong terminal, tài khoản Pro/Max, sau câu trả lời đầu.")
                 : L10n.t("Chưa đọc % hạn mức Claude."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
            if !snapshot.statusLineInstalled {
                Button(L10n.t("Bật trong Cài đặt")) { NotchSurfaceController.shared.openAgentSettings() }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
            }
        }
        if snapshot.claude7d.messages > 0 {
            tokenSummaryLine(today: snapshot.claudeToday, week: snapshot.claude7d)
        }
    }

    @ViewBuilder private var geminiQuotaDetail: some View {
        if snapshot.gemini7d.messages > 0 {
            tokenSummaryLine(today: snapshot.geminiToday, week: snapshot.gemini7d)
        } else {
            Text(L10n.t("Chưa có dữ liệu token cục bộ trong 7 ngày."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    @ViewBuilder private func tokensDetail(_ provider: Provider) -> some View {
        switch provider {
        case .antigravity: tokenBreakdownRows(today: snapshot.antigravityToday, week: snapshot.antigravity7d)
        case .codex: tokenBreakdownRows(today: snapshot.codexToday, week: snapshot.codex7d)
        case .claude: tokenBreakdownRows(today: snapshot.claudeToday, week: snapshot.claude7d)
        case .gemini: tokenBreakdownRows(today: snapshot.geminiToday, week: snapshot.gemini7d)
        }
    }

    @ViewBuilder private func tokenBreakdownRows(today: AgentUsage.Totals, week: AgentUsage.Totals) -> some View {
        if week.messages > 0 {
            tokenStatBlock(title: L10n.t("Hôm nay"), totals: today)
            tokenStatBlock(title: L10n.t("7 ngày"), totals: week)
        } else {
            Text(L10n.t("Không có hoạt động trong 7 ngày."))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    private func tokenStatBlock(title: String, totals: AgentUsage.Totals) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
            Text("\(AgentUsage.compact(totals.output, decimalComma: comma)) \(L10n.t("ra")) · \(AgentUsage.compact(totals.input, decimalComma: comma)) \(L10n.t("vào")) · \(totals.messages) \(L10n.t("lượt"))")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.68))
        }
        .padding(.vertical, 4)
    }

    private func tokenSummaryLine(today: AgentUsage.Totals, week: AgentUsage.Totals) -> some View {
        Text("\(L10n.t("Hôm nay: "))\(AgentUsage.compact(today.output, decimalComma: comma)) · \(L10n.t("7 ngày: "))\(AgentUsage.compact(week.output, decimalComma: comma)) \(L10n.t("token"))")
            .font(.system(size: 10, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.48))
    }

    // MARK: - BuildNotch Horizontal Progress Bar Row

    private func limitBarRow(
        title: String,
        usedPct: Double,
        resetsAt: Date?,
        expired: Bool = false,
        forecast: AgentUsage.AntigravityPulseForecast?
    ) -> some View {
        let clampedUsed = min(100, max(0, usedPct))
        let leftPct = max(0, 100 - clampedUsed)
        let barColor: Color = {
            if clampedUsed >= 90 { return Self.coral }
            if clampedUsed >= 75 { return Self.amber }
            return Color.white.opacity(0.88)
        }()

        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer()
                if let fc = forecast, fc.willExhaustBeforeReset, let eta = fc.etaExhaustSec, eta > 0 {
                    Text("\(L10n.t("Cạn sau "))\(Self.compactDuration(eta))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(fc.severity == "critical" ? Self.coral : Self.amber)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill((fc.severity == "critical" ? Self.coral : Self.amber).opacity(0.16)))
                }
            }

            if expired {
                Text(L10n.t("đã qua giờ reset"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            } else if let resetsAt {
                Text("\(L10n.t("Đặt lại "))\(Self.absoluteResetLabel(resetsAt))")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(clampedUsed > 0 ? 4 : 0, geo.size.width * CGFloat(clampedUsed / 100)))
                }
            }
            .frame(height: 5)

            HStack(spacing: 4) {
                Text("\(Int(clampedUsed.rounded()))% \(L10n.t("đã dùng")) · \(Int(leftPct.rounded()))% \(L10n.t("còn lại"))")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.56))
                if let fc = forecast, fc.burnRatePctPerHour > 0.1 {
                    Text("· \(String(format: "%.1f", fc.burnRatePctPerHour))%/h")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.40))
                }
            }
        }
    }

    // MARK: - Manage Tracked Providers

    private var manageProvidersList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("Chọn nhà cung cấp AI muốn theo dõi"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(Provider.allCases) { p in
                    let enabled = !hiddenSet.contains(p.rawValue)
                    Button {
                        toggleProviderVisibility(p)
                    } label: {
                        HStack(spacing: 8) {
                            AgentBrandTile(kind: p.agentKind, size: 16)
                            Text(p.displayName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 13))
                                .foregroundStyle(enabled ? Self.emerald : .white.opacity(0.32))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(enabled ? Self.emerald.opacity(0.10) : Color.white.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(enabled ? Self.emerald.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: 440, maxHeight: .infinity, alignment: .top)
        .padding(.top, 6)
    }

    private func toggleProviderVisibility(_ p: Provider) {
        var set = hiddenSet
        if set.contains(p.rawValue) {
            set.remove(p.rawValue)
        } else if Provider.allCases.count - set.count > 1 {
            set.insert(p.rawValue)
        }
        let next = set.sorted().joined(separator: ",")
        hiddenProvidersRaw = next
        UserDefaults.standard.set(next, forKey: Self.hiddenProvidersKey)
    }

    // MARK: - Formatting

    static func windowLabel(_ minutes: Int?, fallback: String) -> String {
        guard let m = minutes, m > 0 else { return fallback }
        if m == 300 { return L10n.t("Giới hạn 5 giờ") }
        if m == 10080 { return L10n.t("Giới hạn tuần") }
        if m % 1440 == 0 { return "\(m / 1440) \(L10n.t("ngày"))" }
        if m % 60 == 0 { return "\(m / 60) \(L10n.t("giờ"))" }
        return "\(m) \(L10n.t("phút"))"
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    private static let resetDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"; return f
    }()

    private static func timeLabel(_ date: Date) -> String { timeFormatter.string(from: date) }

    private static func absoluteResetLabel(_ date: Date) -> String {
        resetDateFormatter.string(from: date)
    }

    private static func compactDuration(_ seconds: Int) -> String {
        let m = max(1, seconds / 60)
        if m < 60 { return "\(m)m" }
        let h = m / 60
        let remM = m % 60
        return remM > 0 ? "\(h)h \(remM)m" : "\(h)h"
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
        case "3p-5h", "claude-&-gpt-5h": "Claude/GPT · " + L10n.t("5 giờ")
        case "3p-weekly", "claude-&-gpt-weekly": "Claude/GPT · " + L10n.t("7 ngày")
        default: id
        }
    }
}
