import SwiftUI
import AppKit
import Darwin

/// BuildNotch Tab 2 — Developer Tools (`Code | Terminal | Format`).
/// Pure native SwiftUI + Foundation (`0 MB` WebKit):
/// - `Code`: line-numbered monospace scratchpad with language switcher, auto-saved via `NotchScratchpadStore`, `Copy` & `Clear`.
/// - `Terminal`: interactive macOS `zsh` command session retaining working directory across runs, live output scrollback & `zsh running` status.
/// - `Format`: 2-column split view (`Input [Paste]` -> green arrow -> `Formatted [Copy]`) supporting `JSON` (pretty/minify) and `Base64` (encode/decode).
struct NotchScratchpadPage: View {
    var store: NotchScratchpadStore = .shared
    var focusRequest: Int = 0
    var onEditingChanged: @MainActor (Bool) -> Void = { _ in }
    var copyToPasteboard: @MainActor (String) -> Bool = NotchScratchpadPage.writeToGeneralPasteboard

    @State private var devTab: DevTab = .code
    @State private var codeLanguage: String = UserDefaults.standard.string(forKey: "notch.devtools.codeLang.v1") ?? "Swift"
    @State private var formatMode: FormatMode = .json
    @State private var formatInput: String = ""
    @State private var formatOutput: String = ""
    @State private var formatError: String? = nil

    // Terminal state
    @State private var terminalCwd: String = FileManager.default.homeDirectoryForCurrentUser.path
    @State private var terminalCommand: String = ""
    @State private var terminalLog: String = ""
    @State private var terminalRunning = false

    @FocusState private var editorFocused: Bool
    @State private var copiedFeedback = false
    @State private var copiedResetTask: Task<Void, Never>?

    private static let emerald = Color(red: 0.133, green: 0.773, blue: 0.369)
    private static let cardBG = Color(red: 0.068, green: 0.068, blue: 0.078)
    private static let languages = ["Swift", "Python", "Rust", "TypeScript", "C++", "JSON", "Shell"]

    private enum DevTab: String, CaseIterable {
        case code, terminal, format
        var titleKey: String {
            switch self {
            case .code: "Code"
            case .terminal: "Terminal"
            case .format: "Format"
            }
        }
    }

    private enum FormatMode: String, CaseIterable {
        case json = "JSON"
        case base64 = "Base64"
    }

    private var textBinding: Binding<String> {
        Binding(get: { store.text }, set: { store.updateText($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            headerRow
            switch devTab {
            case .code: codeBody
            case .terminal: terminalBody
            case .format: formatBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if devTab == .code, !store.isReadBlocked {
                editorFocused = true
                onEditingChanged(true)
            }
        }
        .onChange(of: editorFocused) { _, focused in
            onEditingChanged(focused && !store.isReadBlocked)
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
            copiedFeedback = false
            store.cancelClear()
            store.flush()
            onEditingChanged(false)
        }
    }

    // MARK: - Top Segmented Header ([Developer tools | Code | Terminal | Format] ... [Language/Mode])

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(L10n.t("Công cụ lập trình"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))

            HStack(spacing: 2) {
                ForEach(DevTab.allCases, id: \.self) { tab in
                    let active = (devTab == tab)
                    Button {
                        devTab = tab
                        NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                        onEditingChanged(true)
                    } label: {
                        Text(tab.titleKey)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? .black : .white.opacity(0.65))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(active ? Color.white : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.07)))

            Spacer(minLength: 4)

            if devTab == .code {
                Menu {
                    ForEach(Self.languages, id: \.self) { lang in
                        Button(lang) {
                            codeLanguage = lang
                            UserDefaults.standard.set(lang, forKey: "notch.devtools.codeLang.v1")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(codeLanguage).font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.84))
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            } else if devTab == .format {
                Menu {
                    ForEach(FormatMode.allCases, id: \.self) { mode in
                        Button(mode.rawValue) {
                            formatMode = mode
                            recomputeFormatOutput()
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(formatMode.rawValue).font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.84))
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .frame(height: 24)
    }

    // MARK: - 1. Code Scratchpad (Line Numbers + Auto-Save + Copy/Clear)

    private var codeBody: some View {
        let lineCount = max(6, store.text.components(separatedBy: "\n").count)
        return VStack(spacing: 5) {
            HStack(alignment: .top, spacing: 0) {
                // Line number gutter
                VStack(alignment: .trailing, spacing: 2.2) {
                    ForEach(1...min(lineCount, 40), id: \.self) { n in
                        Text("\(n)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.28))
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 26, alignment: .trailing)
                .padding(.top, 7)
                .padding(.trailing, 6)

                Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1)

                ZStack(alignment: .topLeading) {
                    if store.isEmpty && !store.isReadBlocked {
                        Text(L10n.t("Viết nhanh đoạn mã hoặc ghi chú tại đây…"))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.32))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: textBinding)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color(red: 0.86, green: 0.93, blue: 1.0))
                        .scrollContentBackground(.hidden)
                        .focused($editorFocused)
                        .disabled(store.isReadBlocked)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                        .onTapGesture {
                            NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.cardBG))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))

            HStack(spacing: 8) {
                Text("\(L10n.t("Bản nháp cục bộ")) · \(codeLanguage) · \(store.characterCount)/\(store.maxCharacters)")
                    .font(.system(size: 10))
                    .foregroundStyle(store.isOverLimit ? .orange : .white.opacity(0.42))
                Spacer()
                Button(copiedFeedback ? L10n.t("Đã sao chép") : L10n.t("Sao chép")) {
                    triggerCopy(store.text)
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
                .disabled(!store.canCopy)

                Button(L10n.t("Xóa")) {
                    store.updateText("")
                    _ = store.flush()
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
                .disabled(!store.canClear)
            }
            .frame(height: 22)
        }
    }

    // MARK: - 2. Native macOS zsh Terminal

    private var terminalBody: some View {
        let shortCwd = terminalCwd.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        return VStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(terminalLog.isEmpty
                             ? "\(shortCwd) %  # \(L10n.t("Nhập lệnh zsh bên dưới và nhấn Enter"))"
                             : terminalLog)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.86))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .id("termEnd")
                    }
                    .onChange(of: terminalLog) { _, _ in
                        proxy.scrollTo("termEnd", anchor: .bottom)
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                HStack(spacing: 6) {
                    Text("\(shortCwd) %")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Self.emerald)
                        .lineLimit(1)
                    TextField(L10n.t("Nhập lệnh…"), text: $terminalCommand)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.white)
                        .onSubmit { runTerminalCommand() }
                        .onTapGesture {
                            NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                            onEditingChanged(true)
                        }
                    if terminalRunning {
                        ProgressView().controlSize(.mini).scaleEffect(0.6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(red: 0.045, green: 0.047, blue: 0.055)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(Self.emerald).frame(width: 6, height: 6)
                    Text(L10n.t("zsh đang sẵn sàng"))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.48))
                }
                Spacer()
                Button(L10n.t("Sao chép")) {
                    triggerCopy(terminalLog)
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
                .disabled(terminalLog.isEmpty)

                Button(L10n.t("Xóa")) {
                    terminalLog = ""
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
                .disabled(terminalLog.isEmpty)
            }
            .frame(height: 22)
        }
    }

    private func runTerminalCommand() {
        let cmd = terminalCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, !terminalRunning else { return }
        terminalCommand = ""
        let shortCwd = terminalCwd.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        terminalLog += (terminalLog.isEmpty ? "" : "\n") + "\(shortCwd) % \(cmd)\n"

        // Handle bare `cd` locally so cwd persists across commands.
        if cmd == "cd" || cmd.hasPrefix("cd ") {
            let arg = cmd == "cd" ? "~" : String(cmd.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            let expanded = NSString(string: arg).expandingTildeInPath
            let target = expanded.hasPrefix("/") ? expanded : (terminalCwd as NSString).appendingPathComponent(expanded)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue {
                terminalCwd = URL(fileURLWithPath: target).standardizedFileURL.path
            } else {
                terminalLog += "cd: no such directory: \(arg)\n"
            }
            return
        }

        let workDir = terminalCwd
        terminalRunning = true
        Task.detached(priority: .userInitiated) {
            let output = Self.executeZsh(command: cmd, cwd: workDir)
            await MainActor.run {
                terminalRunning = false
                if !output.isEmpty {
                    terminalLog += output
                    if !output.hasSuffix("\n") { terminalLog += "\n" }
                }
                // Keep log bounded to avoid memory bloat
                if terminalLog.count > 16_000 {
                    terminalLog = String(terminalLog.suffix(12_000))
                }
            }
        }
    }

    private nonisolated static func executeZsh(command: String, cwd: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = outPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data.prefix(32_768), encoding: .utf8) ?? ""
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - 3. Split-View Format (JSON Pretty/Minify & UTF-8 Base64 Encode/Decode)

    private var formatBody: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                // Left: Input
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(L10n.t("Đầu vào"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                        Button(L10n.t("Dán")) {
                            if let s = NSPasteboard.general.string(forType: .string) {
                                formatInput = s
                                recomputeFormatOutput()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Self.emerald)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 5)

                    TextEditor(text: $formatInput)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 4)
                        .onChange(of: formatInput) { _, _ in
                            if formatMode == .json { recomputeFormatOutput() }
                        }
                        .onTapGesture {
                            NotchSurfaceController.shared.ensurePanelKeyForKeyboard()
                            onEditingChanged(true)
                        }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.cardBG))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))

                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Self.emerald)

                // Right: Output
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(formatMode == .json ? L10n.t("Đã định dạng") : L10n.t("Kết quả"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                        Button {
                            triggerCopy(formatOutput)
                        } label: {
                            Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(copiedFeedback ? Self.emerald : .white.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .disabled(formatOutput.isEmpty)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 5)

                    ScrollView(.vertical, showsIndicators: true) {
                        Text(formatError ?? (formatOutput.isEmpty ? "—" : formatOutput))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(formatError != nil ? Color.orange : Color(red: 0.68, green: 0.96, blue: 0.78))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.cardBG))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75))
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 6) {
                Text(formatMode == .json ? "JSON" : L10n.t("Mã hoá UTF-8 Base64"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                if formatMode == .json {
                    Button(L10n.t("Nén 1 dòng")) {
                        switch NotchDevToolsRules.minifyJSON(formatInput) {
                        case .success(let s): formatOutput = s; formatError = nil
                        case .failure: formatError = L10n.t("JSON không hợp lệ")
                        }
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
                } else {
                    Button(L10n.t("Mã hoá")) {
                        formatOutput = NotchDevToolsRules.encodeBase64(formatInput)
                        formatError = nil
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))

                    Button(L10n.t("Giải mã")) {
                        switch NotchDevToolsRules.decodeBase64(formatInput) {
                        case .success(let s): formatOutput = s; formatError = nil
                        case .failure: formatError = L10n.t("Chuỗi Base64 không hợp lệ")
                        }
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))

                    Button(L10n.t("Sao chép")) {
                        triggerCopy(formatOutput)
                    }
                    .buttonStyle(NotchPillButtonStyle(primary: false))
                    .disabled(formatOutput.isEmpty)
                }

                Button(L10n.t("Xóa")) {
                    formatInput = ""
                    formatOutput = ""
                    formatError = nil
                }
                .buttonStyle(NotchPillButtonStyle(primary: false))
            }
            .frame(height: 22)
        }
    }

    private func recomputeFormatOutput() {
        guard !formatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            formatOutput = ""; formatError = nil; return
        }
        if formatMode == .json {
            switch NotchDevToolsRules.formatJSON(formatInput) {
            case .success(let s): formatOutput = s; formatError = nil
            case .failure: formatError = L10n.t("JSON không hợp lệ")
            }
        } else {
            formatOutput = NotchDevToolsRules.encodeBase64(formatInput)
            formatError = nil
        }
    }

    private func triggerCopy(_ text: String) {
        guard !text.isEmpty, copyToPasteboard(text) else { return }
        copiedFeedback = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            copiedFeedback = false
        }
    }

    private static func writeToGeneralPasteboard(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }
}
