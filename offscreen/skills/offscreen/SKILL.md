---
name: offscreen
description: Use whenever testing, driving or recording a desktop app, a dev build, a browser app, or a third-party app on the person's Mac, so their screen is never taken over. Makes a hidden monitor (a virtual display only screenshots and recordings can see), launches the app there in the background, drives it through Accessibility or pid-targeted events, takes screenshots and 60 fps recordings of that monitor alone, and puts everything back. Web apps go headless with Playwright instead. It is also the base for screen recordings and for filming kits.
---

# Offscreen

Test or record an app on a monitor the person cannot see, while they keep
working on theirs. One command, `bin/offscreen` (build it once: `scripts/build.sh`).

```sh
O=~/.claude/skills/offscreen/bin/offscreen
$O up                                   # hidden monitor + notice (bottom-left of their screen)
$O launch TextEdit --open /tmp/note.txt # background launch, window onto the hidden monitor
$O tree TextEdit                        # what Accessibility can see and press
$O setvalue TextEdit AXTextArea "hello" # type with no keyboard
$O shot --out before.png                # the hidden monitor only, other windows left out
$O record start --out take.mov; …; $O record stop   # 60 fps, reports frames, drops, worst gap
$O down                                 # ends what it started, puts everything back (safe twice)
```

Everything else: `offscreen` with no arguments prints the usage;
`offscreen status` shows what is up; `offscreen selftest` proves the input
gate, the takeback, the monitor's corner and the profile guard with no input.

## Rules

- **Never use the person's screen, pointer, keyboard or focus.** Apps open
  hidden and never activate; `launch`, `click`, `type` and the Accessibility
  commands check the front app before and after and say so if it changed.
- **Never use the person's own app profiles.** Any app with sign-ins gets a
  private profile (`launch --profile ~/.offscreen/profiles/<app>`). Keep the
  normal HOME (a moved HOME brings up a Keychain dialog). Turn MCP servers and
  plugins off in that profile before anything sends a prompt.
- **Nothing private on camera.** `shot` and `record` leave out every window
  that is not the run's, and the monitor's menu bar is covered. Use fixture
  data and throwaway projects. Delete any picture that caught the person's
  own things.
- **The person's own screen is recorded only with their go, every time.**
  `record start --with-main` films their main display with everything on
  it. Ask in chat for that recording, use it only for what they agreed to,
  and delete what you do not need.
- **The notice is up whenever the hidden monitor exists.** The daemon shows
  it first and takes it away last. There is no flag to hide it.
- **Cleanup always runs.** `down` when done. If the daemon is killed, its
  watchdog cleans up within 0.2 s; if that is gone too, the next `up` or
  `down` does it. A run also ends when the session that started it exits.
- **`down` as soon as a check is done**, not at the end of the task: the
  notice is on the person's screen until then. Going back to code is a
  `down`; the next `up` takes about 4 s. As a backstop a run ends by itself
  5 minutes after the last offscreen command (`up --idle <min>`, 15 at most,
  for a long step you drive some other way) and quits the apps it launched.
  A recording holds it up to 30 minutes.
- **One session at a time.** `up` refuses while another session holds the
  lock (`offscreen status` says who), and while another hidden-monitor tool
  holds `/tmp/director.lock`. Every other command, `down` included, refuses
  a run whose owning session is still alive and is not this one.
- **Heavy renders and encodes run at low priority**, one at a time
  (`taskpolicy -c utility …` or `nice -n 10 …`, or your own heavy-job
  wrapper). So do headless browser batches. A real-time `record` runs as is:
  lowering its priority would drop frames.
- **Act only on what the run started.** Every command takes a run's own app
  (launched or adopted); it refuses any other process. Nothing is ever killed
  by name: `down` ends pids it recorded, checked by start time, plus whatever
  runs under the run's private profile folder.
- **`adopt` is for a window this session opened outside offscreen.** Never
  the person's own window: it shows their account and their work, and what
  you type into it runs there.

## The input ladder: first rung that works

1. **The app's own test hooks or dev flags**, or for a web app, **Playwright
   or CDP headless with no monitor at all** (below).
2. **Accessibility:** `tree`, `press`, `setvalue`, `menu`. No pointer, no keys.
3. **Pid-targeted events:** `click <x> <y> --app A`, `type <text> --app A`.
   They go into that app's process alone, and the command checks that the app
   changed. Points are the hidden monitor's, from its top-left (`tree` prints
   centres in the same points).
4. **The real pointer and keyboard**, only with `--hands-off` and only
   after the person says go in chat. The notice turns to "Hands off". The
   daemon waits until they have been idle 60 s (HIDIdleTime), stops on any
   key, click, scroll or move of theirs, then puts the pointer and the front
   app back. If a step needs this and you have no go, stop and ask.

| What | Use |
| --- | --- |
| A desktop app you build (a dev build) | Its test hooks or dev flags first (control lines, a preview fixture), then Accessibility, on the hidden monitor |
| A third-party desktop app (an editor such as Cursor, a chat client) | Private profile, then Accessibility. Where automation cannot reach it (hover-only buttons, a tree with no controls), recreate its UI in HTML and film that |
| A browser app (localhost or a remote URL) | Playwright headless, no monitor |
| A screen recording or film | `record` on the hidden monitor, then cut it (references/recording.md) |

## Web apps: headless, no monitor

No window opens, so nothing can reach the person's screen. Run it at low
priority.

```js
// check.cjs: node check.cjs <url> <out.png>
const { chromium } = require("playwright");
(async () => {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 2 });
  await page.goto(process.argv[2], { waitUntil: "networkidle" });
  await page.getByRole("button", { name: "Go" }).click();
  await page.screenshot({ path: process.argv[3] });
  await browser.close();
})();
```

- **Localhost dev server:** start it on a free port (never a shared one),
  wait for it to answer, run the check, stop the server. Example:
  `pnpm dev --port $PORT & until curl -sf localhost:$PORT >/dev/null; do sleep 1; done`.
- **Remote URL (staging, production):** the same script with the URL. Use a
  fresh context (Playwright's default), never the person's browser profile.
  A sign-in uses a test account, only on a test host the person named.
- **Playwright not installed in the project:** `npm i -D playwright`, or
  borrow another project's with `NODE_PATH=<that project>/node_modules`
  (CommonJS only: ESM ignores NODE_PATH). Browsers are cached in
  `~/Library/Caches/ms-playwright`.
- **Video of a page:** `browser.newContext({ recordVideo: { dir } })`, or an
  exact frame-by-frame capture with `page.screenshot` on a fixed clock.

## Commands

| Command | What it does |
| --- | --- |
| `up [--size 1440x900] [--scale 2] [--wallpaper png] [--idle 5] [--owner pid]` | Takes the lock, starts the daemon (monitor, notice, watchdog), prints the display ID and frame |
| `down` | Recorder, launched apps and profile leftovers ended; monitor removed; adopted windows put back; state cleared. Safe to run twice |
| `status` | Daemon, owner, monitor, notice, launched apps and their windows, recorder |
| `launch <app\|bundle id\|.app> [--profile dir] [--open file] [--frame x,y,w,h] [-- args]` | New hidden instance, placed while hidden, held at the frame; quit if its window will not stay |
| `adopt <pid\|app>` | Moves a running app's main window over; `down` puts it back |
| `shot [--out f.png] [--window app]` | The hidden monitor (or one window) at 2x, other processes' windows left out |
| `record start [--out f.mov] [--fps 60]` / `record stop` | ScreenCaptureKit at a constant rate; stop prints frames, dropped, late, worst gap |
| `record start … --with-main [--main-out f.mov]` | Also records the person's main display (every window, the notice and the pointer) in the same process; stop prints both files and both frame-0 times on the uptime clock. Only with the person's go in chat, each time |
| `tree <app>` | Every named element, with its role and centre in monitor points |
| `press <app> "A>B"` | Presses each named element in turn (Accessibility) |
| `setvalue <app> <field> <text>` | Sets a field by identifier, title, placeholder, role (`AXTextArea`) or `focused`, and reads it back |
| `menu <app> "File>Open…"` | Presses a menu item without opening any menu |
| `click x y --app A [--hands-off]`, `type text --app A [--hands-off]` | Rungs 3 and 4 of the ladder |
| `notice --preview <folder> [--thumb png]` | Every look of the notice drawn off screen, for review |

State lives in `~/.offscreen/` (`state.json`, `lock/`, `daemon.log`,
`last.json` with the last run's notice log and pointer records).

## The notice

A solid black (#000000) quarter-pill at HUD scale, 56 pt tall and as wide as
its text (up to 340 pt), that grows out of the bottom-left corner of the
person's main screen and reads as the bezel itself: where it meets the
screen's left and bottom edges it flares into the bezel with a 10 pt concave
fillet, as the notch does. It shows the icon of the app running off screen
("+1" when there are more), "Testing / Recording / Driving <app>" (a long
name is cut in the middle at 180 pt), a short second line ("Offscreen",
a red dot and "0:12" while recording, "Hands off"), and a 2 fps thumbnail
of the hidden monitor. The shape grows out of the corner on a spring and the
content fades and blurs in after it; it leaves in reverse. When what it says
changes, the width springs and the old labels fade and blur out (0.08 s)
before the new ones come in (0.16 s), so two never overlap. Real input is sent
only while the window server lists it on screen in its hands-off state.
Previews, motion strips and 4x crops of both fillets: `assets/notice/` at
the repository's root (`offscreen notice --preview <folder>` redraws them).
The director kit builds this notice and the hidden monitor in from
`scripts/src/notice.swift` and `monitor.swift`, so keep those two files free
of anything else in offscreen.

## When it goes wrong

`references/failures.md` lists every failure seen in real runs, with its fix.
Read it before driving a third-party app. `references/recording.md` covers
how to film with this.
