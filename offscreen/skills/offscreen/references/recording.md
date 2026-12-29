# Recording with offscreen

## A plain screen recording

```sh
O=~/.claude/skills/offscreen/bin/offscreen
$O up --size 1440x900 --wallpaper ~/path/plate.png   # the film's desktop, or the plain #edebe7
$O launch "/path/to/Dev Build.app" --frame 0,0,1440,900
$O record start --out take.mov --fps 60
# drive it: the app's own control hooks, then tree/press/setvalue/menu, then pid-targeted click/type
$O record stop     # frames, dropped, late, worst gap; NOT OK past 0.5% dropped
$O down
```

- The file is HEVC (H.264 where there is no hardware HEVC) at the monitor's
  pixel size, a constant frame rate, a key frame every second. It has no
  pointer: draw one in the cut where the film needs a hand.
- Every window that is not the run's is left out of the picture, including
  any window of the person's that crosses the monitor and the monitor's menu
  bar items. The list is read twice a second, so an app launched mid-recording
  is included.
- Cuts, proxies and encodes after the take run at low priority, one at a time.
- Size: 1440 x 900 at 2x by default, which records 2880 x 1800. Review at
  1080p; 4K masters are rarely worth their cost.

## Films with a filming kit

A filming kit (a tool that storyboards, performs and cuts UI films) can use
offscreen as its stage:

- **Storyboard passes and set photos** are input-free, like every offscreen
  command. Have the app perform its own steps through its hooks, and take a
  `shot` per frame.
- **A take that needs a real hand** (a drag, a hover) is offscreen's rung 4.
  The person must be away from the Mac and must have said go. Prefer a take
  the app performs itself, recorded with `record`, when the story needs no
  real hand.
- **Cutting** (zooms that follow the action, a drawn cursor, cuts on the
  beat) happens after `record stop`, from the file and a log of when each
  step happened. Keep that log on the same clock as frame 0.

offscreen holds one lock across sessions. Don't run another tool that makes
its own virtual display while `offscreen up` is running: `up` refuses while
`/tmp/director.lock` is held, but other tools do not know about offscreen.

## Checking a take before anyone watches

- `record stop` must say 0 dropped (or under 0.5%) and not `NOT OK`.
- Look at a still: `ffmpeg -ss 2 -i take.mov -frames:v 1 -vf scale=1440:-2 still.jpg`
  (at low priority). Nothing private, no menu bar, the app where it should
  be.
