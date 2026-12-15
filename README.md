# Clothesline

Clothesline is a macOS menu-bar app that hangs your recent screenshots at the top of the screen. Reach them from your desktop or from a full-screen app.

![Three sample captures hanging in Clothesline](docs/clothesline.png)

## Get started

[![Download for Mac](docs/get-started.svg)](https://github.com/rhussar/Clothesline/releases/latest/download/Clothesline.dmg)

*macOS 14 or later · Apple silicon and Intel*

1. **Install.** Open the download and drag **Clothesline** into **Applications**.
2. **Capture.** Open Clothesline and take a screenshot with your usual shortcut.
3. **Find it.** Rest the pointer at the top center of the screen or press **Control–Option–T**. Click a screenshot to copy it or drag it into another app.

[Download ZIP](https://github.com/rhussar/Clothesline/releases/latest/download/Clothesline.zip) · [Release notes](https://github.com/rhussar/Clothesline/releases/latest)

## Features

- **Screenshots → Handle screenshots** sends new captures straight to Clothesline's inbox. **Also watch folders** picks up images saved by another screenshot app.
- **Features → Hang AirDropped Images** moves new AirDropped images from Downloads to Clothesline’s inbox and hangs them on the line. Turn it on in the menu bar and allow Downloads access if macOS asks.
- **Bring the line down → Over full screen apps** controls top-edge hover and capture previews in full screen. It's on by default. The shortcut and **Show line** work either way.
- **Check for Updates…** looks for a newer version. Clothesline also checks automatically unless you turn it off in **Settings**.
- **Open at login** keeps Clothesline available after you restart.

## Copy a prompt for your coding agent

```text
Help me install Clothesline from https://github.com/rhussar/Clothesline.
Check for macOS 14 or later and use the latest Clothesline.dmg from Releases.
Let me handle any macOS permission prompts. Take a sample screenshot and
check that top-edge hover and Control–Option–T bring the line down in a
full-screen app. Use the build instructions if I ask to work on the source.
```

## Build from source

Install Xcode or the Xcode Command Line Tools. Use Xcode if the command-line toolchain can't load the SwiftUI macro plugin.

```sh
git clone https://github.com/rhussar/Clothesline.git
cd Clothesline
./scripts/build-app.sh
open build/Clothesline.app
```

The build defaults to Apple silicon and Intel. Set `ARCHS=arm64` or `ARCHS=x86_64` to build for one architecture. The app appears in the menu bar.

Run `swift scripts/check-strings.swift` to check localization and `./scripts/test-selection.sh` to run the native checks with sample images.

Clothesline is based on [Tendedero v2.1.1](https://github.com/alejandrobujan/tendedero/releases/tag/v2.1.1) by Alejandro Buján. See [LICENSE](LICENSE) for attribution and the upstream name and artwork terms.
