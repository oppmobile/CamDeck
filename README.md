# CamDeck

A vendor-agnostic webcam manager for macOS. It controls any USB webcam through the
standard USB Video Class (UVC) protocol, so you don't need Logitech, Insta360, Obsbot or
any other vendor's software. Built-in and Continuity cameras work too, with the controls
macOS exposes for them.

## Build and run

Requires macOS 14 or later and Xcode (the SwiftUI macros in the macOS SDK ship with Xcode,
not with the Command Line Tools alone).

```bash
scripts/build-app.sh            # builds build/CamDeck.app
scripts/build-app.sh --install  # also copies it to /Applications
open /Applications/CamDeck.app
```

The first launch asks for camera access, which the preview needs. Hardware controls work
even without it.

If you have an Apple Development certificate from a paid Apple Developer membership, the
script also builds **CamDeck Camera**, the virtual camera (see below). It detects your team
from the certificate, and Xcode's automatic signing registers the two App IDs and creates
development profiles on the first build. Without a certificate, or with
`NO_VIRTUAL_CAMERA=1`, it builds an ad hoc signed app without the virtual camera.

**Building with your own Apple Developer team:** App IDs are unique across Apple's whole
developer program, and `app.camdeck.CamDeck` is already registered. Before your first
signed build, switch to your own identifier everywhere:

```bash
grep -rl app.camdeck.CamDeck --exclude-dir=build --exclude-dir=.build . \
  | xargs sed -i '' 's/app\.camdeck\.CamDeck/com.yourname.CamDeck/g'
```

## Install on another Mac

```bash
scripts/package-dmg.sh   # builds dist/CamDeck-1.0.dmg
```

This builds a universal installer (Apple silicon and Intel, macOS 14 or later) that any Mac
can open. On the other Mac, drag CamDeck to Applications and open it. Because the app isn't
notarized, macOS asks once: click Done, then **Open Anyway** in System Settings → Privacy
& Security. The DMG includes these steps in a short note.

The installer leaves out CamDeck Camera, because macOS only installs camera extensions from
other developers when they're signed with Developer ID and notarized. To get the virtual
camera on another Mac, build CamDeck there with `scripts/build-app.sh --install`.

## What it does

**Zoom and framing**
- Hardware zoom, pan, tilt and roll on cameras that support them. These change the camera
  itself, so every app (Zoom, Teams, Meet, FaceTime…) sees the result.
- Digital zoom up to 10× with pan and tilt, on any camera. Scroll or pinch on the preview
  to zoom, drag to pan, double-click to toggle 2×.
- **Lossless zoom**: capture above your output size (for example 4K capture, 1080p output)
  and CamDeck crops real sensor pixels instead of upscaling. It shows how far you can zoom
  losslessly and offers the right capture size.
- Output aspect ratios (16:9, 4:3, 1:1, 9:16, 21:9), rotation, mirror and flip.

**Resolution and format**
- Every resolution, frame rate and pixel format the camera offers, with live measured
  frame rate, dropped frames and the size the camera actually delivers.
- Display P3 capture on cameras that support it.

**Camera hardware (UVC)**
- Exposure mode, exposure time (shown as a shutter speed), gain and iris.
- Backlight compensation, which many cameras label HDR or WDR.
- Focus (auto/manual) and focus range, white balance (auto, temperature, red/blue
  components), brightness, contrast, saturation, hue, sharpness and gamma.
- Anti-flicker (50/60 Hz), privacy shutter, factory reset.
- Only controls the camera advertises are shown. Values that an automatic mode controls
  update live.
- Vendor extension units are listed and can be inspected read-only. CamDeck never writes
  to them, because they are undocumented and often include firmware access.

**Image (software, GPU)**
- Smart HDR tone mapping (highlight recovery, shadow lift, local contrast).
- Exposure, highlights, shadows, contrast, brightness, gamma, temperature, tint,
  saturation, vibrance, hue, sharpness, noise reduction, vignette and film looks.
- Auto Enhance balances exposure and white balance from the current frame. Compare
  Original shows the image without your adjustments.

**Monitoring aids**: histogram with clipping warning, zebra stripes, focus peaking,
rule-of-thirds grid, center mark, safe areas and aspect guides.

**Apple video effects**: status and controls for Center Stage, Portrait, Studio Light,
Backgrounds, Edge Light and Reactions (with buttons to trigger them), plus low-light noise
reduction on macOS 27 and Desk View for Continuity Camera.

**Profiles and automation**
- Save hardware settings, capture format and image settings as profiles, then apply them
  from the inspector, the menu bar, the CLI or ⌃⌥⌘1–9.
- When a camera connects, CamDeck restores its last settings or applies a default
  profile. Many webcams forget their settings when unplugged.
- It can re-apply settings when another app starts using the camera, and optionally keep
  them locked during calls.
- Import and export profiles as JSON.

**Everywhere else**
- A menu bar window with zoom, pan/tilt, quick auto-mode toggles, profiles and a mirror
  preview.
- Global shortcuts that work while your call app is in front: ⌃⌥⌘ = / − / 0 for zoom,
  ⌃⌥⌘ arrows for pan and tilt, ⌃⌥⌘S for a snapshot. An on-screen display confirms each
  one.
- Snapshots (PNG, JPEG or HEIC, optionally copied to the clipboard) and recordings (H.264
  or HEVC with optional microphone audio), saved to Pictures/CamDeck and Movies/CamDeck.
- Launch at login and an optional Dock icon.

## Virtual camera: CamDeck Camera

Hardware settings live in the camera, so every app sees them. CamDeck's own processing
(digital zoom, framing, Smart HDR, adjustments, capture resolution) reaches other apps
through **CamDeck Camera**, a Core Media I/O camera extension. In Zoom, Teams, Meet,
FaceTime or OBS, choose “CamDeck Camera”.

| Setting | Real camera in other apps | CamDeck Camera |
|---|---|---|
| Hardware controls (UVC zoom, exposure, white balance…) | ✓ | ✓ |
| Profiles applied on connect or when a call starts | ✓ | ✓ |
| Digital zoom, pan, framing, aspect ratio | ✗ | ✓ |
| Smart HDR and image adjustments | ✗ | ✓ |
| Capture resolution chosen in CamDeck | ✗ (each app picks its own) | ✓ |

**Install it once:**

1. Build and install: `scripts/build-app.sh --install` (macOS only installs camera
   extensions from apps in the Applications folder).
2. Open CamDeck, go to the Virtual Camera tab and click **Install CamDeck Camera**, or run
   `open -a CamDeck --args --install-virtual-camera`.
3. Approve it in System Settings → General → Login Items & Extensions → Camera
   Extensions.

**How it works:** the extension (`CameraExtension/`) publishes a device with two streams.
CamDeck pushes each processed frame into the *sink* stream, rendered at exactly the size
the video app selected (1080p, 720p or 480p). The extension forwards those frames to the
*source* stream the video app reads. A custom device property tells CamDeck when an app
starts watching, and CamDeck then starts the real camera automatically, even with its
window closed. While CamDeck isn't running, apps see a placeholder card. CamDeck needs to
be running for live video, so turn on Launch at login.

## Command line

`camdeckctl` lives inside the app bundle (`CamDeck.app/Contents/MacOS/camdeckctl`):

```bash
camdeckctl list                      # cameras and their hardware control support
camdeckctl controls                  # every control: value, range, step, default
camdeckctl set brightness 6
camdeckctl set autoExposureMode manual
camdeckctl set exposureTime 50%
camdeckctl zoom in                   # in | out | reset | value
camdeckctl dump > meeting.json       # current values as JSON
camdeckctl apply meeting.json
camdeckctl profile "Meetings"        # apply a profile saved in the app
camdeckctl formats                   # resolutions and frame rates
camdeckctl xu                        # inspect vendor extension units (read-only)
camdeckctl selftest                  # verify value coding and the image pipeline
```

Use `-c` to pick a camera by index, name or USB ID (for example `-c 046d:085e`).

## How it works

- `Sources/CUVC`: a small C layer that finds every UVC VideoControl interface through
  IOKit, parses its descriptors (camera terminal, processing unit, extension units) and
  sends class requests on the default control pipe. It never claims the device, so the
  macOS camera driver and other apps keep working.
- `Sources/CamDeckKit`: the control catalog (UVC 1.5 selectors, value encoding, safe
  apply order), matching AVFoundation cameras to USB devices, the Core Image pipeline,
  frame analysis and the profile library.
- `Sources/CamDeck`: the SwiftUI app. It contains the capture engine (AVFoundation →
  Core Image → Metal preview, AVAssetWriter recording), the models, the views, global
  shortcuts and the on-screen display.
- `Sources/camdeckctl`: the CLI.
- `CameraExtension/` and `CameraExtension.xcodeproj`: the CamDeck Camera system
  extension. It also has a placeholder host app that carries CamDeck's bundle ID, so
  Xcode's automatic signing creates the profile that lets CamDeck install the extension.

Settings and profiles are stored in `~/Library/Application Support/CamDeck/library.json`.

## Troubleshooting

- **No hardware controls**: built-in and Continuity cameras don't use UVC. A USB camera
  with no controls listed may expose everything through vendor extension units instead.
  Check the Info tab.
- **A value doesn't stick**: some cameras ignore a manual value while the matching
  automatic mode is on (for example exposure time while auto exposure is on). Turn the
  automatic mode off first.
- **Preview resolution differs from the one selected**: another app is streaming from the
  camera at a different size. The Resolution tab shows what macOS actually delivers.
- **"PLA Update available" while building**: Apple has a new Program License Agreement
  for your developer account. Accept it at developer.apple.com/account, then run the build
  again.
- **CamDeck Camera shows the placeholder card**: CamDeck isn't running, or camera access is
  off. Open CamDeck once; it then starts on its own whenever an app opens CamDeck Camera.
- **CamDeck Camera doesn't appear in an app right after installing**: macOS only shows a
  newly enabled camera extension to apps opened afterwards. Restart that app, and CamDeck
  itself (its Virtual Camera tab offers a Restart button).

## License

MIT. See [LICENSE](LICENSE).
