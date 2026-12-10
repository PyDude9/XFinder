import SwiftUI

/// The ONE source of truth for the app's visual scale. Measured before this file existed
/// (2026-10-10): 739 `.font(.system(size:` call sites across 26 distinct sizes, 112 corner radii
/// across 14 values, 256 opacities across 39 values. Pages did not disagree on purpose — they had
/// nothing to agree with. `scripts/audit-ui-tokens.py` fails on new literals in `Views/Detail/`.
///
/// Native on purpose: system font, system colours, light/dark from the OS. A fixed palette or a
/// custom typeface (the web-flavoured tokens in the OneNotch blueprint) breaks in Light mode and
/// against the HIG. `LiquidGlassTokens` stays the glass/overlay section for Dock preview, the
/// ⌘-Tab switcher and the Notch surface.
enum XFinderTokens {

    /// Spacing scale (points).
    enum Space {
        /// Horizontal page inset — every page edge, header, section and row.
        static let page: CGFloat = 20
        /// Between sections.
        static let section: CGFloat = 24
        /// Between rows inside a section.
        static let row: CGFloat = 10
        /// Inside a row (icon ↔ label, label ↔ control).
        static let inline: CGFloat = 12
        static let tight: CGFloat = 6
        /// The vertical inset of a small tag (the PRO badge).
        static let hairline: CGFloat = 2
    }

    /// Corner radii. Five values; anything else is a design mistake, not a choice.
    enum Radius {
        static let badge: CGFloat = 6       // pills, chips, tags
        static let control: CGFloat = 8     // buttons, fields
        static let tile: CGFloat = 12       // grid tiles / thumbnails (TileCard)
        static let surface: CGFloat = 24    // switcher, HUD containers, the notch's peek / pointer tray
        /// The expanded notch hub (D1, user request after the OneNotch reference): on a 752-pt-wide panel a
        /// 24-pt corner reads as a sharp rectangle; the reference's corners measure ≈ 0.155 × panel height
        /// (232 pt ⇒ 36). Continuous (superellipse) curve, like every corner here.
        static let hub: CGFloat = 36
    }

    /// Typography. Sizes are the ones PageHeader / SectionHeader / MetricBigNumber already used,
    /// promoted from literals to names so pages can share them.
    enum Font {
        static let pageTitle = SwiftUI.Font.system(size: 26, weight: .semibold)
        static let pageSubtitle = SwiftUI.Font.system(size: 13)
        static let pageIcon = SwiftUI.Font.system(size: 24, weight: .regular)
        static let sectionTitle = SwiftUI.Font.system(size: 14, weight: .semibold)
        static let sectionSubtitle = SwiftUI.Font.system(size: 12)
        static let sectionIcon = SwiftUI.Font.system(size: 13)
        /// Row label (LabeledLine, ToggleRow, PickerRow, ActionRow).
        static let row = SwiftUI.Font.system(size: 13, weight: .medium)
        /// Row value / status text.
        static let rowValue = SwiftUI.Font.system(size: 12)
        /// Captions, notes, hints.
        static let caption = SwiftUI.Font.system(size: 11)
        /// Big system readouts (CPU %, GB…). Rounded + monospaced digits so the number does not jitter.
        static let metric = SwiftUI.Font.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit()
        static let metricUnit = SwiftUI.Font.system(size: 14, weight: .medium)
        /// Tabular numbers inside rows (percentages, sizes).
        static let mono = SwiftUI.Font.system(size: 12, design: .monospaced)
    }

    /// Fills and strokes, as opacities of the dynamic system colours (so they follow Light/Dark).
    enum Fill {
        /// 1 px separators and tile borders.
        static let hairline = Color.primary.opacity(0.06)
        static let hover = Color.primary.opacity(0.04)
        static let focus = Color.accentColor.opacity(0.35)
        /// Subtle inset fill (search pill, tile background).
        static let inset = Color.primary.opacity(0.06)
        /// Flat in-page surface (TileCard body).
        static let surface = Color(nsColor: .controlBackgroundColor)
        static let window = Color(nsColor: .windowBackgroundColor)
    }

    /// XF-T32 W2 — the file-browser sidebar (Tilde, read from sheet-spaces / sheet-live-groups: Space title 17 pt bold,
    /// 28 pt rows, 16 pt icons, selected row = gray rounded 8, Live Group colour dot 8 pt, pager strip 28 pt).
    enum BrowserSidebar {
        static let spaceTitle: SwiftUI.Font = SwiftUI.Font.system(size: 17, weight: .bold)
        static let headerHeight: CGFloat = 36
        static let headerButton: SwiftUI.Font = SwiftUI.Font.system(size: 13, weight: .regular)
        static let sectionTitle: SwiftUI.Font = SwiftUI.Font.system(size: 11, weight: .semibold)
        static let sectionTopGap: CGFloat = 10
        static let row: SwiftUI.Font = SwiftUI.Font.system(size: 13)
        static let rowHeight: CGFloat = 28
        static let iconSize: CGFloat = 16
        static let rowRadius: CGFloat = 8
        static let selectedFill: Color = Color.primary.opacity(0.09)
        static let groupDot: CGFloat = 8
        static let pagerHeight: CGFloat = 28
        static let pagerDot: CGFloat = 6
        static let pagerDotGap: CGFloat = 6
        static let pagerDotInactive: Color = Color.primary.opacity(0.25)
        static let pagerDotActive: Color = Color.primary.opacity(0.75)
        static let sheetWidth: CGFloat = 300
        static let liveGroupSheetWidth: CGFloat = 780
        static let liveGroupSheetHeight: CGFloat = 560
        static let liveGroupPreviewWidth: CGFloat = 280
    }

    /// XF-T32 W2/W3 — custom-property colours (Tilde's 7: Gray Red Orange Yellow Green Blue Purple, system tints so
    /// light/dark follow the OS). Chip = tint at `chipFill` opacity behind tint text (Tilde: pale pill, bold tint text).
    enum PropertyTint {
        static let chipFill: Double = 0.18
        static func color(_ tint: PropertyColor) -> Color {
            switch tint {
            case .gray: return Color(nsColor: .systemGray)
            case .red: return Color(nsColor: .systemRed)
            case .orange: return Color(nsColor: .systemOrange)
            case .yellow: return Color(nsColor: .systemYellow)
            case .green: return Color(nsColor: .systemGreen)
            case .blue: return Color(nsColor: .systemBlue)
            case .purple: return Color(nsColor: .systemPurple)
            }
        }
        /// Chip background: the tint at `chipFill` opacity.
        static func chipBackground(_ tint: PropertyColor) -> Color { color(tint).opacity(chipFill) }
    }

    /// Motion. Two curves only: surfaces that expand (notch, panels) and overlays that appear.
    /// P1 — the notch surface's own palette and motion, measured on the owner's OneNotch screenshots
    /// (pt = px / 2 of its 700 × 745 window at 2×). Layout sizes live in `NotchSurfaceLayout.Metrics`.
    enum Notch {
        /// The page-dots capsule and the toolbar capsule in the band: #181818 on the black body.
        static let capsule = Color(red: 0x18 / 255, green: 0x18 / 255, blue: 0x18 / 255)
        static let dotLit = Color.white
        static let dotDim = Color(red: 0x52 / 255, green: 0x52 / 255, blue: 0x54 / 255)
        static let toolbarIcon = Color(red: 0x6B / 255, green: 0x6B / 255, blue: 0x6E / 255)
        /// Dots capsule 54 × 20 holding up to 3 dots of 5.5 pt, 15 pt apart; search circle 24; toolbar 63 × 22.
        static let dotsCapsuleHeight: CGFloat = 20
        static let dotSize: CGFloat = 5.5
        static let dotPitch: CGFloat = 15
        static let searchDiameter: CGFloat = 24
        static let toolbarHeight: CGFloat = 22
        static let toolbarIconPitch: CGFloat = 19
        /// The Now Playing progress track (#818184 measured) and a card's hairline.
        static let progressTrack = Color(red: 0x81 / 255, green: 0x81 / 255, blue: 0x84 / 255).opacity(0.45)
        static let cardStroke = Color.white.opacity(0.10)
        /// Opening and closing have distinct timing from switching pages within the shell.
        static let open = Animation.spring(response: 0.24, dampingFraction: 0.82)
        static let close = Animation.spring(response: 0.18, dampingFraction: 0.94)
        static let pageFade = Animation.easeInOut(duration: 0.12)
        static let tabTransition = Animation.easeInOut(duration: 0.19)
        static let tabResize = Animation.smooth(duration: 0.21, extraBounce: 0)
        /// A live notice (volume, brightness, Caps Lock…) is feedback for a key the user JUST pressed: it must be
        /// readable at once, so it grows faster than the hub and does not overshoot. With `open` (0.36, overshoot) the
        /// strip was still growing a third of a second after the first press — the "khựng" the owner reported.
        static let activity = Animation.spring(response: 0.2, dampingFraction: 0.92)
        /// The level bar follows each 1/16 step quickly enough to keep up with key repeat (~80 ms apart).
        static let level = Animation.easeOut(duration: 0.12)
    }

    /// P3 (2026-10-13) — the settings window shell, measured on OneNotch's settings screenshots (870×712 pt @2x,
    /// `scratchpad/uiux2/spec/report-settings.md`). Geometry is copied; colours are NOT copied as hex — each one is the
    /// system colour (or `primary` at an opacity) that renders the measured light-mode value on a white page, so dark
    /// mode keeps working from the OS like every other token here.
    enum Settings {
        /// Fixed, never a range (the "sidebar width jumped" bug).
        static let sidebarWidth: CGFloat = 236
        /// Readable content column cap so labels and trailing controls stay visually connected on wide windows.
        static let maxContentWidth: CGFloat = 760
        /// Coloured icon tile behind every sidebar row: 22×22, corner 6, white glyph.
        static let tileSize: CGFloat = 22
        static let tileRadius: CGFloat = 6
        static let tileGlyph = SwiftUI.Font.system(size: 12, weight: .semibold)
        static let sidebarRow = SwiftUI.Font.system(size: 13)
        /// Sidebar group label — 11 pt semibold secondary.
        static let sidebarHeader = SwiftUI.Font.system(size: 11, weight: .semibold)
        /// Page header bar: 56 tall, title 20 pt semibold, hairline under it.
        static let headerHeight: CGFloat = 56
        static let headerTitle = SwiftUI.Font.system(size: 20, weight: .semibold)
        /// Hairline separator inside cards and under the page header.
        static let hairline = Color.primary.opacity(0.08)
        /// Section title above a card — 13 pt semibold.
        static let sectionTitle = SwiftUI.Font.system(size: 13, weight: .semibold)
        /// Elevated grouped card surface over the settings canvas (clean contrast in both Light and Dark).
        static let cardFill = Color(nsColor: NSColor(name: "XFinderSettingsCard") { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.controlBackgroundColor
        })
        /// Crisp 1 px adaptive border framing each grouped settings card.
        static let cardStroke = Color(nsColor: NSColor(name: "XFinderSettingsCardStroke") { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.black.withAlphaComponent(0.07)
        })
        static let cardRadius: CGFloat = 12
        /// Inside a card: clean 16 pt horizontal inset on the 4pt scale.
        static let cardInset: CGFloat = 16
        /// Comfortable one-line row height; rows with subtitles grow naturally.
        static let rowMinHeight: CGFloat = 36
        static let rowVerticalPadding: CGFloat = 8
        /// Gap between two sections (title + card), aligned to 4pt scale.
        static let sectionGap: CGFloat = 24
        /// Subtle canvas behind elevated grouped cards (Obsidian #09090B in Dark mode so Unified Settings
        /// merges seamlessly inside Dynamic Island; native windowBackgroundColor in Light mode).
        static let contentBackground = Color(nsColor: NSColor(name: "XFinderSettingsCanvas") { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 0.035, green: 0.035, blue: 0.043, alpha: 1.0)
                : NSColor.windowBackgroundColor
        })
        /// A keyboard shortcut drawn as a keycap ("⌘⇧V").
        static let keycap = SwiftUI.Font.system(size: 12, weight: .medium, design: .rounded)
    }

    enum Motion {
        /// Notch / edge panel expand-collapse. `response 0.32, damping 0.82` reads as elastic, not snappy.
        static let surface = Animation.spring(response: 0.32, dampingFraction: 0.82)
        /// Switcher / HUD appearance. One token replaces the 0.18 s literals.
        static let overlayIn: TimeInterval = 0.16
    }

    /// XF-T30 W6 — how a file pending a Windows-style ⌘X cut is drawn (Finder/Explorer fade it).
    enum Emphasis {
        static let cutItemAlpha: CGFloat = 0.45
    }
}
