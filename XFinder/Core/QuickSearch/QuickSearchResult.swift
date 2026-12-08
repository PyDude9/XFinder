import Foundation
import AppKit

/// Một kết quả của Bảng lệnh toàn cục & Tìm nhanh (chuẩn TinyCast/Raycast):
/// gộp ứng dụng, lệnh hệ thống/cửa sổ, cửa sổ đang mở, liên kết nhanh, snippet,
/// clipboard, cài đặt XFinder, phép tính/đổi đơn vị và tập tin trong cùng một danh sách.
struct QuickSearchResult: Identifiable, @unchecked Sendable {
    let id = UUID()
    let type: ResultType
    let title: String
    let subtitle: String
    let icon: NSImage?
    let symbolOverride: String?
    let matchScore: Int
    let isRunning: Bool
    let primaryActionLabelKey: String?
    let secondaryActionLabelKey: String?
    let copyValue: String?
    let action: () -> Void
    let secondaryAction: (() -> Void)?
    let tertiaryAction: (() -> Void)?

    init(
        type: ResultType,
        title: String,
        subtitle: String,
        icon: NSImage? = nil,
        symbolOverride: String? = nil,
        matchScore: Int = 600,
        isRunning: Bool = false,
        primaryActionLabelKey: String? = nil,
        secondaryActionLabelKey: String? = nil,
        copyValue: String? = nil,
        action: @escaping () -> Void,
        secondaryAction: (() -> Void)? = nil,
        tertiaryAction: (() -> Void)? = nil
    ) {
        self.type = type
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.symbolOverride = symbolOverride
        self.matchScore = matchScore
        self.isRunning = isRunning
        self.primaryActionLabelKey = primaryActionLabelKey
        self.secondaryActionLabelKey = secondaryActionLabelKey
        self.copyValue = copyValue
        self.action = action
        self.secondaryAction = secondaryAction
        self.tertiaryAction = tertiaryAction
    }

    /// Loại kết quả hiển thị trên Bảng lệnh & trang Tìm kiếm.
    enum ResultType: Int, CaseIterable {
        case quicklink = 0
        case snippet = 1
        case settingsPage = 2
        case app = 3
        case calculator = 4
        case file = 5
        case command = 6
        case window = 7
        case clipboard = 8

        var titleVI: String {
            switch self {
            case .quicklink: return L10n.t("Liên kết nhanh")
            case .snippet: return L10n.t("Đoạn văn bản nhanh")
            case .settingsPage: return L10n.t("Cài đặt XFinder")
            case .app: return L10n.t("Ứng dụng")
            case .calculator: return L10n.t("Tính toán")
            case .file: return L10n.t("Tập tin")
            case .command: return L10n.t("Lệnh nhanh")
            case .window: return L10n.t("Cửa sổ đang mở")
            case .clipboard: return L10n.t("Clipboard")
            }
        }

        var symbolName: String {
            switch self {
            case .quicklink: return "link.circle.fill"
            case .snippet: return "text.badge.plus"
            case .settingsPage: return "gearshape.fill"
            case .app: return "app.fill"
            case .calculator: return "equal.circle.fill"
            case .file: return "doc.fill"
            case .command: return "bolt.circle.fill"
            case .window: return "macwindow"
            case .clipboard: return "doc.on.clipboard"
            }
        }

        /// Priority boost so exact/prefix Apps & Quicklinks surface ahead of Settings pages on ties.
        var priorityBoost: Int {
            switch self {
            case .calculator: return 220
            case .quicklink: return 110
            case .app: return 95
            case .command: return 75
            case .window: return 65
            case .snippet: return 55
            case .clipboard: return 50
            case .settingsPage: return 20
            case .file: return 0
            }
        }
    }
}

/// Score cho fuzzy matching (càng lớn càng khớp)
struct SearchScore {
    let score: Int
    let result: QuickSearchResult
}
