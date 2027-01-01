# History

## 2026-11-09 — initial design

- AppKit `NSStatusItem` over SwiftUI `MenuBarExtra`: `MenuBarExtra` forces a template (monochrome) label; the icon must be coloured.
- Icon colour follows the official `status.indicator`, not component statuses: Supabase has ~189 region components and one degraded region would keep the icon orange.
- incident.io pages (OpenAI, Supabase): their Statuspage-compatible `summary.json` returned 1 of 189 components for Supabase and no groups for OpenAI, so groups/components come from the page's own `/proxy/<host>` feed, with fallback to `summary.json`. Incidents come from `summary.json` because its update text is plain, while the proxy's is a rich-text tree.
- Platform detection: `/proxy/<host>` returns 404 on Statuspage hosts (checked on githubstatus, status.claude.com, vercel-status), which is cached as "Statuspage".
- Release pipeline (Developer ID, notarytool, Sparkle on gh-pages, Homebrew tap) ported from reLayout, macOS only.

## 2026-11-09 — menu glyphs moved into item titles

On macOS 27.2 `NSMenuItem.image` is not drawn in the status menu at all: a drawingHandler image, a plain bitmap and an SF Symbol all stayed invisible while the state checkmark column rendered (repro: scratch app popping an `NSMenu` and screen-capturing it). No user default controlling it was found. The glyph is now an `NSTextAttachment` at the start of `attributedTitle`, which renders. No unit-test seam: the symptom is AppKit menu drawing.

## 2026-11-09 — stable status item identity

Thaw (Ice fork) keyed the item as `<bundle id>:HealthBar: ok`, i.e. by its accessibility label, which included the current state. Every state change looked like a new item, and new items land in Thaw's hidden section, so the item vanished even after being moved to the visible section. The label is now the constant `HealthBar` (state goes to the accessibility value and tooltip), matching reLayout.

Follow-up, 2026-11-10 (Thaw 3.0.0-beta.6 source, thaw-app/Thaw):
- In Thaw's **standard** hiding mode macOS 27 hides items per app (`hiddenWins`, `AppSiblingSections.swift`): one item of an app in Hidden conceals all of them. Native mode is `visibleWins`.
- macOS keys an item's position as `status:<owner>::<autosaveName>`, the owner being the bundle id or the registered process name. Every build so far ran as process `HealthBar` with `autosaveName` `HealthBar`, so dev, release and test builds shared keys; Thaw "mirrors sibling keys" across them, and a stale `…healthbar.dev::HealthBar: ok` key (from the state-carrying label) kept attracting writes for the dev bundle id. Items landed on the same x, got a "phantom frame", were marked stranded and stayed parked.
- Changes: `autosaveName` = bundle id; dev builds use bundle id `….debug` and executable `HealthBarDev`.
- Result: the release build alone in Visible stays put in standard mode. With a dev and a release copy running together, Thaw still interpolates both into the same position slot (`Interpolated … to 1145 between 1143 and 1147`) and one of them goes phantom; quit one copy (or use native mode) while testing. Stale state is cleared with Thaw quit: `defaults delete com.stonerl.Thaw StrandedMenuBarItems`.

## 2026-11-10 — pie menu bar icon

The bar icon was one glyph for the worst status (filled / half / ring). It is now a pie with one sector per service in config order, each coloured by that service's `status.indicator`, so the icon shows which service is affected. Maintenance (blue) and unreachable (grey) now show in the icon too. Menu rows keep the per-status glyphs.

Drawn as a donut with the hole at 60% of the radius, picked over a full pie and a 45% hole from side-by-side renders at 16 pt on dark and light bars.

## 2026-11-10 — uptime strips replace the components submenu

The second menu level (groups and components) is gone; each service gets a 30-day uptime strip and percentage instead, and its submenu keeps only active incidents.
- Neither platform publishes page-level history, so the strip is built from components: each day is the worst component that day, the percentage is the least available component (the mean hid single-component outages on pages with 59–189 components).
- Polling split by cost (measured, gzip): `status.json` ~0.2 KB per service every minute; summary + history 4–58 KB per service, read at launch, on a status change, then hourly, or every 15 min while not operational. The old per-minute `summary.json` + `/proxy` cost ~19 KB per poll, ~28 MB/day.
- `incidents.json` was rejected as a history source: incident.io returns the last 25 incidents (26 days for OpenAI), and it carries no percentage.
- incident.io's percentage is computed with Statuspage's formula (major outage in full, partial 30%, degraded performance 0) so the two platforms read alike; incident.io's own `component_uptimes` is 90-day only.

## 2026-11-10 — menu updates while open

- Service rows lost their submenu (it held only "Open Status Page" and incidents); the row opens the page, incidents go to the tooltip, and an external-link mark sits where the chevron was.
- A menu opened during loading never showed the results. Two causes: each render assigned a new `NSMenu` to the status item (the open one is now refilled in place), and while a menu is tracked the run loop stays in `NSEventTrackingRunLoopMode`, where common-mode timers fire but the main dispatch queue is not drained, so neither `DispatchQueue.main` blocks nor `@MainActor` continuations ran until it closed (repro: `popUp` the menu, log from a main-queue block and from a common-mode timer). Poll results now come back via `RunLoop.main.perform(inModes: [.common])`.
- The link mark and the shortcuts are drawn as right-aligned tab-stop text: macOS reserves a key-equivalent column (~50 pt) on every row once any item shows one, which left a blank band right of the link marks. ⌘R and ⌘Q are owned by hidden twin items (`allowsKeyEquivalentWhenHidden`), which reserve no column.
- Each service is one two-line item (status, then strip), so the selection highlight covers the whole block; the strip sits on a panel of `windowBackgroundColor` so its gaps and frame don't turn blue under the highlight.
- Services are polled independently and each renders when its own result arrives, instead of after the slowest one.

## 2026-11-10 — per-day strip tooltips

- The strip stretches to fill the row: bars widen so the strip ends before the widest percentage (`100.00 %`), which is right-aligned under the link mark.
- Hovering a strip bar shows that day: each affected component (`Group · Component`) with its status and time in it, most severe first, capped at 8 lines.
- A menu item has one tooltip, so a service is now an `NSMenuItem.view` (`ServiceRowView`) with one `addToolTip` rect per bar. The view draws its own selection and text colours and sends the item's action on mouse-up.
- Durations: Statuspage's `uptime_showcase` gives seconds of partial (`p`) and major (`m`) outage per component per day. incident.io's `component_impacts` gives start/end per component, split at local midnight.
- Names: Statuspage from `summary.json` (`group_id`), already fetched. incident.io from `/proxy/<host>` (`summary.structure`, 4–8 KB gzip), read with the strip; if it fails, ids are shown.
- Checked in the `mac-vm` guest (macOS 26.6): per-bar tooltips change bar to bar, the row tooltip stays over the status line, a click opens the page, and the per-minute refill keeps the open menu (the replaced view drops its tooltip). A copy on the dev Mac closed its menu while the pointer was moved by script during the user's own work; not reproduced in the guest.

## 2026-11-10 — light-theme status colours, Quit action

- The standard system colours read pale on light menus and menu bars. Status colours are now dynamic: system colours on dark appearances, own sRGB shades on light ones (green 40,172,72; orange 245,128,0; red 228,28,38; blue 0,104,240; grey 188,188,193). A first set close to Apple's increased-contrast values (green 36,138,61, grey 108,108,112) was too dark: in the bar icon grey and green sectors merged while it filled in. Healthy strip bars were first dimmed (45% opacity on dark, 70% on light); they are now drawn opaque so the strip, the menu glyphs and the bar icon share one set of colours. Resolving system colours under `accessibilityHighContrastAqua` returned the standard values, so the shades are explicit.
- Tuned by eye: grey 15% lighter on light (198,198,202) and darker on dark (110,110,113, systemGray × 0.85²); green 15% brighter on light (46,198,83) and 15% darker on dark (41,178,75, from systemGreen).
- macOS 26 adds a stock icon to items whose action is `NSApplication.terminate(_:)`, indenting Quit; the item calls its own `quit` action instead.

## 2026-11-10 — refresh starts from no data

Refresh (menu, wake, launch, config reload) clears every service to "updating…" and the icon to grey before polling, so what is shown after it is only what that refresh read; services fill in as they answer.
- The Refresh item is a `RowView` that leaves the menu open, so the refill can be watched.
- A service without data shows an empty grey strip, so rows keep their height; while services load the menu's right edge doesn't move in for the shorter "updating…" titles.

## 2026-11-10 — build targets the declared minimum macOS

`swiftc` ran without `-target`, so the binary's `minos` was the build machine's macOS (27.2 locally, the `macos-latest` runner's in CI) while `Info.plist` declared 13.0: v0.1.0 and v0.2.0 do not launch on older systems. `build.sh` now passes `-target <arch>-apple-macos<LSMinimumSystemVersion>`. Found when a local build would not run in the macOS 26 test VM.

## 2026-11-10 — Settings window replaces the config file

- Services, poll interval, Launch at Login and Sparkle's update options moved into a Settings window (menu → Settings… ⌘,); Edit Config…, Reload Config, Launch at Login and Check for Updates… left the menu. Changes apply at once, no Save.
- Storage moved from `services.json` to `UserDefaults` (key `config`, the same JSON). The file is imported once when nothing is stored, then left in place and ignored. Watching the file for edits was considered and dropped with it.
- A new address is accepted only if its `status.json` decodes; the page's own name is the default service name. 404 or a non-status page reads as "not a Statuspage or incident.io status page".
- The poll interval is a fixed list (30 s – 15 min); an imported value snaps to the nearest, ties to the longer.
- Reordering or adding services keeps the data of those already loaded; only new ones are read in full.
- SwiftUI `Form` in an `NSWindow`. An accessory app shows no menu bar, but `NSApp.mainMenu` gets Edit and Close items so copy/paste and ⌘W work in the window.
- macOS 26 puts a stock gear icon on an item titled "Settings…", indenting it; the item is a `RowView` like Refresh.
- Services became a grouped catalog (`Core/Catalog.swift`, from a survey of pages serving `/api/v2/summary.json` on 2026-11-10) with an enabled flag per page; the original five are enabled by default. Pages added by address go to a Custom group, the only removable ones. Groups fold (Fold all / Unfold all) and are reordered by drag; per-service drag and renaming were dropped. The menu shows enabled services in group order.
- A stored config gains catalog pages it lacks, disabled, on load, so the list can grow in updates. A 0.2.x `services.json` import enables exactly its pages; ones outside the catalog go to Custom.
- Settings iteration (same day): services can sit outside any group (`Config.ungrouped`, listed and shown first); adding and editing a service is a sheet (address, name, group), as is naming a group (New Group…, pencil to rename); New Group… / New Service… sit under the list. Any address can be edited; a changed catalog address leaves the catalog page to be re-added unchecked on the next launch. The address is checked by a HEAD of `status.json` when the field loses focus (green check on 200), then by a GET on save, which also supplies the page's name. Removing a service or group asks first; a group's services can be kept (moved out of the group). Per-service and per-group drag use `draggable` / `onDrop` with a hand-drawn insertion line, since `List.onMove` reorders only within one `ForEach`; the line is drawn only between a drag entering a row and the drop, because macOS 26 sends `dropUpdated` again after `performDrop`. The services list is its own `List` above the `Form`: a `List` inside a `Form` is clipped, not scrolled. Per-group "N of M" counters were dropped.
- Settings follow-up: editing (pencil, after the address) and deleting (inside the edit sheet, confirmed) for services and all groups, catalog ones included; a deleted catalog page is remembered in `Config.removed` so it isn't re-added. Drag handle is a drawn 2×3-dot grip at the row's end (no SF Symbol has six dots). Settings closes on Escape, caught in the window's `sendEvent` because the list consumes it. About HealthBar opens the standard About panel with credits.
- Keyboard focus: opened from the status menu, the Settings window got no key events (Escape, typing) until clicked, though AppKit reported the app active and the window key. `activate(ignoringOtherApps: true)` run after the menu has closed fixes it; the same call during menu teardown, `NSApp.activate()`, and a non-activating `NSPanel` did not (checked with a key-event log in the VM).
- Menu width and shortcuts: once a hidden twin titled "Settings…" was added, macOS reserved the shortcut column again (a blank band on the right), apparently because of the stock icon macOS 26 gives that title. `NSMenuDelegate.menuHasKeyEquivalent` and key equivalents on the view items themselves were tried and never fire while the menu is open (checked with ⌘Q in the VM, against a standard item where it does). Twins stay, untitled; Refresh, About, Settings and Quit are `RowView`s; right padding equals the left.
- About icon: macOS 26 draws a legacy `.icns` app icon shrunk inside a grey rounded-square frame, which read blurry in the About panel. The panel gets the bundle's `AppIcon.icns` image directly (`.applicationIcon`). Finder and the Dock still show the framed icon; that needs an Icon Composer `.icon` asset.

## 2026-11-10 — many services

- With the catalog, the menu outgrew the screen. The services are one menu item holding a scroll view of `RowView`s, 8 visible; the scroll position survives the refills while data arrives. The list owns the hover highlight (rows scrolling under a still pointer get no enter/exit events) and the clicks.
- The bar icon keeps one sector per service up to 10; beyond that 10 sectors, each problem status getting a share proportional to its count (at least one), worst first (`iconSectors`).
- Checking a service in Settings saves at once; its data is fetched in the background (checked in the VM: the box flips within 0.15 s).
- `design/status-icons.svg` has a 5-sector logo variant (`logo5`) in all status colours, for further design.

## 2026-11-10 — concurrency review fixes

- Settings save awaits the page (up to the timeout); Cancel and Delete… in the service sheet were live meanwhile, so a cancelled add still landed, a deleted service came back under its new address, and two adds of one address both passed the duplicate check. Cancel and Delete… are disabled while saving, and `save` re-checks the address and the edited service after the await.
- `StatusFetcher` uses a session with `timeoutIntervalForResource = 30`: the request timeout counts only idle time, and one trickling page kept `pending > 0`, which skips every timer poll.
- Reviewed and left: results applied via `RunLoop.main.perform` were suspected of waiting for the next event with the menu closed; not seen in the VM (the icon filled in sector by sector with no input). A Statuspage host answering 200 with HTML on incident.io's `component_impacts` path would be cached as incident.io; not observed.
- App icon now comes from `design/g2.svg` (the 5-sector logo); `design/g206.svg` is the previous source.

## 2026-11-10 — HIG pass

Decisions from a review against Apple's HIG, and what the experiments showed:
- Reordering in Settings is back on `List.onMove` (native insertion line; the hand-drawn one landed in the wrong place on the user's Mac). Moving a service to another group, and Move Up/Down, are in each row's context menu.
- Menu services list: 8.5 rows visible so the cut-off row shows it scrolls, and a legacy (always visible) scroller in the rows' right padding. Rows carry a VoiceOver label ("GitHub, All Systems Operational, 99.83% uptime over 30 days") and press action; the status item reads a sentence instead of an enum name. A third line shows the first incident (+N more) or the fetch error.
- Arrow keys and Return in the list: not possible. A local event monitor gets no key events while a status menu tracks. Zero-height stand-in items per service did take the arrows, but the menu lays each out at 1 pt without counting it in its height (clipping the bottom or leaving a gap), shifts its content when one is highlighted, and won't send Return to an item that has a view. Reverted.
- Delete confirmations: name in quotes, "This can’t be undone.", buttons named by outcome (Delete Group Only / Delete Group and Services), Cancel as the default button (Return cancels).
- ⌘Q works in the Settings window (app menu in the hidden main menu); the window reopens where it was closed.
- Localisation prep: percentages via `FormatStyle.percent`, intervals via `DateComponentsFormatter`, plurals via automatic grammar agreement; UI strings stay English.
- Differentiate without color: `!`/`~` in the icon's hole, a centre dot on maintenance glyphs; normal appearance unchanged.
- Confirmations are a small sheet (`ConfirmSheet`) styled like the other sheets: SwiftUI's `.alert` on macOS 26 used large capsule buttons unlike the rest, and Escape didn't dismiss it (the window's Escape handler checks `attachedSheet`, which the alert isn't). Cancel is the default button; Return and Escape cancel.
- The Settings list has a selection (Tab reaches it; arrows move): Space checks a service or folds a group, Return edits, Delete deletes (confirmed), ⌥⌘↑/↓ move. Hidden buttons with key equivalents, enabled only while the list has focus, since `onKeyPress` needs macOS 14.
- Of the 59 catalog pages, 15 give no per-day history (checked 2026-11-10): Statuspage pages with uptime display off answer `uptime_showcase` with no timelines (Snyk, Deepgram, DigitalOcean, Linode, MongoDB, Grafana, New Relic, Mailgun, Jira, Figma, Zoom, Dropbox), Cloudflare's answers 404, Mistral's and Replit's `component_impacts` 403. Their rows say "No uptime history" in the strip's place, so a grey strip means only "loading".
- The menu list's scroller took width from its clip view while the content kept the full width, so it scrolled sideways; the content now matches the clip width.
- After 0.3.0: the menu list uses the standard overlay scroller (appears while scrolling) instead of an always-visible one, and the cut-off row shows its title and the top edge of its strip. "No uptime history" sits over a 25%-opacity placeholder strip.

## 2026-11-11 — simpler history schedule

Details (incidents and the strip) are read hourly and at once on a status change; the 15-minute schedule while a page is not operational is gone. Status changes already trigger a read, so the extra polls mostly re-read an unchanged incident list.

## 2026-11-11 — Settings polish

- The window can only be made taller (the list grows): width is fixed and the default height (570 pt of content) is the least. Limits come from the SwiftUI frame via `sizingOptions = [.minSize, .maxSize]`; `contentMaxSize` alone left the width free. Zoom is disabled, and a restored frame is clamped. It remembers which groups are folded (`settingsExpandedGroups`).
- Focus starts in the list, not on the Expand All link (`defaultFocus` plus a deferred set: on macOS 27 the window picked the link as first responder after `onAppear`).
- The footer hint moved into an ⓘ next to "Services", as a tooltip, the way reLayout puts hints on ⓘ.
- Import… / Export… read and write the whole config as JSON (`Config.importing` also takes a 0.2.x `services.json`); import replaces after a confirmation.
- `docs/SERVICES.md` lists the catalog with platform, default and whether each page publishes history; regenerate with `scripts/services-doc.py`.
- A band across the strips of rows scrolled into view in the dark menu (macOS 27, Retina; not reproduced in the macOS 26 VM): the part drawn while the row peeked out had dark-theme colours, the rest looked like the light palette. The band showed only while scrolling and went away when the rows were redrawn after it (`didEndLiveScroll`), so it is responsive scrolling's pre-rendered overdraw; opting the list out of responsive scrolling, or drawing inside `performAsCurrentDrawingAppearance`, did not help. The strip was an `NSImage` with a drawing handler, which AppKit runs later and caches outside the view's appearance; it is now drawn directly in `RowView.draw`, which did not help either. What works is a full redraw: visible rows repaint on every scroll step (confirmed on the user's Mac). Likely a macOS 27 compositing bug; the responsive-scrolling opt-out and direct strip drawing stay, harmless, though not shown to be needed.

## 2026-11-11 — audit fixes

From a whole-repo review:
- Polling is keyed by URL: each request has an id, a timer poll skips only services still in flight, and a config change reads only new services (previously a checkbox re-read all, and one slow page held every timer poll).
- The menu is rebuilt only while open, or when it opens after a change (`menuNeedsUpdate`); closed, a result only redraws the icon. Day tooltips are built on hover with shared formatters, instead of ~30 per row on every refill.
- The session waits for connectivity (within the 30 s cap): after wake every service used to fail at once and stay "unreachable" until the next poll.
- The icon's summary counts unreachable services as problems.
- A stored config that can't be decoded (e.g. after a downgrade) is kept under `config.unreadable` before the default replaces it. Import drops repeated addresses.
- Removed: `IconState`, `Config.move(_:to:after:)`, `move(_:intoGroup:)`, `moveGroup`, `ServiceGroup.isCustom`, unused incident fields, the `NSMenuItem` used only as a title holder, the two `SettingsModel` inits. Version / Check Now left Settings; Check for Updates… is a menu item again.

## 2026-11-11 — keyboard and VoiceOver in the menu

Checked with VoiceOver in the macOS VM (v0.3.4): the icon and Settings read well, but the services were out of reach. Arrow keys and VoiceOver move between menu items only, and the scrolling list is one item, announced as an unnamed "scroll area"; VO-Shift-Down did not step into it.
- The list item's title is the icon's summary ("1 of 15 services with problems: Snyk"), read when VoiceOver reaches it. The item is disabled: enabled, Up from the first service moved onto it with the first row still lit, so Down took two presses to reach the second. The arrow keys skip a disabled item; VoiceOver still stops there (with no row lit), and the view still gets the mouse.
- Each service gets a stand-in item after the list: a 0.1 pt view and its spoken text as a 0.1 pt title (a full-size title widened the menu). The menu walks them; highlighting one lights its row and scrolls it into view. A zero-height view was laid out a point high but measured as nothing, so the whole menu scrolled. 1 pt views fixed that but left a gap of a point per service under the list; letting the list draw over them failed, since the menu clips each item to its frame.
- The menu sends no action for items drawn by a view, on Return or on VoiceOver's press. `ViewMenuItem.perform()` takes both (a hidden Return item, `accessibilityPerformPress`) as well as clicks on its `RowView`. Return through the hidden item closes the menu, Refresh included; a click on Refresh still keeps it open. By the time the hidden Return item runs the menu may report nothing highlighted, so the last highlighted item is tracked.
- Rows other than services are no longer accessibility elements: an element under a menu item made VoiceOver announce every one as a group to step into. Their shortcut (⌘R…) is no longer spoken, since it lives on a hidden twin.
- Testing VO-Space by posted ⌃⌥Space failed in the VM because that chord switches the input source there; VoiceOver's AppleScript `perform action` stands in (needs `/private/var/db/Accessibility/.VoiceOverAppleScriptEnabled` and a VoiceOver restart).

## 2026-11-13 — order-free icon

The ring no longer follows the list order with 10 services or fewer: every count uses the rule that applied above 10 — problem statuses first, worst first, in proportion, green for the rest — with as many sectors as services, at most 10. One rule instead of two; the icon no longer changes its logic at the 11th service.

## 2026-11-14 — ring size

The ring grows from 13 to 14 pt inside the same 16 pt image (1 pt margin instead of 1.5): it looked small next to other menu bar items. 15 and 16 pt were tried and judged too big; 16 needed a 17 pt image to keep the edge from clipping.

## 2026-11-14-site

Landing, privacy policy and terms live on the `gh-pages` branch next to `appcast.xml`, served at https://healthbar.forfutdinov.com/ by the feed worker (`/` now serves `index.html`; the feed URL in installed apps is `/appcast.xml`, so nothing changes for Sparkle). Reason: directories and r/macapps ask for a site with a privacy policy and terms.

## 2026-11-14 — menu wider than its rows

The list item's title (the VoiceOver summary, e.g. "2 of 15 services with problems: OpenAI, Claude, Cloudflare") counted toward the menu's width though a view draws the item, leaving an empty band on the right that grew with the number of problems. It gets the same 0.1 pt font as the stand-ins; measured by `NSMenu.size`: 314.9 → 298.9 pt, equal to the list.

## 2026-11-15-catalog-120

The built-in list grows from 68 to 123 pages and gets a Payments, commerce group. Every address was checked live with `scripts/services-doc.py` before it went in; pages whose `summary.json` is blocked for non-browser clients (Datadog) or does not answer (Character.AI, Clarifai) were left out. Pages added to the list appear unchecked for existing installs.

## 2026-11-29-claude-md

Added `CLAUDE.md` with the macOS menu pitfalls (retro candidates 45, 67, 77): `NSMenuItem.image` not drawn on 27.2, key equivalents reaching only ordinary items (twin items stay untitled), view-item titles widening the menu. Detail stays in the entries above.

## 2026-12-07-catalog-count

The catalog has 113 pages, up from 59; the 123 and 68 in 2026-11-15-catalog-120 were miscounted. README and USAGE said "about 120". All 113 answered a live `scripts/services-doc.py` run; Temporal has moved to incident.io, and Mux returned no uptime history.

## 2026-12-07-cloud-feeds

AWS, Google Cloud, Firebase, Google Workspace and Oracle Cloud serve no Statuspage JSON, so `Core/CloudFeeds.swift` reads their own feeds, chosen by host; the stored config is unchanged. Two AWS events (UAE, Bahrain) had been open since March 2026 at the top severity with no update since September, which would have kept AWS red for good: an event without an update for 7 days no longer sets the level. A per-region choice would be more exact but needs new settings. AWS status 1 ("informational") counts as degraded, because nearly every past AWS incident, us-east-1 connectivity included, carries it.

Left out: IBM Cloud (1.1 MB RSS, state only in prose), Hetzner (a 2024 phishing notice still in its feed), Alibaba and Tencent (no current-status feed found), Huawei (no answer). Akamai, OVH Public Cloud, IONOS Cloud, UpCloud and STACKIT are ordinary Statuspage pages.

## 2026-12-07-services-filter

Settings → Services gets a filter by name, applied 150 ms after the last keystroke. The list is rebuilt for each filter (`.id(filter)`): without it an unfolded group that left the list and came back was drawn folded (row count 76 → 67 after clearing). Reordering is off while filtering, since offsets in the filtered list are not offsets in the config.

## 2026-12-07-space-voiceover

With VoiceOver on, Space on a service in Settings opened its edit sheet instead of checking it (v0.3.9 too). A stack trace in the VM (macOS 26.6.2) showed no `performKeyEquivalent` call for Space: it went straight to `NSTableView.keyDown`, which clicks a button in the row, here the pencil. `SettingsWindow.sendEvent` now offers Space to the key equivalents first while the list has the focus.

## 2026-12-07-settings-clicks

In Settings a click anywhere on a group's name row folds or unfolds it, not only on the arrow (`SettingsWindow.clickedTopRow`; with a SwiftUI tap gesture on the row, the group could no longer be dragged by its name), and a double click on a service opens its edit sheet (the list's `primaryAction`). The name is no longer the checkbox's label: in the macOS 26.6.2 VM a click on the label switched the box, and a double click switched it twice without opening the sheet. A click on a row's checkbox or pencil also selects the row.

## 2026-12-07-move-shortcut

The selected service or group in Settings moves with ⌘↑/↓ instead of ⌥⌘↑/↓, as in Things.

## 2026-12-07-group-clicks-macos-27

In v0.4.0 a click on a group did nothing on macOS 27: there the mouse-up after a click in the list comes to `SettingsWindow.sendEvent` as its own event, while on 26 the list takes it while handling the mouse-down. Both are handled now. Return did not open a group's edit sheet because the list's `primaryAction`, which Return also triggers, skipped groups; a double click on a group now edits it too. The click handling had been checked only in the macOS 26 VM.

## 2026-12-07-azure-feeds

Azure and Azure DevOps join `Core/CloudFeeds.swift`. The Azure RSS feed is empty between events, so its rules come from 367 web.archive.org snapshots (2014-06 to 2026-11), 18 of them with an entry. There is no severity field, hence never red. Since 2022 outages list services and regions as `category`; the CrowdStrike guidance (July 2024) and the Middle East latency notice (September 2025) list none. The CrowdStrike notices were seen over 6 days and would have kept Azure yellow, so an entry without categories is shown in the tooltip only. The cost: a real problem published that way doesn't colour the service. The `/status/history/` page holds only post-incident reviews, in prose, so there is no strip.

Azure DevOps: Microsoft documents four health values (healthy, degraded, unhealthy, advisory) but doesn't define them one by one. `advisory` is maintenance because the live page gave it with "Service maintenance is in effect"; no archived copy of the JSON (7) shows a real outage.

## 2026-12-31-problems-first

The menu lists services with problems first: 8.5 rows show without scrolling, so an outage further down had to be looked for. The order is worked out when the menu opens and stays until it closes; otherwise a poll could move a row from under the pointer just before a click.

## 2026-12-31-network-status

The ring can hold a network dot, so a separate ping item (Stats) is not needed in the menu bar. It runs `/sbin/ping`, which needs no privileges and no new code for ICMP; the app isn't sandboxed. The dot is always solid: a hollow red one was blurred at menu bar size. The ring is 18 pt (was 16) with or without the dot, so the switch doesn't change its size. A red dot alone doesn't mean "offline", since some networks block ping: the "No internet connection" row also needs every service to be unreachable.

## 2026-12-31-notify-when-resolved

The only notification in the app, asked for by hand during an outage. Notifying on every outage and hiding a known problem were both rejected: the first distracts, the second is easy to forget.

## 2026-12-31-incident-age

The third line ends with how long the incident has lasted; the line is now cut in the middle, so the time stays visible. Azure DevOps gives no start time.

## 2026-12-31-watch-components

A service can watch chosen components of its page. 115 of the 125 catalog pages list components, from a few to 688 (median 22), hence the filter and the list being out of sight until asked for. The row and the Settings list say "3 of 11", because a green service that ignores part of its page is easy to trust too much. When a chosen component is gone from the page the whole page counts: a needless alarm beats a missed outage. An incident that names no component counts only while a watched one has a problem. incident.io gives its components the same ids in `summary.json` and `component_impacts` (OpenAI, Tailscale, Resend), so the strip can be narrowed there too.

The Settings list shows the number of components for unchecked services too, so that it is plain which ones have a choice; a page is read for it only when its row comes on screen. Snowflake lists 688 components (54 regions with 13 products), hence Select All for what the filter finds, and a service sheet that can be resized. SwiftUI makes sheets of a fixed size, resets the window's size limits on each layout and sizes the sheet anew when an error appears, so `ResizableWindow` sets the limits during a drag and restores the user's size after other resizes.

## 2026-12-31-web-addresses-only

A click opened whatever `page.url` a status page sent, `file:` and app schemes included. Now only http(s) addresses with a host are opened, and a page that sends another kind is opened at its configured address. The host isn't required to match the service's: a page may name another domain as its own.

## 2026-12-31-audit-fixes

From a whole-product audit. `status.json` was read on every poll and `summary.json` hourly or on a level change, so an incident on a page that stays green was unseen for up to an hour, and one failed summary read left an outage without its reason as long. The summary is now read on every poll: at most 41 KB compressed among the catalog pages (OVH), 540 KB for all of them.

A page that reports all operational with an incident open stays green, with the incident in the third line. Supabase and MongoDB did so on this day, MongoDB since September: coloured by incidents it would have been red for four months, and red would stop meaning anything.

An answer is cut off at 8 MB unpacked: 1 MB of gzip unpacked to 1 GB and took 2.2 GB of memory. The largest real answer seen is 1.8 MB, an `uptime_showcase`. Text from pages is cut too, since a long one widens the menu.

LangSmith is out of the catalog. Its page moved to regional subpages whose `status.json` holds nulls; the root page answers but lists no components and showed no trace of a regional incident two days earlier, so it could stay green through an outage.

## 2027-01-01-refresh-key

⌘R refreshed but closed the menu, while a click on Refresh leaves it open: macOS closes a menu after any item's key equivalent. Tried in the VM (macOS 27.3): a Carbon hot key is held back until the menu closes, a Carbon raw-key handler is not called. What works is a run loop observer in the event-tracking mode that looks at the next key press in the queue and takes it out when it is ⌘R. The hidden twin item stays, for a system where the observer gets nothing.

## 2027-01-01-logo-network

- The bars in the centre of the logo (`design/g2.svg`) gave way to a pie of three equal sectors in the network dot's states: replies (green), no reply (red), no answer yet (grey). Its radius keeps the dot-to-ring proportion of the menu bar icon; no sector sits next to a ring sector of its own colour.

## 2027-01-01-ponytail-review

- `collect` gathers bytes in an array: 2 MB took about 50 ms of CPU with `Data.append`, about 6 ms this way (`-O`, local HTTP server).
- HTTP 429 on a strip read is retried in 5 minutes like other passing failures; as a 4xx it used to leave the row without a strip for up to an hour.
- The fetcher remembers only which pages are on Statuspage: the incident.io value was stored and never read.

## 2027-01-01-request-queue

All services used to be read at once. With the 124 of the catalog on a link slowed to 0.25 Mbit/s, 107 ran into the 30 s limit at launch and 17 at the next poll, and showed as unreachable. Now 8 requests run at a time, and a request's time starts when its turn comes: none and none, launch taking 2 minutes. The price on a fast link, all 124: launch 29 s instead of 17, a poll 1.9 s instead of 0.5.

- Spreading the reads over the poll interval was rejected: launch, wake and ⌘R have to be fast, and they are the heaviest reads.
- "No internet connection" needs every read to fail, which 8 at a time would take minutes without internet. So when a request times out and no other got an answer meanwhile, everything queued starts at once. Failing the queue instead was tried: eight dead pages at its head then made every live one unreachable, poll after poll.
- The price: a dead page holds its place for 30 s. With 8 or more of them the live pages can show up to 30 s late, more when dead and live are mixed (30 among 90: 92 s), and with more than 8 services "No internet connection" comes after about a minute instead of 30 s. Nothing fails because of it.
- The app itself in a macOS 27.3 VM, 125 services, 0.25 Mbit/s by `dnctl`: after launch the old build shows 104 services with problems, the new one 11, the same as on a fast link. With ports 80 and 443 and ping blocked it knows of the lost connection after 62 s. A minute of polling takes 26 KB for 6 services and 0.74 MB for 125, TLS included.

## 2027-01-01-release-protection

Anyone able to push could ship an update to every user: all seven secrets were repository-wide, so a workflow on any branch could read them, and the feed was unsigned.

- The feed is signed and the app requires it (Sparkle 2.11.2; 2.9 or later needed). 0.5.0 and older ignore the signature and update as before.
- Secrets live in the environment `release`, behind the owner's approval. A rule on who may create tags was left out: the owner is the only collaborator, and a tag pushed by a workflow's own token starts no run.
- GitHub's actions are pinned by commit, and only the `build` job may write to the repository.
- Found in review: `ref: v0.5.0` checks out a branch of that name before the tag; the public key and the feed URL were repository variables, so a collaborator could have a clean release trust another key; the setup script would have replaced the Sparkle key on a Mac without it. A release tag must be on a commit of `main`.
- `SUSignedFeedFailureExpirationInterval` stays at Sparkle's 20 days, not 0 (never): 0 would strand every copy if the key were lost.
- reLayout held the same Developer ID and notarization secrets repository-wide; they move to an environment `release` there too. The setup script no longer copies them from it: a throwaway branch can't read that environment, which is the point.
