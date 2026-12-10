import Foundation
import Observation
import SwiftUI

/// Ngôn ngữ giao diện XFinder.
enum AppLanguage: String, CaseIterable, Identifiable {
    case vietnamese
    case english
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .vietnamese: return "Tiếng Việt"
        case .english: return "English"
        }
    }
}

/// Bộ dịch của XFinder.
///
/// **Khoá là chính chuỗi tiếng Việt đang dùng ở call site.** Nhờ vậy một call
/// site đọc như tiếng Việt tự nhiên (`L10n.t("Mở khóa “")`) mà vẫn tra được bản
/// tiếng Anh, và không cần đổi hàng trăm chỗ sang key.
///
/// Toàn bộ bản dịch nằm trong **một** file dữ liệu duy nhất —
/// `Resources/L10n.strings.json` — chứ không rải trong ba dictionary Swift như
/// trước. Lý do là lỗi ngôn ngữ đã được báo **bốn lần**: với ba dictionary, không
/// ai biết một chuỗi mới phải nằm ở đâu, nên nó thường nằm ở "không đâu cả". Và
/// vì `t()` rơi về tiếng Việt khi trượt, giao diện tiếng Anh lặng lẽ hiện tiếng
/// Việt mà build không hề báo.
///
/// Cấu trúc mỗi entry:
///
///     "Kéo LÊN": { "en": "Drag UP", "scope": "sentence" }
///     " mục":    { "en": " items",  "scope": "fragment" }
///
/// `scope` thay cho việc "chuỗi này nằm ở dict nào" trước đây. `fragment` là
/// một *mảnh* được ghép chuỗi, luôn giữ khoảng trắng hai đầu — chính khoảng
/// trắng đó làm câu ghép đọc đúng ở cả hai ngôn ngữ. `sentence` là câu hoàn
/// chỉnh, không có khoảng trắng thừa.
@MainActor
@Observable
final class L10n {
    static let shared = L10n()

    var language: AppLanguage = {
        let raw = UserDefaults.standard.string(forKey: "AppLanguage") ?? ""
        return AppLanguage(rawValue: raw) ?? .vietnamese
    }() {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "AppLanguage") }
    }

    func set(_ lang: AppLanguage) { language = lang }

    /// Nonisolated — đọc thẳng UserDefaults nên gọi được từ enum `titleVI`
    /// (không ở MainActor). Re-render toàn cửa sổ do `.id(language)` của
    /// RootView đảm nhiệm khi đổi ngôn ngữ.
    ///
    /// Tra cứu trực tiếp từ bảng nhị phân tĩnh `__TEXT,__const` của `libxfinder_core.a`
    /// (`xf-l10n`, `O(log N)` ~60ns, 0 JSON decode lúc khởi động, 0 cấp phát `[String: String]` trên heap).
    nonisolated static func t(_ vi: String) -> String {
        guard LanguageIsEnglish else { return vi }
        return rustLookupEnglish(vi) ?? vi
    }

    /// The English text for a store key regardless of the UI language (nil-free: falls back to the
    /// key). Used by sidebar search so a page is findable by either of its names.
    nonisolated static func english(_ vi: String) -> String {
        rustLookupEnglish(vi) ?? vi
    }

    nonisolated private static func rustLookupEnglish(_ vi: String) -> String? {
        var copy = vi
        return copy.withUTF8 { buf in
            var outPtr: UnsafePointer<UInt8>? = nil
            var outLen: Int = 0
            guard xf_l10n_lookup_en(buf.baseAddress, buf.count, &outPtr, &outLen) else {
                return nil
            }
            guard outLen > 0, let ptr = outPtr else { return "" }
            return String(decoding: UnsafeBufferPointer(start: ptr, count: outLen), as: UTF8.self)
        }
    }

    /// Dạng `LocalizedStringKey` cho chuỗi có markdown (`**bold**`).
    nonisolated static func md(_ vi: String) -> LocalizedStringKey {
        LocalizedStringKey(t(vi))
    }

    /// For number formatting (decimal comma in Vietnamese). Same source as `t(_:)`.
    nonisolated static var isEnglish: Bool { LanguageIsEnglish }

    nonisolated private static var LanguageIsEnglish: Bool {
        UserDefaults.standard.string(forKey: "AppLanguage") == AppLanguage.english.rawValue
    }
}

// MARK: - Mouse-gesture semantic keys
//
// The gesture *model* never returns display text (that is how Vietnamese leaked
// into an English UI: three call sites wrapped `L10n.t` around a value the model
// had already rendered, and two did not). Instead the model exposes semantic
// cases — `ButtonKey`, `GestureDirection.motionKey` — and these overloads are the
// **only** place they become words. `LanguageNeutralKeys` lists what is a symbol
// rather than a sentence, so a test can assert every *word* key is translated
// while the symbols legitimately pass through.
extension L10n {
    enum LanguageNeutralKeys {
        /// Keys that are symbols, not words, so they are identical in every language.
        /// Kept explicit so "this resolves to itself" is a declared fact rather than
        /// an untranslated string hiding among the rest.
        ///
        /// Only symbols belong here. This list previously held three **Vietnamese
        /// sentences** — `"Nút 3 (bấm con lăn xuống)"` and friends — declared as
        /// "language-neutral" and therefore returned verbatim by `t(_:)`. That is the
        /// exact mechanism behind the user's report of Vietnamese leaking into the
        /// English page: not a missing translation, but a line of code asserting the
        /// string must never be translated.
        ///
        /// It was also factually wrong. macOS numbers mouse buttons from **0**: 0 =
        /// left, 1 = right, 2 = middle (the wheel), 3 = first side button. The old
        /// label called the wheel "Nút 3", so it misnamed the very button this feature
        /// now defaults to as its hold trigger.
        ///
        /// Button labels are now ordinary translatable sentences; what stays neutral
        /// is the bare modifier symbols, which are language-independent glyphs.
        static let all: Set<String> = [
            "⌘", "⌥", "⌃", "⇧",
        ]
    }

    /// Resolve a semantic button reference to its label.
    ///
    /// `Nút N` is numbered the way the user counts (macOS numbers from 0), and the
    /// three numbers every mouse shares carry a short factual note. A modifier
    /// trigger prints its own symbols, which are language-neutral.
    ///
    /// The **structure** — which key to use, and the `+ 1` offset — comes from
    /// `ButtonLabelStructure`, which imports nothing but Foundation and is symlinked
    /// into the test package. Putting it there is what let the mutation harness
    /// catch a broken numbering again; living in this SwiftUI-importing file it was
    /// unreachable and three mutations stayed green.
    nonisolated static func t(_ key: ButtonKey) -> String {
        switch key {
        case .index(let n):
            if let named = ButtonLabelStructure.namedKey(forButtonNumber: n) { return t(named) }
            let number = t(ButtonLabelStructure.numberedPrefixKey)
                + "\(ButtonLabelStructure.displayNumber(forButtonNumber: n))"
            // A side button carries a positional hint, because "Button 4" alone does
            // not tell the user where to put their thumb. The hint is a separate
            // translatable sentence, so it says "usually" in both languages rather
            // than inventing a position no API can confirm.
            guard let hint = ButtonLabelStructure.hintKey(forButtonNumber: n) else { return number }
            return number + " — " + t(hint)
        case .modifier(let flags):
            return GestureShortcut(key: 0, flags: flags).modifierLabel
        }
    }

    /// The label for a control drawn as a chip on the mouse diagram: the bare user-facing
    /// **number**, never the descriptive name.
    ///
    /// Two measured reasons, not a style choice: a chip is 46 pt wide and the Vietnamese
    /// name for the wheel (`Bấm con lăn xuống`, 17 characters) does not fit at any legible
    /// size, and the user asked for buttons to be named by number. The descriptive name is
    /// not lost — the chip's tooltip and the Assigned-buttons list both print it, and both
    /// read it from the same table.
    nonisolated static func t(compactButton key: ButtonKey) -> String {
        switch key {
        case .index(let n):
            let parts = ButtonLabelStructure.compactLabel(forButtonNumber: n)
            // A fragment cannot be a dictionary key once a runtime value is in it, so the
            // number is appended outside the lookup — the same join `t(_ key:)` performs.
            return parts.appendNumber.map { t(parts.key) + "\($0)" } ?? t(parts.key)
        case .modifier(let flags):
            return GestureShortcut(key: 0, flags: flags).modifierLabel
        }
    }

    /// The heading for one direction, naming the held button. Composed here (not in
    /// the model) so both halves are translated and the joined sentence reads
    /// correctly in each language.
    ///
    /// The *shape* of the join lives in `ButtonLabelStructure.HeadingStructure`, so
    /// the "does the heading name the held button?" property is testable. This
    /// function only supplies the words.
    nonisolated static func t(_ direction: GestureDirection, trigger: TriggerSource) -> String {
        let parts = ButtonLabelStructure.HeadingStructure.parts(for: direction, trigger: trigger)
        guard let buttonKey = parts.buttonKey else { return t(parts.motionKey) }
        // The interpolated case joins a *fragment* to a runtime value: the key keeps
        // its trailing space and the number is appended, because a key containing a
        // runtime value can never be looked up.
        let button = parts.appendNumber.map { t(buttonKey) + "\($0)" } ?? t(buttonKey)
        return button + ButtonLabelStructure.HeadingStructure.separator + t(parts.motionKey)
    }
}
