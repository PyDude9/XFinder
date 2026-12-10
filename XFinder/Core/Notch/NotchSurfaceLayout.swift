import Foundation

enum NotchDisplayScale: String, CaseIterable, Sendable {
    case small, regular, large

    var widthAdjustment: CGFloat {
        switch self {
        case .small: -48
        case .regular: 0
        case .large: 72
        }
    }
}
import CoreGraphics

/// Pure sizes, frames and trigger zones of the Notch surface, so the controller (window frame and
/// hit-testing) and the SwiftUI root (drawn shape) can never disagree. All rects are AppKit space
/// (origin bottom-left), like `SurfaceGeometry`.
enum NotchSurfaceLayout {

    /// P1 (2026-10-13, measured on the owner's OneNotch screenshots: the collapsed shape is 262 × 32 — exactly
    /// the notch's height, nothing hangs below it — with one icon in each WING beside the camera). What can sit
    /// in a wing: the left one carries agents and held files, the right one the track and a countdown.
    enum WingItem: Equatable, Hashable {
        case agent, files, music, timer, agentActivity, agentCounted
        /// Multiple distinct agent kinds live simultaneously (2 or 3 tiles side-by-side, each with its own status badge).
        case agentMulti(Int)

        var isAgentSlot: Bool {
            switch self {
            case .agent, .agentCounted, .agentMulti: return true
            default: return false
            }
        }
    }

    struct Metrics: Equatable {
        /// Collapsed wings: the narrowest wing (262 = 185 + 2 × 38.5, measured), the gap between its content and
        /// the shape's outer edge, the gap between two items, and each item's slot.
        var wingMin: CGFloat = 38.5
        var wingInset: CGFloat = 14
        var wingSpacing: CGFloat = 6
        /// Gap between a wing's outer edge and its first item (the view pads each wing by this).
        var wingEdgePadding: CGFloat = 9
        func wingItemWidth(_ item: WingItem) -> CGFloat {
            switch item {
            case .agent: return 20
            case .files: return 34      // tray glyph + a two-digit count
            case .music: return 24      // the waveform bars, or an 18-pt artwork thumb (one item ⇒ the measured 38.5 wing)
            case .timer: return 50      // timer glyph + "12:34"
            case .agentCounted: return 32    // the lead agent's tile + the number of live sessions beside it
            case .agentMulti(let kinds): return kinds >= 3 ? 84 : 56
            case .agentActivity: return 18   // the 3×3 activity grid (OneNotch shows one on the right wing while an agent runs)
            }
        }
        /// The collapsed shape flares into the top edge too, but only a little (measured 275 top edge vs 262 body).
        var collapsedFillet: CGFloat = 6.5
        var collapsedFilletDepth: CGFloat = 4
        /// Measured: a circular arc of r ≈ 14.6 fits the collapsed corners (RMSE 0.5 px); continuous 12 matches it.
        var collapsedBottomRadius: CGFloat = 12
        /// Extra width on EACH side of the notch for the peek strip.
        var peekWing: CGFloat = 56
        /// B6: the peek of a playing track (no files held) needs room for title, artist and three controls.
        var nowPlayingPeekWing: CGFloat = 118
        /// Height of the peek strip below the notch.
        var peekDrop: CGFloat = 40
        /// BuildNotch-unified expanded shell geometry (798 × 292 notched / 798 × 290 notchless):
        /// top header (`36pt` notched / `34pt` plain), `224pt` tall Dashboard Card Rail viewport,
        /// and `28pt` minimal Bottom Hint Bar (+`4pt` shell slack = `256pt` drop below header).
        var bandHeight: CGFloat = 36
        var plainHeaderHeight: CGFloat = 34
        var narrowWidth: CGFloat = 460
        var wideWidth: CGFloat = 760
        /// Unified Full Settings drawer inside Dynamic Island: 216pt Obsidian sidebar + ~680pt detail canvas.
        var settingsWidth: CGFloat = 920
        var narrowDrop: CGFloat = 256     // 292 − 36
        var wideDrop: CGFloat = 256       // 292 − 36
        var toolDrop: CGFloat = 256       // 292 − 36
        var expandedBodyHeight: CGFloat = 224
        var settingsBodyHeight: CGFloat = 540
        var bottomNavHeight: CGFloat = 28
        var shellBodySlack: CGFloat = 4

        var settingsExtraHeight: CGFloat { settingsBodyHeight - expandedBodyHeight }

        func resized(_ scale: NotchDisplayScale) -> Metrics {
            var result = self
            result.wideWidth += scale.widthAdjustment
            result.narrowWidth += scale.widthAdjustment / 2
            result.settingsWidth += scale.widthAdjustment
            return result
        }
        /// The expanded shape flares into the top edge: 19 pt each side.
        var topFillet: CGFloat = 19
        var topFilletDepth: CGFloat = 8
        /// Continuous corner radius matching BuildNotch's Obsidian shell.
        var expandedBottomRadius: CGFloat = 24

        /// Unified expanded width across all main Dynamic Island pages so switching between
        /// Home, Dev Tools, File Tray, Clipboard, System, and AI Usage never jumps width.
        static func isWide(_ page: NotchSurfaceMachine.Page) -> Bool {
            true
        }

        /// Internal page content budget inside `expandedBodyHeight` (`224pt`), verified per page by
        /// `NotchSurfaceLayoutTests.testPageBudgetsFillTheirBodiesExactly`.
        func contentBudget(for page: NotchSurfaceMachine.Page) -> CGFloat {
            switch page {
            case .nowPlaying: return 196
            case .files, .clipboard, .agents: return 212
            case .calendar, .timer, .aiUsage: return 224
            }
        }

        /// Page budgets inside the 224-pt BuildNotch viewport:
        /// Clipboard (212): 2 + chip row 26 + 8 + card 168 + 8 = 212.
        var clipboardTopInset: CGFloat = 2
        var chipRowHeight: CGFloat = 26
        var chipToDeckGap: CGFloat = 8
        var clipCardWidth: CGFloat = 174
        var clipCardHeight: CGFloat = 168
        var clipCardGap: CGFloat = 10
        var clipboardBottomInset: CGFloat = 8
        /// Now Playing (196): 6 + artwork 140 + 10 + progress 28 + 12 = 196.
        var pageTopInset: CGFloat = 6
        var pageBottomInset: CGFloat = 12
        var artworkSide: CGFloat = 140
        var artworkToProgressGap: CGFloat = 10
        var progressAreaHeight: CGFloat = 28
        /// Agents (212): 6 + header 22 + 8 + two 78-pt rows 8 apart + 12 = 212.
        var agentsHeaderHeight: CGFloat = 22
        var agentsHeaderGap: CGFloat = 8
        var agentRowHeight: CGFloat = 78
        var agentRowGap: CGFloat = 8
        /// AI usage (224): 6 + header 24 + 8 + detail area 174 + 12 = 224.
        var usageHeaderHeight: CGFloat = 24
        var usageHeaderGap: CGFloat = 8
        var usageColumnsHeight: CGFloat = 174
        /// Calendar (224): 6 + header 28 + 6 + nine-day strip 46 + 8 + list 118 + 12 = 224.
        var calendarHeaderHeight: CGFloat = 28
        var calendarHeaderGap: CGFloat = 6
        var calendarStripHeight: CGFloat = 46
        var calendarStripGap: CGFloat = 8
        var calendarListHeight: CGFloat = 118
        /// Timer (224): 6 + title 20 + 8 + time 68 + 8 + ruler 34 + 12 + controls 56 + 12 = 224.
        var timerTitleHeight: CGFloat = 20
        var timerTitleGap: CGFloat = 8
        var timerTimeHeight: CGFloat = 68
        var timerTimeGap: CGFloat = 8
        var timerRulerHeight: CGFloat = 34
        var timerRulerGap: CGFloat = 12
        var timerControlsHeight: CGFloat = 56
        /// The band's capsules (P2 review: three tools + a separate ✕ needed 93 pt in a narrow page's 86.5-pt right wing).
        /// The ✕ is now the toolbar capsule's last slot; `testTheBandsCapsulesFitTheirWings` keeps both wings honest.
        var bandInset: CGFloat = 12
        var dotPitch: CGFloat = 15
        var dotsCapsulePadding: CGFloat = 4.5
        var toolbarSlot: CGFloat = 19
        var toolbarCapsulePadding: CGFloat = 3

        func expandedWidth(for page: NotchSurfaceMachine.Page) -> CGFloat {
            Self.isWide(page) ? wideWidth : narrowWidth
        }

        /// Height of the body below the band.
        func expandedDrop(for page: NotchSurfaceMachine.Page) -> CGFloat {
            switch page {
            case .files, .clipboard, .agents: return wideDrop
            case .calendar, .timer, .aiUsage: return toolDrop
            case .nowPlaying: return narrowDrop
            }
        }
        /// Live activity strip (B4): extra width each side of the notch, and its depth below it.
        var activityWing: CGFloat = 130
        var activityDrop: CGFloat = 36
        /// Volume / brightness feedback (`compactActivity`): the collapsed wings' own shape — notch-high, glyph on the
        /// left wing, level bar on the right — instead of a strip below the notch (owner, 2026-10-19: the strip read as
        /// a separate HUD pasted on). Each wing: 9 edge padding + a 44-pt bar + room to the camera.
        var hudWing: CGFloat = 64
        var hudBarWidth: CGFloat = 44
        /// Stand-in notch width on a screen without one (external display / iMac).
        var virtualNotchWidth: CGFloat = 185
        /// A screen without a notch: the collapsed state is a pill at the top edge (the virtual notch, D0c). OneNotch's
        /// own default on this Mac's external display: 120 pt wide, ~24 pt tall, widening only when its content needs it.
        var pillWidth: CGFloat = 120
        var pillHeight: CGFloat = 24
        /// The drag zone reaches this far beyond each side of the notch, and this far below the top edge,
        /// so a file drag does not have to land on the notch to the pixel.
        var dragMargin: CGFloat = 96
        var dragDepth: CGFloat = 64
        /// A shaken-open tray sits this far below the pointer, as the old ShakePin tray did.
        var pointerGap: CGFloat = 24
        static let standard = Metrics()
    }

    /// One wing of the expanded band: half of what the body leaves beside the camera, minus the band's inset.
    static func bandWingWidth(bodyWidth: CGFloat, notchWidth: CGFloat, metrics m: Metrics = .standard) -> CGFloat {
        max(0, (bodyWidth - notchWidth) / 2 - m.bandInset)
    }

    /// 15 n + 9: 54 pt for three dots, as measured on OneNotch.
    static func dotsCapsuleWidth(dots: Int, metrics m: Metrics = .standard) -> CGFloat {
        CGFloat(dots) * m.dotPitch + 2 * m.dotsCapsulePadding
    }

    /// One slot per tool plus the ✕ (always the last slot).
    static func toolbarCapsuleWidth(slots: Int, metrics m: Metrics = .standard) -> CGFloat {
        CGFloat(slots) * m.toolbarSlot + 2 * m.toolbarCapsulePadding
    }

    /// The physical notch, or a zero-height stand-in centred at the top of a screen without one.
    static func notch(screen: CGRect, auxLeft: CGRect?, auxRight: CGRect?,
                      metrics m: Metrics = .standard) -> CGRect {
        if let n = SurfaceGeometry.notchRect(auxLeft: auxLeft, auxRight: auxRight) { return n }
        return CGRect(x: screen.midX - m.virtualNotchWidth / 2, y: screen.maxY, width: m.virtualNotchWidth, height: 0)
    }

    /// What sits in each collapsed wing: agents and held files on the left, the track and a countdown on the right.
    /// `agentBusy`: an agent is thinking, working or waiting — the activity grid sits first on the RIGHT wing, the
    /// agent's own tile on the left (OneNotch, owner's screenshot 2026-10-14: the agent on the left, a dot grid
    /// running on the right).
    static func wingItems(itemCount: Int, timerActive: Bool, nowPlayingActive: Bool,
                          agentActive: Bool, agentBusy: Bool = false, agentCount: Int = 1,
                          agentKindCount: Int = 1) -> (left: [WingItem], right: [WingItem]) {
        var left: [WingItem] = [], right: [WingItem] = []
        if agentActive {
            if agentKindCount >= 2 {
                left.append(.agentMulti(min(agentKindCount, 3)))
            } else {
                left.append(agentCount > 1 ? .agentCounted : .agent)
            }
        }
        if agentActive && agentBusy { right.append(.agentActivity) }
        if itemCount > 0 { left.append(.files) }
        if nowPlayingActive { right.append(.music) }
        if timerActive { right.append(.timer) }
        return (left, right)
    }

    /// P10 — OneNotch's "AI edge" (measured 2026-10-14: "Point at the AI edge of the notch to see what's running right
    /// now", "Open the latest running agent when hovering the AI edge"): the agent item in the collapsed LEFT wing, with
    /// 4 pt of slack each side. nil when the agent is not the left wing's first item or the screen has no notch (the
    /// pill packs both sides together; no edge to point at).
    static func agentEdgeRect(notch: CGRect, left: [WingItem], right: [WingItem], metrics m: Metrics = .standard) -> CGRect? {
        guard notch.height > 0, let first = left.first, first.isAgentSlot else { return nil }
        let wing = wingWidth(left: left, right: right, metrics: m)
        let x = notch.minX - wing + m.wingEdgePadding
        return CGRect(x: x - 4, y: notch.minY, width: m.wingItemWidth(first) + 8, height: notch.height)
    }

    /// Width the items of one side need, edge to edge.
    static func sideWidth(_ items: [WingItem], metrics m: Metrics = .standard) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        return items.map(m.wingItemWidth).reduce(0, +) + m.wingSpacing * CGFloat(items.count - 1)
    }

    /// Both wings are as wide as the fuller side, so the notch stays centred; never narrower than measured.
    static func wingWidth(left: [WingItem], right: [WingItem], metrics m: Metrics = .standard) -> CGFloat {
        guard !(left.isEmpty && right.isEmpty) else { return 0 }
        return max(m.wingMin, max(sideWidth(left, metrics: m), sideWidth(right, metrics: m)) + m.wingInset)
    }

    /// Size of the drawn surface for a state; nil ⇒ nothing is drawn. Collapsed: the notch widened by a wing on
    /// each side and exactly as tall as it (P1), or (`pillOnPlainScreens`) a pill on a screen without a notch.
    static func size(for state: NotchSurfaceMachine.State, anchor: NotchSurfaceMachine.Anchor,
                     itemCount: Int, notch: CGRect, timerActive: Bool = false, nowPlayingActive: Bool = false,
                     agentActive: Bool = false, agentBusy: Bool = false, agentCount: Int = 1, agentKindCount: Int = 1,
                     pillOnPlainScreens: Bool = true,
                     compactActivity: Bool = false, settingsPresented: Bool = false, metrics m: Metrics = .standard) -> CGSize? {
        switch state {
        case .activity where compactActivity:
            // Always drawn, also without the pill switch: the key was swallowed, so this is the only answer.
            if notch.height > 0 { return CGSize(width: notch.width + 2 * m.hudWing + 2 * m.collapsedFillet, height: notch.height) }
            return CGSize(width: max(m.pillWidth, 18 + m.wingSpacing * 2 + m.hudBarWidth + 2 * m.wingInset), height: m.pillHeight)
        case .collapsed:
            let (left, right) = wingItems(itemCount: itemCount, timerActive: timerActive,
                                          nowPlayingActive: nowPlayingActive, agentActive: agentActive, agentBusy: agentBusy,
                                          agentCount: agentCount, agentKindCount: agentKindCount)
            guard !(left.isEmpty && right.isEmpty) else { return nil }
            if notch.height > 0 {
                let wing = wingWidth(left: left, right: right, metrics: m)
                return CGSize(width: notch.width + 2 * wing + 2 * m.collapsedFillet, height: notch.height)
            }
            guard pillOnPlainScreens else { return nil }
            // No camera to keep clear: both sides sit together in the middle of the pill.
            let both = !left.isEmpty && !right.isEmpty
            let content = sideWidth(left, metrics: m) + sideWidth(right, metrics: m) + (both ? 2 * m.wingSpacing : 0)
            return CGSize(width: max(m.pillWidth, content + 2 * m.wingInset), height: m.pillHeight)
        case .peek:
            // Files take precedence in the strip; the wider now-playing strip only when none are held.
            let wing = (itemCount == 0 && nowPlayingActive) ? m.nowPlayingPeekWing : m.peekWing
            return CGSize(width: notch.width + 2 * wing, height: notch.height + m.peekDrop)
        case .activity:
            return CGSize(width: notch.width + 2 * m.activityWing, height: notch.height + m.activityDrop)
        case .expanded(let page) where anchor == .pointer:
            let w = settingsPresented ? m.settingsWidth : m.expandedWidth(for: page)
            return CGSize(width: w, height: m.bandHeight + m.expandedDrop(for: page)
                          + (settingsPresented ? m.settingsExtraHeight : 0))
        case .expanded(let page):
            let topClearance: CGFloat = (notch.height > 0) ? max(notch.height, m.bandHeight) : m.plainHeaderHeight
            let bodyW = settingsPresented ? m.settingsWidth : m.expandedWidth(for: page)
            return CGSize(width: max(bodyW, notch.width) + 2 * m.topFillet,
                          height: topClearance + m.expandedDrop(for: page) + (settingsPresented ? m.settingsExtraHeight : 0))
        }
    }

    /// Window frame for a state; nil ⇒ order the window out. At a real notch: glued to the top of the
    /// screen, centred on the notch. On a screen WITHOUT a notch (B7): the same shapes hang from the
    /// bottom of the menu bar instead — the top edge there is the menu bar, which must stay usable.
    /// At the pointer: centred under the pointer by `pointerGap`, clamped to the VISIBLE frame.
    static func frame(for state: NotchSurfaceMachine.State, anchor: NotchSurfaceMachine.Anchor,
                      itemCount: Int, notch: CGRect, screen: CGRect, visible: CGRect,
                      pointer: CGPoint, timerActive: Bool = false, nowPlayingActive: Bool = false,
                      agentActive: Bool = false, agentBusy: Bool = false, agentCount: Int = 1, agentKindCount: Int = 1,
                      pillOnPlainScreens: Bool = true,
                      compactActivity: Bool = false, settingsPresented: Bool = false, metrics m: Metrics = .standard) -> CGRect? {
        guard let size = size(for: state, anchor: anchor, itemCount: itemCount, notch: notch,
                              timerActive: timerActive, nowPlayingActive: nowPlayingActive, agentActive: agentActive,
                              agentBusy: agentBusy, agentCount: agentCount, agentKindCount: agentKindCount,
                              pillOnPlainScreens: pillOnPlainScreens, compactActivity: compactActivity,
                              settingsPresented: settingsPresented, metrics: m) else { return nil }
        if case .expanded = state, anchor == .pointer {
            let centre = CGPoint(x: pointer.x, y: pointer.y - m.pointerGap - size.height / 2)
            return SurfaceGeometry.frame(size: size, anchor: .pointer(centre), screen: screen, visible: visible)
        }
        if notch.height > 0 { return SurfaceGeometry.expandedNotchFrame(collapsed: notch, size: size, screen: screen) }
        // D0c (user, 2026-10-12, after the OneNotch reference): a screen WITHOUT a notch gets a VIRTUAL one —
        // every state hangs from the top edge over the menu bar's centre, exactly as at a real notch, so the
        // surface looks the same on an external display. (B7 hung it under the menu bar; that is withdrawn.)
        let w = min(size.width, screen.width)
        return SurfaceGeometry.clamp(CGRect(x: notch.midX - w / 2, y: notch.maxY - size.height, width: w, height: size.height), into: screen)
    }

    /// N1 (2026-10-13, after measuring OneNotch: its notch window is ONE fixed 700×745 panel whose frame
    /// never changes while the content animates inside it). The surface at a notch now lives in a fixed
    /// window big enough for EVERY notch-anchored state — collapsed badge, peek, activity strip, every
    /// hub page — centred on the notch and glued to the top edge, so a state change never calls
    /// `setFrame` (the grow / shrink-after-0.32 s / union dance of D0c is gone with it). The transparent
    /// part of the window must let clicks through (measured with `NSWindow.windowNumber(at:)`), and the
    /// drop target / hit-tests use `frame(for:)` of the DRAWN state, never this frame.
    /// Available width on one header wing beside the physical camera notch (`notchWidth`) inside `bodyWidth`.
    /// Used by `NotchSurfaceView` so right-wing controls (`Edit/Done`, `CPU/RAM/Battery %`, `Pin/Settings/Close`)
    /// never spill leftward into the physical hardware notch cutout.
    static func headerWingWidth(bodyWidth: CGFloat, notchWidth: CGFloat, horizontalPadding: CGFloat = 16) -> CGFloat {
        max(56, (bodyWidth - notchWidth - 2 * horizontalPadding) / 2)
    }

    /// True when a notched header right wing has enough horizontal clearance for the full `Edit/Done` text pill
    /// alongside the `CPU% · RAM% · Pin%` telemetry capsule and 3 icon controls (`263 pt` worst-case at 100%).
    static func rightWingFitsEditLabel(wingWidth: CGFloat) -> Bool {
        wingWidth >= 266
    }

    /// Maximum settings body height that keeps the unified Settings drawer cleanly above the Dock with margin.
    static func clampedSettingsBodyHeight(screenHeight: CGFloat, visibleHeight: CGFloat,
                                          topClearance: CGFloat, metrics m: Metrics = .standard) -> CGFloat {
        let maxShellHeight = max(360, min(screenHeight, visibleHeight + topClearance) - 24)
        let chrome = topClearance + m.bottomNavHeight + m.shellBodySlack
        return min(m.settingsBodyHeight, max(280, maxShellHeight - chrome))
    }

    static func panelSize(notch: CGRect, timerActive: Bool = false, settingsPresented: Bool = false, metrics m: Metrics = .standard) -> CGSize {
        let all: [WingItem] = [.agent, .files, .music, .timer]
        let fullWing = wingWidth(left: [.agent, .files], right: [.music, .timer], metrics: m)
        let expandedBodyW = settingsPresented ? m.settingsWidth : max(m.wideWidth, m.narrowWidth)
        let widths: [CGFloat] = [
            max(expandedBodyW, notch.width) + 2 * m.topFillet,                       // every hub page, flares included
            notch.width + 2 * fullWing + 2 * m.collapsedFillet,                      // the fullest collapsed wings
            notch.width + 2 * m.nowPlayingPeekWing, notch.width + 2 * m.activityWing,
            max(m.pillWidth, sideWidth(all, metrics: m) + 2 * m.wingSpacing + 2 * m.wingInset),
        ]
        let drops: [CGFloat] = [m.narrowDrop, m.wideDrop, m.toolDrop, m.peekDrop, m.activityDrop]
        let band = max(notch.height, m.bandHeight)
        let height = band + (drops.max() ?? 0) + (settingsPresented ? m.settingsExtraHeight : 0)
        return CGSize(width: widths.max() ?? 0, height: max(height, m.pillHeight))
    }

    /// The fixed window frame at a notch (real or virtual): `panelSize`, centred on the notch, top glued to
    /// the screen's top edge, never wider than the screen.
    static func panelFrame(notch: CGRect, screen: CGRect, settingsPresented: Bool = false, metrics m: Metrics = .standard) -> CGRect {
        let size = panelSize(notch: notch, settingsPresented: settingsPresented, metrics: m)
        let w = min(size.width, screen.width)
        return SurfaceGeometry.clamp(CGRect(x: notch.midX - w / 2, y: notch.maxY - size.height, width: w, height: size.height), into: screen)
    }

    /// The pill's own rect on a plain screen (what the hover zone becomes while it is shown): at the top edge.
    static func pillRect(notch: CGRect, visible: CGRect, width: CGFloat? = nil, metrics m: Metrics = .standard) -> CGRect {
        let w = width ?? m.pillWidth
        return CGRect(x: notch.midX - w / 2, y: notch.maxY - m.pillHeight, width: w, height: m.pillHeight)
    }

    /// Where the pointer must rest for a hover: the collapsed shape as drawn — the notch plus its wings while
    /// something sits in them (P1: the wings are BESIDE the camera, in the menu-bar strip, never below it), else
    /// the bare notch. Nothing under the notch ever counts: that strip is the centre of every window's title bar,
    /// and grabbing a title bar must never count as hovering the tray. Notch-less screen: the pill while it is
    /// shown, else an 8-pt strip at the top centre.
    static func hoverZone(notch: CGRect, screen: CGRect, itemCount: Int, nowPlayingActive: Bool = false,
                          timerActive: Bool = false, agentActive: Bool = false, agentBusy: Bool = false, agentCount: Int = 1,
                          agentKindCount: Int = 1,
                          visible: CGRect? = nil, pillShown: Bool = false, metrics m: Metrics = .standard) -> CGRect {
        let collapsed = size(for: .collapsed, anchor: .notch, itemCount: itemCount, notch: notch, timerActive: timerActive,
                             nowPlayingActive: nowPlayingActive, agentActive: agentActive, agentBusy: agentBusy,
                             agentCount: agentCount, agentKindCount: agentKindCount, metrics: m)
        guard notch.height > 0 else {
            if pillShown, let visible { return pillRect(notch: notch, visible: visible, width: collapsed?.width, metrics: m) }
            return CGRect(x: notch.minX, y: screen.maxY - 8, width: notch.width, height: 8)
        }
        guard let c = collapsed else { return notch }
        return CGRect(x: notch.midX - c.width / 2, y: notch.minY, width: c.width, height: notch.height)
    }

    /// Cheap vertical pre-filter for `.mouseMoved` ticks when the surface is collapsed.
    /// True whenever `point` is at or above the lowest Y edge any collapsed hover zone or
    /// agent-edge wing can occupy on `screen`, allowing callers to skip projection and layout
    /// work for pointer movement elsewhere on the display.
    static func mayHitCollapsedHover(point: CGPoint, screen: CGRect, notch: CGRect,
                                     metrics m: Metrics = .standard) -> Bool {
        let minY: CGFloat
        if notch.height > 0 {
            minY = min(notch.minY, screen.maxY - max(notch.height, m.pillHeight))
        } else {
            minY = screen.maxY - max(m.pillHeight, 8)
        }
        return point.y >= minY
    }

    /// Where a FILE drag opens the surface: the notch widened by `dragMargin` each side and reaching
    /// `dragDepth` below the top edge (at least the notch's own height).
    static func dragZone(notch: CGRect, screen: CGRect, metrics m: Metrics = .standard) -> CGRect {
        let depth = max(notch.height, m.dragDepth)
        return CGRect(x: notch.minX - m.dragMargin, y: screen.maxY - depth,
                      width: notch.width + 2 * m.dragMargin, height: depth)
    }
}
