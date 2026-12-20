# RemoteOS: the OPPO Pad Mini experience on an iPad mini 7 or Galaxy Tab, by remote

The upstream project boots macOS natively on the OPPO Pad Mini's own Snapdragon
chip. That cannot be repeated on an iPad mini 7 (locked boot chain) or a Galaxy
Tab A11+ (different chip, no port), and none of the boot images, drivers or
flashing scripts in this repository may be used on them.

What can be reproduced is the result: a full macOS desktop and a coding terminal
in your hands on a small tablet. Here the Mac stays at home and the tablet is its
screen, reached over Tailscale.

## How the pieces fit

| Need | Tool | Path |
|---|---|---|
| Private network from anywhere | Tailscale | Mac, tablet and Rex's own node in one tailnet |
| Coding terminal that keeps running | Rex server on the Mac, Rex app on the tablet | `https://<name>.<tailnet>.ts.net`, owner-only |
| Full macOS desktop | Yosei for Mac + Yosei on the iPad | same tailnet, or USB-C / Wi-Fi at home |
| Fallback desktop and rescue shell | macOS Screen Sharing, Remote Login | tailnet only |

Rex sessions live on the Mac, so an agent keeps working when the tablet sleeps or
loses signal, and the tablet picks the session up again later.

## Upstream feature, and its remote equivalent

| OPPO Pad Mini (native) | iPad mini 7 (remote) |
|---|---|
| Direct touch and trackpad mode with multi-finger gestures | Yosei Direct Touch and Trackpad modes |
| On-screen keyboard with terminal shortcut bar | Yosei's modifier and per-app key row; Rex's own terminal keys |
| Native panel resolution, portrait and landscape | Yosei virtual display sized to the iPad, both orientations |
| 144 Hz | 60 Hz (the iPad mini 7 panel limit; Yosei goes to 120 on ProMotion iPads) |
| Pencil | Apple Pencil with pressure and tilt through Yosei |
| Speakers and microphone | Mac audio on the iPad, iPad as the Mac's microphone |
| Small-screen tuning (`opd-smallscreen-tune.sh`) | `remote/scripts/tablet-tune.sh`, the same idea for any Mac |
| Works with no network | Needs a connection; a relayed Tailscale path adds lag |

## Device support

**iPad mini 7:** fully covered. Yosei needs iPadOS 26 or later and a Mac with
Apple silicon on macOS 26 or later. Rex for iPad is on the App Store.

**Samsung Galaxy Tab A11+:** not covered by either app today. Yosei has no
Android version, and Rex's Android client is announced but not released. Until
then, untested fallbacks over the same tailnet are Termius (SSH into the Mac) for
a terminal and a VNC viewer pointed at macOS Screen Sharing for the desktop.
Neither attaches to Rex sessions the way the Rex app does.

## Setup

On the Mac that stays at home:

```bash
bash remote/scripts/doctor.sh        # read-only: what is missing
bash remote/scripts/setup-host.sh    # asks before each change
bash remote/scripts/tablet-tune.sh apply   # optional; undo with "reset"
```

Then by hand:

1. Tailscale admin console: turn on MagicDNS and HTTPS certificates (Rex's
   tailnet address needs both).
2. Install Yosei for Mac from <https://yosei.app/get>, grant Screen Recording and
   Accessibility, and set it to open at login.
3. On the iPad: install Tailscale, Rex and Yosei. Sign in to the same tailnet.
   Scan the QR code from `rex server tailscale pair` in Rex. In Yosei, pair with
   the six-digit code, or use Add by Address with the Mac's tailnet name.
4. In the Tailscale app, check that the Mac shows a direct connection, not a relay.

A MacBook Pro sleeps when its lid closes. Yosei's Mac menu has "Stay awake when
closed", but a session must be started once with the lid open, and the Mac sleeps
two minutes after you disconnect. The Mac mini is the better always-on host. With FileVault on, a restarted
Mac waits at the unlock screen and nothing is reachable until it is unlocked.

## On mobile data

- Yosei on the iPad: turn on "Keep Mobile Data Ready" (Connection) so a session
  moves off Wi-Fi quickly, and pick the Low Data quality on slow or metered links.
- Yosei on the Mac: Display > Quality offers Automatic, Crisper Text and Less Data.
- Away from home Tailscale may relay at first. Allowing incoming UDP on the home
  network lets it find a direct path.
- A Mac serves one Yosei device at a time. Rex has no such limit.

Other iPads: any iPad on iPadOS 26 runs both apps, including the iPad Pro
12.9-inch 3rd generation and 11-inch 1st generation onwards. ProMotion models get
up to 120 fps.

## Sources

- Yosei help: <https://yosei.app/help>

- Yosei: <https://yosei.app>, <https://apps.apple.com/app/id6822048555>
- Rex remote access: <https://www.superlogical.com/rex/docs/linux/remote-access>
- Rex CLI reference: <https://www.superlogical.com/rex/docs/reference/cli>

## Our own host (`remote/host`)

A second path that needs no app on the tablet, so it also covers Android. One Go
program on the Mac keeps shell sessions alive and serves a touch terminal to any
browser.

```bash
remote/host/build.sh            # builds remoteos-host and remoteos-capture
remote/host/remoteos-host       # this Mac only: http://127.0.0.1:7420
remote/host/remoteos-host --tailnet   # joins the tailnet as "remoteos", HTTPS, owner-only
```

Terminal (`/`):

- Sessions live on the Mac. Closing the page or losing signal does not end them;
  any device reattaches and gets the recent output replayed (512 KB per session).
- Key row for touch: esc, tab, sticky ctrl and alt, arrows with key repeat, ^C ^D
  ^Z ^L ^R, home/end/page keys, common symbols, paste. The page resizes above the
  on-screen keyboard and reconnects by itself.

Desktop (`/desk.html`):

- `remoteos-capture` (Swift) captures the display with ScreenCaptureKit, encodes
  low-latency H.264 with VideoToolbox, and posts mouse and key events. The host
  starts it when the first viewer connects and stops it 20 s after the last leaves.
- The browser decodes with WebCodecs and draws to a canvas. A viewer that falls
  behind skips to a fresh keyframe instead of queueing stale frames.
- Touch mode: tap to click, drag to drag, hold for right click. Trackpad mode:
  slide to move, tap to click, hold then slide to drag. Two fingers scroll, a
  two-finger tap right-clicks. Mouse, pen and hardware keyboards work directly.
- Key row with sticky ⌘ ⌃ ⌥ ⇧, arrows, common shortcuts, Mission Control and
  Space switching. "Keyboard" raises the on-screen keyboard.
- Virtual display: the page tells the Mac the shape of its own screen area, and
  the Mac creates a Retina screen of exactly that shape, so the desktop fills the
  tablet or phone with no bars. Rotating the device rebuilds it. Phones get more
  points than they have so macOS windows still fit; the "Size" button changes
  how much desktop fits (auto, 1x, 1.25x, 1.5x, 2x).
- `--desk-arrange mirror` (default) makes the Mac's real screens show the
  virtual one while someone is connected, so every window is on it. `extend`
  adds it as an extra screen and leaves the real one alone. `off` streams the
  Mac's own screen. Everything returns to normal when the viewer leaves.
- With two viewers, the first one's screen shape is kept and the second shares it.
- Flags: `--desk-fps` (30), `--desk-bitrate` (8000000), `--desk-width` (2800).
- macOS asks once for Screen Recording and Accessibility, for the app that runs
  the host (the terminal you start it from).
- The page needs HTTPS or localhost, because browsers only decode video on
  secure pages. `--tailnet` provides HTTPS.

Both:

- `--tailnet` embeds the tailnet device in the program (no Tailscale app needed on
  the Mac) and admits only the account that owns that device. Local mode refuses
  any non-loopback address because it has no sign-in.
- Requests for another host name or from another website are refused.

The virtual display uses CoreGraphics classes that have no public header
(`capture/CGVirtualDisplay.h`), so a macOS update can break it; the helper then
reports it and `--desk-arrange off` still works.

Not built yet: audio, pinch zoom, clipboard sharing, start at login, and
session survival across a host restart.

## Relay through our own server (option A)

When a tablet and the Mac cannot connect directly, Tailscale normally falls back
to its shared relays. The Oracle server in Stockholm (`ssh oracle`, tailnet name
`oracle-sthlm`) is set up as a peer relay, which Tailscale tries before its own.
Direct connections are still used when they work; Tailscale has no setting to
forbid them.

On the server (done):

```bash
sudo tailscale up --hostname=oracle-sthlm --accept-dns=false --accept-routes=false
sudo tailscale set --relay-server-port=40000 --relay-server-static-endpoints="<server public IP>:40000"
# iptables: UDP 40000 accepted, saved in /etc/iptables/rules.v4
# (previous rules kept in /etc/iptables/rules.v4.bak-remoteos)
```

By hand:

1. Oracle Cloud console: add an ingress rule for UDP 40000 from 0.0.0.0/0 to the
   instance's security list or network security group.
2. Tailscale admin console, Access controls: add a grant that lets your devices
   use the relay. Do not use `*` as the source.

   ```json
   {
     "src": ["autogroup:member"],
     "dst": ["<tailnet IP of oracle-sthlm>"],
     "app": { "tailscale.com/cap/relay": [] }
   }
   ```

Check from the Mac: `tailscale status | grep peer-relay` shows the relayed peers.
Undo on the server: `sudo tailscale set --relay-server-port=""` and remove the
iptables rule.
