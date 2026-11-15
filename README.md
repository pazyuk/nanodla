# nanoDLA

[Русская версия](README.ru.md)

A native macOS app for the **nanoDLA** and other 8‑channel FX2‑based logic analyzers
(Saleae Logic clones, anything that runs the sigrok `fx2lafw` firmware).
SwiftUI, no dependencies, no drivers, no libusb — it talks to the device through `IOUSBHost`.

![Main window: waveforms with UART, I²C and SPI decoders](docs/main.png)

## Features

- **Capture** 8 channels at 20 kHz … 24 MHz, up to 200 M samples, drawn live while capturing.
- **Trigger** on a rising/falling edge or level of any channel, with 0–90 % pre‑trigger history.
- **Protocol decoders** — every decoder of [sigrok](https://sigrok.org) (UART, I²C, SPI, CAN, 1‑Wire,
  … 100+), including stacked decoders (e.g. an EEPROM decoder on top of I²C). Needs `sigrok-cli`.
- **“What is this?”** (⌘D) — guesses protocols from the signal itself: UART (baud rate, framing,
  inversion), I²C, SPI (mode, CS polarity), square wave / PWM; assigns channels, names them and adds decoders.
- **Decode panel** (⌘T) — a searchable table of all annotations, a UART terminal, CSV export.
- **Measurements** — markers A/B, pulse width, period, frequency, duty cycle, edge counts.
- **sigrok session files** (`.sr`) — open and save; compatible with PulseView and `sigrok-cli`.
- **Demo mode** without hardware: `--demo`.
- English and Russian UI (follows the system language).

| Protocol detection | Decode panel |
| --- | --- |
| ![Protocol detection sheet](docs/detect.png) | ![Decode table](docs/decode.png) |

## Hardware

| USB ID | Device |
| --- | --- |
| `0925:3881` | nanoDLA / Saleae Logic clone (firmware is uploaded to RAM on first capture) |
| `1d50:608c` | sigrok FX2 8ch (fx2lafw already in EEPROM) |

If the device is held by PulseView or `sigrok-cli`, close them first.

## Install

Download `nanoDLA-<version>.zip` from [Releases](../../releases), unpack it and move `nanoDLA.app` to
`/Applications`. For protocol decoders: `brew install sigrok-cli`.

Building from source needs macOS 14+ and Xcode command line tools (Swift 5.9+):

```sh
brew install sigrok-cli      # optional: protocol decoders
./build_app.sh --install     # builds dist/nanoDLA.app and copies it to /Applications
```

Without installing:

```sh
swift run NanoDLA            # run from sources (UI in Russian: no bundle, no localization)
swift run NanoDLA --demo     # emulated signals: UART, I²C, SPI, two square waves
swift test
```

## Usage

| Action | How |
| --- | --- |
| Start / stop capture | ⌘R |
| Zoom | pinch, ⌘ + scroll, mouse wheel, ⌘+ / ⌘− ; whole capture — ⌘0 |
| Pan | horizontal scroll, ⇧ + wheel, drag the frame in the overview strip |
| Markers | click — A, ⇧click — B |
| Jump to next / previous edge of the active channel | → / ← (marker A), ⇧→ / ⇧← (marker B) |
| Change the active channel | ↑ / ↓ |
| Next / previous annotation | ⌥→ / ⌥← |
| Capture start / end / trigger | Home / End / T |
| Detect protocols | ⌘D |
| Decode panel, search in it | ⌘T, ⌘F, ⌘G / ⇧⌘G |
| Open / save `.sr`, export CSV | ⌘O (or drop a file onto the window) / ⌘S / ⇧⌘E |

Channels can be renamed in place, reordered by dragging the colour bar, and hidden from the context menu.
Settings, channel names and decoders are remembered between launches.

## Source layout

```
Sources/NanoDLAKit/   logic without UI, covered by tests
  USB.swift           FX2Device: firmware upload, fx2lafw protocol, streaming over IOUSBHost
  Acquire.swift       capture loop: trigger and pre-trigger ring buffer
  Core.swift          Capture (samples + edge index), Source protocol, decoder models
  Decoders.swift      protocol decoding via the external sigrok-cli
  Detect.swift        protocol auto-detection
  Measure.swift       pulse / period / duty measurements
  Sr.swift            sigrok .sr files (via /usr/bin/zip and unzip)
  Export.swift        CSV export, UART terminal
  Demo.swift          signal emulator for --demo
Sources/NanoDLA/      SwiftUI app: Model (state), Views, Wave (waveform canvas), Panels
Resources/            fx2lafw firmware, localizations (keys are the Russian source strings)
build_app.sh          assembles and signs nanoDLA.app
```

## Releases

`.github/workflows/release.yml` runs the tests on every push and pull request. Pushing a tag
builds a universal app, signs it with Developer ID, notarizes it and publishes
`nanoDLA-<version>.zip` in [GitHub Releases](../../releases):

```sh
git tag v1.1.0 && git push origin v1.1.0
```

The version is taken from the tag, the build number from the CI run number.

One‑time setup (needs an Apple Developer Program membership):

1. In the [Apple Developer account](https://developer.apple.com/account) create a
   *Developer ID Application* certificate and export it with its private key from Keychain Access as `.p12`.
2. Create an App Store Connect API key (Users and Access → Integrations, role *Developer*) — it is used for notarization.
3. Add repository secrets:

| Secret | Value |
| --- | --- |
| `MAC_CERTS_P12` | `base64 -i cert.p12` |
| `MAC_CERTS_PASSWORD` | password of the `.p12` |
| `ASC_KEY_ID`, `ASC_ISSUER_ID` | key ID and issuer ID of the API key |
| `ASC_KEY_P8` | contents of `AuthKey_XXXX.p8` |

The app is not in the Mac App Store: the App Sandbox required there cannot run `sigrok-cli`,
and the App Store terms conflict with the GPL.

## License

nanoDLA is free software: you can redistribute it and/or modify it under the terms of the
GNU General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. See [LICENSE](LICENSE).

`Resources/fx2lafw-saleae-logic.fw` is a build of the
[sigrok fx2lafw firmware](https://sigrok.org/wiki/Fx2lafw) (GPL‑2.0‑or‑later); its source code is at
<https://sigrok.org/gitweb/?p=sigrok-firmware-fx2lafw.git>. The USB protocol implementation follows libsigrok.
