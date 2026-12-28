# Spatialize All

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Spatialize All is a macOS menu-bar app that routes stereo audio from apps macOS does not natively spatialize through an Apple playback API that supports Spatialize Stereo. It is intended for AirPods models with Spatial Audio support, and works with any number of apps playing at once — including apps launched after the relay starts.

It is a fork of [Spatial Relay](https://github.com/shevlfs/spatial-relay) by shevlfs, which relayed Spotify Desktop only. Spatialize All keeps the same native-audio approach and extends capture to every other stereo app while leaving apps that already produce native Spatial Audio untouched. It also roughly halves the buffered playback delay: clock-paced scheduling brings the queue down from 550+ ms in upstream to about 240 ms on AirPods Pro.

```text
Non-spatial apps -> exclusive Core Audio process tap -> stereo Float32 PCM ring buffer
                 -> AVSampleBufferAudioRenderer -> current output device
```

The app runs in the menu bar and has no Dock icon. Closing its panel does not stop an active relay.

The panel was redesigned to be simpler and Liquid Glass-compatible: a monochrome, neutral-tinted layout with just the app title, the current output, an ellipsis menu for Quit, a live section that appears only while relaying (status, buffered-latency readout, level meter, and hint), and one full-width capsule action button. On macOS 26 and later the button uses the native Liquid Glass style; earlier versions fall back to a bordered capsule. There are no custom colors, decorative chrome, or footer text.

<img src="docs/screenshot.png" width="421" alt="Spatialize All menu-bar panel relaying audio at 242 ms buffered">

## Requirements

- Apple silicon Mac
- macOS 14.2 or later
- Spatial Audio-capable AirPods or Beats
- Xcode 16.4 or later when building from source

## Install

Build from source:

1. Clone the repository.
2. Open `SpatialRelay.xcodeproj` in Xcode.
3. Select the **SpatialRelay** scheme (the built app is named **Spatialize All** in the menu bar and permission prompts) and your Mac.
4. Choose a Development Team if Xcode requests one.
5. Run the app.

Release builds packaged with `Scripts/package-release.sh` are ad-hoc signed and not notarized. For a Gatekeeper-trusted build, compile the app with your own Apple development identity.

## Use

1. Connect your AirPods and select them as the Mac's output. For AirPods Max over USB-C, [keep Bluetooth on for Spatial Audio](https://support.apple.com/en-us/108364).
2. Open Spatialize All from its waveform icon in the menu bar.
3. Click **Start Spatial Audio**. Nothing needs to be playing yet; the relay picks up apps whenever they start playing.
4. On first use, approve **System Audio Recording** access when macOS asks.
5. Play audio in any app that does not already support Spatial Audio — Spotify, Chrome, Firefox, VLC, a game, several apps at once, or an app you open later.
6. Open the macOS Sound or AirPods menu and select **Fixed** or **Head Tracked** under Spatial Audio.

The relay starts in an unmuted probe state and only mutes and re-routes captured apps after a non-zero sample proves audio is actually arriving. Until then — and whenever nothing is playing — apps sound exactly as they normally do.

Stop the relay before intentionally changing output devices. If the output device changes during playback, the relay stops and restores direct output for every app. Start it again to use the new device. Use **Quit Spatialize All** from the ellipsis menu to close the app.

### Apps that stay direct

Apps that already hand macOS spatializable audio are never captured, so their sound is not spatialized twice and native Spatial Audio keeps working. Spatialize All leaves these apps (and their helpers) out of the tap:

- Apple Music (`com.apple.Music`), Apple TV (`com.apple.TV`), Podcasts (`com.apple.podcasts`), QuickTime Player (`com.apple.QuickTimePlayerX`), FaceTime (`com.apple.FaceTime`)
- Safari (`com.apple.Safari`) and WebKit-based browsers such as Orion (`com.kagi.kagimacOS`)
- IINA (`com.colliderli.iina`), Infuse (`com.firecore.infuse`), Petrichor (`org.Petrichor`)
- System call and helper processes `com.apple.avconferenced` and `com.apple.WebKit.GPU`

Everything else on the selected output device is captured, including Spotify, Chromium and Gecko browsers, video players, games, and system sounds. There are no per-app toggles.

When a native-spatial app or WebKit helper launches or quits while the relay is running, the relay rebuilds its tap within about a second so the change takes effect; audio may briefly pass through or skip during that rebuild. On macOS 26 and later, native-spatial bundle identifiers are also excluded by bundle ID with process restore enabled, so relaunches stay out of the tap.

## Audio and privacy

The relay accepts stereo, native-endian 32-bit floating-point PCM from Core Audio and submits Float32 PCM at the output device's nominal sample rate. It does not add lossy encoding, sample-rate conversion, normalization, EQ, or gain changes. Each app's own source quality and processing still apply.

Capture uses a device-stream process tap to follow the output stream's format and clock. The tap is created exclusive: it captures every process routed to that device stream except Spatialize All itself and the native-spatial apps and helpers listed above. Spatialize All always excludes its own audio process so its rendered output cannot be captured again; if that process cannot be identified, it refuses to start.

With AirPods Max over USB-C, macOS can send app audio to a hidden USB device. Spatialize All detects that routing, captures the hidden USB stream, and plays it through the selected AirPods output so the Spatial Audio controls remain available.

Audio remains in a bounded in-memory buffer. It is not written to disk, sent over the network, or collected as telemetry. App output is muted only while the process tap is active and proven to be receiving audio. Normal stop, quit, and failure paths restore direct output for every app.

The playback timeline is paced against the renderer's own clock, which roughly halves the buffered playback delay compared with upstream's fixed-buffer approach — about 240 ms instead of 550+ ms on AirPods Pro. Queued audio is kept a lead ahead of that clock equal to the output device's reported delay (device latency, safety offset, I/O buffer, and stream latency) plus a 60 ms safety margin, with an extra 50 ms for built-in outputs. A 4 ms pump tops up the lead from the capture ring. The reported delay is re-read every 500 ms, and the timeline restarts if it moves by more than 20 ms. If the device delay cannot be read, the relay falls back to a conservative 500 ms lead for wireless outputs or 250 ms for wired outputs. While the output clock is held, only the freshest captured audio is kept so delay cannot accumulate. The panel shows audio queued in the capture buffer plus the renderer lead ahead of the clock; it does not measure physical Bluetooth or device output delay.

Spatial Audio mode changes can briefly reconfigure the renderer. Spatialize All gives those changes a five-second recovery window, stops the clock, flushes, and rebases the timeline so the next buffer is scheduled a device-delay lead ahead of the parked clock, keeping only recent captured audio when resuming. Recovery may cause a brief gap, but avoids carrying a long delay into playback. The relay stops safely if the output does not recover or if another app's audio is not reaching the muted tap.

## Limitations

- Relay is tied to the current default output route. Changing the default output while running stops the relay and restores direct audio; restart it on the new device.
- The relay captures the selected device's stereo output stream. Apps with built-in Spatial Audio keep their native handling and are not relayed.
- Start with nothing playing uses an unmuted pass-through until the first sound proves capture; after that the tap is rebuilt muted. A refused permission never silences the Mac.
- Spatial Audio options require compatible AirPods or Beats selected as the output.

## Development

Run the unit tests from the command line:

```sh
xcodebuild \
  -project SpatialRelay.xcodeproj \
  -scheme SpatialRelay \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO \
  test
```

CI runs the unit tests on an Intel macOS runner, then analyzes and cross-builds the arm64 Release target. Tags matching `vMAJOR.MINOR.PATCH` also run the tests on a native arm64 runner, build an ad-hoc signed app, verify it, and publish a ZIP and SHA-256 checksum to GitHub Releases.

The hosted test suite cannot exercise the System Audio Recording prompt, real app playback, AirPods routing, or the Spatial Audio menu. Changes to those paths should also be checked on a physical Mac.

See [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request. Security reports are covered by [SECURITY.md](SECURITY.md).

## License and attribution

Spatialize All is open source under the [MIT License](LICENSE). It is a fork of [Spatial Relay](https://github.com/shevlfs/spatial-relay), Copyright (c) 2026 shevlfs, and preserves the upstream MIT license and attribution.

Spotify, AirPods, Spatial Audio, macOS, and Apple are trademarks of their respective owners. This project is independent and is not affiliated with, endorsed by, or sponsored by Spotify or Apple.
