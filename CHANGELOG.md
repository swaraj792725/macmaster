# Changelog

All notable changes to MacMaster are listed here. Versions follow [Semantic Versioning](https://semver.org).
The app reads this file for its "What's New" window, so keep the format: `## [x.y.z] - YYYY-MM-DD`,
then `### Group` headings with `- ` bullets.

## [0.6.4] - 2026-12-19

### Fixed
- **Mouse gestures work after a restart without opening MacMaster.** If macOS gives MacMaster a mouse hook that receives nothing (common right after login), MacMaster notices your first click or scroll and sets it up again within seconds. The same applies after sleep or reconnecting the mouse.
- Open at login starts the MacMaster in Applications, and any other copy hands over to it, so only one copy runs.
- A Space swipe is no longer undone when your hand drifts back at the end of the drag. Pause, then swipe back, to go back.
- Performance Guard no longer pauses idle background processes, which could stall helpers and make the Mac lag. It only slows work that is actually using the CPU.

### Changed
- **Optimizer does more.** It finds idle background programs holding lots of memory, leftover copies of the same job piling up, and virtual machines started by apps (shown under the app). Leftover copies can be stopped in one click; other programs are only stopped if you tick them.
- Optimizer reports memory freed honestly (the real drop in used memory), lists cleared file cache apart, and shows how much is swapped to disk before and after.
- "Purge inactive memory" is now "Clear the file cache", with a plain explanation of what it does.
- Each Space swipe is checked and logged; if the Space didn't move, MacMaster tries the arrow-key shortcut.

## [0.6.3] - 2026-12-18

### Added
- **Other Computers: heavy builds and tests run on your server.** Connect a Linux computer you reach with SSH, choose your projects, and `npm`, `pnpm`, `yarn`, `bun`, `npx`, `cargo` and `go` builds, tests and type checks go there by themselves. The command stays open on the Mac with the same output and exit code, and the results land in your project.
- A live meter for each connected computer: its CPU and memory, with its own work and what your jobs add shown apart, the last minutes as a graph, and how many cores are free for you.
- Other Computers is off and empty until you connect a computer of your own. A short guide on the page shows how.
- Other Computers connects to Claude Code with one button, so Claude's heavy commands are sent too and Claude still sees them as its own.
- Jobs only use what the other computer has to spare. Its own work is measured every second; a fifth of the CPU always stays clear, and a job moves to fewer cores, pauses, or returns to the Mac when the computer needs its power, memory or disk. With several computers, each job goes to the one with the most room.
- If the other computer is busy, offline, missing a tool or fails at something this Mac can do, the command runs on the Mac as usual.
- Nothing is installed on the other computer. Everything stays in `~/.macmaster`, job files are deleted when a job ends, and one button removes the rest.
- Secrets such as `.env`, keys and `.npmrc` are never sent unless you allow a project's `.env` files. Files you edit while a job runs are never replaced.
- `mm run`, `mm jobs`, `mm log` and `mm stop` for the terminal.

### Fixed
- Sideways mouse swipes no longer seem dead after a macOS update. "Spaces follow the mouse" stays off once it was found not to work, until you switch it on again.
- A mouse that disconnects and connects again, or a Mac that wakes, starts clean: no button stays stuck and pointer settings are set again.
- A second copy of MacMaster (from a disk image or reopened after a restart) leaves the work to the one in Applications.

## [0.6.2] - 2026-12-17

### Added
- **Mouse: Spaces follow the mouse.** Hold a side button and drag sideways, and the Space slides along with your hand like on a trackpad. If macOS doesn't accept it, MacMaster switches with the normal animation instead.
- **Mouse: gestures out of the box.** Side buttons still click Back and Forward. Hold Back and drag to switch Spaces, open Mission Control (up) or App Exposé (down); hold Forward and drag to scroll. Applies to new installs and to setups with no buttons configured.
- **Mouse: Use recommended.** One button puts scrolling, buttons and pointer back to the best settings and keeps your scroll direction.
- The mouse test area shows the last gesture it recognized.
- **Performance Guard: what it achieves.** The page shows how many cores background work wants and how many it gets, what each slowed task is doing ("next build", started by which app), and what else is busy but left alone, including macOS's own work such as photo analysis or Spotlight.
- Performance Guard: right-click a slowed task to never slow it again.

### Changed
- **Performance Guard is much stronger and decides by importance.** Background work now shares a CPU budget that shrinks as the Mac gets warmer and tightens further while it stays warm. The app you use is never touched, apps you just left keep most of their speed, and work nobody is waiting for gets the least. Shares move in small steps and are corrected every few seconds.
- Performance Guard steps in after a minute of heavy load, before the Mac gets hot.
- Performance Guard's process check takes a few milliseconds instead of half a second.
- One swipe moves one Space, however long the drag. Pause or reverse for the next one. Volume, pages, tabs and undo still step while you drag.
- Swipe distance starts at 40 pt, and a quick flick needs even less. Saved distances are reset to this once, because the old value meant something else.
- Back and Forward navigate in code editors instead of indenting the line.

### Fixed
- Performance Guard ignored builds, tests and scripts started by the app in front (a terminal, an editor, Claude), and could only lower the priority of command-line work, which barely helped. Both are now held back properly. Databases, shells, live sessions and virtual machines are still never paused.
- Processes started by a slowed task stayed at low priority after it was released.
- Performance Guard no longer slows and releases the same work over and over.
- Mouse gestures that did nothing: short or fast drags are no longer swallowed, and a missed button release no longer blocks the next gesture or freezes the pointer.
- Drag scrolling keeps gliding when you let go while moving, and pressing a button stops the glide.
- Slow wheel turns scroll a full step instead of barely moving, and the end of a glide no longer stutters.
- Scrolling and gestures stay smooth while MacMaster has no window open.

## [0.6.1] - 2026-12-14

### Added
- **Remote Screen.** View this Mac from a phone, tablet or another computer's browser on the same network: press Start, open the address (or scan the QR code) and enter the 6-digit PIN. You approve each viewer, and control with mouse and keyboard is off until you allow it. Works only on your local network, stops by itself when idle, and shows a red menu bar dot while someone is watching. Links to Apple's Screen Sharing and Sidecar for a full remote desktop or a second display.
- **Battery: time on battery.** Today on battery, time since unplugged, average drain per hour, longest unplugged stretch this week, how long a full charge lasts, when you will reach 20%, and time spent above 90% this week.
- **Battery: biggest energy users.** Top apps by energy while on battery, today or the last 7 days. Helper processes count toward their app. Collected only while unplugged and kept on this Mac.
- **Battery menu bar icon settings on the Battery page.** On/off, a style gallery with live previews, time left and "Hide until it matters" (shows only while charging or at 30% or below). Options on MacMaster Icons now jumps straight to the Battery and Wi-Fi icon styles.
- **9 new battery icon styles:** watts, temperature, time left, health, cycles, charge-limit bar, gauge, percent + bolt and big digits.
- **8 new Wi-Fi icon styles:** network badge, traffic sparkline, quality word, signal meter, band + channel, latency dot, router + internet and minimal dot.
- **Compact strip.** One small menu bar icon with battery, Wi-Fi and CPU, in the order you choose. Saves space next to the notch.

### Fixed
- **Permissions: Grant always does something.** It shows the macOS prompt when macOS still allows one and otherwise opens the right System Settings page. Grant no longer removes MacMaster from the Accessibility list, and each missing permission says where to find its switch (on macOS 27 Accessibility is called "Device Control and Data Access").
- Time on battery no longer counts time plugged in while charging is paused (charge limit or optimized charging).
- Screen Time, Printers & Scanners and Storage links in the Command Bar open the right System Settings page.
- "Hide until it matters" no longer flickers the battery icon at 30%, and the compact strip is never an empty item on a Mac without a battery.

## [0.6.0] - 2026-12-10

### Added
- **Performance Guard.** Keeps your Mac from lagging and heating up. When the Mac gets warm or the CPU stays maxed out, heavy background apps are slowed (lower priority first, short pauses only when it is really hot) and put back as soon as things calm down or you switch to them. The app you are using, music, calls, full-screen apps and system processes are never touched. Off, Balanced or Cool & Quiet, with a never-slow list and an activity log.
- **Cleaner: System Data.** Shows what fills the "System Data" bucket in macOS Storage, largest first, and cleans the safe parts: app and browser caches, logs, temp files, Xcode and developer caches, QuickLook thumbnails. Backups, installers, simulators and Docker data are listed for review; things macOS manages are shown as info only.

- **Bluetooth device batteries.** AirPods (left, right, case), Magic Mouse, Keyboard and Trackpad levels on the Battery page and in the battery menu, with a one-time alert at 15%.
- **App Usage.** System Stats shows how long you used each app today and over the last 7 days. Stored only on this Mac.
- **MacMaster Icons.** One page lists every menu bar icon MacMaster can show, each with an on/off switch, a short description and a link to its options.
- **Four new menu bar icons** (off until you turn them on): Keep Awake, Device batteries, Performance Guard status and Quick actions (lock, screen saver, sleep displays, dark mode, free memory, eject disks, empty Trash).
- **Dashboard summary.** "Your Mac is fine" or a short list of what needs attention, each with one button that fixes it, plus quick actions.
- **Restart suggestion** after a long uptime, **startup impact** flags in Startup Manager, and **Old Downloads & Screenshots**: review old files and move the ones you pick to the Trash.

### Changed
- New calm look: neutral colors with one accent, color only where it means something (good, warning, problem), smaller text and icons, flat tiles and a simpler menu bar panel.
- Battery glyph, Stats bars, Wi-Fi, Sound, Power, Mouse and other settings icons are now grey; color is kept for status only.
- Clearer sidebar names: Menu Bar Hiding (other apps' icons), Apple's Menu Bar Icons, MacMaster Icons.

### Fixed
- The Wi-Fi switch now really turns Wi-Fi on and off, waits for macOS to confirm, and shows a clear message if it can't. The tile no longer flips back while switching.
- No more double Wi-Fi and battery icons in the menu bar: MacMaster hides its own while macOS shows one. "Show both" brings it back.
- Battery health ring turned red at high health.
- Wi-Fi and battery icons vanished when macOS had hidden its own: MacMaster read an outdated setting and hid its icons too. It now checks the real menu bar.
- MacMaster's main, Clock and Clipboard icons no longer swap places when another icon appears.
- The Drop Shelf icon now goes away when Drop Shelf is turned off.
- Keep Awake no longer wakes the CPU every second when it has no time limit.

## [0.5.1] - 2026-10-25

### Added
- **Cleaner: Memory.** See which apps hold your RAM, with each app's helper and background processes counted together. Idle apps and apps that opened at login are marked. Select idle apps and quit them in one click (gracefully, so they can ask to save), optionally clearing the file cache too, and see how much memory came back. A shortcut opens Login Items so those apps stop starting with your Mac.

### Fixed
- Free RAM no longer looks like it does nothing: it only clears cached files, and now says so and points to Cleaner › Memory for app memory.
- The optimizer now suggests quitting idle apps that run several processes (browsers, Electron apps). A short spike in one helper used to hide them.

## [0.5.0] - 2026-10-21

### Added
- **Command Bar.** A floating launcher (⌥Space once you turn it on) for apps, MacMaster pages and settings, system actions, a calculator, unit conversions, clipboard history, snippets, System Settings panes, files and web search. Results you pick often move up.
- **Sound.** Switch output and input devices, set volume and mute, see sample rates, and rank devices so MacMaster switches to the best one when headphones or AirPods connect. Speakers can come up muted when headphones are unplugged. Mic mute shortcut, a live input level meter and an optional menu bar item.
- **Capture.** Copy text from anything on screen (OCR), scan QR and barcodes, pick colors (HEX, RGB, HSL, SwiftUI) with a contrast check, and take region screenshots that can be pinned above other windows. Each has its own shortcut.
- **App Updates.** One list of updates for apps that use Sparkle, the App Store and Homebrew, with release notes, ignore rules and one-click Homebrew updates.
- **Toolbox: Timer & Stopwatch.** Timers, Pomodoro and a stopwatch with a menu bar countdown. Running timers survive a relaunch.
- **Toolbox: Notes.** Markdown notes saved as plain .md files, with checklists and a floating note you can toggle with a shortcut, also over full-screen apps.
- **Toolbox: Teleprompter.** A notch-pinned or floating prompter that is hidden from screen sharing and recordings. It can scroll at a fixed speed or follow your voice.
- **Toolbox: Dictation.** Hold a shortcut, speak, release: the text is typed into the app in front. Recognition stays on this Mac when the language supports it.
- **Toolbox: Privacy Guard.** Uses the camera to notice when you walk away or someone looks over your shoulder, then blurs the screen or locks the Mac.
- **Toolbox: Disk Map and Port Manager.** A treemap of what fills a folder or disk, and a list of listening ports with the process behind each one and a Kill button.
- **Clipboard.** Ignore password managers and chosen apps, clear the clipboard after a set time, paste as plain text, strip tracking parameters from copied links, and a quick paste panel with search and ⌘1–9.
- **Cleaner: Projects.** Finds node_modules, build folders, virtual environments and other rebuildable folders in projects you haven't touched for a while.
- **Uninstaller: Unused apps.** Lists apps you haven't opened in a chosen number of days and how much space they use.
- **Mouse and windows.** Click debounce for worn mice that double-click by themselves, click a Dock icon to minimize its app, quit an app when its last window closes (with a keep-open list), and make the green button fill the screen instead of entering full screen.
- Dashboard tiles for App Updates, Sound, Command Bar and Capture, with live status.

### Changed
- Every new feature is off until you turn it on, and asks for a permission only then. Nothing new runs in the background while it is off.
- Global shortcuts from different features no longer take each other's key presses.
- Sound priority puts real external devices first, then built-in, then virtual devices (Teams, Zoom, Continuity) last.

## [0.4.5] - 2026-10-16

### Added
- MacMaster now notices when macOS keeps its icons out of the menu bar (System Settings › Menu Bar › Allow in the Menu Bar switched off). It warns you once, with a button that opens that setting, and the Permissions page shows a Menu Bar row with the same fix.

### Changed
- Permissions are checked in the background, also while you are in System Settings, and again after wake and display changes, so a permission you grant or revoke shows up within seconds.
- Accessibility that is switched on but doesn't actually work (left over from an older version) is now shown as a problem, with a Fix button that clears the old entry.
- A Screen Recording grant is noticed right away, without reopening MacMaster.

### Fixed
- Clicking Apple's Control Center or clock in a full-screen app again opens MacMaster's dropdown and Clock. They opened out of sight while MacMaster was open in the Dock.

## [0.4.4] - 2026-10-15

### Changed
- ⌘Q now closes MacMaster's windows and takes it out of the Dock and ⌘Tab, but keeps it running, so menu bar icons, shortcuts, mouse and tiling keep working. Open it again from its menu bar icon. To quit for real, use ⌥⌘Q (Quit MacMaster Completely) or Quit from the Dock icon.
- When Apple's Control Center or clock is set to open MacMaster, MacMaster's own matching menu bar icon is hidden, so you don't see two.
- Menu Bar Manager: Control Center and Clock still can't be dragged (macOS pins them), but you can now choose right there whether clicking them opens MacMaster's dropdown and Clock. Their tiles show when a click is redirected, and right-clicking a tile has the same switches.

### Fixed
- Mouse: a side button with a drag action (switch Spaces, scroll) often did nothing when clicked, because the slightest hand movement during the press counted as a drag. A quick press that barely moves now always counts as a click.
- Clicking Apple's Control Center or clock did nothing in a full-screen app when it was set to open MacMaster. It now opens MacMaster's dropdown or Clock there too, also when MacMaster is open in the Dock. The dropdown and Clock also show when MacMaster is switched off under System Settings › Menu Bar › Allow in the Menu Bar. They also no longer close again the instant they open while another app is in front.
- ⌘Tab switcher: windows parked in Stage Manager's side strip no longer show a shrunk, tilted picture, and windows in another Stage Manager set now show their contents instead of only the app icon.
- Mouse: the scroll wheel could stop working entirely (often after sleep or a display change) until Mouse was turned off and on. Smooth scrolling no longer depends on the display timer that could stop, a stalled glide now lets the wheel through, and a dead event tap is rebuilt on its own.
- Mouse page no longer uses high CPU after a missed button release, and redraws less when idle.
- Tiling: modifier-drag, ⌘Tab switcher and the Control Center/clock redirect now rebuild themselves if macOS disables their event tap, and notice when Accessibility is revoked or granted again. A dead ⌘Tab switcher can no longer leave you with no app switcher at all.
- Keyboard cleaning mode ends (and frees the pointer) if Accessibility is revoked while it's on.
- Menu bar scanning no longer shortens how long every other feature waits on slow apps (it changed a process-wide timeout), and a hung app can't freeze Snap Layouts.
- Network speed no longer shows a huge one-off spike after a failed reading. Stats menu bar items no longer redraw on every settings write, and a slow sensor read no longer piles up more reads behind it. Battery history is saved off the main thread; turning off the Hyper key and the Control Center redirect test no longer briefly freeze the app.
- Mission Control, Spotlight and other system shortcut actions no longer lose your own shortcut setting when triggered twice quickly.
- Startup items: removing a system item no longer reports success when the file was left in place. Large Files and Duplicates no longer mix results when rescanning or stopping. Clipboard history caps memory used by images. Optimizer "Restore all" only reverts tweaks MacMaster made. Shell commands can no longer hang the app past their timeout.

## [0.4.3] - 2026-10-14

### Fixed
- The « menu bar dropdown opened as a small empty strip with cut-off text instead of showing the hidden icons. It now sizes itself to its contents again. The menu bar tray had the same problem and is fixed too.

## [0.4.2] - 2026-10-14

### Fixed
- MacMaster could crash while "focus follows mouse" was on and the pointer passed over one of its own windows. Window tiling and menu bar icon dragging now ask only the app under the pointer, never MacMaster itself.
- Building and installing no longer leaves a second copy of MacMaster that shows up twice in Spotlight and Launchpad.

## [0.4.1] - 2026-10-13

### Fixed
- MacMaster could still freeze, soon after launch or while the menu bar tray was in use. It read its own menu bar icons through Accessibility, which ran interface code off the main thread. It now reads and clicks its own icons directly. Window tiling, the window switcher and Dock previews also stopped querying MacMaster's own windows through Accessibility.

## [0.4.0] - 2026-10-13

### Added
- Battery: set the charge limit (80, 85, 90, 95 or 100%) from the battery menu bar dropdown. It is macOS's own charge limit, so it keeps working when MacMaster is closed. The same control is on the Battery page (now near the top) and in Power settings.

### Changed
- While the battery is held at the charge limit, MacMaster says so ("Not charging (80% charge limit)", "Held at 80%") instead of "paused by macOS".
- The battery dropdown says "Drawing from battery" instead of "Discharging" when the Mac is on the charger, and "Idle" when no power flows.
- "Checked 5 min ago" style times now update on their own.

### Fixed
- Installed memory showed as "17.18 GB" on a 16 GB Mac. Memory is now shown the way About This Mac shows it.
- Cleaner: items in a location that can't be removed were counted as freed space. They are now listed as failures.
- Uninstaller: files that were already gone were counted as removed and added to the space freed.
- Processes: the first refresh no longer lists every process at 0% in random order.
- Disk activity no longer shows a huge spike when a drive's counters reset.
- Toolbox: a card's arrow no longer stays visible after you leave the page.
- "1 cycles", "1 days" and similar counts now read correctly.

## [0.3.0] - 2026-10-13

### Fixed
- MacMaster could freeze for good, usually while you scrolled. Saving mouse stats in the background could deadlock with the interface. Settings changes no longer make any background work wait for the interface.
- The menu bar "next event" could freeze the same way when Calendar changed, at midnight, or after a clock change.
- Turning the menu bar "next event" off and on no longer piles up duplicate refreshes.

## [0.2.0] - 2026-10-13

### Added
- Mouse: hold a button and drag to switch Spaces, open Mission Control or App Exposé, scroll (grab and drag), scroll sideways, or run your own action for each direction.
- Mouse: about 30 new button actions: tabs, windows, undo/redo, media keys, volume, Spotlight, Notification Center, screenshot, lock screen, Page Up/Down and more, grouped in the picker.
- Mouse: settings for buttons 6 to 9, and pressing a button on your mouse selects it on the Mouse page.
- Updates: MacMaster checks GitHub for new versions once a day (can be turned off), plus "Check for Updates…" in the app menu and Settings.
- What's New window with this changelog, shown once after an update.
- Menu bar tray: hide menu bar icons behind a « button or keep them always hidden.
- Drop Shelf menu bar icon. The popover accepts drops, including screenshot thumbnails.
- Optional click redirect for Apple's Control Center and Clock icons. Off by default.
- Wi-Fi: Instant Hotspot and network automations.
- Clock: world map with a live day/night line, plus calendar events.
- Battery: charge limit, more menu bar glyphs and a low power tint.
- Sidebar groups, settings search (⌘F) and a dashboard launcher.

### Changed
- Spaces, Mission Control and similar actions now use the system's own shortcuts, so they work even if you turned those shortcuts off in System Settings.
- The mouse's Back and Forward side buttons now appear in the right places on the illustration.
- The old "Gestures" card is now each button's "Hold & drag" option. Existing gesture settings are carried over.
- One MacMaster menu bar icon. Its dropdown includes the Control Center controls.

### Fixed
- Clipboard history: clicking an item pastes it into the app you were using. Before, MacMaster's own window, or the desktop, came to the front.
- Menu bar popovers give focus back to the app you were in when they close.
- Window switcher: apps in the Stage Manager side strip show a preview instead of just their icon.
- Window switcher: no longer lists closed windows that an app keeps alive in the background, such as welcome screens.
- Instant Hotspot crash.

## [0.1.0] - 2026-10-13

### Added
- First release: dashboard, live stats in the menu bar, cleaner, optimizer, uninstaller, battery and power tools, keyboard remapping, mouse smooth scrolling and button remapping, window tiling, window switcher and Dock previews, clipboard history, Drop Shelf, Wi-Fi tools and world clock.
