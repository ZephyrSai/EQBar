# EQBar

All your Mac's sound in one menu: a system-wide equalizer, headphone correction, bass and room effects, a volume for every app and several outputs at once.

**[Website](https://zephyrsai.github.io/EQBar/)** · **[Download](https://github.com/ZephyrSai/EQBar/releases/latest)** · by [ZephyrSai](https://github.com/ZephyrSai)

<p align="center"><img src="docs/img/equalizer-dark.png" width="280" alt="Equalizer page"> <img src="docs/img/space-dark.png" width="280" alt="Space page"> <img src="docs/img/output-dark.png" width="280" alt="Output page"></p>

EQBar is a native AppKit app. It has no account, no web views, no third-party dependencies and no audio driver to install.

Measured on an Apple M4 Pro with the output at 96 kHz. Memory is what Activity Monitor reports, CPU is a share of one core:

| | |
|---|---|
| Download | 1.8 MB (universal) |
| Memory after launch | 10 MB, 11 MB with every effect on |
| Memory with the menu open | about 30 MB, plus about 100 MB for a second or two when a page makes the menu taller (macOS uses it for the resize) |
| Memory after the menu has been used | about 28 MB |
| CPU, nothing playing | 0.1% or less |
| CPU, 10-band equalizer playing | 0.3% |
| CPU, every effect on with the cathedral room | 1.3% |
| Launch to menu bar icon | about 100 ms |

## Features

**Equalizer**
- **Basic** (bass, mid, treble), **10 bands** with 18 presets, **31 bands**, and **Expert** with up to 64 parametric bands: seven filter types, for both ears or one. Drag bands in the graph, scroll to change their width.
- Automatic preamp that makes room for your boosts, and a live spectrum behind the curve.
- Your own presets. Reads Equalizer APO and AutoEq `ParametricEQ.txt` files and eqMac preset exports, and writes `ParametricEQ.txt`.

**Headphone correction**
- Search about 8,850 [AutoEq](https://github.com/jaakkopasanen/AutoEq) measurements from the menu, or use a file of your own.
- It works on its own layer, from 0 to 150% strength, and leaves your equalizer alone.

**Tone**
- **Bass** with three ready curves (Air, Deep, Punch) or your own, and **warmth**, which adds the overtones small speakers can play.
- **Clarity**, **voice** and **tube**.
- **Full when quiet** keeps bass and treble at low volume, following the ISO 226 hearing curves. **Even loudness** levels out tracks, and **night mode** narrows the gap between quiet and loud.

**Space**
- **Crossfeed**, **width** and **mono**, worked out on the sides of the sound so the centre isn't recoloured.
- **Nine rooms** added around the original stereo. Centred sound keeps its tone within about 1 dB.

**Apps**
- Volume (0–150%), mute and a 10-band equalizer for each app.
- Send an app to its own output, or leave it alone completely.
- Mark calls as **priority**, and everything else drops while someone talks.

**Outputs**
- **Play on several devices together**, each with its own level and delay. EQBar matches their sample rates and restores them afterwards.
- Switch automatically when a device connects, and load a sound profile for each device.
- Sample rate and bit depth, balance, swapped channels, up to 500 ms of delay for slow TVs, and a keep-awake option for DACs that clip the first note.
- Microphone level and mute.

**Volume**
- One volume control: 0–100% is the Mac's own volume, and 100–200% adds up to +12 dB. Boost never follows you to another output.
- The volume keys continue past 100%, and work on HDMI and DisplayPort outputs that macOS can't adjust.
- A true-peak limiter stops clipping without distorting bass.

**Studio**
- Any AUv2 or AUv3 effect, with its own editor, and impulse responses of real rooms and cabinets.
- Record what you hear as AAC, Apple Lossless or WAV.
- A sleep timer that fades out.

**Profiles and control**
- Save the whole sound as a profile and switch between them. If one replaces a sound you hadn't saved, you can bring it back. **Compare** plays the original at the same loudness, so you hear the difference and not the volume.
- Eight keyboard shortcuts you can set, and `eqbar://` links for Shortcuts, Raycast, Stream Deck and scripts:

| Link | |
|---|---|
| `eqbar://on` `off` `toggle` `compare` `mute` `unmute` | |
| `eqbar://volume?set=60` | percent, up to 100 |
| `eqbar://profile?name=Evening` `eqbar://profile/next` | |
| `eqbar://preset?name=Rock` | |
| `eqbar://output?name=AirPods` `eqbar://output/next` | |
| `eqbar://mic/mute` | |
| `eqbar://sleep?minutes=45` | 0 cancels |

Links can come from anywhere, web pages included, so none of them can record, switch a microphone on, boost the volume, install or delete anything.

## How it works

EQBar uses **Core Audio process taps** (macOS 14.4+) instead of a virtual audio driver.

```
one app with its own settings:  tap → equalizer → volume → ducking ┐
everything else:                tap ───────────────────────────────┴→ plugins → impulse response → preamp
  → equalizer and bass → warmth → clarity and tube → voice, width, crossfeed → even loudness → night mode
  → room → headphone correction → boost → true-peak limiter → volume, balance, delay → your outputs
```

- Nothing is installed into the system and no admin password is needed. If EQBar quits or crashes, the taps disappear and audio plays normally again.
- The signal chain is C, in 64-bit, at the output's own rate from 44.1 to 768 kHz. With everything off, your sound passes through bit for bit.
- The audio thread never allocates memory or waits on a lock. Settings reach it as immutable snapshots through a lock-free handoff.
- Every control glides, so moving one never clicks. After a short silence, EQBar skips all processing.
- The menu is built when you click the icon and thrown away when it closes. Live graphs are layers rather than redrawn views, which saves about 100 MB of graphics memory.
- Only one copy runs at a time. A second copy asks whether to keep the running one or replace it.

## Install

1. Download `EQBar-<version>.zip` from the [latest release](https://github.com/ZephyrSai/EQBar/releases/latest) and unzip it.
2. Move **EQBar.app** to Applications. If you have EQBar 1, quit it first and replace it. Your settings carry over, and a copy of the old file is kept as `settings-1.0.json`.
3. Open it. The release is a universal build (Apple silicon and Intel) signed ad hoc and not notarized, so macOS blocks the first launch:
   - **macOS 15 and later:** open System Settings → Privacy & Security, scroll down to the message about EQBar and click **Open Anyway**.
   - **macOS 14:** Control-click EQBar.app in Finder, choose **Open**, then **Open** again.
   - Or, in Terminal: `xattr -dr com.apple.quarantine /Applications/EQBar.app`
4. Allow **System Audio Recording** when asked, and **Accessibility** if you want the volume keys.

You can also build it yourself in a minute; see [Building](#building).

## Requirements

- macOS 14.4 or later.
- The **System Audio Recording** permission. macOS asks on first launch. Audio is processed on your Mac, never uploaded, and recorded only when you press Record.
- The **Accessibility** permission, only for the volume keys. EQBar ignores every other key, and you can turn volume keys off.
- **Settings → Permissions** shows the state of both and opens the right page.

## Building

You need the Swift toolchain only: the Xcode Command Line Tools are enough, and there's no Xcode project.

```bash
scripts/build-app.sh        # release build → build/EQBar.app (ad-hoc signed)
scripts/test.sh             # unit tests
open build/EQBar.app
```

Options for `build-app.sh`:

| Variable | Default | |
|---|---|---|
| `SIGN_IDENTITY` | `-` (ad-hoc) | e.g. `Developer ID Application: Your Name (TEAMID)` for distribution |
| `BUNDLE_ID` | `io.github.zephyrsai.eqbar` | |
| `VERSION` | `2.0.1` | |
| `UNIVERSAL` | `0` | `1` builds arm64 + x86_64 |
| `OUTPUT` | `build` | folder for EQBar.app |

macOS ties permissions to the code signature, and ad-hoc builds get a new one each time. For day-to-day development, sign with your Apple Development certificate so permissions stay granted:

```bash
SIGN_IDENTITY="Apple Development" scripts/build-app.sh
```

To distribute, sign with Developer ID and notarize (`xcrun notarytool`).

Development aids, all set through the environment:

- `EQBAR_SETTINGS=/some/dir` keeps settings there instead of in your own settings folder. Use it with everything below.
- `EQBAR_SELFTEST=<device UID>[,<device UID>]` runs the real engine on real outputs with a quiet test tone of its own and measures what arrives. It leaves other apps alone.
- `EQBAR_SNAPSHOT=/some/dir` renders every menu page to PNG, light and dark.
- `EQBAR_MEMTEST=/some/report.txt` drives the app through its features and writes the memory footprint after each step.
- `EQBAR_DEBUG=1` logs launch time and, every 2 seconds, the engine status.

```bash
open --env EQBAR_DEBUG=1 --stderr /tmp/eqbar.log build/EQBar.app
```

## Project layout

```
Sources/
  CAtomics/       acquire/release primitives for the lock-free handoff
  CSound/         the signal chain in C: filters, bass, stereo, rooms, convolver, loudness, limiter
  EQBarCore/      everything except UI (unit tested)
    CoreAudio/    devices, formats, sample-rate matching, processes, permission
    Engine/       taps, output groups, the real-time path, recorder, self-test
    DSP/          sound design (settings → parameters), spectrum, Audio Units, impulse responses
    Model/        settings, equalizer, presets
    AutoEQ/       AutoEq search and download, Equalizer APO and eqMac importers
    Controller/   settings, engine lifecycle, devices, profiles, links
  EQBar/          the menu bar app
Tests/  scripts/  Resources/  design/
```

## Known limitations

- macOS 14.4 or later only. Older versions would need a virtual driver.
- The first time an app gets settings of its own, EQBar gives it its own tap, which causes a brief gap in the audio.
- Sound is delayed by one output buffer and 1.5 ms for the limiter, usually 7 to 12 ms in all.
- Devices playing together must share a sample rate. A few virtual audio devices only accept very short buffers and can't take part. EQBar says so and leaves them out.
- macOS's own audio service (`coreaudiod`) can get stuck, whichever apps you use. If Activity Monitor shows it near 100% CPU, or apps stay silent with EQBar closed, restart it with `sudo killall coreaudiod`. Sound cuts out for a few seconds.
- There's no head tracking and no exclusive output mode.

## Credits

- **[eqMac](https://github.com/bitgapp/eqMac)** by **Roman Kisil** (Nodeful / Bitgapp), Apache 2.0. The app that inspired EQBar. Thank you, Roman.
- **[ZH3 Control](https://github.com/ZephyrSai/ZH3Control)**, the author's own app for the Fosi ZH3, where the approach to space and bass comes from.
- **[AutoEq](https://github.com/jaakkopasanen/AutoEq)** by **Jaakko Pasanen**, MIT. Headphone measurements and correction profiles, downloaded at runtime.
- Robert Bristow-Johnson's *Audio EQ Cookbook* (filters), Boris Mikhaylov's **bs2b** (the idea of crossfeed) and Julius O. Smith III's *Physical Audio Signal Processing* (rooms).

## License

Copyright 2026 [ZephyrSai](https://github.com/ZephyrSai). Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
