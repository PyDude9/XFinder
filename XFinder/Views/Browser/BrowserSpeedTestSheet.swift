import AppKit
import SwiftUI

/// XF-T42-W5d — Sheet presenting the built-in Browser Speed Test with ms & items/sec table and Markdown export.
struct BrowserSpeedTestSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var isRunning = false
    @State private var currentStep: BrowserSpeedTest.StepKind?
    @State private var report: BrowserSpeedTest.Report?
    @State private var errorMessage: String?
    @State private var didCopyMarkdown = false
    @State private var runTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: XFinderTokens.Space.row) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Đo tốc độ trình duyệt tệp"))
                        .font(XFinderTokens.Font.sectionTitle)
                    Text(L10n.t("Chạy 4 bài đo thực tế trong thư mục tạm riêng và tự dọn sạch ngay khi kết thúc."))
                        .font(XFinderTokens.Font.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            resultsTable

            if let errorMessage {
                Text(errorMessage)
                    .font(XFinderTokens.Font.caption)
                    .foregroundColor(.red)
            }

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            footerControls
        }
        .padding(XFinderTokens.Space.page)
        .frame(width: 640, height: 360)
        .onDisappear {
            runTask?.cancel()
            runTask = nil
        }
    }

    // MARK: - Table

    private var resultsTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: XFinderTokens.Space.inline) {
                Text(L10n.t("Bài đo"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("Quy mô"))
                    .frame(width: 84, alignment: .trailing)
                Text(L10n.t("Thời gian"))
                    .frame(width: 110, alignment: .trailing)
                Text(L10n.t("Tốc độ"))
                    .frame(width: 150, alignment: .trailing)
            }
            .font(XFinderTokens.Font.caption)
            .foregroundColor(.secondary)
            .padding(.vertical, XFinderTokens.Space.tight)
            .padding(.horizontal, XFinderTokens.Space.row)

            Rectangle()
                .fill(XFinderTokens.Fill.hairline)
                .frame(height: 1)

            ForEach(Array(BrowserSpeedTest.StepKind.allCases.enumerated()), id: \.element.id) { index, kind in
                if index > 0 {
                    Rectangle()
                        .fill(XFinderTokens.Fill.hairline)
                        .frame(height: 1)
                }
                stepRow(kind)
            }

            Spacer(minLength: 0)
        }
        .background(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .fill(XFinderTokens.Fill.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: XFinderTokens.Radius.control, style: .continuous)
                .stroke(XFinderTokens.Fill.hairline)
        )
    }

    private func stepRow(_ kind: BrowserSpeedTest.StepKind) -> some View {
        let stepResult = report?.steps.first(where: { $0.kind == kind })
        let isActiveStep = isRunning && currentStep == kind

        return HStack(spacing: XFinderTokens.Space.inline) {
            HStack(spacing: XFinderTokens.Space.tight) {
                if isActiveStep {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(stepTitle(kind))
                    .font(XFinderTokens.Font.rowValue)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(scaleText(for: kind, result: stepResult))
                .font(XFinderTokens.Font.mono)
                .foregroundColor(.secondary)
                .frame(width: 84, alignment: .trailing)

            Text(durationText(for: stepResult, isActive: isActiveStep))
                .font(XFinderTokens.Font.mono)
                .foregroundColor(stepResult?.isAvailable == false ? .secondary : .primary)
                .frame(width: 110, alignment: .trailing)

            Text(throughputText(for: stepResult))
                .font(XFinderTokens.Font.mono)
                .foregroundColor(.secondary)
                .frame(width: 150, alignment: .trailing)
        }
        .padding(.vertical, XFinderTokens.Space.row)
        .padding(.horizontal, XFinderTokens.Space.row)
    }

    // MARK: - Footer

    private var footerControls: some View {
        HStack(spacing: XFinderTokens.Space.inline) {
            if isRunning {
                Button(L10n.t("Dừng")) {
                    runTask?.cancel()
                }
                .controlSize(.regular)
            } else {
                Button(L10n.t("Chạy đo tốc độ")) {
                    startBenchmark()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            Button(didCopyMarkdown ? L10n.t("Đã sao chép") : L10n.t("Sao chép Markdown")) {
                copyMarkdownToPasteboard()
            }
            .disabled(report == nil || isRunning)
            .controlSize(.regular)

            Spacer()

            Button(L10n.t("Đóng")) {
                runTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - Actions

    private func startBenchmark() {
        runTask?.cancel()
        isRunning = true
        didCopyMarkdown = false
        errorMessage = nil
        currentStep = .listDirectory

        runTask = Task { @MainActor in
            do {
                let completed = try await BrowserSpeedTest.run(
                    configuration: .standard,
                    indexProbe: { await Self.measureFilenameIndex() },
                    onProgress: { step in
                        Task { @MainActor in
                            if isRunning { currentStep = step }
                        }
                    }
                )
                report = completed
            } catch BrowserSpeedTest.SpeedTestError.cancelled {
                // Cleanly cancelled by user; defer already removed temp directory.
            } catch is CancellationError {
                // Cleanly cancelled.
            } catch {
                errorMessage = L10n.t("Không hoàn tất được bài đo tốc độ.")
            }
            isRunning = false
            currentStep = nil
            runTask = nil
        }
    }

    private nonisolated static func measureFilenameIndex() async -> BrowserSpeedTest.IndexProbeResult {
        let statuses = await FilenameIndex.shared.status()
        let hasReadyRoot = statuses.values.contains { status in
            if case .ready = status { return true }
            return false
        }
        guard hasReadyRoot else {
            return .notActive
        }

        let sampleQueries = ["readme", "main", "config", "package", "doc", "test", "app", "data", "view", "model"]
        let t0 = DispatchTime.now().uptimeNanoseconds
        for query in sampleQueries {
            if Task.isCancelled { return .notActive }
            _ = await FilenameIndex.shared.search(query, within: nil, limit: 50)
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let totalMs = Double(t1 &- t0) / 1_000_000.0
        return .measured(queryCount: sampleQueries.count, totalDurationMs: totalMs)
    }

    private func copyMarkdownToPasteboard() {
        guard let report else { return }
        let labels = BrowserSpeedTest.MarkdownLabels(
            title: L10n.t("Đo tốc độ trình duyệt tệp"),
            benchmarkColumn: L10n.t("Bài đo"),
            itemsColumn: L10n.t("Quy mô"),
            durationColumn: L10n.t("Thời gian"),
            throughputColumn: L10n.t("Tốc độ"),
            listStepTitle: stepTitle(.listDirectory),
            filterSortStepTitle: stepTitle(.filterAndSort),
            copyStepTitle: stepTitle(.copyAcrossSubfolders),
            indexStepTitle: stepTitle(.filenameIndexQuery),
            itemsPerSecSuffix: L10n.t(" mục/giây"),
            queriesPerSecSuffix: L10n.t(" truy vấn/giây"),
            notAvailableLabel: L10n.t("Chưa bật chỉ mục")
        )
        let markdown = BrowserSpeedTest.formatMarkdown(report: report, labels: labels)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        didCopyMarkdown = true
    }

    // MARK: - Formatting helpers

    private func stepTitle(_ kind: BrowserSpeedTest.StepKind) -> String {
        switch kind {
        case .listDirectory:
            return L10n.t("Liệt kê 10.000 tệp (DirectoryReader)")
        case .filterAndSort:
            return L10n.t("Lọc + sắp xếp 100.000 mục trong bộ nhớ")
        case .copyAcrossSubfolders:
            return L10n.t("Sao chép 1.000 tệp nhỏ qua thư mục con")
        case .filenameIndexQuery:
            return L10n.t("Độ trễ truy vấn FilenameIndex")
        }
    }

    private func scaleText(for kind: BrowserSpeedTest.StepKind, result: BrowserSpeedTest.StepResult?) -> String {
        if let result {
            if !result.isAvailable { return "—" }
            return result.itemCount.formatted(.number)
        }
        let cfg = BrowserSpeedTest.Configuration.standard
        switch kind {
        case .listDirectory: return cfg.listFileCount.formatted(.number)
        case .filterAndSort: return cfg.inMemoryEntryCount.formatted(.number)
        case .copyAcrossSubfolders: return cfg.copyFileCount.formatted(.number)
        case .filenameIndexQuery: return "—"
        }
    }

    private func durationText(for result: BrowserSpeedTest.StepResult?, isActive: Bool) -> String {
        if isActive { return L10n.t("Đang đo…") }
        guard let result else { return "—" }
        guard result.isAvailable, let ms = result.durationMs else {
            return L10n.t("Chưa bật chỉ mục")
        }
        return String(format: "%.2f ms", ms)
    }

    private func throughputText(for result: BrowserSpeedTest.StepResult?) -> String {
        guard let result else { return "—" }
        guard result.isAvailable, let rate = result.itemsPerSecond else {
            return "N/A"
        }
        let formatted = Int(rate.rounded()).formatted(.number)
        if result.kind == .filenameIndexQuery {
            return "\(formatted)\(L10n.t(" truy vấn/giây"))"
        }
        return "\(formatted)\(L10n.t(" mục/giây"))"
    }
}
