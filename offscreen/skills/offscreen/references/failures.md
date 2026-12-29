# Failures seen in real runs, and their fixes

Each one happened in a real run: screen-recording sessions of desktop apps
(including a third-party Electron editor and a notch overlay) and offscreen's
own tests. The fix is what offscreen does now, or what you must do.

## The person's screen

- **One session ended another's run.** `up` was refused because another
  agent session held the run, but the same script went on: `launch` put its
  app on that session's monitor and `down` ended the run and quit the other
  session's app. *Fix:* every command, `down` included, refuses a run whose
  owning session is alive and is not an ancestor of the caller. Check that
  `up` succeeded before doing anything else.
- **A window parked on the person's screen.** A window made before AppKit
  listed the new display landed on the person's display, over their work.
  *Fix:* the daemon makes nothing for the monitor until `NSScreen.screens`
  lists it, and stops rather than fall back.
- **The pointer slid onto the fake monitor and vanished.** macOS puts a new
  display against a whole edge of another. *Fix:* the monitor is moved so it
  meets the real displays at one corner only. If macOS refuses (error 1006 on
  macOS 27.0), the fence puts the pointer back just inside the person's screen,
  30 times a second, with no event posted. macOS 27.2 grants the move.
- **The fake monitor became the main display.** This happens when the Mac's
  own screen is asleep or its lid is shut: every window of the person's moves
  onto it. *Fix:* the daemon checks `CGMainDisplayID()`, removes the monitor
  and stops.
- **The private display API broke after a macOS update.** `CGVirtualDisplay`
  is private. *Fix:* when it cannot be made, the daemon stops with that
  reason and never records or acts on the real screen. Every command checks
  that the display in state is still active, not main, and where it was.
  Never fall back to recording display 1.
- **An app's window or chat stayed on the person's screen after a run.** An
  Electron editor with an agent still working refused quit and force-quit,
  and kept running on the person's screen once the display was gone. *Fix:*
  `down` ends every launched app before the monitor goes: terminate, 5 s,
  force, SIGKILL. A daemon killed with SIGKILL is covered by its watchdog. If
  daemon and watchdog are both killed, the app's window lands on the person's
  screen until the next `up` or `down` cleans up.
- **Acting on "the front window" of an app the person uses.** A script that
  placed an app's front window moved one of the person's own Terminal
  windows. *Fix:* commands act only on pids the run launched or adopted,
  found by pid, never by name or front window.
- **`pkill` of a shared name** could kill another session's copy of an app.
  *Fix:* nothing is killed by name. Pids are checked against their start
  time, and profile leftovers are matched by the run's private profile path
  only.
- **Adopting the person's own window.** A stand-in window ended on another
  desktop after the run, and a person's window shows their account. *Fix:*
  don't. `adopt` refuses the front app. Put adopted windows back only after
  the monitor is gone (a frame set while it was still there left the window
  gone).

## Profiles and sign-ins

- **A Keychain dialog when an app ran with a separate HOME.** "Keychain Not
  Found" covered the window, and the app could not be quit behind it. *Fix:*
  keep the normal HOME; give the app a private user-data folder
  (`--profile`, which becomes `--user-data-dir` for Chromium and Electron
  apps).
- **A leftover worker or crashpad process.** An Electron app's agent worker
  (reparented to launchd) and its crashpad handler outlived the app. *Fix:*
  `down` also ends every process whose command line holds the run's profile
  path. Profiles must live under `~/.offscreen/profiles/` or `/tmp/` so that
  match is the run's alone.
- **MCP servers and account plugins started in the private profile.** Once
  signed in, an editor started a couple of dozen servers from the account
  (mail, chat, issue trackers), and the run sent real prompts. *Fix:* turn
  every one off in the private profile before a prompt is sent, and check the
  count.
- **Cocoa apps reopen their last windows.** A new instance shares the
  person's preferences. *Fix:* `launch` passes `-ApplePersistenceIgnoreState
  YES` to non-Chromium apps.

## Windows that move

- **Windows re-centre after they are placed, and onboarding windows jump.**
  An Electron editor restored its last frame, opened a second window at its
  default place, then its onboarding re-centred the window on the display
  under the pointer. *Fix:* `launch` holds the window at its frame until it
  stays 0.6 s (20 s at most). The daemon's keeper moves any window of a
  launched app that leaves the monitor straight back, and quits the app if
  one stays off for 3 s. Use the app's own flags too (`--skip-onboarding`,
  `--skip-welcome`).
- **A window that ignored its move read as steady.** *Fix:* steady means at
  the target, within a point, not merely unmoved.
- **A window shown on the person's screen while it was placed.** *Fix:*
  `launch` opens the app hidden and places its windows before showing them
  ("placed while hidden"). It counts any moment a window showed outside the
  monitor and says so.
- **"No Available Windows" on the capture display.** macOS draws this when an
  app with no window there is brought forward. *Fix:* never activate apps
  (offscreen does not). Keep the app's window on the monitor. In a cut, take
  those frames from elsewhere.

## Driving apps

- **Buttons that only appear on hover, or that Accessibility does not
  expose.** A "+" on a sidebar row showed only under the pointer, and a whole
  window's controls were missing from the tree, so a click missed twice.
  *Fix:* `tree` first. If the control is not there, use the app's own flag or
  keyboard route. If nothing reaches it, recreate the UI in HTML and film
  that. Use the real pointer only with `--hands-off` and a go.
- **Electron and Chrome build no accessibility tree until asked.** *Fix:*
  every read sets `AXManualAccessibility`, and `AXEnhancedUserInterface` only
  when the tree reads as almost empty. That flag made an editor say "Screen
  reader detected"; turning its accessibility support off in the private
  profile's settings stops that.
- **Prompts ran together when Return did not send.** A seeded draft
  swallowed Return, and four prompts ended up in one box. *Fix:* after each
  send, check that it was sent (the app's own state, or the field's value
  emptying) before typing the next. `click` and `type` report whether the
  app changed.
- **A menu item reads as disabled in a background app.** "Edit > Select All"
  in TextEdit is disabled while the app is not active. *Fix:* use `setvalue`
  or `press` on the element itself. Activating the app would take the
  person's focus.
- **Keys sent to "whatever is in front".** On a fake monitor that is the
  person's app: arrows meant for a notch overlay paged through the person's
  browser. *Fix:* `type` posts to the app's pid only. Hands-off typing
  activates the app, checks it is in front, and hands the front back.

## Recording

- **Recordings with gaps.** ScreenCaptureKit delivers frames only on change,
  and a recorder that drops frames while the encoder is busy leaves gaps.
  *Fix:* the recorder's own clock repeats the last picture, and only frames
  past a 2 s backlog count as dropped. In testing: 441 frames, 0 dropped,
  worst gap 18 ms.
- **The menu bar on camera** (the front app's name, a calendar event's
  title). *Fix:* the monitor's menu bar sits under a strip of its wallpaper,
  and the recorder leaves out every window that is not the run's.
- **The recording indicator and the shade under the menu bar** show in the
  picture. *Fix:* both are excluded before frame 0.
- **Swift CLI gotchas:** a `main.swift` global declared after a line that
  never returns is never initialized. `AVAssetImageGenerator` deadlocks
  without a run loop (read with `AVAssetReader`).
- **The disk.** A Swift build needs about 1.5 GB and a take about 300 MB.
  Check `df -h /` first.
