import XCTest
import Foundation
import CoreGraphics

final class NotchSurfaceLayoutTests: XCTestCase {
    func testSettingsUsesTallerPanelWithTheSelectedDisplayWidth() throws {
        let notch = CGRect(x: 400, y: 700, width: 180, height: 32)
        let regular = NotchSurfaceLayout.Metrics.standard
        let large = regular.resized(.large)
        let normalSize = try XCTUnwrap(NotchSurfaceLayout.size(for: .expanded(.aiUsage), anchor: .notch,
                                                              itemCount: 0, notch: notch, metrics: regular))
        let settingsSize = try XCTUnwrap(NotchSurfaceLayout.size(for: .expanded(.aiUsage), anchor: .notch,
                                                                itemCount: 0, notch: notch, settingsPresented: true, metrics: large))
        XCTAssertEqual(settingsSize.height - normalSize.height, large.settingsExtraHeight)
        XCTAssertEqual(settingsSize.width - normalSize.width,
                       (large.settingsWidth - regular.wideWidth))
        XCTAssertEqual(NotchSurfaceLayout.panelSize(notch: notch, settingsPresented: true, metrics: large),
                       settingsSize)
    }

    func testUnifiedSettingsClampingAndRightWingNotchClearance() {
        let m = NotchSurfaceLayout.Metrics.standard
        // 16" MBP keeps the full 540pt unified settings body height.
        XCTAssertEqual(
            NotchSurfaceLayout.clampedSettingsBodyHeight(screenHeight: 1117, visibleHeight: 1015, topClearance: 36, metrics: m),
            540
        )
        // Compact scaled display (640pt tall, 540pt visible) clamps cleanly above the Dock.
        let compactHeight = NotchSurfaceLayout.clampedSettingsBodyHeight(screenHeight: 640, visibleHeight: 540, topClearance: 36, metrics: m)
        XCTAssertLessThan(compactHeight, 540)
        XCTAssertGreaterThanOrEqual(compactHeight, 280)

        // Regular MBP (760pt body, 185pt camera notch) gives 271.5pt right wing -> fits full Edit/Done pill + CPU/RAM/Battery %.
        let mbpWing = NotchSurfaceLayout.headerWingWidth(bodyWidth: m.wideWidth, notchWidth: 185, horizontalPadding: 16)
        XCTAssertEqual(mbpWing, 271.5, accuracy: 0.01)
        XCTAssertTrue(NotchSurfaceLayout.rightWingFitsEditLabel(wingWidth: mbpWing))

        // Small scale (712pt body, 200pt camera notch) gives 240pt right wing -> collapses Edit/Done to icon-only to avoid camera clipping.
        let smallWing = NotchSurfaceLayout.headerWingWidth(bodyWidth: m.resized(.small).wideWidth, notchWidth: 200, horizontalPadding: 16)
        XCTAssertEqual(smallWing, 240, accuracy: 0.01)
        XCTAssertFalse(NotchSurfaceLayout.rightWingFitsEditLabel(wingWidth: smallWing))
    }
    typealias L = NotchSurfaceLayout
    typealias S = NotchSurfaceMachine.State
    // This MacBook Pro, measured: 1728×1117 screen, aux areas 771.5 wide × 32 tall ⇒ notch 185×32.
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let visible = CGRect(x: 0, y: 70, width: 1728, height: 1015)   // menu bar 32, Dock 70
    let auxL = CGRect(x: 0, y: 1085, width: 771.5, height: 32)
    let auxR = CGRect(x: 956.5, y: 1085, width: 771.5, height: 32)
    let external = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
    var notch: CGRect { L.notch(screen: screen, auxLeft: auxL, auxRight: auxR) }

    func testRealNotchComesFromTheAuxiliaryAreas() {
        XCTAssertEqual(notch, CGRect(x: 771.5, y: 1085, width: 185, height: 32))
    }

    func testNotchlessScreenGetsAZeroHeightStandInAtTheTopCentre() {
        let n = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        XCTAssertEqual(n.height, 0); XCTAssertEqual(n.midX, external.midX); XCTAssertEqual(n.minY, external.maxY)
    }

    func testNotchFramesAreGluedToTheTopAndCentredOnTheNotch() {
        for state in [S.peek, .expanded(.files), .collapsed] {
            guard let f = L.frame(for: state, anchor: .notch, itemCount: 3, notch: notch, screen: screen,
                                  visible: visible, pointer: .zero) else { return XCTFail("\(state) drew nothing") }
            XCTAssertEqual(f.maxY, screen.maxY, "\(state)")
            XCTAssertEqual(f.midX, notch.midX, accuracy: 0.001, "\(state)")
            XCTAssertGreaterThanOrEqual(f.width, notch.width, "\(state) must at least cover the notch")
            if state == .collapsed {
                XCTAssertEqual(f.height, notch.height, "P1: collapsed is notch-high, visible through its wings")
                XCTAssertGreaterThan(f.width, notch.width, "collapsed must reach past the notch or it is invisible")
            } else {
                XCTAssertGreaterThan(f.height, notch.height, "\(state) must reach below the notch or it is invisible")
            }
        }
    }

    /// BuildNotch unified expanded shell geometry:
    /// - WIDE 760: 798 × 292 notched / 798 × 290 notchless (224pt body + 28pt bottom hint bar + 4pt slack = 256pt drop).
    func testPagesUseTheTwoMeasuredBodiesPlusTheFlares() {
        let fl = 2 * L.Metrics.standard.topFillet
        XCTAssertEqual(fl, 38, "top edge flares 19pt each side")
        let files = L.size(for: .expanded(.files), anchor: .notch, itemCount: 1, notch: notch)!
        let player = L.size(for: .expanded(.nowPlaying), anchor: .notch, itemCount: 1, notch: notch)!
        let clip = L.size(for: .expanded(.clipboard), anchor: .notch, itemCount: 1, notch: notch)!
        let agents = L.size(for: .expanded(.agents), anchor: .notch, itemCount: 1, notch: notch)!
        let cal = L.size(for: .expanded(.calendar), anchor: .notch, itemCount: 1, notch: notch)!
        let timer = L.size(for: .expanded(.timer), anchor: .notch, itemCount: 1, notch: notch)!
        let usage = L.size(for: .expanded(.aiUsage), anchor: .notch, itemCount: 1, notch: notch)!
        XCTAssertEqual(clip, CGSize(width: 760 + fl, height: 292), "Clipboard: 798 × 292 BuildNotch wide shell")
        XCTAssertEqual(player, clip, "Now Playing uses unified wide 798 × 292 shell to prevent width jump")
        XCTAssertEqual(cal, clip, "Calendar uses unified wide 798 × 292 shell to prevent width jump")
        XCTAssertEqual(timer, clip, "Timer uses unified wide 798 × 292 shell to prevent width jump")
        XCTAssertEqual(files, clip, "Khay uses the wide 798 × 292 shell")
        XCTAssertEqual(agents, clip, "Agents shares the wide 798 × 292 shell")
        XCTAssertEqual(usage, clip, "AI Usage shares the wide 798 × 292 shell")
        let plain = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        XCTAssertEqual(L.size(for: .expanded(.files), anchor: .notch, itemCount: 1, notch: plain),
                       CGSize(width: 798, height: 290), "notchless display uses 34pt plain top header + 256pt drop = 290pt")
        XCTAssertEqual(L.size(for: .expanded(.nowPlaying), anchor: .notch, itemCount: 1, notch: plain),
                       CGSize(width: 798, height: 290), "notchless unified wide shell is 798 × 290")
        let pointerClip = L.size(for: .expanded(.clipboard), anchor: .pointer, itemCount: 1, notch: notch)!
        XCTAssertEqual(pointerClip, CGSize(width: 760, height: 292), "a pointer tray has no top edge to flare into, but keeps the shell")
        let f = L.frame(for: .expanded(.clipboard), anchor: .notch, itemCount: 1, notch: notch, screen: screen, visible: visible, pointer: .zero)!
        XCTAssertEqual(f.midX, notch.midX, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(f.minX, 0); XCTAssertLessThanOrEqual(f.maxX, screen.width)
    }

    /// P1: the collapsed surface is exactly as tall as the notch (nothing hangs over the title bars below it) and
    /// widens sideways — a wing each side, the fuller side setting both so the camera stays centred.
    /// Each page's internal content budget stays exact and fits inside `expandedBodyHeight` (`224pt`),
    /// which together with `bottomNavHeight` (`28pt`) + `shellBodySlack` (`4pt`) fills `256pt`.
    func testPageBudgetsFillTheirBodiesExactly() {
        let m = L.Metrics.standard
        XCTAssertEqual(m.clipboardTopInset + m.chipRowHeight + m.chipToDeckGap + m.clipCardHeight + m.clipboardBottomInset,
                       m.contentBudget(for: .clipboard), accuracy: 0.001, "clipboard: chip row + card row fill the content budget")
        XCTAssertEqual(m.pageTopInset + m.artworkSide + m.artworkToProgressGap + m.progressAreaHeight + m.pageBottomInset,
                       m.contentBudget(for: .nowPlaying), accuracy: 0.001, "now playing: artwork row + progress fill the content budget")
        // Roughly four cards show across the 760-pt wide body.
        let visible = (m.wideWidth - 2 * 14 + m.clipCardGap) / (m.clipCardWidth + m.clipCardGap)
        XCTAssertGreaterThan(visible, 3.8); XCTAssertLessThan(visible, 4.4)
        // P2 pages: Agents (wide), and the three tools (one height).
        XCTAssertEqual(m.pageTopInset + m.agentsHeaderHeight + m.agentsHeaderGap + 2 * m.agentRowHeight + m.agentRowGap
                       + m.pageBottomInset, m.contentBudget(for: .agents), accuracy: 0.001, "agents: header + two rows")
        XCTAssertEqual(m.pageTopInset + m.usageHeaderHeight + m.usageHeaderGap + m.usageColumnsHeight + m.pageBottomInset,
                       m.contentBudget(for: .aiUsage), accuracy: 0.001, "AI usage: header + columns")
        XCTAssertEqual(m.pageTopInset + m.calendarHeaderHeight + m.calendarHeaderGap + m.calendarStripHeight
                       + m.calendarStripGap + m.calendarListHeight + m.pageBottomInset,
                       m.contentBudget(for: .calendar), accuracy: 0.001, "calendar: header + strip + list")
        XCTAssertEqual(m.pageTopInset + m.timerTitleHeight + m.timerTitleGap + m.timerTimeHeight + m.timerTimeGap
                       + m.timerRulerHeight + m.timerRulerGap + m.timerControlsHeight + m.pageBottomInset,
                       m.contentBudget(for: .timer), accuracy: 0.001, "timer: title + time + ruler + controls")
        XCTAssertEqual(m.expandedBodyHeight + m.bottomNavHeight + m.shellBodySlack, m.toolDrop, accuracy: 0.001)
        for page in NotchSurfaceMachine.Page.allCases {
            XCTAssertLessThanOrEqual(m.contentBudget(for: page), m.expandedBodyHeight, "\(page) fits inside middle body container")
            XCTAssertEqual(m.expandedDrop(for: page), 256, accuracy: 0.001)
        }
        XCTAssertTrue(L.Metrics.isWide(.files))
        XCTAssertTrue(L.Metrics.isWide(.aiUsage))
        XCTAssertTrue(L.Metrics.isWide(.timer))
        XCTAssertTrue(L.Metrics.isWide(.calendar))
    }

    /// P2 review: three tools + a separate ✕ needed 93 pt in a narrow page's 86.5-pt right wing. Every page, every tool and
    /// every dot page at once must fit both wings (the ✕ is the toolbar's last slot; the clipboard's left wing also holds
    /// the 24-pt search circle).
    func testTheBandsCapsulesFitTheirWings() {
        let m = L.Metrics.standard
        let tools = NotchPages.toolbar(NotchPages.defaultOrder).count
        let dots = NotchPages.dots(NotchPages.defaultOrder).count
        XCTAssertEqual(tools, 3); XCTAssertEqual(dots, 4)
        for page in NotchSurfaceMachine.Page.allCases {
            let wing = L.bandWingWidth(bodyWidth: m.expandedWidth(for: page), notchWidth: notch.width)
            XCTAssertLessThanOrEqual(L.toolbarCapsuleWidth(slots: tools + 1), wing, "\(page): tools + close fit the right wing")
            let left = L.dotsCapsuleWidth(dots: dots) + (page == .clipboard ? 8 + 24 : 0)
            XCTAssertLessThanOrEqual(left, wing, "\(page): the dots (and the search circle) fit the left wing")
        }
        XCTAssertEqual(L.dotsCapsuleWidth(dots: 3), 54, accuracy: 0.001, "OneNotch's measured three-dot capsule")
    }

    func testCollapsedIsNotchHighWithSymmetricWings() {
        let m = L.Metrics.standard
        let one = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, nowPlayingActive: true)!
        XCTAssertEqual(one.height, notch.height, "nothing below the notch")
        XCTAssertEqual(one.width, notch.width + 2 * m.wingMin + 2 * m.collapsedFillet, "one item: the measured 262-pt body")
        XCTAssertEqual(notch.width + 2 * m.wingMin, 262, accuracy: 0.001)
        let busy = L.size(for: .collapsed, anchor: .notch, itemCount: 3, notch: notch, timerActive: true,
                          nowPlayingActive: true, agentActive: true)!
        XCTAssertGreaterThan(busy.width, one.width, "more items widen the wings")
        let w = L.wingWidth(left: [.agent, .files], right: [.music, .timer])
        XCTAssertEqual(busy.width, notch.width + 2 * w + 2 * m.collapsedFillet, "both wings take the fuller side's width")
        XCTAssertEqual(L.wingWidth(left: [], right: []), 0)
        // The wings follow the FULLER side, whichever it is: a track + a countdown with nothing on the left must still
        // widen BOTH wings, or the camera would sit off-centre in the shape (mutation M44).
        let rightHeavy = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, timerActive: true,
                                nowPlayingActive: true)!
        let rw = L.sideWidth([.music, .timer]) + m.wingInset
        XCTAssertGreaterThan(rw, m.wingMin)
        XCTAssertEqual(rightHeavy.width, notch.width + 2 * rw + 2 * m.collapsedFillet, accuracy: 0.001)
        let sides = L.wingItems(itemCount: 2, timerActive: true, nowPlayingActive: true, agentActive: true)
        XCTAssertEqual(sides.left, [.agent, .files]); XCTAssertEqual(sides.right, [.music, .timer])
    }

    /// Volume / brightness wear the collapsed wings' shape: notch-high, symmetric, no strip below the notch.
    func testKeyFeedbackIsDrawnInTheWingsShapeNotAsAStrip() {
        let m = L.Metrics.standard
        let hud = L.size(for: .activity, anchor: .notch, itemCount: 0, notch: notch, compactActivity: true)!
        XCTAssertEqual(hud.height, notch.height, "nothing below the notch")
        XCTAssertEqual(hud.width, notch.width + 2 * m.hudWing + 2 * m.collapsedFillet, accuracy: 0.001)
        let strip = L.size(for: .activity, anchor: .notch, itemCount: 0, notch: notch)!
        XCTAssertGreaterThan(strip.height, notch.height, "an ordinary notice keeps its strip")
        XCTAssertLessThan(hud.width, strip.width)
        XCTAssertGreaterThanOrEqual(m.hudWing, m.wingEdgePadding + m.hudBarWidth, "the bar fits its wing")
        let v = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        let pill = L.size(for: .activity, anchor: .notch, itemCount: 0, notch: v, pillOnPlainScreens: false, compactActivity: true)
        XCTAssertEqual(pill?.height, m.pillHeight, "a plain screen gets the pill — even with the pill switch off (the key was swallowed)")
        let frame = L.frame(for: .activity, anchor: .notch, itemCount: 0, notch: notch, screen: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                            visible: CGRect(x: 0, y: 0, width: 1728, height: 1084), pointer: .zero, compactActivity: true)!
        XCTAssertEqual(frame.maxY, notch.maxY, accuracy: 0.001, "glued to the top edge like the wings")
        XCTAssertEqual(frame.midX, notch.midX, accuracy: 0.001, "centred on the camera")
        XCTAssertEqual(frame.height, notch.height, accuracy: 0.001, "the frame follows the compact size (mutation M64: it used the strip)")
    }

    func testSizesGrowBadgeToPeekToExpanded() {
        let b = L.size(for: .collapsed, anchor: .notch, itemCount: 1, notch: notch)!
        let p = L.size(for: .peek, anchor: .notch, itemCount: 1, notch: notch)!
        let e = L.size(for: .expanded(.files), anchor: .notch, itemCount: 1, notch: notch)!
        XCTAssertLessThan(b.width, p.width); XCTAssertLessThan(p.width, e.width)
        XCTAssertLessThan(b.height, p.height); XCTAssertLessThan(p.height, e.height)
    }

    func testCollapsedDrawsNothingWithoutFilesAndAPillOnlyWhenAllowed() {
        XCTAssertNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch), "no files ⇒ no badge")
        let v = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        XCTAssertNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: v), "nothing held ⇒ no pill either")
        let pill = L.size(for: .collapsed, anchor: .notch, itemCount: 5, notch: v)
        XCTAssertEqual(pill, CGSize(width: L.Metrics.standard.pillWidth, height: L.Metrics.standard.pillHeight), "one item fits the 120-pt pill")
        let wide = L.size(for: .collapsed, anchor: .notch, itemCount: 5, notch: v, timerActive: true, nowPlayingActive: true, agentActive: true)!
        XCTAssertGreaterThanOrEqual(wide.width, L.sideWidth([.agent, .files]) + L.sideWidth([.music, .timer]),
                                    "the pill widens only when its content runs out of room")
        XCTAssertEqual(wide.height, L.Metrics.standard.pillHeight)
        XCTAssertNil(L.size(for: .collapsed, anchor: .notch, itemCount: 5, notch: v, pillOnPlainScreens: false), "the pill is a switch")
        XCTAssertNotNil(L.size(for: .peek, anchor: .notch, itemCount: 5, notch: v))
    }

    /// B7: on a plain screen every state hangs from the bottom of the menu bar, never over it.
    /// D0c (user, after the OneNotch reference): a screen without a notch gets a VIRTUAL one — every state is
    /// flush with the top edge, centred, exactly as at a real notch. B7's "hang under the menu bar" is withdrawn.
    func testPlainScreenSurfacesHangFromTheTopEdgeLikeAVirtualNotch() {
        let ext = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
        let extVisible = CGRect(x: 1728, y: 0, width: 2560, height: 1440 - 24)   // 24 pt menu bar, no Dock
        let v = L.notch(screen: ext, auxLeft: nil, auxRight: nil)
        for state in [S.collapsed, .peek, .expanded(.files), .expanded(.clipboard)] {
            guard let f = L.frame(for: state, anchor: .notch, itemCount: 2, notch: v, screen: ext, visible: extVisible, pointer: .zero)
            else { return XCTFail("\(state) drew nothing") }
            XCTAssertEqual(f.maxY, ext.maxY, accuracy: 0.001, "\(state) is flush with the top edge, over the menu bar's centre")
            XCTAssertEqual(f.midX, ext.midX, accuracy: 0.001)
            XCTAssertLessThanOrEqual(f.maxX, ext.maxX); XCTAssertGreaterThanOrEqual(f.minX, ext.minX)
        }
        let pill = L.pillRect(notch: v, visible: extVisible)
        XCTAssertEqual(pill, L.frame(for: .collapsed, anchor: .notch, itemCount: 2, notch: v, screen: ext, visible: extVisible, pointer: .zero),
                       "one item: the pill is exactly its default size")
        XCTAssertEqual(pill.maxY, ext.maxY, "the pill IS the virtual notch")
        // A real notch is unchanged: glued to the screen top.
        let f = L.frame(for: .collapsed, anchor: .notch, itemCount: 2, notch: notch, screen: screen, visible: visible, pointer: .zero)!
        XCTAssertEqual(f.maxY, screen.maxY)
    }

    func testPointerTraySitsUnderThePointerInsideTheVisibleFrame() {
        let p = CGPoint(x: 900, y: 600)
        let f = L.frame(for: .expanded(.files), anchor: .pointer, itemCount: 0, notch: notch, screen: screen,
                        visible: visible, pointer: p)!
        XCTAssertEqual(f.midX, p.x, accuracy: 0.001)
        XCTAssertEqual(f.maxY, p.y - L.Metrics.standard.pointerGap, accuracy: 0.001, "the tray hangs just below the hand")
        // Near the top-left corner it must be clamped into the visible frame, not under the menu bar.
        let c = L.frame(for: .expanded(.files), anchor: .pointer, itemCount: 0, notch: notch, screen: screen,
                        visible: visible, pointer: CGPoint(x: 5, y: 1110))!
        XCTAssertTrue(visible.contains(c), "\(c) escaped the visible frame \(visible)")
    }

    func testExpandedNeverExceedsTheScreenWidth() {
        let tiny = CGRect(x: 0, y: 0, width: 300, height: 260)
        let n = L.notch(screen: tiny, auxLeft: nil, auxRight: nil)
        let f = L.frame(for: .expanded(.files), anchor: .notch, itemCount: 0, notch: n, screen: tiny, visible: tiny, pointer: .zero)!
        XCTAssertLessThanOrEqual(f.width, tiny.width); XCTAssertGreaterThanOrEqual(f.minX, tiny.minX)
    }

    /// The strip under the notch is the centre of every window's title bar, so the hover zone NEVER reaches below
    /// the notch (P1: the wings sit beside the camera, in the menu-bar strip). It is the collapsed shape as drawn
    /// while something sits in the wings, else the bare notch.
    func testHoverZoneIsTheDrawnWingsAndNeverReachesBelowTheNotch() {
        let empty = L.hoverZone(notch: notch, screen: screen, itemCount: 0)
        XCTAssertEqual(empty, notch)
        let held = L.hoverZone(notch: notch, screen: screen, itemCount: 2, agentActive: true)
        let drawn = L.size(for: .collapsed, anchor: .notch, itemCount: 2, notch: notch, agentActive: true)!
        XCTAssertEqual(held.maxY, screen.maxY)
        XCTAssertEqual(held.minY, notch.minY, "never the title-bar strip below the notch")
        XCTAssertEqual(held.width, drawn.width, "resting on a wing counts")
        XCTAssertEqual(held.midX, notch.midX, accuracy: 0.001)
        let v = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        let zv = L.hoverZone(notch: v, screen: external, itemCount: 2)
        XCTAssertEqual(zv.height, 8); XCTAssertEqual(zv.maxY, external.maxY, "no pill shown ⇒ the bare strip in the menu bar")
        let extVisible = CGRect(x: external.minX, y: 0, width: external.width, height: external.height - 24)
        let zp = L.hoverZone(notch: v, screen: external, itemCount: 2, visible: extVisible, pillShown: true)
        XCTAssertEqual(zp, L.pillRect(notch: v, visible: extVisible))
        XCTAssertEqual(zp.maxY, external.maxY, "the pill zone sits at the top edge like a notch")
        XCTAssertEqual(zp.height, L.Metrics.standard.pillHeight)
        let zw = L.hoverZone(notch: v, screen: external, itemCount: 2, nowPlayingActive: true, timerActive: true,
                             agentActive: true, visible: extVisible, pillShown: true)
        XCTAssertGreaterThan(zw.width, zp.width, "a widened pill is hovered over its whole width")
    }

    func testDragZoneIsWiderAndDeeperThanTheNotchAndTouchesTheTop() {
        let z = L.dragZone(notch: notch, screen: screen)
        XCTAssertTrue(z.contains(CGPoint(x: notch.midX, y: screen.maxY - 1)))
        XCTAssertGreaterThan(z.width, notch.width)
        XCTAssertGreaterThanOrEqual(z.height, notch.height)
        XCTAssertEqual(z.maxY, screen.maxY)
        XCTAssertFalse(z.contains(CGPoint(x: notch.midX, y: screen.midY)), "the middle of the screen is not the notch")
        let v = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        let zv = L.dragZone(notch: v, screen: external)
        XCTAssertGreaterThan(zv.height, 0, "a notch-less screen still gets a reachable target")
    }

    /// B4b: a running countdown shows the badge even with no files held — on a real notch only.
    func testTheBadgeAlsoShowsForARunningTimer() {
        XCTAssertNotNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, timerActive: true))
        XCTAssertNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, timerActive: false))
        let v = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        XCTAssertNotNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: v, timerActive: true),
                        "B7: on a notch-less screen the timer shows in the pill")
        XCTAssertNil(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: v, timerActive: true, pillOnPlainScreens: false))
    }

    /// N1 (2026-10-13, after OneNotch's one fixed 700×745 window): every notch-anchored state — badge, peek with
    /// files or a track, activity strip, every hub page, with or without a timer — fits inside the ONE fixed
    /// panel, which is centred on the notch, glued to the top edge and never wider than the screen. That is
    /// what lets a state change skip `setFrame` entirely. Checked on the notched screen AND a plain one.
    func testEveryNotchAnchoredStateFitsInsideTheFixedPanel() {
        let plain = L.notch(screen: external, auxLeft: nil, auxRight: nil)
        let externalVisible = CGRect(x: external.minX, y: external.minY + 70, width: external.width, height: external.height - 102)
        let states: [S] = [.collapsed, .peek, .activity, .expanded(.files), .expanded(.clipboard), .expanded(.nowPlaying),
                           .expanded(.agents), .expanded(.calendar), .expanded(.timer), .expanded(.aiUsage)]
        for (scr, vis, n) in [(screen, visible, notch), (external, externalVisible, plain)] {
            let panel = L.panelFrame(notch: n, screen: scr)
            XCTAssertEqual(panel.maxY, scr.maxY, accuracy: 0.001)
            XCTAssertEqual(panel.midX, n.midX, accuracy: 0.001)
            XCTAssertLessThanOrEqual(panel.width, scr.width)
            var drawn = 0
            for state in states { for items in [0, 3] { for np in [false, true] { for timer in [false, true] { for agent in [false, true] {
                guard let f = L.frame(for: state, anchor: .notch, itemCount: items, notch: n, screen: scr, visible: vis,
                                      pointer: .zero, timerActive: timer, nowPlayingActive: np, agentActive: agent) else { continue }
                drawn += 1
                XCTAssertTrue(panel.insetBy(dx: -0.001, dy: -0.001).contains(f),
                              "\(state) items \(items) track \(np) timer \(timer) agent \(agent): \(f) is not inside the fixed panel \(panel)")
            } } } } }
            XCTAssertGreaterThan(drawn, 20, "the walk must actually draw states, or the test proves nothing")
        }
    }

    /// The fixed panel is as wide as the widest state (the wide hub plus its two flares) and as tall as the deepest
    /// page (the calendar view) — nothing more, so the transparent remainder stays small.
    func testTheFixedPanelIsExactlyTheUnionOfTheStates() {
        let m = L.Metrics.standard
        let size = L.panelSize(notch: notch)
        XCTAssertEqual(size.width, m.wideWidth + 2 * m.topFillet)
        XCTAssertEqual(size.height, max(notch.height, m.bandHeight) + m.toolDrop)
        XCTAssertEqual(size, CGSize(width: 798, height: 292), "BuildNotch panel union: 798 × 292")
    }

    /// P8: the activity grid sits first on the RIGHT wing only while an agent is busy, and widens the notch evenly.
    func testTheActivityGridJoinsTheRightWingOnlyWhileAnAgentIsBusy() {
        let idle = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: true, agentActive: true, agentBusy: false)
        XCTAssertEqual(idle.left, [.agent]); XCTAssertEqual(idle.right, [.music])
        let busy = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: true, agentActive: true, agentBusy: true)
        XCTAssertEqual(busy.right, [.agentActivity, .music])
        XCTAssertEqual(L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: false, agentActive: false, agentBusy: true).right, [],
                       "no agent ⇒ no grid, whatever the busy flag says")
        let notch = CGRect(x: 0, y: 0, width: 185, height: 32)
        let a = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, nowPlayingActive: true, agentActive: true, agentBusy: false)!
        let b = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, nowPlayingActive: true, agentActive: true, agentBusy: true)!
        XCTAssertGreaterThan(b.width, a.width, "the grid takes room on the right wing")
        XCTAssertEqual(b.height, notch.height, "the wings never hang below the notch")
    }

    /// Owner 2026-10-14: stacked agent tiles were ugly; one tile, and the session count BESIDE it only when there is one
    /// to show — the wing widens for the number, never for a single session.
    func testOneSessionKeepsTheNarrowWingAndSeveralAddOnlyTheirCount() {
        let one = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: false, agentActive: true, agentCount: 1)
        XCTAssertEqual(one.left, [.agent])
        let six = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: false, agentActive: true, agentCount: 6)
        XCTAssertEqual(six.left, [.agentCounted])
        let notch = CGRect(x: 0, y: 0, width: 185, height: 32)
        let a = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 1)!
        let b = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 6)!
        let c = L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 2)!
        XCTAssertGreaterThanOrEqual(b.width, a.width, "a count may need a little room")
        XCTAssertEqual(b.width, c.width, "the wing does not keep growing with the count — 2 and 6 sessions are the same width")
    }

    func testMultipleDistinctAgentKindsUseMultiSlotAndPreserveAgentEdge() throws {
        let two = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: false, agentActive: true, agentCount: 3, agentKindCount: 2)
        XCTAssertEqual(two.left, [.agentMulti(2)])
        let three = L.wingItems(itemCount: 0, timerActive: false, nowPlayingActive: false, agentActive: true, agentCount: 5, agentKindCount: 3)
        XCTAssertEqual(three.left, [.agentMulti(3)])
        let notch = CGRect(x: 771.5, y: 1085, width: 185, height: 32)
        let s1 = try XCTUnwrap(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 2, agentKindCount: 1))
        let s2 = try XCTUnwrap(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 3, agentKindCount: 2))
        let s3 = try XCTUnwrap(L.size(for: .collapsed, anchor: .notch, itemCount: 0, notch: notch, agentActive: true, agentCount: 5, agentKindCount: 3))
        XCTAssertGreaterThan(s2.width, s1.width)
        XCTAssertGreaterThan(s3.width, s2.width)
        let edge = try XCTUnwrap(L.agentEdgeRect(notch: notch, left: two.left, right: two.right))
        XCTAssertLessThan(edge.maxX, notch.minX)
    }

    /// P10 — the "AI edge": the agent item of the left wing, on a notched screen only.
    func testTheAgentEdgeIsTheAgentItemOfTheLeftWing() throws {
        let notch = CGRect(x: 771.5, y: 1085, width: 185, height: 32)
        let w = L.wingItems(itemCount: 2, timerActive: false, nowPlayingActive: false, agentActive: true, agentCount: 3)
        let edge = try XCTUnwrap(L.agentEdgeRect(notch: notch, left: w.left, right: w.right))
        XCTAssertLessThan(edge.maxX, notch.minX, "entirely in the left wing, never under the camera")
        XCTAssertEqual(edge.height, notch.height)
        let files = L.wingItems(itemCount: 2, timerActive: false, nowPlayingActive: false, agentActive: false)
        XCTAssertNil(L.agentEdgeRect(notch: notch, left: files.left, right: files.right), "no agent ⇒ no edge")
        XCTAssertNil(L.agentEdgeRect(notch: CGRect(x: 800, y: 1117, width: 120, height: 0), left: w.left, right: w.right),
                     "a screen without a notch has no edge")
    }

    func testMayHitCollapsedHoverCoversNotchAndPlainScreensAndRejectsLowerScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let notch = CGRect(x: 771.5, y: 1085, width: 185, height: 32)
        XCTAssertTrue(L.mayHitCollapsedHover(point: CGPoint(x: 860, y: 1100), screen: screen, notch: notch))
        XCTAssertTrue(L.mayHitCollapsedHover(point: CGPoint(x: 10, y: notch.minY), screen: screen, notch: notch))
        XCTAssertFalse(L.mayHitCollapsedHover(point: CGPoint(x: 860, y: notch.minY - 1), screen: screen, notch: notch))
        XCTAssertFalse(L.mayHitCollapsedHover(point: CGPoint(x: 860, y: 500), screen: screen, notch: notch))

        let plainScreen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let virtualNotch = CGRect(x: 900, y: 1080, width: 120, height: 0)
        let pillBottom = plainScreen.maxY - L.Metrics.standard.pillHeight
        XCTAssertTrue(L.mayHitCollapsedHover(point: CGPoint(x: 960, y: 1076), screen: plainScreen, notch: virtualNotch))
        XCTAssertTrue(L.mayHitCollapsedHover(point: CGPoint(x: 960, y: pillBottom), screen: plainScreen, notch: virtualNotch))
        XCTAssertFalse(L.mayHitCollapsedHover(point: CGPoint(x: 960, y: pillBottom - 1), screen: plainScreen, notch: virtualNotch))
    }
}
