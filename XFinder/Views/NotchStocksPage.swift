import SwiftUI
import AppKit

/// The watchlist is usable independently of the optional market-data adapter.
struct NotchStocksSetupPage: View {
    private let assets = UserDefaultsStocksWatchlistStore().loadWatchlist()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.t("Chưa cấu hình nguồn giá chứng khoán"), systemImage: "chart.line.uptrend.xyaxis")
                .font(.system(size: 12, weight: .semibold))
            if !assets.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(assets) { asset in
                            Text(asset.shortTicker)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge, style: .continuous))
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            HStack {
                Button(L10n.t("Quản lý danh sách theo dõi")) {
                    NotchSurfaceController.shared.openInlineNotchSettings(showStocks: true)
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))
                if let stocks = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.stocks") {
                    Button(L10n.t("Mở Apple Stocks")) { NSWorkspace.shared.open(stocks) }
                        .buttonStyle(NotchPillButtonStyle(primary: false))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

/// Compact watchlist with one price chart per symbol and expandable details.
public struct NotchStocksPage: View {
    @ObservedObject public var viewModel: StocksViewModel
    public var embedsInIsland: Bool
    @FocusState private var isSearchFieldFocused: Bool
    @State private var expandedAssetID: String?
    @State private var hoveredAssetID: String?

    public init(viewModel: StocksViewModel, embedsInIsland: Bool = true) {
        self.viewModel = viewModel
        self.embedsInIsland = embedsInIsland
    }

    public var body: some View {
        GeometryReader { geo in
            let isNarrow = geo.size.width < 460
            VStack(alignment: .leading, spacing: isNarrow ? 5 : 6) {
                headerBar(isNarrow: isNarrow)
                if viewModel.isShowingSearch {
                    searchOverlay
                } else {
                    contentBody(isNarrow: isNarrow)
                }
                HStack {
                    Text("\(viewModel.coordinator.attribution.serviceName) · \(L10n.t(viewModel.coordinator.attribution.noticeKey))")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let openSettings = viewModel.onOpenSettingsRequested {
                        Button(action: openSettings) {
                            Text(L10n.t("Quản lý"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.62))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Cài đặt nguồn giá"))
                        .accessibilityLabel(L10n.t("Cài đặt nguồn giá"))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            if !embedsInIsland { viewModel.onAppear() }
        }
        .onDisappear {
            if !embedsInIsland { viewModel.close() }
        }
    }

    // MARK: - Header

    private func headerBar(isNarrow: Bool) -> some View {
        HStack(spacing: 6) {
            if !viewModel.isShowingSearch {
                Button { viewModel.openSearch() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                        Text(L10n.t("Tìm mã (AAPL, NVDA, BTC/USD)"))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "plus.circle")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: XFinderTokens.Radius.control))
                }
                .buttonStyle(.plain)
            } else {
                Spacer(minLength: 0)
            }

            if case .ready(_, _, let bannerErr, _) = viewModel.state, let bannerErr {
                let pres = StocksErrorPresentation(for: bannerErr, isDemoAccess: viewModel.coordinator.isDemoAccess)
                Label(L10n.t(pres.titleKey), systemImage: pres.symbolName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if !isNarrow, let quote = viewModel.selectedQuote ?? viewModel.watchlist.lazy
                .compactMap({ viewModel.rowState(for: $0.id)?.quote }).first {
                Text(quoteDate(quote))
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.60))
                    .lineLimit(1)
            }

            if viewModel.isShowingSearch {
                Button { viewModel.closeSearch() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .help(L10n.t("Đóng tìm mã"))
                .accessibilityLabel(L10n.t("Đóng tìm mã"))
            }

            Button {
                viewModel.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(viewModel.isRefreshing ? 0.35 : 0.85))
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isRefreshing)
            .help(L10n.t("Làm mới"))
            .accessibilityLabel(L10n.t("Làm mới"))
        }
    }

    // MARK: - Content Routing

    @ViewBuilder
    private func contentBody(isNarrow: Bool) -> some View {
        switch viewModel.state {
        case .unconfigured:
            VStack(spacing: 7) {
                Text(L10n.t("Chưa chọn nguồn giá hoặc mã theo dõi"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.80))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Button(L10n.t("Thêm mã")) { viewModel.openSearch() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    if let onSettings = viewModel.onOpenSettingsRequested {
                        Button(L10n.t("Cài đặt")) { onSettings() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .empty:
            VStack(spacing: 7) {
                Text(L10n.t("Danh sách theo dõi chưa có mã nào"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                Button(L10n.t("Thêm mã")) { viewModel.openSearch() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .loadingInitial(let wl):
            let loadingRows = Dictionary(uniqueKeysWithValues: wl.map { ($0.id, StocksRowState.loading) })
            readyBody(rows: loadingRows, isNarrow: isNarrow)

        case .offlineNoData(let err), .failedNoData(let err):
            let pres = StocksErrorPresentation(for: err, context: .quote, isDemoAccess: viewModel.coordinator.isDemoAccess)
            VStack(spacing: 5) {
                Image(systemName: pres.symbolName)
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                Text(L10n.t(pres.titleKey))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let hint = pres.hintKey {
                    Text(L10n.t(hint))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if pres.canRetry {
                        Button(L10n.t("Thử lại")) { viewModel.refresh() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    if case .accessRequired = err, let openSettings = viewModel.onOpenSettingsRequested {
                        Button(L10n.t("Thêm khóa API trong Cài đặt"), action: openSettings)
                            .buttonStyle(NotchPillButtonStyle(primary: !pres.canRetry))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .ready(let rows, _, _, _):
            readyBody(rows: rows, isNarrow: isNarrow)
        }
    }

    private func readyBody(rows: [String: StocksRowState], isNarrow: Bool) -> some View {
        ScrollView {
            VStack(spacing: 3) {
                ForEach(viewModel.watchlist) { asset in
                    let row = rows[asset.id] ?? .loading
                    watchlistRow(asset: asset, row: row, isNarrow: isNarrow)
                    if expandedAssetID == asset.id {
                        detailPanel(asset: asset, rowState: row, compact: isNarrow)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private static let appleGreen = Color(red: 0.19, green: 0.82, blue: 0.35)
    private static let appleRed = Color(red: 1.0, green: 0.27, blue: 0.23)

    private func watchlistRow(asset: StockAssetDescriptor, row: StocksRowState, isNarrow: Bool) -> some View {
        let quote = row.quote
        let delta = quote?.changeAmount
        let deltaTint: Color = delta.map { $0 == 0 ? .secondary : ($0 > 0 ? Self.appleGreen : Self.appleRed) } ?? .secondary
        let points = quote?.series(for: .oneWeek) ?? []
        let chartTint: Color = Self.seriesTint(for: points, fallback: deltaTint)
        let expanded = expandedAssetID == asset.id
        let hovered = hoveredAssetID == asset.id

        return HStack(spacing: 8) {
            Button {
                viewModel.selectedAssetId = asset.id
                expandedAssetID = expanded ? nil : asset.id
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(asset.shortTicker)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(asset.displayName)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .lineLimit(1)
                    .frame(width: isNarrow ? 76 : 114, alignment: .leading)

                    if points.count >= 2 {
                        StockSparklineView(points: points, tint: chartTint, interactive: false)
                            .frame(height: 22)
                            .accessibilityHidden(true)
                    } else {
                        Spacer(minLength: 4)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        if let quote {
                            Text(quote.formattedPrice())
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .monospacedDigit()
                            if let percent = quote.formattedChangePercent() {
                                Text(percent)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .frame(minWidth: 46, alignment: .trailing)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(deltaTint.opacity(delta == 0 ? 0.25 : 0.92))
                                    )
                            }
                            if row.error != nil {
                                Text(L10n.t("Giá đã lưu")).font(.caption2).foregroundStyle(.orange)
                            }
                        } else if let error = row.error {
                            let pres = StocksErrorPresentation(for: error, isDemoAccess: viewModel.coordinator.isDemoAccess)
                            Text(L10n.t(pres.titleKey))
                                .font(.caption2).foregroundStyle(.orange)
                        } else {
                            Text(L10n.t("Đang tải...")).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(rowAccessibilityLabel(asset: asset, rowState: row))
            .help(rowHelpText(asset: asset, row: row))

            if case .accessRequired = row.error, let openSettings = viewModel.onOpenSettingsRequested {
                Button(action: openSettings) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 10))
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
                .help(L10n.t("Thêm khóa API trong Cài đặt"))
                .accessibilityLabel(L10n.t("Thêm khóa API trong Cài đặt") + " · " + asset.shortTicker)
            }

            if row.error != nil, let url = asset.publicQuoteURL {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right.square")
                        .frame(width: 20, height: 22)
                }
                .foregroundStyle(.secondary)
                .help(L10n.t("Xem trên Yahoo Finance"))
                .accessibilityLabel(L10n.t("Xem trên Yahoo Finance") + " · " + asset.shortTicker)
            }

            if hovered || expanded {
                Button {
                    if expanded { expandedAssetID = nil }
                    viewModel.removeAsset(id: asset.id)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.t("Xóa mã"))
                .accessibilityLabel(L10n.t("Xóa mã"))
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(.white.opacity(expanded ? 0.095 : (hovered ? 0.065 : 0.04)), in: RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous))
        .onHover { over in
            hoveredAssetID = over ? asset.id : (hoveredAssetID == asset.id ? nil : hoveredAssetID)
        }
    }

    private static func seriesTint(for points: [StockPricePoint], fallback: Color) -> Color {
        guard let first = points.first?.price, let last = points.last?.price, points.count >= 2 else {
            return fallback
        }
        if abs(last - first) < 0.00001 { return .secondary }
        return last > first ? appleGreen : appleRed
    }

    // MARK: - Detail Chart Panel

    private func detailPanel(asset: StockAssetDescriptor, rowState: StocksRowState, compact: Bool) -> some View {
        let quote = rowState.quote
        let deltaPct = quote?.formattedChangePercent()
        let deltaAmt = quote?.formattedChangeAmount()
        let isPositive = (quote?.changeAmount ?? 0) >= 0
        let deltaTint: Color = isPositive ? Self.appleGreen : Self.appleRed
        let points = quote?.series(for: viewModel.selectedRange) ?? []
        let chartTint = Self.seriesTint(for: points, fallback: deltaTint)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(asset.displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(asset.providerCode)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    if let quote {
                        Text("\(viewModel.sessionBadgeText(for: quote)) · \(viewModel.changeBasisText(for: quote))")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let quote {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(quote.formattedPrice())
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .lineLimit(1)
                        if let deltaPct {
                            Text("\(deltaAmt ?? "") (\(deltaPct))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(deltaTint)
                                .monospacedDigit()
                                .lineLimit(1)
                        } else {
                            Text("—")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }

            if quote != nil && !viewModel.availableRanges.isEmpty {
                HStack(spacing: 2) {
                    ForEach(viewModel.availableRanges) { r in
                        let active = viewModel.selectedRange == r
                        Button { viewModel.selectedRange = r } label: {
                            Text(r.rawValue)
                                .font(.system(size: 10, weight: active ? .semibold : .medium))
                                .monospacedDigit()
                                .foregroundStyle(active ? .white : .white.opacity(0.62))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.white.opacity(active ? 0.18 : 0))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
            }

            if let err = rowState.error {
                let pres = StocksErrorPresentation(for: err, context: .quote, isDemoAccess: viewModel.coordinator.isDemoAccess)
                Label(L10n.t(pres.titleKey), systemImage: pres.symbolName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                if let hint = pres.hintKey {
                    Text(L10n.t(hint))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .accessRequired = err, let openSettings = viewModel.onOpenSettingsRequested {
                    Button(L10n.t("Thêm khóa API trong Cài đặt"), action: openSettings)
                        .buttonStyle(NotchPillButtonStyle(primary: false))
                }
            } else if points.count >= 2 {
                StockSparklineView(
                    points: points,
                    tint: chartTint,
                    interactive: true,
                    range: viewModel.selectedRange,
                    currency: asset.kind == .index ? nil : asset.currency
                )
                .frame(height: compact ? 68 : 84)
            } else {
                Text(L10n.t("Chưa có dữ liệu biểu đồ cho kỳ này"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, minHeight: compact ? 36 : 44, alignment: .center)
            }

            let sourceLabel = quote.map { viewModel.sourceDisplayName(for: $0) } ?? viewModel.coordinator.attribution.serviceName
            Text("\(sourceLabel) · \(L10n.t(viewModel.coordinator.attribution.noticeKey))")
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.6)
        )
    }

    private func quoteDate(_ quote: StockQuote) -> String {
        quote.quotedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: quote.asset.timeZone))
    }

    private func rowHelpText(asset: StockAssetDescriptor, row: StocksRowState) -> String {
        if let quote = row.quote { return quoteDate(quote) }
        if let error = row.error {
            let pres = StocksErrorPresentation(for: error, isDemoAccess: viewModel.coordinator.isDemoAccess)
            if let hint = pres.hintKey { return L10n.t(hint) }
            return L10n.t(pres.titleKey)
        }
        return asset.displayName
    }

    // MARK: - Search Overlay

    private var searchOverlay: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                TextField(L10n.t("Tìm mã Mỹ (S&P 500, AAPL, NVDA, ETF)..."), text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .focused($isSearchFieldFocused)
                    .onChange(of: viewModel.searchText) { _, newValue in
                        viewModel.onSearchTextChanged(newValue)
                    }
                    .onAppear { isSearchFieldFocused = true }
                if !viewModel.searchText.isEmpty {
                    Button { viewModel.onSearchTextChanged("") } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: XFinderTokens.Radius.control).fill(Color.white.opacity(0.10)))

            if viewModel.isSearching {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 50)
            } else if let searchErr = viewModel.searchError {
                let pres = StocksErrorPresentation(for: searchErr, context: .search)
                HStack(spacing: 6) {
                    Label(L10n.t(pres.titleKey), systemImage: pres.symbolName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Spacer()
                    if pres.canRetry {
                        Button(L10n.t("Thử lại")) { viewModel.onSearchTextChanged(viewModel.searchText) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
                .padding(.top, 8)
            } else if viewModel.searchResults.isEmpty {
                let trimmed = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(trimmed.isEmpty ? L10n.t("Nhập mã cổ phiếu hoặc chỉ số để thêm") : L10n.t("Không tìm thấy mã phù hợp"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 50)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 3) {
                        ForEach(viewModel.searchResults) { hit in
                            Button {
                                viewModel.addAsset(hit)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(hit.displayName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(L10n.t(hit.kind.badgeKey))
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.cyan)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge).fill(Color.cyan.opacity(0.16)))
                                    Spacer()
                                    Text("\(hit.shortTicker) · \(hit.exchange)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.6))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: XFinderTokens.Radius.badge).fill(Color.white.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func rowAccessibilityLabel(asset: StockAssetDescriptor, rowState: StocksRowState) -> String {
        let kindLabel = L10n.t(asset.kind.badgeKey)
        switch rowState {
        case .loading:
            return "\(asset.displayName), \(kindLabel), \(asset.exchange), \(L10n.t("Đang tải..."))"
        case .loaded(let q):
            let delta = q.formattedChangePercent() ?? L10n.t("Chưa có biến động")
            return "\(asset.displayName), \(kindLabel), \(asset.exchange), \(q.formattedPrice()), \(delta), \(viewModel.sessionBadgeText(for: q))"
        case .failed(let err, let cached):
            let pres = StocksErrorPresentation(for: err, context: .quote, isDemoAccess: viewModel.coordinator.isDemoAccess)
            if let cached {
                return "\(asset.displayName), \(cached.formattedPrice()), \(L10n.t(pres.titleKey))"
            }
            return "\(asset.displayName), \(L10n.t(pres.titleKey))"
        }
    }
}

private struct StockSparklineView: View {
    let points: [StockPricePoint]
    let tint: Color
    var interactive: Bool = false
    var range: StockChartRange = .oneWeek
    var currency: String? = nil

    @State private var hoverIndex: Int?

    private var values: [Double] { points.map(\.price) }

    var body: some View {
        let minVal = values.min() ?? 0
        let maxVal = values.max() ?? 1
        let span = max(0.0001, maxVal - minVal)
        let midVal = minVal + span * 0.5

        VStack(alignment: .leading, spacing: interactive ? 3 : 0) {
            HStack(spacing: interactive ? 7 : 0) {
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    let topPad: CGFloat = interactive ? 4 : 2
                    let bottomPad: CGFloat = interactive ? 4 : 2
                    let plotH = max(1, h - topPad - bottomPad)
                    let coords = Self.coordinates(
                        values: values,
                        width: w,
                        topPad: topPad,
                        plotHeight: plotH,
                        minVal: minVal,
                        span: span
                    )
                    let linePath = Self.crispPolyline(through: coords)
                    let baselineY = coords.first?.y ?? (topPad + plotH / 2)

                    ZStack(alignment: .topLeading) {
                        // Subtle Apple Stocks hairline gridlines (expanded chart only)
                        if interactive {
                            Path { p in
                                for frac in [CGFloat(0.0), 0.5, 1.0] {
                                    let y = topPad + frac * plotH
                                    p.move(to: CGPoint(x: 0, y: y))
                                    p.addLine(to: CGPoint(x: w, y: y))
                                }
                                for frac in [CGFloat(0.333), 0.666] {
                                    let x = w * frac
                                    p.move(to: CGPoint(x: x, y: topPad))
                                    p.addLine(to: CGPoint(x: x, y: topPad + plotH))
                                }
                            }
                            .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                        }

                        // Apple Stocks dotted/dashed opening reference baseline
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: baselineY))
                            p.addLine(to: CGPoint(x: w, y: baselineY))
                        }
                        .stroke(
                            Color.white.opacity(interactive ? 0.22 : 0.24),
                            style: StrokeStyle(lineWidth: 0.75, dash: [1.5, 2.5])
                        )

                        // Rich Apple Stocks multi-stop translucent area gradient
                        Self.areaPath(from: linePath, coords: coords, bottomY: h)
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: tint.opacity(interactive ? 0.36 : 0.28), location: 0.0),
                                        .init(color: tint.opacity(interactive ? 0.12 : 0.08), location: 0.68),
                                        .init(color: tint.opacity(0.0), location: 1.0),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                        // Razor-sharp fine Apple Stocks price line
                        linePath.stroke(
                            tint,
                            style: StrokeStyle(
                                lineWidth: interactive ? 1.35 : 1.2,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )

                        // Interactive hover crosshair scrub
                        if interactive, let idx = hoverIndex, coords.indices.contains(idx), points.indices.contains(idx) {
                            let pt = coords[idx]
                            Path { p in
                                p.move(to: CGPoint(x: pt.x, y: 0))
                                p.addLine(to: CGPoint(x: pt.x, y: h))
                            }
                            .stroke(Color.white.opacity(0.35), lineWidth: 0.75)

                            Circle()
                                .fill(tint)
                                .frame(width: 6, height: 6)
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.25))
                                .position(pt)

                            scrubCallout(for: points[idx], at: pt.x, totalWidth: w)
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard interactive, coords.count >= 2 else { return }
                        switch phase {
                        case .active(let loc):
                            let ratio = min(1, max(0, loc.x / w))
                            let idx = Int((ratio * CGFloat(coords.count - 1)).rounded())
                            hoverIndex = min(coords.count - 1, max(0, idx))
                        case .ended:
                            hoverIndex = nil
                        }
                    }
                }

                // Right-side Y-axis price ticks (Apple Stocks style)
                if interactive {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(Self.compactBound(maxVal, currency: currency))
                        Spacer(minLength: 0)
                        Text(Self.compactBound(midVal, currency: currency))
                        Spacer(minLength: 0)
                        Text(Self.compactBound(minVal, currency: currency))
                    }
                    .font(.system(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.48))
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            // Bottom X-axis date/time labels (Apple Stocks style)
            if interactive, let first = points.first, let last = points.last {
                let mid = points[points.count / 2]
                HStack {
                    Text(axisDateLabel(first.timestamp))
                    Spacer(minLength: 0)
                    Text(axisDateLabel(mid.timestamp))
                    Spacer(minLength: 0)
                    Text(axisDateLabel(last.timestamp))
                }
                .font(.system(size: 8.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.42))
                .padding(.trailing, 42)
            }
        }
    }

    private func axisDateLabel(_ date: Date) -> String {
        switch range {
        case .oneDay:
            return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
        case .oneWeek, .oneMonth:
            return date.formatted(.dateTime.month(.abbreviated).day())
        case .threeMonths:
            return date.formatted(.dateTime.month(.abbreviated))
        }
    }

    private func scrubCallout(for point: StockPricePoint, at x: CGFloat, totalWidth: CGFloat) -> some View {
        let timeText = range == .oneDay
            ? point.timestamp.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
            : point.timestamp.formatted(.dateTime.month(.abbreviated).day())
        let label = "\(Self.compactBound(point.price, currency: currency)) · \(timeText)"
        let clampedX = min(max(52, x), max(52, totalWidth - 52))
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.black.opacity(0.86))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.6)
                    )
            )
            .fixedSize()
            .position(x: clampedX, y: 10)
    }

    private static func coordinates(
        values: [Double],
        width: CGFloat,
        topPad: CGFloat,
        plotHeight: CGFloat,
        minVal: Double,
        span: Double
    ) -> [CGPoint] {
        guard !values.isEmpty else { return [] }
        let usableW = max(1, width - 2)
        let step = values.count > 1 ? usableW / CGFloat(values.count - 1) : usableW
        return values.enumerated().map { idx, val in
            let x = 1 + CGFloat(idx) * step
            let norm = CGFloat((val - minVal) / span)
            let y = topPad + (1 - norm) * plotHeight
            return CGPoint(x: x, y: y)
        }
    }

    /// Crisp Apple Stocks polyline preserving authentic peaks and troughs without artificial spline overshoot.
    private static func crispPolyline(through pts: [CGPoint]) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        for pt in pts.dropFirst() {
            path.addLine(to: pt)
        }
        return path
    }

    private static func areaPath(from linePath: Path, coords: [CGPoint], bottomY: CGFloat) -> Path {
        guard let first = coords.first, let last = coords.last else { return Path() }
        var area = linePath
        area.addLine(to: CGPoint(x: last.x, y: bottomY))
        area.addLine(to: CGPoint(x: first.x, y: bottomY))
        area.closeSubpath()
        return area
    }

    private static func compactBound(_ value: Double, currency: String?) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.decimalSeparator = "."
        let decimals = abs(value) >= 1000 ? 0 : 2
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        f.locale = Locale(identifier: "en_US_POSIX")
        let num = f.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)
        if currency == "USD" { return "$\(num)" }
        return num
    }
}
