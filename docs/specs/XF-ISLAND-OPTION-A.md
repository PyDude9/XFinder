# XF-ISLAND-OPTION-A — Dynamic Island Single-Row Toolbar & Spotlight Tools Directory

- **Status:** Approved Option A (Mốc 1 + Mốc 2)
- **Base Commit:** `2d10898` (`Hand off installed XFinder UI and performance integration`)
- **Worktree / Branch:** `/tmp/xf-ui-ceo` (`agent/bench-ui-ceo`)
- **Authority:** `/Users/wolong/github/XFinder-handoff-local/ui-ux-redesign/XFinder-Gemini-Phuong-An-A.md`, `Reports/ui-ceo-engineer.md` (`8d42c2b`), `XFinder/Core/Notch/NotchDestinationCatalog.swift`

---

## 1. Wireframes (Option A — Narrow `382 pt` & Wide `612 pt`)

### 1.1 Wide (`612 pt`, regular) — Active Tool (AI Usage 4-Provider Context)
```text
┌─ Hạn mức AI ─────────────────────────────────────── [📌] [✕] ┐
│ Quota / Tokens                           Updated 15:30   [⟳] │
│ Claude Code      Codex        Antigravity       Gemini       │
│   [quota / token metrics & provider status — 156 pt body]    │
├──────────────────────────────────────────────────────────────┤
│ [⌂ Tổng quan] [📥] [⏱] [🖥] [📊] [📋]       [⌕ Công cụ] [⚙] │
└──────────────────────────────────────────────────────────────┘
```
- Bottom toolbar (`36 pt` height): single non-scrolling row.
- Left: `Overview` (`.home`, when openable) + up to **5** pinned openable tools (in saved pin order).
- Right: `Tools` (`magnifyingglass` + `Công cụ`, always visible) + `Settings` (`gearshape`, always visible).

### 1.2 Narrow (`382 pt`, regular) — Active Tool & Non-Scrolling Toolbar
```text
┌─ Hạn mức AI ─────────────────── [📌] [✕] ┐
│ Quota / Tokens            15:30      [⟳] │
│ Claude · Codex · Antigravity · Gemini    │
│   [compact provider metrics — 156 pt]    │
├──────────────────────────────────────────┤
│ [⌂] [📥] [⏱] [🖥]             [⌕]  [⚙]  │
└──────────────────────────────────────────┘
```
- Left: `Overview` icon (tooltip + VoiceOver `Tổng quan`) + up to **3** pinned openable tools (icon + tooltip + VoiceOver).
- Overflow pinned tools (slots 4+) stay pinned in `notch.pinnedTools.v1` and remain accessible in Tools → `Đã ghim`.
- Right: `Tools` icon (`magnifyingglass`) + `Settings` icon (`gearshape`) — always visible, zero horizontal scroll.

### 1.3 Tools Directory Open — Empty Query (Browse Mode, 156 pt Body)
```text
┌─ Tất cả mục ─────────────────────────────────────── [📌] [✕] ┐
│ [ ⌕ Tìm kiếm…                                 ] [‹ Quay lại] │
│ ĐÃ GHIM                                                      │
│   ▸ Khay           (F)                            [📌 Bỏ ghim]│
│   ▸ Hẹn giờ        (T)                            [📌 Bỏ ghim]│
│ TỔNG QUAN                                                    │
│   ▸ Tổng quan      (H)                                       │
│ TỆP                                                          │
│   ▸ Khay · Clipboard · Chụp màn hình · Chuyển ảnh · Liên kết │
│ … (vertical scroll through remaining 5 groups + unready)     │
├──────────────────────────────────────────────────────────────┤
│ [⌂ Tổng quan] [📥] [⏱] [🖥] [📊] [📋]     [[⌕ Công cụ]] [⚙] │
└──────────────────────────────────────────────────────────────┘
```

### 1.4 Tools Directory Open — Filtered Query (VI/EN / Diacritic-Insensitive / Shortcut)
```text
┌─ Tất cả mục ─────────────────────────────────────── [📌] [✕] ┐
│ [ ⌕ doi don vi                              ✕ ] [‹ Quay lại] │
│ TIỆN ÍCH                                                     │
│  [▸ Đổi đơn vị    (J)                                [📌] ]  │  ← selected (↑/↓/↵)
├──────────────────────────────────────────────────────────────┤
│ [⌂ Tổng quan] [📥] [⏱] [🖥] [📊] [📋]     [[⌕ Công cụ]] [⚙] │
└──────────────────────────────────────────────────────────────┘
```

### 1.5 Tools Directory Open — Enabled-but-Unready Section
```text
│ CẦN BẬT TRONG CÀI ĐẶT                                        │
│   ▸ Đang phát          [Chưa bật]                        ›   │
│   ▸ Thời tiết          [Chưa kết nối]                    ›   │
│   ▸ Doanh thu          [Chưa kết nối]                    ›   │
```
- Clicking an unready item dismisses the Island and opens its owning `SidebarDestination` (via `id.settingsTarget(for: readiness)`), or `notchInterface` if no specific target exists.
- Disabled tabs (`!entry.enabled` in `notch.tabCatalog.v1`) do **not** appear in Tools; they remain manageable in Settings.

---

## 2. Complete 31-ID Baseline Inventory & 7-Group Mapping

Source of truth: `NotchDestinationCatalog.canonicalOrder` (`31` IDs = `NotchDestinationID.allCases.filter { $0 != .fileBrowser }`).

| Group | Verified L10n Key (`vi` → `en`) | IDs (Count) |
|---|---|---|
| `.overview` | `"Tổng quan"` → `"Overview"` | `home` (1) |
| `.filesAndImages` | `"Tệp"` → `"File"` | `files`, `clipboard`, `capture`, `imageConvert`, `links` (5) |
| `.media` | `"Âm thanh"` → `"Audio"` | `nowPlaying`, `audio`, `sounds`, `mirror`, `teleprompter` (5) |
| `.aiAndWork` | `"Agent AI"` → `"AI agents"` | `agents`, `aiUsage`, `localChat`, `message`, `feedback` (5) |
| `.time` | `"Thời gian"` → `"Time"` | `calendar`, `reminders`, `timer`, `todos` (4) |
| `.utilities` | `"Tiện ích"` → `"Utilities"` | `system`, `units`, `appUsage`, `shortcuts`, `notes`, `scratchpad`, `emoji` (7) |
| `.data` | `"Thông tin"` → `"Information"` | `weather`, `stocks`, `revenue`, `websiteAnalytics` (4) |

- **Total:** `1 + 5 + 5 + 5 + 4 + 7 + 4 = 31` (exact bijection with `NotchDestinationCatalog.canonicalOrder`, verified by unit test).
- **`fileBrowser`:** Explicitly excluded from `canonicalOrder` and the Tools directory; remains a separate dropdown window route.
- **`settings`:** Dedicated navigation button on the bottom toolbar, never counted as one of the 31 catalog tabs.

---

## 3. Formal 3-State Contract (`Enabled` vs `Pinned` vs `Ready`)

| State | Source of Truth | Semantics |
|---|---|---|
| **Enabled** | `notch.tabCatalog.v1` (`NotchTabCatalogState`) | Whether the user enabled the tab and its persistent catalog order. Pinning/unpinning NEVER mutates `notch.tabCatalog.v1`. |
| **Ready / Openable** | `NotchDestinationAvailability.canOpen(_:)` | Runtime readiness (feature switches + provider configuration). Preserves the `.stocks` exception (`canOpen(.stocks) == true` even when unconfigured so users can configure from the tab). |
| **Pinned** | `notch.pinnedTools.v1` (`NotchToolsDirectoryRules`) | Toolbar display priority order. Separate from catalog order. |

### `notch.pinnedTools.v1` Persistence Rules
- `nil` or `""` (unset): derives default suggestions from openable catalog destinations (excluding `.home` and `.fileBrowser`), prioritizing `[.files, .timer, .system, .aiUsage, .clipboard]` and topping up from remaining openable catalog IDs in user order up to `5`.
- `"v1:none"`: intentional empty pin list (`[]`), preserved across restarts and never overwritten by defaults.
- `"v1:id1,id2,..."`: explicit ordered list; deduplicated; `.home` and `.fileBrowser` stripped; unknown tokens ignored.
- Single reader/writer: `NotchSurfaceController` reads/writes `UserDefaults.standard` and mirrors resolved IDs to `NotchSurfaceModel.pinnedToolIDs`.

---

## 4. Command Palette Boundary

- **Tools Directory (Island):** Catalog-only destination launcher for the 31 Dynamic Island tabs. Indexes only tab titles, VI/EN aliases, `rawValue`, `shortcutKey`, and `digitKey`. **Zero user data** (no clipboard items, messages, URLs, files, or provider data).
- **Command Palette (App-wide):** Separate global launcher; keeps its existing global hotkey untouched. No second search engine, no second global hotkey, no duplicate history store.
- **Future Integration Seam:** `NotchToolsDirectoryRules.normalizeSearchText(_:)` and `matches(_:query:)` are pure Foundation functions and can be adapted behind a thin adapter once the Command Palette commit stabilizes.

---

## 5. Failure-Case Matrix

| Failure Case | Expected Behavior |
|---|---|
| Owning feature disabled (`nowPlaying`, `agents`/`aiUsage`, `calendar`) | Tab moves to `Cần bật trong Cài đặt` with `"Chưa bật"` badge and Settings deep-link (`media`, `aiAgents`, `calendar`). |
| Provider unconfigured (`weather`, `revenue`) | Tab moves to `Cần bật trong Cài đặt` with `"Chưa kết nối"` badge (`.stocks` stays openable per existing exception). |
| All destinations hidden (`visibleDestinations.isEmpty`) | Toolbar shows `Mở Cài đặt…` recovery + `Settings` button; Tools shows all-hidden recovery card. |
| User unpins every tool | Persisted as `"v1:none"`; toolbar shows `Overview` (if openable) + `Tools` + `Settings` with zero pinned slots; defaults never override `"v1:none"`. |
| More pinned tools than toolbar width allows (>3 narrow, >5 wide) | Toolbar caps cleanly without horizontal scrolling; overflow pinned tools remain in `notch.pinnedTools.v1` and appear in Tools → `Đã ghim`. |
| Active tab is not pinned | Top header shows active tab title; toolbar does NOT auto-pin or reorder. |
| Tab becomes disabled/unready mid-search | `NotchToolsDirectoryRules.clampedSelectionIndex` clamps `selectedIndex` into bounds; no out-of-range crash. |
| Esc or Back from Tools when prior tab was an extra module or became unavailable | `NotchSurfaceController` restores `sectionsReturnDestination` via `tabCatalog.fallbackDestination(from:availability:)`, falling back to all-hidden recovery if none remain. |
| Hover-leave while typing in Tools search | `model.extraModule == .sections` is included in `settings.composing`, preventing auto-collapse. |
| Typing letters (`F`, `T`, `S`, …) in Tools search | `syncGalleryKeyboard()` intercepts ONLY `Esc` (`keyCode == 53`); all character keys reach the search `TextField`. |

---

## 6. Touch-Map & Rollback

- **Created:** `docs/specs/XF-ISLAND-OPTION-A.md`, `XFinder/Core/Notch/NotchToolsDirectoryRules.swift`, `Tests/XFinderLogicTests/NotchToolsDirectoryRules.swift` (symlink), `Tests/XFinderLogicTests/NotchToolsDirectoryRulesTests.swift`.
- **Modified:** `XFinder.xcodeproj/project.pbxproj`, `XFinder/Views/NotchSurfaceView.swift`, `XFinder/Views/NotchSectionsView.swift`, `XFinder/Core/Notch/NotchSurfaceController.swift`.
- **Rollback:** `git revert <coder-commit-sha>` cleanly restores the prior horizontal-scrolling toolbar and 3×3 gallery without touching `notch.tabCatalog.v1` or `L10n.strings.json`.
