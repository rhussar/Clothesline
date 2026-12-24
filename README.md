# Clothesline

Clothesline hangs your recent screenshots at the top of the screen. Reach them from your desktop or from a full-screen app.

![Three sample captures hanging in Clothesline](docs/clothesline.png)

## Get started

[![Download for Mac](docs/get-started.svg)](https://github.com/rhussar/Clothesline/releases/latest/download/Clothesline.dmg)

*macOS 14 or later · Apple silicon and Intel*

1. **Install.** Open the download and drag **Clothesline** into **Applications**.
2. **Capture.** Open Clothesline and take a screenshot with your usual shortcut.
3. **Find it.** Rest the pointer at the top center of the screen or press **Control–Option–T**. Click a screenshot to copy it or drag it into another app.

[Download ZIP](https://github.com/rhussar/Clothesline/releases/latest/download/Clothesline.zip) · [Release notes](https://github.com/rhussar/Clothesline/releases/latest)

[![Download for Windows](docs/windows.svg)](https://github.com/rhussar/Clothesline/releases/download/windows-v0.1.0/Clothesline-Windows.exe)

*Windows 10 or 11 · Portable preview*

1. Open **Clothesline-Windows.exe**. While it runs, Clothesline saves your last 20 clipboard images in `%LOCALAPPDATA%\Clothesline\Recent`.
2. Press **Windows–Shift–S** and select an area to capture.
3. Press **Ctrl–Alt–T** or rest the pointer at the top center of the screen. Click an image to copy it or drag it into another app. Right-click the tray icon to quit.

## Mac features

- **Open screenshots folder** opens the capture folder in Finder. Hold **Option** to copy its path instead.
- **Take everything down** clears loose items from the line. Press **Command–Z** to undo. **Deleted Screenshots** opens the recovery folder or restores selected files. Hold **Option** in the main menu to copy its path. Clothesline removes deleted files after 30 days.
- **Screenshots → Save screenshots to Clothesline** sends new captures straight to Clothesline's inbox. **Copy each screenshot** adds new captures to the clipboard.
- **Clipboard** lets you hang copied images, text, and links.
- **Settings → Other image sources** groups AirDrop and watched folders. Enable AirDrop and allow Downloads access if macOS asks, or select a folder used by another screenshot app.
- **Settings → Show line** controls when the line appears automatically, including over full-screen apps. The shortcut and **Show line** work either way.
- **Check for Updates…** looks for a newer version. Automatic updates and opening at login are under **Settings → App**.

## Copy a prompt for your coding agent

```text
Help me install Clothesline from https://github.com/rhussar/Clothesline.
Check for macOS 14 or later and use the latest Clothesline.dmg from Releases.
Let me handle any macOS permission prompts. Take a sample screenshot and
check that top-edge hover and Control–Option–T bring the line down in a
full-screen app. Use the build instructions if I ask to work on the source.
```

## Build from source

For Windows, run the build command in [.github/workflows/windows.yml](.github/workflows/windows.yml) from Windows PowerShell with .NET Framework 4.8 installed. The executable opens in the system tray.

For Mac, install Xcode or the Xcode Command Line Tools. Use Xcode if the command-line toolchain can't load the SwiftUI macro plugin.

```sh
git clone https://github.com/rhussar/Clothesline.git
cd Clothesline
./scripts/build-app.sh
open build/Clothesline.app
```

The build defaults to Apple silicon and Intel. Set `ARCHS=arm64` or `ARCHS=x86_64` to build for one architecture. The app appears in the menu bar.

Run `swift scripts/check-strings.swift` to check localization and `./scripts/test-selection.sh` to run the native checks with sample images.

Clothesline is based on [Tendedero v2.1.1](https://github.com/alejandrobujan/tendedero/releases/tag/v2.1.1) by Alejandro Buján. See [LICENSE](LICENSE) for attribution and the upstream name and artwork terms.
