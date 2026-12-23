<div align="center">

<img src="Tools/icon.png" width="140" alt="Encore">

# Encore

**Your old MacBook still has a job.**

Turn it into a second display for your new one.

[![CI](https://github.com/chachasmooth/Encore/actions/workflows/ci.yml/badge.svg)](https://github.com/chachasmooth/Encore/actions/workflows/ci.yml)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey.svg)](#requirements)
[![Status](https://img.shields.io/badge/status-working-brightgreen.svg)](#status)

</div>

---

## Status

It works end to end. Install it on both Macs, pair them with a short code, and the spare becomes a second display you can drag windows onto.

Verified across two Macs over Wi-Fi, an M5 MacBook Air streaming to an M1 Air: 47 to 49 fps, peaking at 51 Mb/s while a window was dragged around. Windows dropped onto the second screen land there and stay there. The cursor crosses onto it.

| Milestone | State |
|---|---|
| **1. Virtual display** | Working, verified on macOS 26.5 and 27 |
| **2. Capture frames off that display** | Working, verified on macOS 26.5 and 27 |
| **3. Encode and decode as HEVC** | Working, verified on macOS 26.5 and 27 |
| **4. Send frames over the network** | Working, verified across two Macs |
| **5. Client that displays them fullscreen** | Working, verified across two Macs |
| **6. One app, pick a role, done** | Working, unsigned so it needs one command to open |

Still rough in places. It has been tested by one person, so expect to find things I have not.

**Versions 0.4.0 and 0.4.1 have only been tested on one Mac**, with the host and the spare running side by side on macOS 27. The two-Mac results above are from earlier versions. I no longer have a second Mac, so if you have two, a [compatibility report](https://github.com/chachasmooth/Encore/issues/new?template=compatibility_report.yml) would really help, even if everything works.

I am not a developer and this is my first project, which is worth knowing before you read the source.

## What it does

Open Encore on both Macs, pair them with a short code, and the spare one becomes a second display for the main one. Drag windows onto it, park your reference docs there, extend your desktop the way you would with any monitor.

macOS treats it as attached hardware. The cursor crosses onto it. Windows remember where they were. It appears in System Settings alongside anything else you have plugged in.

## What it won't do

It will not replace what macOS already has if that works for you. [AirPlay to Mac](https://support.apple.com/en-us/108046) lets one Mac act as a display for another, on most Macs from 2018 onwards running macOS 12 or later. It is built in and supported by Apple, so try it first. Encore is an open source alternative that sends the spare's full native resolution. The two have not been measured against each other.

Encore is built on private system API, which carries real costs. See [Caveats](#caveats).

Protected video will not show up. Netflix, Apple TV+ and anything else using DRM will render as a black rectangle. macOS blocks screen capture of protected content at a level no application can reach around.

It will also never appear on the Mac App Store. Private API disqualifies it.

## Requirements

- Two Apple Silicon MacBooks, M1 or newer, running macOS 14 (Sonoma) or later
- Both on the same Wi-Fi network
- Screen Recording permission on the host Mac

No cable. Every M-series MacBook has hardware HEVC encoding and decoding, which is why the requirement is drawn there. Intel Macs are untested.

A compressed stream needs a few Mb/s, which any modern Wi-Fi handles comfortably, so bandwidth is not the constraint. Consistency is. Wi-Fi's problem is not its average latency but its occasional spikes, and a display that is reliably 30 ms behind feels far better than one that is usually 20 ms and jumps to 120 ms. Encore drops stale frames rather than queueing them for exactly this reason.

A Thunderbolt cable or a pair of USB-C Ethernet adapters will both be faster and steadier, and they work with no extra setup because the transport is ordinary TCP over whichever interface exists. Neither is required.

Encore pairs with a twelve character code shown on the host, new each time you start it. That code becomes the TLS pre-shared key for the connection, so a machine that does not have it cannot complete the handshake and never receives a frame. Both Macs need the same version of Encore.

### Supported panels

The spare MacBook gets a virtual display matching its own screen exactly, so nothing is rescaled.

| Model | Native | Sent as |
|---|---|---|
| Air 13.3-inch (M1), Pro 13.3-inch (M1, M2) | 2560×1600 | 1280×800 at 2x |
| Air 13.6-inch (M2 onwards) | 2560×1664 | 1280×832 at 2x |
| Air 15.3-inch (M2 onwards) | 2880×1864 | 1440×932 at 2x |
| Pro 14.2-inch (M1 Pro onwards) | 3024×1964 | 1512×982 at 2x |
| Pro 16.2-inch (M1 Pro onwards) | 3456×2234 | 1728×1117 at 2x |

Six models, five resolutions, and Apple has not changed any of them between the M1 and the M5.

## How it works

```
        HOST MAC                                   CLIENT MAC
   (the one being extended)                     (the spare laptop)

  ┌─────────────────────────┐                ┌─────────────────────┐
  │  Virtual display        │                │                     │
  │  macOS sees a monitor   │                │                     │
  │  that does not exist    │                │                     │
  └───────────┬─────────────┘                │                     │
              │ frames                       │                     │
  ┌───────────▼─────────────┐                │                     │
  │  ScreenCaptureKit       │                │                     │
  │  capture that display   │                │                     │
  └───────────┬─────────────┘                │                     │
              │ CVPixelBuffer                │                     │
  ┌───────────▼─────────────┐                ┌─────────▼───────────┐
  │  VideoToolbox           │                │  VideoToolbox       │
  │  hardware HEVC encode   │                │  hardware decode    │
  └───────────┬─────────────┘                └─────────┬───────────┘
              │                                        │
              └────────────── Wi-Fi ───────────────────┘
                    paired, TLS, stale frames dropped
```

Step one carries all the risk. macOS exposes no public way to register a virtual monitor, so Encore calls four undocumented CoreGraphics classes. Every one of those calls lives in [a single file](Sources/CVirtualDisplay/ENVirtualDisplay.m). When Apple eventually changes something, one small well-marked place breaks instead of the whole application.

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) covers the details, including three display APIs that each fail in a different way and cost a lot of debugging time.

## Installing

```bash
curl -fsSL https://raw.githubusercontent.com/chachasmooth/Encore/main/install.sh | bash
```

That downloads the latest release, puts it in `/Applications`, and clears the macOS quarantine flag. Then open it from Spotlight.

The quarantine step is needed because Encore is not signed with a paid Apple Developer certificate, so macOS treats it as an unidentified download and refuses to open it. The install script says so while it runs rather than doing it quietly.

If you would rather not pipe a URL into a shell, which is a reasonable thing to prefer, do the same three things by hand. Download `Encore.zip` from [Releases](https://github.com/chachasmooth/Encore/releases), unzip it into `/Applications`, then:

```bash
xattr -dr com.apple.quarantine /Applications/Encore.app
```

## Using it

Open Encore on both Macs.

On the Mac you want to extend, choose **Extend this Mac**, pick which MacBook is acting as the screen and which edge it sits on, then press Start. It shows a twelve character code.

On the spare, choose **Be the second screen** and enter that code. It fills the screen and starts drawing. Escape leaves fullscreen, and the host has a Stop button that ends the session from the other end.

You can move the second screen to a different edge while it is running. The host's picker stays live.

The host asks for Screen Recording permission the first time, and the spare asks for Local Network access. Both are required, and macOS may need the app restarted after granting.

The role is chosen once per launch and cannot be switched back, because only one virtual display can exist on the machine at a time and a host that stopped would not reliably get another. Quit and reopen to change roles.

### Turn off Universal Control first

If both Macs are signed into the same Apple ID, macOS Universal Control is probably already on, and it will fight Encore for the same screen edge. Turn it off in System Settings > Displays > Advanced, under "Allow your pointer and keyboard to move between any nearby Mac or iPad".

The two do genuinely different things and are easy to confuse. Universal Control sends your *cursor* to the other Mac so you can use its own apps. Encore gives you a second *display* whose windows live on this Mac. When the spare is showing Encore fullscreen and your cursor arrives via Universal Control, you are pointing at the spare's own desktop sitting on top of the picture, and clicking does nothing to the window you can see.

Encore cannot detect Universal Control to work around it. CoreGraphics does not report the link as a display at all, so only you can see where it is.

If you want to keep Universal Control, put Encore on an edge it is not using. Above and Below are usually free, since two laptops side by side link along a left or right edge.

### When the picture is not there

The spare shows a small box in the top left corner if three seconds pass with no new frame. It stays hidden the rest of the time. It reports how many frames and keyframes have arrived, how long ago the last one was, and what the first keyframe decoded to.

That last line is the useful one. The spare decodes its first keyframe a second time and measures it, so a peak above zero means a real picture arrived. A frame count that climbs while the screen stays black means something is wrong with drawing it, not with sending it.

To see that keyframe for yourself, run this on the spare, reopen Encore and connect:

```bash
defaults write io.github.chachasmooth.encore SaveFirstKeyframe -bool true
```

Each connection then saves its first keyframe to `~/Library/Logs/Encore/client-keyframe.png`, replacing the last one. It is a picture of whatever is on the shared screen, so this is off by default. Afterwards, delete the file and turn it off again with `defaults delete io.github.chachasmooth.encore SaveFirstKeyframe`.

An idle desktop legitimately sends almost nothing, because ScreenCaptureKit only produces a frame when something changes. A heartbeat covers that once a second. Low numbers on a still screen are normal.

## Building it yourself

```bash
git clone https://github.com/chachasmooth/Encore.git
```

```bash
cd Encore && ./Tools/build-app.sh
```

That produces `build/Encore.app`, already signed for local use, plus a zip. Xcode is not required, Command Line Tools are enough.

The app icon is built from `Tools/icon.png` during the build, so replacing that one file changes it. `Tools/icon.svg` is the artwork, and `swift Tools/render-icon.swift` re-renders one into the other.


### Trying it

The probe exercises everything built so far on a single machine: it creates the display, captures it, encodes and decodes, then streams real frames to a client over a socket on loopback.

```bash
swift run encore-probe 20
```

```
  ✓ Backing resolution matches: 2560×1600 px
  ✓ Retina/HiDPI confirmed (2.0x scale)
  ✓ Frames are arriving
  ✓ Frames contain real pixels (peak 153, mean 0.0018)
  ✓ Encoder is hardware accelerated
  ✓ 50 frames survived the wire format intact
  ✓ Image survived the round trip (peak 158 vs 153 source)
  ✓ Host discovered over Bonjour by name
  ✓ Client paired and connected over TLS
  ✓ all 39 frames arrived over the socket, none dropped
  ✓ 39 frames decoded from bytes received over the socket
  ✓ A client with the wrong pairing code was refused
```

The first captured frame is saved to `~/Library/Logs/Encore/probe-capture.png` and the probe prints the path, so you can open it and see exactly what came back.

Two things surprise people here. The probe's display has no wallpaper, so that PNG is mostly black with only a menu bar across the top, and that is correct rather than broken. The app sets one; the probe does not, on purpose, because a black frame with a bright menu bar is a better test of whether real pixels are arriving. An idle screen also produces very few frames with new content.

Open System Settings > Displays while it runs and you will find a second monitor listed. Windows dragged onto it disappear, because the probe has no client attached to draw them anywhere.

## Caveats

Encore depends on private Apple API. No public alternative exists, and every application in this category makes the same compromise. What that means in practice:

A macOS update can break it. Encore checks that the classes and methods it needs are still present and reports a clear error if they are not, so you get an explanation rather than a crash. It still stops working until somebody updates it.

Releases are signed ad-hoc rather than with a paid Apple Developer certificate, so Gatekeeper treats the app as an unidentified download. Clearing the quarantine flag is enough to open it, and the installer does that for you. Plenty of open source Mac apps ship this way. It does mean you are trusting the source, so the install script is short enough to read before you run it.

Only one virtual display can exist on the machine at a time. Not one per process, which is what I assumed at first and spent a while being wrong about. A leaked display blocks every other process from creating one, including the next launch of Encore. That is why the role is chosen once per launch and cannot be changed back, and it needs solving before more than one spare MacBook can be driven.

## Roadmap

- [x] Create a Retina virtual display and confirm macOS accepts it
- [x] Capture the virtual display with ScreenCaptureKit
- [x] Hardware HEVC encode and decode, tuned for latency ahead of quality
- [x] Wi-Fi transport with Bonjour discovery and paired TLS
- [x] Pairing, so the two Macs find each other without configuration
- [x] Client rendering the stream fullscreen
- [x] Single app bundle with a host and client role picker
- [x] Verify across two machines over real Wi-Fi, windows and all (before 0.4.0)
- [ ] Verify 0.4.x across two machines
- [ ] Measure true glass-to-glass latency
- [ ] Work out why the stream settles around 47 fps rather than 60
- [ ] Signed, notarized releases
- [ ] More than one client Mac

Out of scope for now: driving the host from the spare Mac's keyboard and trackpad, iPad support, and clients on Windows or Linux.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Compatibility reports are useful even when everything works, since the private API this relies on can shift between macOS releases and there is no way to know without people running it.

## License

[GPL-3.0](LICENSE).

Use it, change it, share it. If you distribute a modified version, you have to
release your changes under the same licence. That keeps Encore open, and
stops anyone shipping a closed commercial fork of it.

Copyright (C) 2026 chachasmooth
