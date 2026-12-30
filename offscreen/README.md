# Offscreen

[![A 20 second demo: a prompt is sent, the notice grows out of the screen's corner, its thumbnail opens into the hidden monitor where an app is clicked and typed into by itself, then both screens side by side, the Displays settings, and the notice leaving](assets/demo.webp)](assets/demo.mp4)

<sub>The hidden monitor and the Displays settings are real recordings. "Your screen" is drawn, and the pointer on the hidden monitor was added in the edit. [Full quality](assets/demo.mp4)</sub>

Test, drive or record a Mac app on a hidden monitor, so your own screen, pointer, keyboard and focus are never taken over. An agent can run a dev build, a third-party app or a screen recording while you keep working.

## Status

**v0.1.0, thin dogfood.** Smoke-tested on one Mac (macOS 27.2) with TextEdit: up, launch, screenshots, a 60 fps recording with 0 dropped frames, typing through Accessibility and by pid, down twice, and cleanup after a SIGKILL. The `--hands-off` path (the real pointer and keyboard) has not been run yet. Neither has `record start --with-main`, which also films your main display.

## What it does

![System Settings › Displays listing a second display named Offscreen beside the built-in one, with the offscreen notice in the bottom-left corner of the screen: "Testing TextEdit", "Offscreen"](assets/hero.png)

- Makes a virtual display that only screenshots and recordings can see, at one corner of your displays so your pointer cannot slide onto it.
- Launches apps there hidden and in the background, places their windows before they show, and keeps them there.
- Drives them through Accessibility (`tree`, `press`, `setvalue`, `menu`) or events posted to the app's process alone.
- Takes screenshots and constant-rate recordings of that monitor, with every window that is not the run's left out.
- Shows a notice in the bottom-left corner of your screen for as long as the hidden monitor exists, with the app, what is being done, and a live thumbnail.
- Ends exactly what it started and puts everything back, even after a crash.

## Requirements

- macOS 14 or later on Apple silicon.
- The Xcode command-line tools (`xcode-select --install`) to build the Swift binary.
- Screen Recording and Accessibility permissions for the app that runs it (your terminal, or your agent's app).
- For web apps: Node and Playwright (headless, no monitor).

## Install

```bash
npx skills add tjcages/skills --skill offscreen --global --agent '*' --yes
~/.claude/skills/offscreen/scripts/build.sh
```

Or clone this repository, run `skills/offscreen/scripts/build.sh`, and link `skills/offscreen` into your agent's skills folder.

## Quick start

```bash
O=~/.claude/skills/offscreen/bin/offscreen
$O up                                     # the hidden monitor and the notice
$O launch TextEdit --open /tmp/note.txt   # opens hidden, lands on the hidden monitor
$O setvalue TextEdit AXTextArea "hello"   # types with no keyboard
$O shot --out shot.png                    # a picture of the hidden monitor only
$O down                                   # ends what it started; safe to run twice
```

`offscreen selftest` checks the input gate, the corner placement and the profile guard without sending any input. `offscreen notice --preview <folder>` draws every state of the notice, with its motion, off screen. The skill's rules and the input ladder are in [`skills/offscreen/SKILL.md`](skills/offscreen/SKILL.md).

## Limits

- **Private API.** The hidden monitor is a `CGVirtualDisplay`, a private CoreGraphics class. A macOS update can break it. offscreen then stops and says so, and never falls back to your real screen.
- **Keystrokes.** A background app only takes input through Accessibility, its own hooks, or events posted to its process. Apps that need the real pointer or keyboard (hover-only buttons, some menus) need `--hands-off` and your go: it waits until you have left the Mac for 60 s and stops on your first touch.
- **One run at a time** across all sessions on a Mac.
- **The recording indicator.** macOS's screen-capture indicator may show while the hidden monitor is up, because the notice's thumbnail is a small live capture.

## Layout

```
README.md, LICENSE
assets/hero.png           System Settings › Displays with the hidden monitor, captured with offscreen
assets/notice/            the notice's states, motion and 4x junction crops, drawn by `offscreen notice --preview`
skills/offscreen/
  SKILL.md                when and how an agent uses it
  references/             failures seen in real runs; recording
  scripts/build.sh        builds bin/offscreen
  scripts/src/*.swift     the command and its daemon (the director kit builds in monitor.swift and notice.swift)
```

## License

MIT
