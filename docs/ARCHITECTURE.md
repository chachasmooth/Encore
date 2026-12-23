# Architecture

How Encore is put together, and why. This document records findings that
cost real debugging time, so nobody has to rediscover them.

## Layout

```
Sources/
  CVirtualDisplay/     Objective-C. The only code that touches private Apple API.
  EncoreKit/       Swift. Both pipelines, transport, codecs, display management.
  Encore/          SwiftUI app. Role picker and two screens. Owns no pipeline.
  encore-probe/    Diagnostic CLI exercising every stage on one machine.
Tools/
  build-app.sh         Builds and ad-hoc signs Encore.app, no Xcode needed.
  make-icon.swift      Draws Tools/icon.png, the source for the app icon.
  dump-private-api.m   Prints the live signatures of Apple's private classes.
Tests/
  EncoreKitTests/  Pure-logic tests. No display creation, CI is headless.
```

`HostSession` and `ClientSession` hold the entire pipeline for each role, and
the app owns none of it. Command-line copies of both existed once and silently
fell behind every fix, so the app was tested against code the scripts no longer
shared. Everything that drives a pipeline now drives the same one.

The private-API surface is deliberately tiny and sits behind
`ENVirtualDisplay`, which exposes a normal Objective-C class with normal errors.
Swift never sees a private type. When a future macOS release changes something,
exactly one file needs attention.

## Creating a display macOS believes in

macOS has no public API for registering a virtual monitor. DriverKit exposes no
graphics driver class, and `CoreMediaIO` plugins are cameras, not displays. The
only route is four private CoreGraphics classes:

| Class | Role |
|---|---|
| `CGVirtualDisplayDescriptor` | Identity and physical characteristics |
| `CGVirtualDisplayMode` | One resolution + refresh rate |
| `CGVirtualDisplaySettings` | Mode list, HiDPI flag, rotation |
| `CGVirtualDisplay` | The display itself |

The display exists for exactly as long as the `CGVirtualDisplay` object is
retained. Releasing it unregisters the monitor, which is why `VirtualDisplay`
must be held by the host app for the session's lifetime.

### The symbols are not linkable

The classes live in CoreGraphics, but `_OBJC_CLASS_$_CGVirtualDisplay` and
friends are **absent from the SDK stub** (`CoreGraphics.tbd`). Referencing them
directly fails at link time.

They are therefore resolved at runtime with `objc_getClass`, and the interfaces
are re-declared locally purely to give the compiler type information. Declaring
an `@interface` emits no symbol; only messaging a class by name would.

`+[ENVirtualDisplay isSupported]` checks all four classes exist, and each
required selector is checked with `respondsToSelector:` before use, so an API
change surfaces as `ENVirtualDisplayErrorIncompatibleAPI` rather than a crash.

Signatures were read off the live runtime rather than copied from a header.
Re-run `Tools/dump-private-api.m` after each major macOS release to check:

```bash
clang -fobjc-arc -framework Foundation Tools/dump-private-api.m -o /tmp/dump && /tmp/dump
```

### Getting a Retina display

Verified on macOS 26.5. To produce a HiDPI display of *W*×*H* points:

- `descriptor.maxPixelsWide/High` = the **pixel** size (2W × 2H)
- `settings.modes` = a single mode at the **point** size (W × H)
- `settings.hiDPI` = 1

macOS then reports a display of W×H points backed by 2W×2H pixels. Expressing
the mode in pixels instead does not produce a HiDPI display.

## Reading display geometry is genuinely hard

Three APIs report screen geometry, and each is unreliable in a different way.
Encore uses all three because no single one is trustworthy.

| API | Gives | Fails when |
|---|---|---|
| `CGGetActiveDisplayList`, `CGDisplayPixelsWide` | Point size, always current | Never, but it only reports points |
| `CGDisplayCopyDisplayMode` | True pixel size | Returns **nil** for freshly created virtual displays in some processes, from Objective-C as well as Swift |
| `NSScreen.backingScaleFactor` | Scale factor, public and documented | `NSScreen.screens` is **cached** until an AppKit run loop processes a screen-change notification |

`DisplayInfoReader` enumerates with CoreGraphics and resolves scale from
NSScreen. `CGDisplayCopyDisplayMode` was tried as a fallback for when NSScreen
is stale and has since been removed: in that exact situation it returns nil too,
so it never rescued a single case. Don't re-add it without new evidence.

`DisplayInfo.scaleFactor` is optional because there are moments when neither
remaining source can answer honestly. Reporting a guess would silently look like
a non-Retina display, which is the bug that cost the most time to find.

### The NSScreen cache trap

`NSScreen.screens` is populated on first access and only refreshed when an
AppKit run loop processes `NSApplicationDidChangeScreenParametersNotification`.
In a command-line process there is no such loop, so **the first read wins for
the lifetime of the process**.

Anything that initialises AppKit counts as a read, including
`NSApplication.shared` and `finishLaunching()`. `encore-probe` therefore
deliberately avoids both, and lists pre-existing displays using CoreGraphics
only. Reading `NSScreen` before creating the virtual display makes the display
appear non-Retina forever afterwards.

A real GUI app is unaffected, because it creates displays after `NSApp` is
already running and processing notifications.

## Known limitations

**One virtual display at a time, machine-wide.** Not per process, as first
recorded here. While one process holds a virtual display, another process
creating one fails outright, and creating a second after releasing the first
fails within the same process too. Confirmed by a leaked display in the app
blocking `encore-probe` entirely until the app was quit.

The practical consequence is that a partially-failed host must tear its display
down. `HostSession.start` does, because a leak holds the machine's only slot and
leaves a phantom screen with nothing driving it.

**DRM content captures as black.** ScreenCaptureKit refuses protected content.
Unfixable.

## Capture

`DisplayCapture` runs an `SCStream` filtered to the virtual display's ID,
delivering `CVPixelBuffer`s on a dedicated queue rather than the main one, so a
slow consumer stalls capture instead of the interface.

Two behaviours are worth knowing before debugging anything here.

**Most frames carry nothing new.** ScreenCaptureKit attaches a status to every
frame and only `.complete` means fresh content. An idle desktop produces mostly
non-complete frames, so a low delivered-frame count on a static screen is
correct rather than a fault. `DisplayCapture` counts those separately in
`idleFrameCount` and does not pass them on, because re-encoding an unchanged
screen spends bandwidth for no visible gain.

**A missing permission looks like success.** Without Screen Recording access
macOS still starts the stream and still delivers frames at exactly the right
size. Every pixel is simply zero. Average brightness cannot detect this, because
a newly created virtual display has no wallpaper and no windows on it, so a
perfectly good capture of one also averages near zero. The probe therefore tests
the *peak* pixel value, which only real content can raise, and writes the first
frame to a PNG so the question can be settled by looking.

## Encoding

`FrameEncoder` and `FrameDecoder` wrap VideoToolbox HEVC. B-frames are disabled,
because a B-frame references a future frame and the encoder cannot emit anything
until that frame arrives, which is unusable for live output.

**Do not set `EnableLowLatencyRateControl`.** The name suggests exactly what this
project wants, and it does the opposite: on macOS 26 it forces HEVC onto the
software encoder. Measured at 3024×1964:

| Configuration | Hardware | ms/frame |
|---|---|---|
| Low-latency rate control | no | 12.4 |
| Default rate control | yes | 6.3 |

It does produce smaller frames, but a compressed stream is a few Mb/s against a
Wi-Fi link with far more headroom than that, so bitrate is not the constraint and
latency is the whole product. `FrameEncoder.isHardwareAccelerated` reports
what VideoToolbox actually picked, and the probe fails if it is software, so a
future regression here surfaces immediately instead of as vague sluggishness.

Pixel format barely matters, incidentally. Feeding the encoder BGRA rather than
4:2:0 YUV costs about 0.2 ms per frame at this size, so capture stays BGRA and
frames can be inspected without a conversion step.

Round-trip measurements on an idle desktop: encode 10 to 13 ms per frame, decode
about 5 ms, output identical in size to the input and visually intact. Compression
lands between 6000:1 and 9000:1, though that number flatters itself on a mostly
static screen and will fall sharply with real content in motion.

## Transport

Frames travel as length-prefixed messages over TCP, with Bonjour for discovery
and TLS for pairing. Nothing in it is specific to Wi-Fi: it is ordinary TCP over
whichever interface exists, so a Thunderbolt cable or a USB-C Ethernet adapter
works with no code change and no configuration.

**Parameter sets have to be sent explicitly.** In-process the decoder reads a
stream's VPS, SPS and PPS straight off the encoder's format description. Across
a socket the client has none of that, and every frame is meaningless bytes until
they arrive. `StreamProtocol` extracts them, sends them as their own message
before the first frame, and rebuilds a format description on the far side.

**Pairing is the security boundary, not a convenience.** Anything that connects
sees the host's screen. A twelve character code shown on the host is hashed into a TLS
pre-shared key that both ends derive independently, so a machine without the code
cannot complete the handshake and never receives a frame. The probe tests this by
attempting a connection with a deliberately wrong code and requiring it to fail.

The code is long because a handshake lets an attacker test guesses offline, so
limiting attempts on the host would not protect a short one. The cipher suite is
`ECDHE_PSK`, chosen explicitly because Network framework otherwise picks one
without forward secrecy. The host's single client slot is claimed only after a
handshake succeeds, and unfinished handshakes are cut off after five seconds.

**Queued frames are latency.** Every frame waiting behind another is one the
viewer sees late, so the sender allows at most two writes in flight and discards
newer frames beyond that rather than buffering them. Discarding has a cost worth
knowing: HEVC frames reference earlier ones, so a gap corrupts the picture until
a self-contained frame arrives. `FrameEncoder.encode` therefore takes a
`forceKeyframe` flag, and a drop is expected to trigger one.

`TCP_NODELAY` is set. Nagle's algorithm holds small writes back to batch them,
which is precisely wrong here: a frame delayed to save a packet is a frame late.

## Rendering

Decoded frames go to an `AVSampleBufferDisplayLayer`, not a `CAMetalLayer`.
It decodes internally, which means the client hands it encoded sample buffers
and never touches VideoToolbox for display. Each frame carries
`kCMSampleAttachmentKey_DisplayImmediately`, so the layer presents on arrival
rather than scheduling against a timebase. For a live screen, late is worse
than uneven.

**A zero-sized layer looks exactly like a broken network.** This cost two days.
`AVSampleBufferDisplayLayer` with `bounds` of zero accepts every frame, decodes
it, and reports `.rendering`, while drawing nothing at all. The client honestly
displayed `frames 936, last 0.4s ago, rendering` over a black screen, and every
number was true. Suspicion went to dropped keyframes, to the HEVC reference
chain, to the send queue, and to SwiftUI recreating the layer. All wrong.

Two mistakes produced it, both in the SwiftUI bridge and neither present in the
command-line client that worked:

1. `view.wantsLayer = true` followed by `view.layer = CALayer()`. Apple
   documents the opposite order. Assigning a layer to a view that is already
   layer-backed is unsupported.
2. Setting the video layer's frame only inside `updateNSView`. SwiftUI does not
   run that pass for an AppKit-driven resize, which is what entering fullscreen
   is, and a representable with unchanged stored properties may not be updated
   at all.

The fix is what the script did: add the sublayer to AppKit's own layer, give it
an explicit frame, and set
`autoresizingMask = [.layerWidthSizable, .layerHeightSizable]` so it follows its
superlayer without waiting for SwiftUI to notice. Verified tracking resizes from
900×418 to 1440×868 to 700×368.

The general lesson is worth more than the specific bug. Every health signal in
that failure was real and reported truthfully by the component that owned it.
No component was lying; none of them could see the rectangle. When the numbers
all look right and the output is wrong, stop reading numbers and capture the
pixels. Three throwaway harnesses settled in ten minutes what two days of
theorising did not.

The client now decodes its first keyframe a second time, on purpose, and
measures it. With the `SaveFirstKeyframe` default set it also writes it to
`~/Library/Logs/Encore/client-keyframe.png`. It also counts keyframes separately
from frames, because a stream carrying deltas and no keyframes cannot be decoded
at all and looks healthy by frame count alone.

The latency target is **under 30 ms glass-to-glass**, still unmeasured. Past
roughly 60 ms it stops feeling like a monitor and starts feeling like screen
sharing, which is the difference between a tool people use daily and one they
try once.

## The second screen has to look like a desktop

macOS paints a wallpaper on physical monitors and leaves a virtual display pure
black except for the menu bar. Streamed to another Mac that reads as a failed
connection rather than an empty desktop, which was the single most misleading
thing about the product. `VirtualDisplay.adoptMainScreenWallpaper` copies the
main screen's desktop picture across on start.

The probe deliberately does not, because a black frame with a bright menu bar is
a better test of whether real pixels are arriving than a frame that is bright
everywhere.
