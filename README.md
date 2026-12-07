# TesMac

**Turn your car's touchscreen into a second Mac monitor while parked.**

TesMac is a small macOS menu bar app. It adds a virtual display to your Mac, streams it with full
system audio to the car's web browser over your local network, and turns taps on the car screen into
clicks on the Mac. Nothing goes through the cloud and there is no account: your Mac serves
everything.

> **Status: early alpha.** The pieces are tested on their own, but TesMac has not yet had a full
> run on real car hardware. Reports and fixes are welcome.
>
> **Parked use only.** Don't watch or use it while driving.

## Features

- **A real second monitor.** It's a virtual display sized to the car's screen. Drag windows onto
  it like any external monitor.
- **Full system audio.** Sound from the Mac plays through the car speakers.
- **Touch control.** Tap to click, drag, long press for right click, two-finger drag to scroll,
  and an on-screen keyboard.
- **Motion and Detail modes.** Motion is smooth 60 fps for video. Detail gives sharper text for
  work.
- **Adjustable text size.** Lowers the display resolution so everything looks bigger on the car
  screen.
- **Local only.** It works on a phone hotspot or any shared Wi-Fi and uses a PIN to pair.
- **No dependencies.** Plain Swift and Apple frameworks, plus a single-file web client.

## Requirements

- A Mac with macOS 14 (Sonoma) or later
- A car with a Chromium-based web browser, such as a Tesla
- A network both can join: a phone hotspot, home Wi-Fi, or the Mac's own Wi-Fi

## Install

TesMac builds from source with the free Xcode command-line tools:

```bash
xcode-select --install                 # once, if you don't have the tools
git clone https://github.com/Abhinav-ranish/TesMac.git
cd TesMac
./scripts/build.sh
open dist/TesMac.app
```

The script creates `dist/TesMac.app` and a `dist/TesMac.dmg`.

On first launch, allow **Screen & System Audio Recording** and **Accessibility** in
System Settings > Privacy & Security. Then quit and reopen TesMac. If macOS asks whether TesMac
can accept incoming connections, choose Allow.

<details>
<summary>Signing and notarizing your own build</summary>

macOS only remembers privacy permissions across rebuilds if the app is signed with a stable
identity. With a Developer ID:

```bash
security find-identity -v -p codesigning
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build.sh

# Optional notarization (one-time setup: xcrun notarytool store-credentials tesmac ...)
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=tesmac ./scripts/build.sh
```

Other options: `BUNDLE_ID` (default `com.tesmac.app`), `VERSION`, and `UNIVERSAL=1` to build for
both arm64 and x86_64 (needs full Xcode).
</details>

## Connect the car

1. Put the Mac and the car on the same network.
2. Click the car icon in the Mac menu bar. It shows a few addresses and a 4-digit PIN.
3. Type one of the addresses into the car's browser and enter the PIN. The car remembers the PIN
   for next time.

Some car browsers refuse private addresses such as `192.168.x.x`, `172.20.10.x` or `10.x`, and
which ones depends on the software version. TesMac gives you three kinds of address. Try them in
this order:

| Address | Works when |
|---|---|
| `http://172.20.10.3` | The car still allows private IP addresses |
| `http://172-20-10-3.sslip.io` | The network has internet (phone hotspots do) and the car only blocks typed IP addresses |
| `http://198.51.100.1` | You use **Mac Wi-Fi mode** (below) |

The address only needs a port number (`:8899`) when port 80 is already taken on your Mac.

### Mac Wi-Fi mode

Use this when the car refuses the other addresses. The Mac becomes the car's Wi-Fi router.

1. Connect the Mac to the internet through something other than Wi-Fi: an iPhone over USB, or
   Ethernet.
2. Open System Settings > General > Sharing > **Internet Sharing**. Share that connection to
   Wi-Fi.
3. Join the car to the Mac's Wi-Fi network.
4. In the TesMac menu, click **Add car address** (it asks for your admin password).
5. In the car, open `http://198.51.100.1`.

`198.51.100.1` is a reserved test address that the browser doesn't block. Because the Mac is the
car's router, traffic to that address goes straight to the Mac.

## Use it

| Gesture | Does |
|---|---|
| Tap | Click (tap twice to double-click) |
| Drag | Click and drag |
| Long press | Right click |
| Two-finger drag | Scroll |
| Three-finger tap, or the tab on the left edge | Show controls |

The controls are Sound (needs one tap, because browsers block autoplaying audio), Motion/Detail,
Text size, Keyboard, and Full screen.

You can arrange the TesMac display in System Settings > Displays. It disappears 20 seconds after the
car disconnects, and macOS moves its windows back.

## How it works

```
Mac                                                        Car browser (plain http)
Virtual display ─► ScreenCaptureKit ─► H.264 (VideoToolbox) ─► fMP4 fragments ─┐
                   + system audio  ─► 48 kHz PCM ─────────────────────────────┤  one WebSocket,
Mouse/keyboard  ◄─ CGEvent        ◄─ touch events (JSON) ◄────────────────────┘  one TCP port
```

- **Virtual display.** It uses `CGVirtualDisplay`, the same macOS API behind DeskPad and
  BetterDisplay.
- **Video.** The car page loads over plain `http://`. Chromium turns off WebCodecs and
  AudioWorklet on plain http, so they can't be used. Instead, each hardware-encoded frame becomes
  a small fragmented-MP4 segment. That segment plays through Media Source Extensions in a normal
  `<video>` element, kept at the live edge to keep lag low. If the browser can't play H.264, TesMac
  switches to JPEG frames automatically.
- **Audio.** System audio is sent as raw PCM and scheduled with Web Audio, using a buffer of about
  80 ms.
- **Low lag.** When the network falls behind, TesMac drops frames and restarts at the next
  keyframe, so lag doesn't build up. On a still screen it resends the last frame twice a second,
  so the player never runs dry.
- **Server.** A small HTTP/1.1 and WebSocket server built on Network.framework. A connection must
  send the PIN within 20 seconds. Five wrong PINs lock that device out for a minute.

## Limitations

- `CGVirtualDisplay` is a private macOS API, so a macOS update could break it.
- System audio also keeps playing on the Mac's own speakers. Turn the Mac volume down if you only
  want sound in the car.
- The stream isn't encrypted on the local network. The PIN stops others from viewing or
  controlling the Mac, but it doesn't hide the traffic.
- DRM-protected video (Netflix and similar) shows up black in screen capture.

## Project layout

```
Sources/CGVirtualDisplayBridge/   Objective-C wrapper for the virtual display API
Sources/TesMac/App/               Menu bar app and settings UI
Sources/TesMac/Engine.swift       Display, capture and encoder lifecycle; frame pipeline
Sources/TesMac/Video/             Capture, H.264 encoder, fMP4 writer, JPEG fallback
Sources/TesMac/Server/            HTTP and WebSocket server, PIN auth, backpressure
Sources/TesMac/Input/             Touch to mouse and keyboard
Sources/TesMac/System/            Network addresses, Mac Wi-Fi mode
web/                              The car page
scripts/build.sh                  Build, bundle, sign, DMG, notarize
```

## Contributing

Issues and pull requests are welcome, especially reports from real cars. Please include the car's
software version and which address worked. To work on the car page alone, serve `web/` from any
server that speaks the same WebSocket messages; `web/app.js` documents them.

## License

[MIT](LICENSE)

TesMac is an independent project. It isn't affiliated with or endorsed by Tesla, Inc. or Apple
Inc. Tesla and Mac are trademarks of their respective owners.
