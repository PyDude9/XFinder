import SwiftUI
import AppKit

/// Liên kết thiết bị (`DeviceHub`) — Ferret v1 E2EE LAN/VPN device bridge built on Rust `xf-devicehub`.
struct DeviceHubDetailView: View {
    @State private var hub = DeviceHubController.shared
    @AppStorage("deviceHub.enabled") private var enabled = false
    @AppStorage("deviceHub.alwaysVisible") private var alwaysVisible = false
    @AppStorage("deviceHub.sharePairings") private var sharePairings = true
    @AppStorage("deviceHub.localSendEnabled") private var localSendEnabled = true

    @State private var showAddSheet = false
    @State private var directHostInput = ""
    @State private var handoffURLInput = ""
    @State private var handoffTargetPeerID: String?
    @State private var expandedPeerID: String?
    @State private var macAddressDrafts: [String: String] = [:]
    @State private var copiedURI = false
    @State private var copiedDoctor = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: XFinderTokens.Settings.sectionGap) {
                PageHeader(
                    title: L10n.t("Liên kết thiết bị"),
                    subtitle: L10n.t("Gửi tệp, đồng bộ clipboard, nhận mã OTP và tìm thiết bị qua kênh mã hóa Noise XX trên mạng nội bộ."),
                    trailing: AnyView(statusBadge)
                )

                if hub.isRingingLocally {
                    ringingBanner
                }

                if let countdown = hub.actionCountdown {
                    countdownBanner(countdown)
                }

                if let prompt = hub.activePairing {
                    sasPairingCard(prompt)
                }

                if !hub.pendingIntroductions.isEmpty {
                    introductionsSection
                }

                SettingsSection(
                    title: L10n.t("Trạng thái & quyền riêng tư mạng"),
                    footer: L10n.t("Khóa riêng X25519 nằm trong Login Keychain trên máy Mac này và không bao giờ đồng bộ lên đám mây.")
                ) {
                    ToggleRow(
                        title: L10n.t("Bật Liên kết thiết bị"),
                        subtitle: L10n.t("Lắng nghe kết nối mã hóa đầu-cuối từ điện thoại và máy tính đã ghép đôi. Tắt là đóng mọi phiên ngay."),
                        isOn: $enabled
                    )
                    .onChange(of: enabled) { FeatureHub.apply(.deviceHub) }
                    .settingsRow()

                    SettingsDivider()

                    ToggleRow(
                        title: L10n.t("Luôn hiển thị tên máy trên mọi mạng Wi-Fi"),
                        subtitle: L10n.t("Khi tắt, XFinder tự ẩn tên máy ở mạng lạ (quán cà phê, sân bay) trừ khi bạn đang mở hộp thoại Thêm thiết bị."),
                        isOn: $alwaysVisible
                    )
                    .onChange(of: alwaysVisible) { hub.applySettings() }
                    .disabled(!enabled)
                    .settingsRow()

                    SettingsDivider()

                    ToggleRow(
                        title: L10n.t("Ghép một lần cho mọi thiết bị của tôi"),
                        subtitle: L10n.t("Cho phép thiết bị đã tin cậy giới thiệu các thiết bị khác cùng thuộc về bạn (luôn hỏi trước khi thêm)."),
                        isOn: $sharePairings
                    )
                    .disabled(!enabled)
                    .settingsRow()

                    SettingsDivider()

                    ToggleRow(
                        title: L10n.t("Nhận tệp từ ứng dụng LocalSend trên mạng nội bộ"),
                        subtitle: L10n.t("Tự mở bộ nhận tương thích LocalSend v2 (cổng 53317, chỉ nhận IP mạng nội bộ) để điện thoại gửi tệp không cần ghép đôi."),
                        isOn: $localSendEnabled
                    )
                    .onChange(of: localSendEnabled) { hub.applySettings() }
                    .disabled(!enabled)
                    .settingsRow()

                    if !hub.localDeviceID.isEmpty {
                        SettingsDivider()
                        HStack(spacing: XFinderTokens.Space.inline) {
                            Text(L10n.t("Mã định danh máy Mac này"))
                                .font(XFinderTokens.Font.row)
                            Spacer()
                            Text(DeviceHubRules.groupedDeviceID(hub.localDeviceID))
                                .font(XFinderTokens.Font.mono)
                                .foregroundColor(.secondary)
                            if hub.listeningPort > 0 {
                                Text("\(L10n.t("· cổng "))\(hub.listeningPort)")
                                    .font(XFinderTokens.Font.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .settingsRow()
                    }
                }

                HStack(spacing: XFinderTokens.Space.inline) {
                    Button {
                        showAddSheet = true
                        hub.setAddDeviceSheetOpen(true)
                    } label: {
                        Label(L10n.t("Thêm thiết bị…"), systemImage: "qrcode")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!enabled)
                    .popover(isPresented: $showAddSheet, arrowEdge: .bottom) {
                        addDevicePopover
                            .onDisappear { hub.setAddDeviceSheetOpen(false) }
                    }

                    Button {
                        hub.runConnectionDoctor()
                    } label: {
                        Label(L10n.t("Chẩn đoán kết nối"), systemImage: "stethoscope")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let otp = hub.lastCopiedOTP, !otp.isEmpty {
                        Button {
                            hub.copyLastOTP()
                        } label: {
                            Label("\(L10n.t("Chép OTP "))\(otp)", systemImage: "key.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()
                }
                .padding(.horizontal, XFinderTokens.Space.page)

                if let msg = hub.lastStatusMessage, !msg.isEmpty {
                    Text(msg)
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, XFinderTokens.Space.page)
                }

                pairedDevicesSection

                if enabled && !hub.nearbyDevices.isEmpty {
                    nearbyDevicesSection
                }

                if !hub.transfers.isEmpty {
                    transfersSection
                }

                if !hub.doctorSteps.isEmpty {
                    doctorSection
                }
            }
            .padding(.bottom, XFinderTokens.Space.section)
            .pageWidthSafe()
        }
        .background(XFinderTokens.Settings.contentBackground)
        .onAppear {
            if enabled { hub.applySettings() }
        }
    }

    // MARK: - Header & Banners

    private var statusBadge: some View {
        let onlineCount = hub.connectedPeerIDs.count
        let label: String = {
            if !enabled { return L10n.t("Đang tắt") }
            if onlineCount > 0 { return "\(onlineCount)\(L10n.t(" thiết bị đang kết nối"))" }
            return L10n.t("Đang chờ thiết bị")
        }()
        return Text(label)
            .font(XFinderTokens.Font.rowValue)
            .foregroundColor(!enabled ? .secondary : (onlineCount > 0 ? .green : .secondary))
    }

    private var ringingBanner: some View {
        SettingsSection {
            HStack(spacing: XFinderTokens.Space.inline) {
                Image(systemName: "bell.and.waves.left.and.right.fill")
                    .font(XFinderTokens.Font.sectionIcon)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Đang đổ chuông tìm máy Mac"))
                        .font(XFinderTokens.Font.row)
                    Text(L10n.t("Âm lượng trước đó sẽ được khôi phục ngay khi bạn bấm Đã tìm thấy."))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(L10n.t("Đã tìm thấy")) {
                    hub.stopLocalRing(reason: 1)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .settingsRow()
        }
    }

    private func countdownBanner(_ item: DeviceHubController.ActionCountdownBanner) -> some View {
        SettingsSection {
            HStack(spacing: XFinderTokens.Space.inline) {
                Image(systemName: "timer")
                    .font(XFinderTokens.Font.sectionIcon)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(XFinderTokens.Font.row)
                    Text("\(L10n.t("Yêu cầu từ "))\(item.peerName)\(L10n.t(" · thực thi sau "))\(item.remainingSeconds)\(L10n.t(" giây"))")
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(L10n.t("Hủy")) {
                    hub.cancelActionCountdown()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .settingsRow()
        }
    }

    private func sasPairingCard(_ prompt: DeviceHubController.ActivePairingPrompt) -> some View {
        SettingsSection(title: L10n.t("Xác nhận mã ghép đôi 6 chữ số")) {
            VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
                HStack(spacing: XFinderTokens.Space.inline) {
                    Image(systemName: "lock.shield.fill")
                        .font(XFinderTokens.Font.pageIcon)
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(L10n.t("Kiểm tra mã trên "))\(prompt.peerName)")
                            .font(XFinderTokens.Font.row)
                        Text(L10n.t("Chỉ bấm Trùng khớp nếu cả hai màn hình hiện cùng 6 chữ số dưới đây."))
                            .font(XFinderTokens.Font.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(prompt.sasSixDigits)
                        .font(XFinderTokens.Font.metric)
                }

                HStack(spacing: XFinderTokens.Space.inline) {
                    Spacer()
                    Button(L10n.t("Từ chối")) {
                        hub.confirmActiveSASPairing(accepted: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(prompt.localConfirmed ? L10n.t("Đang chờ thiết bị kia…") : L10n.t("Trùng khớp")) {
                        hub.confirmActiveSASPairing(accepted: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(prompt.localConfirmed || prompt.sasSixDigits == "------")
                }
            }
            .settingsRow()
        }
    }

    private var introductionsSection: some View {
        SettingsSection(title: L10n.t("Cần bạn duyệt")) {
            ForEach(Array(hub.pendingIntroductions.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { SettingsDivider() }
                HStack(spacing: XFinderTokens.Space.inline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(item.sponsorName)\(L10n.t(" muốn thêm "))\(item.deviceName)")
                            .font(XFinderTokens.Font.row)
                        Text(DeviceHubRules.groupedDeviceID(item.deviceID))
                            .font(XFinderTokens.Font.mono)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(L10n.t("Để sau")) { hub.resolveIntroduction(item, accept: false) }
                        .buttonStyle(.bordered).controlSize(.small)
                    Button(L10n.t("Thêm")) { hub.resolveIntroduction(item, accept: true) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                .settingsRow()
            }
        }
    }

    // MARK: - Paired Devices & Per-Device ACL

    private var pairedDevicesSection: some View {
        SettingsSection(title: L10n.t("Thiết bị đã ghép đôi")) {
            if hub.pairedDevices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Chưa có thiết bị nào được ghép đôi."))
                        .font(XFinderTokens.Font.row)
                    Text(enabled
                         ? L10n.t("Bấm Thêm thiết bị để mở mã QR chuẩn Ferret v1 cho điện thoại quét hoặc nhập địa chỉ IP.")
                         : L10n.t("Bật Liên kết thiết bị ở trên để bắt đầu ghép đôi với iPhone, Android hoặc máy tính khác."))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
                .settingsRow()
            } else {
                ForEach(Array(hub.pairedDevices.enumerated()), id: \.element.id) { idx, peer in
                    if idx > 0 { SettingsDivider() }
                    pairedDeviceRow(peer)
                }
            }
        }
    }

    private func pairedDeviceRow(_ peer: DeviceKeychainStore.PairedDeviceRecord) -> some View {
        let online = hub.connectedPeerIDs.contains(peer.id)
        let reconnecting = hub.reconnectingPeerIDs.contains(peer.id)
        let isExpanded = (expandedPeerID == peer.id)

        return VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
            HStack(spacing: XFinderTokens.Space.inline) {
                Image(systemName: DeviceHubRules.sfSymbol(platform: Int(peer.platform), formFactor: Int(peer.formFactor)))
                    .font(XFinderTokens.Font.sectionIcon)
                    .foregroundColor(online ? .green : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: XFinderTokens.Space.tight) {
                        Text(peer.name).font(XFinderTokens.Font.row)
                        if let bat = hub.peerBatteryPercent[peer.id] {
                            Text("\(bat)%")
                                .font(XFinderTokens.Font.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Text(online
                         ? L10n.t("Đã kết nối · mã hóa đầu-cuối")
                         : (reconnecting ? L10n.t("Đang kết nối lại…") : L10n.t("Ngoại tuyến")))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(online ? .green : .secondary)
                }

                Spacer()

                if online {
                    Button { pickAndSendFiles(to: peer.id) } label: {
                        Label(L10n.t("Gửi tệp…"), systemImage: "paperplane")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(L10n.t("Đẩy Clipboard")) {
                        hub.pushCurrentClipboard(toDeviceID: peer.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        hub.ringPeer(peer.id)
                    } label: {
                        Image(systemName: "bell.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.t("Đổ chuông tìm thiết bị"))
                } else if !peer.macAddress.isEmpty {
                    Button {
                        hub.wakePeer(peer.id)
                    } label: {
                        Label(L10n.t("Đánh thức"), systemImage: "bolt.horizontal.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button(isExpanded ? L10n.t("Thu gọn") : L10n.t("Quyền…")) {
                    expandedPeerID = isExpanded ? nil : peer.id
                    if macAddressDrafts[peer.id] == nil {
                        macAddressDrafts[peer.id] = peer.macAddress
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if isExpanded {
                peerACLPanel(peer, online: online)
            }
        }
        .settingsRow()
    }

    private func peerACLPanel(_ peer: DeviceKeychainStore.PairedDeviceRecord, online: Bool) -> some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.tight) {
            SettingsDivider()

            Toggle(L10n.t("Nhận & gửi Clipboard hai chiều"), isOn: Binding(
                get: { peer.acl.clipboardReceive && peer.acl.clipboardSend },
                set: { val in hub.updateACL(for: peer.id) { $0.clipboardReceive = val; $0.clipboardSend = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Nhận tệp & thư mục tự động vào ~/Downloads/XFinder"), isOn: Binding(
                get: { peer.acl.dropReceive },
                set: { val in hub.updateACL(for: peer.id) { $0.dropReceive = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Tiếp tục mở liên kết Web (Handoff)"), isOn: Binding(
                get: { peer.acl.handoff },
                set: { val in hub.updateACL(for: peer.id) { $0.handoff = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Hiện thông báo, cuộc gọi & trích xuất mã OTP"), isOn: Binding(
                get: { peer.acl.notifications && peer.acl.calls },
                set: { val in hub.updateACL(for: peer.id) { $0.notifications = val; $0.calls = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Cho phép đổ chuông tìm máy Mac này"), isOn: Binding(
                get: { peer.acl.findRing },
                set: { val in hub.updateACL(for: peer.id) { $0.findRing = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Cho phép khóa màn hình, chỉnh âm lượng & hẹn ngủ từ xa"), isOn: Binding(
                get: { peer.acl.computerActions },
                set: { val in hub.updateACL(for: peer.id) { $0.computerActions = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            Toggle(L10n.t("Tự khóa màn hình máy Mac khi điện thoại mất kết nối đột ngột"), isOn: Binding(
                get: { peer.acl.proximityAutoLock },
                set: { val in hub.updateACL(for: peer.id) { $0.proximityAutoLock = val } }
            ))
            .font(XFinderTokens.Font.rowValue)

            if online {
                HStack(spacing: XFinderTokens.Space.tight) {
                    TextField(L10n.t("Dán liên kết https:// để mở trên thiết bị…"), text: $handoffURLInput)
                        .textFieldStyle(.roundedBorder)
                        .font(XFinderTokens.Font.rowValue)
                    Button(L10n.t("Mở trên thiết bị")) {
                        hub.sendHandoffURL(handoffURLInput, toDeviceID: peer.id)
                        handoffURLInput = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(handoffURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            HStack(spacing: XFinderTokens.Space.tight) {
                TextField(L10n.t("Địa chỉ MAC đánh thức từ xa (AA:BB:CC:DD:EE:FF)"), text: Binding(
                    get: { macAddressDrafts[peer.id] ?? peer.macAddress },
                    set: { macAddressDrafts[peer.id] = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .font(XFinderTokens.Font.mono)

                Button(L10n.t("Lưu MAC")) {
                    let mac = (macAddressDrafts[peer.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    DeviceKeychainStore.shared.updatePeerWakeInfo(deviceID: peer.id, macAddress: mac, broadcast: "")
                    hub.applySettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(role: .destructive) {
                    hub.unpairDevice(peer.id)
                } label: {
                    Text(L10n.t("Hủy ghép đôi"))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Nearby Devices, Transfers, Doctor & Add Popover

    private var nearbyDevicesSection: some View {
        SettingsSection(title: L10n.t("Thiết bị lân cận trong mạng nội bộ")) {
            ForEach(Array(hub.nearbyDevices.enumerated()), id: \.element.id) { idx, cand in
                if idx > 0 { SettingsDivider() }
                HStack(spacing: XFinderTokens.Space.inline) {
                    Image(systemName: DeviceHubRules.sfSymbol(platform: Int(cand.platform), formFactor: Int(cand.formFactor)))
                        .font(XFinderTokens.Font.sectionIcon)
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cand.name).font(XFinderTokens.Font.row)
                        Text(DeviceHubRules.groupedDeviceID(cand.id))
                            .font(XFinderTokens.Font.mono)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(L10n.t("Ghép đôi")) {
                        hub.pairWithCandidate(cand)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .settingsRow()
            }
        }
    }

    private var transfersSection: some View {
        SettingsSection(title: L10n.t("Truyền tệp gần đây")) {
            ForEach(Array(hub.transfers.enumerated()), id: \.element.id) { idx, t in
                if idx > 0 { SettingsDivider() }
                HStack(spacing: XFinderTokens.Space.inline) {
                    Image(systemName: t.isOutbound ? "arrow.up.doc.fill" : "arrow.down.doc.fill")
                        .font(XFinderTokens.Font.sectionIcon)
                        .foregroundColor(t.errorText != nil ? .red : .accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(t.title)\(L10n.t(" · "))\(t.peerName)")
                                .font(XFinderTokens.Font.row)
                                .lineLimit(1)
                            Spacer()
                            if let err = t.errorText {
                                Text(err).font(XFinderTokens.Font.caption).foregroundColor(.red)
                            } else if t.completedURL != nil {
                                Text(L10n.t("Đã kiểm tra SHA-256"))
                                    .font(XFinderTokens.Font.caption)
                                    .foregroundColor(.green)
                            }
                        }
                        ProgressView(value: t.fraction)
                            .progressViewStyle(.linear)
                    }
                    if let url = t.completedURL {
                        Button(L10n.t("Hiện trong Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .settingsRow()
            }
        }
    }

    private var doctorSection: some View {
        SettingsSection(title: L10n.t("Kết quả chẩn đoán kết nối")) {
            ForEach(Array(hub.doctorSteps.enumerated()), id: \.element.id) { idx, step in
                if idx > 0 { SettingsDivider() }
                HStack(spacing: XFinderTokens.Space.inline) {
                    Image(systemName: step.passed ? "checkmark.circle.fill" : (step.warning ? "exclamationmark.triangle.fill" : "xmark.circle.fill"))
                        .font(XFinderTokens.Font.sectionIcon)
                        .foregroundColor(step.passed ? .green : (step.warning ? .orange : .red))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).font(XFinderTokens.Font.row)
                        Text(step.detail).font(XFinderTokens.Font.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .settingsRow()
            }
            SettingsDivider()
            HStack {
                Text(L10n.t("Báo cáo đã ẩn danh địa chỉ IP cuối (192.168.x.x)."))
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button(copiedDoctor ? L10n.t("Đã chép") : L10n.t("Chép báo cáo ẩn danh")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hub.doctorReportText, forType: .string)
                    copiedDoctor = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .settingsRow()
        }
    }

    private var addDevicePopover: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
            Text(L10n.t("Ghép đôi thiết bị mới"))
                .font(XFinderTokens.Font.sectionTitle)

            if let img = hub.currentPairQRImage {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 180, height: 180)
                    .padding(XFinderTokens.Space.tight)
                    .background(
                        RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                            .fill(Color.white)
                    )
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            Text(L10n.t("Quét mã này trong ứng dụng Ferret trên điện thoại (hiệu lực 5 phút, dùng 1 lần)."))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)

            if let uri = hub.currentPairURI {
                HStack(spacing: XFinderTokens.Space.tight) {
                    Button(copiedURI ? L10n.t("Đã chép") : L10n.t("Chép liên kết ghép đôi")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(uri, forType: .string)
                        copiedURI = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(L10n.t("Tạo mã mới")) {
                        copiedURI = false
                        hub.refreshPairingOfferQR()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Divider()

            Text(L10n.t("Hoặc dán liên kết ferret://pair?o=… / địa chỉ IP:Cổng"))
                .font(XFinderTokens.Font.caption)
                .foregroundColor(.secondary)

            HStack(spacing: XFinderTokens.Space.tight) {
                TextField("192.168.1.25:47640", text: $directHostInput)
                    .textFieldStyle(.roundedBorder)
                    .font(XFinderTokens.Font.mono)
                Button(L10n.t("Kết nối")) {
                    hub.pairByDirectAddress(directHostInput)
                    directHostInput = ""
                    showAddSheet = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(directHostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(XFinderTokens.Space.page)
        .frame(width: 340)
    }

    private func pickAndSendFiles(to deviceID: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("Gửi")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        hub.sendFiles(panel.urls, toDeviceID: deviceID)
    }
}
