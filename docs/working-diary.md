# Working diary

Notes on the `remote/` work in this fork. The rest of the repository is the
upstream OPPO Pad Mini port and is not changed here.

## 2026-12-21: remote access kit, our own host, desktop stream, virtual display

**TL;DR.** The upstream project boots macOS natively on the OPPO Pad Mini and
cannot be repeated on an iPad mini 7, an iPhone or a Galaxy Tab. This fork adds
`remote/`: the same result by remote, with the Mac at home and the tablet as its
screen. It has setup scripts for the tools already owned (Tailscale, Rex, Yosei)
and our own host: a browser terminal and a desktop stream with a virtual display
sized to the device. All of it works on the development Mac. None of it has been
tried on a real tablet or over the tailnet yet.

**Done**

- `remote/scripts/doctor.sh`: read-only readiness check for the home Mac
  (Tailscale, Rex on the tailnet, Yosei, sharing, sleep, FileVault).
- `remote/scripts/setup-host.sh`: puts Rex on the tailnet, keeps it on with a
  login item, stops sleep on power, opens Sharing settings; asks before each step.
- `remote/scripts/tablet-tune.sh`: larger Dock, sidebars and scroll bars for
  finger use, adapted from `tools/tablet/opd-smallscreen-tune.sh`, with `reset`.
- `remote/host` (Go): `remoteos-host` keeps shell sessions alive on the Mac and
  serves a touch terminal (xterm.js, key row, replay on reattach).
- `remote/host/capture` (Swift): `remoteos-capture` captures a display with
  ScreenCaptureKit, encodes low-latency H.264 with VideoToolbox, and posts mouse
  and key events. The host starts it on the first viewer and stops it 20 s after
  the last. The browser decodes with WebCodecs.
- Virtual display: the page reports its screen area, the helper creates a Retina
  display of that shape and mirrors the real screens to it (or extends, or off).
  Phones get a scaled-up desktop; a Size button changes it.
- A cloud server was set up as a Tailscale peer relay (steps in `remote/README.md`).

**Why these choices**

- WebSocket plus WebCodecs instead of WebRTC: one HTTPS connection works through
  an embedded tailnet node with no ICE, and the code stays small. The cost is
  TCP head-of-line delay on bad links.
- Capture and input in a separate Swift helper: ScreenCaptureKit and VideoToolbox
  have no Go bindings worth trusting, and a helper can be killed without losing
  terminal sessions.
- Keyframes on request, not on a timer: a still screen sends almost nothing, and a
  viewer that falls behind skips to a fresh keyframe.
- Identity from the network: tailnet mode admits only the owner of the device;
  local mode refuses any non-loopback address because it has no sign-in.
- Peer relay as a preferred path, not a forced one: Tailscale has no setting to
  forbid direct connections, and forcing every packet through a far server would
  add about 200 ms each way when tablet and Mac are near each other.

**Hard parts**

- `rex server install` does not support macOS, and `rex server tailscale on` lasts
  only until the server stops, so a LaunchAgent re-enables it.
- A still screen produces no frames, so a new viewer would see nothing; the helper
  keeps the last frame and re-encodes it as a keyframe on request.
- Two viewers with different screen shapes would restart capture in a loop; the
  first shape is kept and later viewers share it.
- The on-screen keyboard changes the page height; only a width change (rotation)
  rebuilds the virtual display.
- `CGVirtualDisplay` has no public header; `capture/CGVirtualDisplay.h` declares
  it and the helper checks at run time that the class exists.
- The interactive shell aliases `open` to another program; scripts call
  `/usr/bin/open`.

**Checked**

- Terminal: create, attach, replay after reattach, exit, delete; cross-site and
  wrong-host requests refused; typing, up arrow and sticky ctrl in desktop Chrome.
- Desktop: first frame in about 0.25 s, second viewer in 8 ms, Chrome decoded
  1920x1240 at about 27 fps, a pointer move from the page landed at the expected
  point on the Mac.
- Virtual display through the host: 1132x644 pt (iPad mini landscape), 744x1032 pt
  (portrait), 1744x600 pt (phone, scaled); second viewer shared the first shape;
  mirror mode switched the built-in display to mirroring and restored it after.

**Not verified**

- Any real iPad, iPhone or Android browser. Safari's WebCodecs decoder is the
  main risk.
- `--tailnet` mode end to end (compiles; needs a first sign-in and HTTPS
  certificates on the tailnet).
- Clicks, typing and touch gestures on the desktop page; only pointer movement
  was exercised, to avoid clicking on a live desktop.
- The peer relay carrying traffic; it waits for the server's tailnet sign-in, a
  cloud ingress rule and a grant in the tailnet policy.
- `setup-host.sh` as a whole script; its steps were run by hand.

**Open**

- Test on the iPad mini over the tailnet, then fix what Safari needs.
- Audio, pinch zoom, clipboard sharing, start at login, sessions that survive a
  host restart.
- Android has no Rex or Yosei client; our browser host is the path there.
