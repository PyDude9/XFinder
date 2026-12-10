import SwiftUI

/// Dynamic Island page for foreground app usage ("Thời lượng ứng dụng").
///
/// Supports two modes:
/// 1. **Screen Time (`screenTime`, default):** Reads Apple's `knowledgeC.db` read-only ON DEMAND when opened
///    (zero background RAM, zero timers) and supports horizontal swipe / `<` `>` paging across `Máy Mac này`,
///    synced iCloud devices (`iPhone`, `iPad`, `Mac`), and Apple Family Sharing (`Gia đình`).
/// 2. **Nội bộ (`localTracker`):** Opt-in local foreground tracker stored locally in JSON without Full Disk Access.
struct NotchAppUsagePage: View {
    var screenTime: ScreenTimeStore = .shared
    var tracker: LocalAppUsageTracker = .shared
    @Environment(\.notchAccent) private var accent

    private typealias N = XFinderTokens.Notch

    private static let headerHeight: CGFloat = 22
    private static let sectionGap: CGFloat = 6
    private static let bodyHeight: CGFloat = 112

    private var isScreenTimeMode: Bool {
        screenTime.sourceMode == .screenTime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.sectionGap) {
            headerRow
                .frame(height: Self.headerHeight, alignment: .center)

            Group {
                if isScreenTimeMode {
                    screenTimeBody
                } else if tracker.isReadBlocked {
                    readErrorView
                } else if !tracker.isTrackingEnabled {
                    optInView
                } else {
                    dashboardView(for: tracker.snapshot, caption: L10n.t("Ứng dụng ở trước khi XFinder chạy, trừ lúc nhàn rỗi."))
                }
            }
            .frame(height: Self.bodyHeight, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            screenTime.refreshForDisplay()
        }
    }

    // MARK: - Header Row (22 pt)

    private var headerRow: some View {
        HStack(spacing: XFinderTokens.Space.tight) {
            Image(systemName: isScreenTimeMode ? screenTime.currentPage.symbol : (tracker.isActivelyCollecting ? "hourglass.circle.fill" : "hourglass"))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor((isScreenTimeMode || tracker.isActivelyCollecting) ? accent : .white.opacity(0.75))

            if isScreenTimeMode && screenTime.accessState == .ready {
                devicePagerHeader
            } else {
                Text(L10n.t("Thời lượng ứng dụng"))
                    .font(XFinderTokens.Font.row)
                    .lineLimit(1)
                if !isScreenTimeMode {
                    statusBadge
                }
            }

            Spacer(minLength: XFinderTokens.Space.tight)

            sourceModeToggle

            if !isScreenTimeMode {
                if tracker.saveError != nil && !tracker.isReadBlocked {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                        .help(L10n.t("Không thể lưu dữ liệu thời lượng. Dữ liệu cũ trên máy vẫn được giữ."))
                        .accessibilityLabel(L10n.t("Lỗi lưu dữ liệu thời lượng"))
                }
                headerActions
            } else if screenTime.accessState == .ready {
                Button {
                    screenTime.refreshForDisplay()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.white.opacity(0.6))
                .help(L10n.t("Làm mới"))
                .accessibilityLabel(L10n.t("Làm mới"))
            }
        }
    }

    private var devicePagerHeader: some View {
        let page = screenTime.currentPage
        let count = screenTime.pages.count
        let idx = ScreenTimeRules.clampedPageIndex(screenTime.selectedPageIndex, pageCount: count)
        let pageTitle = page.isLocalizedKey ? L10n.t(page.title) : page.title
        return HStack(spacing: 5) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { screenTime.stepPage(by: -1) }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .foregroundColor(.white.opacity(idx > 0 ? 0.8 : 0.25))
            .disabled(idx <= 0)
            .accessibilityLabel(L10n.t("Thiết bị trước"))

            Text(pageTitle)
                .font(XFinderTokens.Font.row)
                .lineLimit(1)

            Text("\(idx + 1)/\(max(1, count))")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundColor(.white.opacity(0.45))
                .monospacedDigit()

            Button {
                withAnimation(.easeOut(duration: 0.16)) { screenTime.stepPage(by: 1) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .foregroundColor(.white.opacity(idx + 1 < count ? 0.8 : 0.25))
            .disabled(idx + 1 >= count)
            .accessibilityLabel(L10n.t("Thiết bị tiếp theo"))
        }
    }

    private var sourceModeToggle: some View {
        HStack(spacing: 2) {
            modeChip(title: "Screen Time", active: isScreenTimeMode) {
                screenTime.setSourceMode(.screenTime)
            }
            modeChip(title: L10n.t("Nội bộ"), active: !isScreenTimeMode) {
                screenTime.setSourceMode(.localTracker)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
    }

    private func modeChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: active ? .semibold : .regular))
                .foregroundColor(.white.opacity(active ? 0.95 : 0.55))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(active ? Color.white.opacity(0.16) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Screen Time Body + Horizontal Swipe Gesture

    @ViewBuilder private var screenTimeBody: some View {
        switch screenTime.accessState {
        case .needsFullDiskAccess:
            screenTimePermissionView
        case .databaseMissing:
            screenTimeMissingView
        case .ready:
            let page = screenTime.currentPage
            Group {
                if page.isFamilyPortal {
                    familyPortalView
                } else {
                    let caption = page.isLocalMac
                        ? L10n.t("Đọc trực tiếp từ Thời gian sử dụng của macOS — tốn 0 MB nền.")
                        : L10n.t("Thiết bị đồng bộ qua iCloud Thời gian sử dụng — trượt ngang để đổi.")
                    dashboardView(for: page.snapshot, caption: caption)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 22)
                    .onEnded { value in
                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                        if value.translation.width < -24 {
                            withAnimation(.easeOut(duration: 0.16)) { screenTime.stepPage(by: 1) }
                        } else if value.translation.width > 24 {
                            withAnimation(.easeOut(duration: 0.16)) { screenTime.stepPage(by: -1) }
                        }
                    }
            )
        }
    }

    private var screenTimePermissionView: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            Text(L10n.t("Cần quyền Toàn quyền ổ đĩa để đọc dữ liệu Screen Time có sẵn của macOS (0 MB chạy nền, hỗ trợ thiết bị đồng bộ iCloud)."))
                .font(XFinderTokens.Font.rowValue)
                .fixedSize(horizontal: false, vertical: true)

            Text(L10n.t("XFinder chỉ mở tệp thống kê ứng dụng ở chế độ chỉ đọc khi bạn mở trang này."))
                .font(XFinderTokens.Font.caption)
                .opacity(0.6)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: XFinderTokens.Space.tight) {
                Button(L10n.t("Cấp Toàn quyền ổ đĩa")) {
                    screenTime.openFullDiskAccessSettings()
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))

                Button(L10n.t("Mở Screen Time")) {
                    screenTime.openSystemScreenTime()
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))

                Button(L10n.t("Dùng bộ đếm nội bộ")) {
                    screenTime.setSourceMode(.localTracker)
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
            }
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var screenTimeMissingView: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            Text(L10n.t("Chưa có cơ sở dữ liệu Thời gian sử dụng trên máy Mac này."))
                .font(XFinderTokens.Font.rowValue)
            Text(L10n.t("Hãy bật Thời gian sử dụng & Chia sẻ trên các thiết bị trong Cài đặt hệ thống của Apple."))
                .font(XFinderTokens.Font.caption)
                .opacity(0.6)
            Spacer(minLength: 0)
            HStack(spacing: XFinderTokens.Space.tight) {
                Button(L10n.t("Mở Screen Time")) {
                    screenTime.openSystemScreenTime()
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))
            }
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var familyPortalView: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            HStack(spacing: XFinderTokens.Space.tight) {
                Image(systemName: "person.2.circle.fill")
                    .font(.system(size: 15))
                    .foregroundColor(accent)
                Text(L10n.t("Chia sẻ trong gia đình · Apple Screen Time"))
                    .font(XFinderTokens.Font.row)
            }
            Text(L10n.t("Các thiết bị cùng tài khoản iCloud của bạn tự hiện thành các trang bên trái để trượt ngang. Để xem thành viên khác trong Chia sẻ gia đình hoặc giới hạn trẻ em, mở thẳng bảng Gia đình của macOS."))
                .font(XFinderTokens.Font.caption)
                .opacity(0.65)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack(spacing: XFinderTokens.Space.tight) {
                Button(L10n.t("Mở Gia đình trong Screen Time")) {
                    screenTime.openSystemScreenTime()
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))
                Button(L10n.t("Quay về Máy Mac này")) {
                    withAnimation(.easeOut(duration: 0.16)) { screenTime.selectedPageIndex = 0 }
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
            }
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Local Tracker Header Controls

    @ViewBuilder private var statusBadge: some View {
        if tracker.isReadBlocked {
            Text(L10n.t("Lỗi đọc tệp"))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.orange)
                .lineLimit(1)
        } else if !tracker.isTrackingEnabled {
            Text(L10n.t("Đang tắt"))
                .font(XFinderTokens.Font.caption)
                .opacity(0.55)
                .lineLimit(1)
        } else if tracker.isPaused {
            Text(L10n.t("Đang tạm dừng"))
                .font(XFinderTokens.Font.caption)
                .opacity(0.7)
                .lineLimit(1)
        } else if tracker.isSuspended {
            Text(L10n.t("Tạm hoãn"))
                .font(XFinderTokens.Font.caption)
                .opacity(0.6)
                .lineLimit(1)
        } else if tracker.isIdle {
            Text(L10n.t("Đang nhàn rỗi"))
                .font(XFinderTokens.Font.caption)
                .opacity(0.6)
                .lineLimit(1)
        } else {
            Text(L10n.t("Đang ghi"))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(accent)
                .lineLimit(1)
        }
    }

    @ViewBuilder private var headerActions: some View {
        if tracker.isReadBlocked {
            Button(L10n.t("Thử lại")) {
                tracker.retryLoad()
            }
            .buttonStyle(NotchPillButtonStyle(primary: true))
            .accessibilityLabel(L10n.t("Thử đọc lại dữ liệu thời lượng"))
        } else if tracker.confirmingClear {
            HStack(spacing: 4) {
                Button(L10n.t("Xác nhận xóa")) {
                    tracker.confirmClearHistory()
                }
                .buttonStyle(NotchPillButtonStyle(primary: true))
                .accessibilityLabel(L10n.t("Xác nhận xóa lịch sử thời lượng"))

                Button(L10n.t("Hủy")) {
                    tracker.cancelClearHistory()
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
                .accessibilityLabel(L10n.t("Hủy xóa lịch sử"))
            }
        } else {
            HStack(spacing: 4) {
                if tracker.isTrackingEnabled {
                    if tracker.isPaused {
                        Button(L10n.t("Tiếp tục")) {
                            tracker.resumeTracking()
                        }
                        .buttonStyle(NotchPillButtonStyle(primary: true))
                        .help(L10n.t("Tiếp tục ghi thời lượng ứng dụng"))
                        .accessibilityLabel(L10n.t("Tiếp tục ghi thời lượng ứng dụng"))
                    } else {
                        Button(L10n.t("Tạm dừng")) {
                            tracker.pauseTracking()
                        }
                        .buttonStyle(NotchPillButtonStyle(primary: false))
                        .help(L10n.t("Tạm dừng ghi thời lượng ứng dụng"))
                        .accessibilityLabel(L10n.t("Tạm dừng ghi thời lượng ứng dụng"))
                    }

                    Button(L10n.t("Tắt")) {
                        tracker.stopTracking()
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
                    .help(L10n.t("Tắt theo dõi thời lượng ngay lập tức"))
                    .accessibilityLabel(L10n.t("Tắt theo dõi thời lượng"))
                }

                if tracker.hasHistory {
                    Button(L10n.t("Xóa lịch sử")) {
                        tracker.requestClearHistory()
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
                    .help(L10n.t("Xóa toàn bộ lịch sử thời lượng trên máy"))
                    .accessibilityLabel(L10n.t("Xóa lịch sử thời lượng"))
                }
            }
        }
    }

    // MARK: - Local Read Error & Opt-In States

    private var readErrorView: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            HStack(spacing: XFinderTokens.Space.tight) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.orange)
                Text(L10n.t("Không thể đọc tệp dữ liệu thời lượng."))
                    .font(XFinderTokens.Font.row)
            }
            Text(L10n.t("Tệp hiện có trên máy được giữ nguyên để tránh mất dữ liệu. Hãy thử đọc lại sau khi khắc phục."))
                .font(XFinderTokens.Font.caption)
                .opacity(0.65)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var optInView: some View {
        HStack(spacing: XFinderTokens.Space.inline) {
            VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
                Text(L10n.t("Chỉ tính thời gian ứng dụng ở trước khi XFinder đang chạy và bạn không nhàn rỗi."))
                    .font(XFinderTokens.Font.rowValue)
                    .fixedSize(horizontal: false, vertical: true)

                Text(L10n.t("Lưu riêng trên máy tối đa 30 ngày, chỉ gồm định danh, tên ứng dụng và số giây theo ngày. Không lưu tiêu đề cửa sổ, phím gõ, URL hay nội dung và không dùng lịch sử hệ thống."))
                    .font(XFinderTokens.Font.caption)
                    .opacity(0.6)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                HStack(spacing: XFinderTokens.Space.row) {
                    Button(L10n.t("Bật theo dõi")) {
                        tracker.startTracking()
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: true))
                    .accessibilityLabel(L10n.t("Bật theo dõi thời lượng ứng dụng"))

                    if tracker.hasHistory {
                        Text("\(L10n.t("Hôm nay: "))\(formatDuration(tracker.snapshot.todayTotalSeconds))")
                            .font(XFinderTokens.Font.caption.monospacedDigit())
                            .opacity(0.65)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 2)
    }

    // MARK: - Shared Two-Column Dashboard

    private func dashboardView(for snap: LocalAppUsageRules.DashboardSnapshot, caption: String) -> some View {
        HStack(spacing: 0) {
            summaryColumn(for: snap, caption: caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, XFinderTokens.Space.row)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, 4)

            appsColumn(for: snap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, XFinderTokens.Space.row)
        }
    }

    private func summaryColumn(for snap: LocalAppUsageRules.DashboardSnapshot, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: XFinderTokens.Space.tight) {
                Text(L10n.t("Hôm nay"))
                    .font(XFinderTokens.Font.caption)
                    .opacity(0.6)
                Text(formatDuration(snap.todayTotalSeconds))
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                Spacer(minLength: 0)
                Text("\(L10n.t("7 ngày: "))\(formatDuration(snap.sevenDayTotalSeconds))")
                    .font(XFinderTokens.Font.caption.monospacedDigit())
                    .opacity(0.55)
                    .lineLimit(1)
            }

            sevenDayChart(for: snap)
                .frame(height: 62)

            Text(caption)
                .font(XFinderTokens.Font.caption)
                .opacity(0.45)
                .lineLimit(1)
        }
    }

    private func sevenDayChart(for snap: LocalAppUsageRules.DashboardSnapshot) -> some View {
        let days = snap.lastSevenDays
        let maxSeconds = max(1, days.map(\.totalSeconds).max() ?? 1)

        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(days) { day in
                let ratio = CGFloat(day.totalSeconds) / CGFloat(maxSeconds)
                let barHeight = day.totalSeconds > 0 ? max(4, 42 * ratio) : 2

                VStack(spacing: 3) {
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(day.isToday ? accent : (day.totalSeconds > 0 ? Color.white.opacity(0.55) : N.progressTrack))
                        .frame(height: barHeight)
                    Text(shortWeekdayLabel(for: day.date))
                        .font(.system(size: 9, weight: day.isToday ? .semibold : .regular))
                        .opacity(day.isToday ? 0.95 : 0.5)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(shortWeekdayLabel(for: day.date))
                .accessibilityValue(formatDuration(day.totalSeconds))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("Biểu đồ thời lượng 7 ngày"))
    }

    private func appsColumn(for snap: LocalAppUsageRules.DashboardSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L10n.t("Theo ứng dụng"))
                    .font(XFinderTokens.Font.caption)
                    .opacity(0.6)
                Spacer(minLength: 0)
                if !snap.todayApps.isEmpty {
                    Text("\(snap.todayApps.count)\(L10n.t(" ứng dụng"))")
                        .font(XFinderTokens.Font.caption.monospacedDigit())
                        .opacity(0.45)
                }
            }

            if snap.todayApps.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Chưa có dữ liệu hôm nay."))
                        .font(XFinderTokens.Font.caption)
                        .opacity(0.6)
                    Text(isScreenTimeMode
                         ? L10n.t("Trượt sang trái/phải để xem thiết bị khác hoặc mục Gia đình.")
                         : L10n.t("Chuyển giữa các ứng dụng khi theo dõi đang bật để bắt đầu ghi nhận."))
                        .font(XFinderTokens.Font.caption)
                        .opacity(0.45)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 5) {
                        ForEach(snap.todayApps) { row in
                            appRow(row)
                        }
                    }
                }
            }
        }
    }

    private func appRow(_ row: LocalAppUsageRules.AppUsageRow) -> some View {
        let name = row.displayName.isEmpty ? L10n.t("Ứng dụng không rõ") : row.displayName
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: XFinderTokens.Space.tight) {
                Text(name)
                    .font(XFinderTokens.Font.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(formatDuration(row.seconds))
                    .font(XFinderTokens.Font.caption.monospacedDigit())
                    .opacity(0.75)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(N.progressTrack)
                    Capsule()
                        .fill(accent.opacity(0.85))
                        .frame(width: max(3, geo.size.width * CGFloat(row.share)))
                }
            }
            .frame(height: 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(formatDuration(row.seconds))
    }

    // MARK: - Formatting Helpers

    private func formatDuration(_ totalSeconds: Int) -> String {
        let parts = LocalAppUsageRules.durationParts(seconds: totalSeconds)
        if parts.hours > 0 {
            if parts.minutes > 0 {
                return "\(parts.hours)\(L10n.t("g "))\(parts.minutes)\(L10n.t("p"))"
            }
            return "\(parts.hours)\(L10n.t("g"))"
        }
        if parts.minutes > 0 {
            return "\(parts.minutes)\(L10n.t("p"))"
        }
        if parts.seconds > 0 {
            return "\(parts.seconds)\(L10n.t("s"))"
        }
        return "0\(L10n.t("p"))"
    }

    private func shortWeekdayLabel(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.isEnglish ? "en_US" : "vi_VN")
        formatter.setLocalizedDateFormatFromTemplate("EEE")
        return formatter.string(from: date)
    }
}
