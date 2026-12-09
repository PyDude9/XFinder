import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// BuildNotch Tab 5 — System (`Volume` blue slider synced live with CoreAudio + `Wallpaper` 3-column macOS
/// gallery + `Choose wallpaper…` + compact live CPU/RAM/Caffeine controls).
struct NotchSystemPage: View {
    @State private var monitor = SystemMonitorManager.shared
    @State private var volumeObserver = VolumeObserver.shared
    @State private var caffeine = CaffeineController.shared
    @State private var wallpapers: [URL] = []
    @State private var thumbs: [URL: NSImage] = [:]
    @State private var wallpaperNotice: String? = nil
    @Environment(\.notchAccent) private var accent

    private static let cardBG = Color(red: 0.082, green: 0.082, blue: 0.094)
    private static let blueAccent = Color(red: 0.231, green: 0.510, blue: 0.965) // #3B82F6
    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)

    var body: some View {
        let metrics = monitor.currentMetrics
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Volume Control Card (BuildNotch Spec §3.5)
                volumeCard

                // 2. Wallpaper Switcher Card (3-column thumbnail grid + Choose wallpaper…)
                wallpaperCard

                // 3. Compact Live Telemetry + Caffeine Row
                telemetryAndCaffeineRow(metrics: metrics)
            }
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            monitor.retain()
            volumeObserver.retain()
            caffeine.refreshPowerState()
            loadWallpapersIfNeeded()
        }
        .onDisappear {
            monitor.release()
            volumeObserver.release()
        }
    }

    // MARK: - Volume Card

    private var volumeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { volumeObserver.toggleMute() } label: {
                    Image(systemName: volumeObserver.isMuted || volumeObserver.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(volumeObserver.isMuted ? .white.opacity(0.45) : Self.blueAccent)
                }
                .buttonStyle(.plain)

                Text(L10n.t("Âm lượng"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(Int((volumeObserver.volume * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.85))
            }

            GeometryReader { geo in
                let fraction = CGFloat(min(1, max(0, volumeObserver.volume)))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12)).frame(height: 6)
                    Capsule()
                        .fill(volumeObserver.isMuted ? Color.gray : Self.blueAccent)
                        .frame(width: max(8, geo.size.width * fraction), height: 6)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 13, height: 13)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: max(0, min(geo.size.width - 13, geo.size.width * fraction - 6.5)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard geo.size.width > 0 else { return }
                            volumeObserver.setVolume(Double(min(1, max(0, v.location.x / geo.size.width))))
                        }
                )
            }
            .frame(height: 16)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Self.cardBG))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))
    }

    // MARK: - Wallpaper Switcher Card

    private var wallpaperCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                Text(L10n.t("Hình nền"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button(L10n.t("Chọn hình nền…")) {
                    pickWallpaperFromDisk()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
            }

            if !wallpapers.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(wallpapers.prefix(12), id: \.self) { url in
                        Button {
                            applyDesktopWallpaper(url)
                        } label: {
                            Group {
                                if let img = thumbs[url] {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    Color.white.opacity(0.06)
                                        .overlay {
                                            Image(systemName: "photo")
                                                .font(.system(size: 12))
                                                .foregroundStyle(.white.opacity(0.35))
                                        }
                                }
                            }
                            .frame(height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(url.deletingPathExtension().lastPathComponent)
                    }
                }
            }

            if let wallpaperNotice {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Self.emerald)
                    Text(wallpaperNotice)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Self.cardBG))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))
    }

    // MARK: - Compact Telemetry + Caffeine Row

    private func telemetryAndCaffeineRow(metrics: SystemMetrics) -> some View {
        HStack(spacing: 8) {
            Label("CPU \(Int(metrics.cpuUsage.rounded()))%", systemImage: "cpu")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
            Label("\(metrics.memoryUsedString)/\(metrics.memoryTotalString)", systemImage: "memorychip")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
            Spacer()
            Menu {
                ForEach(MenubarPanelRules.unsleepPresets) { preset in
                    Button(L10n.t(preset.labelKey)) {
                        caffeine.activate(duration: preset.minutes == 0 ? .indefinite : .minutes(preset.minutes))
                    }
                }
                if caffeine.isActive {
                    Divider()
                    Button(L10n.t("Dừng")) { caffeine.deactivate() }
                }
            } label: {
                Label("Caffeine", systemImage: caffeine.isActive ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(caffeine.isActive ? Self.emerald : .white.opacity(0.75))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                NotchSurfaceController.shared.dismiss()
                AppState.shared.navigate(to: .system)
            } label: {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .buttonStyle(.plain)
            .help(L10n.t("Mở bảng Hệ thống"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.cardBG))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5))
    }

    // MARK: - Wallpaper Discovery & Application

    private func loadWallpapersIfNeeded() {
        guard wallpapers.isEmpty else { return }
        Task.detached(priority: .utility) {
            let candidates = Self.discoverSystemWallpapers()
            await MainActor.run {
                wallpapers = candidates
            }
            for url in candidates.prefix(12) {
                if let thumb = Self.makeThumbnail(url: url, maxSide: 220) {
                    await MainActor.run { thumbs[url] = thumb }
                }
            }
        }
    }

    private nonisolated static func discoverSystemWallpapers() -> [URL] {
        let fm = FileManager.default
        let exts: Set<String> = ["heic", "jpg", "jpeg", "png", "webp"]
        let roots = [
            URL(fileURLWithPath: "/System/Library/Desktop Pictures"),
            URL(fileURLWithPath: "/Library/Desktop Pictures"),
        ]
        var found: [URL] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for url in items where exts.contains(url.pathExtension.lowercased()) {
                found.append(url)
                if found.count >= 12 { return found }
            }
        }
        return found
    }

    private nonisolated static func makeThumbnail(url: URL, maxSide: CGFloat) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func pickWallpaperFromDisk() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let controller = NotchSurfaceController.shared
        let wasPinned = controller.model.isPinned
        controller.model.isPinned = true
        let response = panel.runModal()
        controller.model.isPinned = wasPinned
        guard response == .OK, let url = panel.url else { return }
        applyDesktopWallpaper(url)
        if !wallpapers.contains(url) {
            wallpapers.insert(url, at: 0)
            if let t = Self.makeThumbnail(url: url, maxSide: 220) {
                thumbs[url] = t
            }
        }
    }

    private func applyDesktopWallpaper(_ url: URL) {
        let ws = NSWorkspace.shared
        var succeeded = false
        for screen in NSScreen.screens {
            if (try? ws.setDesktopImageURL(url, for: screen, options: [:])) != nil {
                succeeded = true
            }
        }
        wallpaperNotice = succeeded
            ? L10n.t("Đã đặt hình nền màn hình.")
            : L10n.t("Không thể đặt hình nền.")
    }
}
