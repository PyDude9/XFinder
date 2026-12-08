import Foundation
import AppKit

/// Máy tính & bộ đổi đơn vị / hệ cơ số tức thì (0 ms, 100% offline):
/// - Số học an toàn qua Rust `SafeArithmetic` (`12*(3+4)`, `2^10`, `sqrt(144)`).
/// - Phần trăm (`15% of 240`, `200 + 15%`), hệ cơ số (`0xff`, `255 to hex`, `42 to bin`),
///   và đổi đơn vị chiều dài / khối lượng / nhiệt độ / dung lượng / thời gian (`10 km to mi`, `72 f to c`, `2.5 gb to mb`).
/// - Hành động chính (`↵`): sao chép kết quả; hành động phụ (`⌘↵`): dán thẳng vào ứng dụng đang dùng.
final class Calculator: Sendable {
    static let shared = Calculator()

    private init() {}

    func evaluate(query: String, pasteHandler: (@Sendable (String) -> Void)? = nil) -> QuickSearchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Đổi đơn vị / hệ cơ số / phần trăm
        if let ext = QuickSearchCalcRules.evaluate(trimmed) {
            return makeResult(
                display: ext.displayValue,
                copyText: ext.copyValue,
                subtitle: ext.detail,
                pasteHandler: pasteHandler
            )
        }

        // 2. Biểu thức số học thuần qua SafeArithmetic (Rust core)
        let mathPattern = #"^[\d\s\+\-\*\/\^\.\(\)]+$"#
        let hasDigit = trimmed.contains(where: \.isNumber)
        let hasOperator = trimmed.contains { "+-*/^".contains($0) }
        guard trimmed.range(of: mathPattern, options: .regularExpression) != nil,
              hasDigit, hasOperator else {
            return nil
        }

        guard let resultValue = SafeArithmetic.evaluate(trimmed) else { return nil }
        let formatted = QuickSearchCalcRules.formatNumber(resultValue)
        guard !formatted.isEmpty else { return nil }

        return makeResult(
            display: "= \(formatted)",
            copyText: formatted,
            subtitle: trimmed,
            pasteHandler: pasteHandler
        )
    }

    private func makeResult(
        display: String,
        copyText: String,
        subtitle: String,
        pasteHandler: (@Sendable (String) -> Void)?
    ) -> QuickSearchResult {
        QuickSearchResult(
            type: .calculator,
            title: display,
            subtitle: subtitle,
            icon: nil,
            symbolOverride: "equal.circle.fill",
            matchScore: 1000,
            primaryActionLabelKey: "Sao chép",
            secondaryActionLabelKey: pasteHandler != nil ? "Dán ngay" : nil,
            copyValue: copyText,
            action: {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(copyText, forType: .string)
            },
            secondaryAction: pasteHandler.map { handler in
                { handler(copyText) }
            }
        )
    }
}
