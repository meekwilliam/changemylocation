# changemylocation: iPhone location simulator for Mac and Windows

**Set a simulated GPS location on your own iPhone, for free.** You don't need a jailbreak or an app on the phone, and once the location is set, the iPhone **keeps it on its own**, even after you unplug it, lock it, or close your computer. Works with **iOS 17, 18, 26 and 27**. It can also move: follow a route along real roads, trace a path you draw, or wander around a spot.

<p>
  <a href="https://github.com/meekwilliam/changemylocation/releases/latest/download/changemylocation.zip"><img alt="Download for macOS" src="https://img.shields.io/badge/Download_for-macOS-1f6feb?style=for-the-badge"></a>
  &nbsp;
  <a href="https://github.com/meekwilliam/changemylocation/releases/latest/download/changemylocation.exe"><img alt="Download for Windows" src="https://img.shields.io/badge/Download_for-Windows-1f6feb?style=for-the-badge"></a>
</p>

[![Latest release](https://img.shields.io/github/v/release/meekwilliam/changemylocation)](https://github.com/meekwilliam/changemylocation/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Windows-lightgrey)
![iOS](https://img.shields.io/badge/iOS-17%2B-lightgrey)

<img src="docs/demo.gif" alt="Right-clicking San José airport in changemylocation on a Mac and choosing Set Location Here; the iPhone's Maps app, shown with iPhone Mirroring on the right, jumps there" width="800">

<details>
<summary><b>Table of contents</b></summary>

- [Features](#features)
- [How it compares](#how-it-compares)
- [Requirements](#requirements)
- [Install](#install)
- [Set up your iPhone](#set-up-your-iphone-once)
- [Use](#use)
- [FAQ](#faq)
- [How it works](#how-it-works)
- [Build from source](#build-from-source)
- [Contributing](#contributing)
- [Responsible use](#responsible-use)
- [License](#license)
</details>

## Features

- **Change your iPhone's GPS location** to anywhere: search an address or place, click the map, or paste coordinates (`lat, lon`).
- **Holds the location without staying connected.** The iPhone runs the simulation itself, you can unplug it, lock it, and take it off Wi-Fi.
- **Routes.** Pick a start and a destination, add up to six stops, and the iPhone travels there along real roads, walking or driving.
- **Draw your own path.** Sketch any line on the map and the iPhone follows it, down a trail, around a park, or anywhere a route won't go.
- **Wander.** The iPhone slowly walks around a spot for hours, staying within a radius you pick.
- **Speed and pause.** Set routes and drawn paths from a slow walk to a fast drive, and pause or resume any movement.
- **No jailbreak, and nothing to install on the iPhone.**
- **iOS 17 and later**, including iOS 18, iOS 26 and iOS 27.
- **Works over a USB cable or Wi-Fi.**
- **Works on several iPhones at once.**
- **Updates itself** on Mac and Windows.
- **macOS and Windows.** Free and open source.

## How it compares

| | changemylocation | Older spoofing tools | Live-connection tools |
|---|---|---|---|
| iOS 17 and later | ✅ | ❌ often broken | ✅ |
| Keeps the location after unplugging or sleeping | ✅ | varies | ❌ drops back to real GPS |
| Jailbreak needed | No | Sometimes | No |
| App on the iPhone | No | Sometimes | Sometimes |
| Price | Free, open source | Often paid | Varies |

## Requirements

| | macOS | Windows |
|---|---|---|
| Computer | macOS 26 or later | Windows 10 or 11 |
| Extra software | None | [**Apple Devices**](https://apps.microsoft.com/detail/9np83lwlpz9k) from the Microsoft Store, or [iTunes](https://apps.microsoft.com/detail/9pb2mz1zmb1s) |
| iPhone | iOS 17 or later, **Developer Mode** on | iOS 17 or later, **Developer Mode** on |

changemylocation is tested on iOS 27.

## Install

**macOS:** [Download `changemylocation.zip`](https://github.com/meekwilliam/changemylocation/releases/latest/download/changemylocation.zip), unzip it, and move **changemylocation** to Applications. The app isn't notarized by Apple, so the first time you open it, macOS will say it "could not verify" the app. Click **Done**, then go to **System Settings › Privacy & Security**, scroll down, and click **Open Anyway** next to changemylocation. Or run this in Terminal instead:

```sh
xattr -dr com.apple.quarantine /Applications/changemylocation.app
```

**Windows:** First install [**Apple Devices**](https://apps.microsoft.com/detail/9np83lwlpz9k) from the Microsoft Store, which gives Windows the iPhone driver. Then [download `changemylocation.exe`](https://github.com/meekwilliam/changemylocation/releases/latest/download/changemylocation.exe) and run it. SmartScreen may warn that it's unrecognized, because it isn't code-signed. Choose **More info › Run anyway**.

**Check a download (optional):** every release is built by GitHub Actions from this repo's code, so you can confirm a file came from here. Each release lists SHA-256 checksums in `SHA256SUMS.txt`, and with the [GitHub CLI](https://cli.github.com) you can check the signed build record:

```sh
gh attestation verify changemylocation.zip --repo meekwilliam/changemylocation
```

Both apps update themselves. On a Mac you can also use **changemylocation › Check for Updates…**; on Windows, click the banner when a new version is out.

## Set up your iPhone (once)

1. Plug the iPhone into your computer, unlock it, and tap **Trust**.
2. Turn on **Developer Mode** in **Settings › Privacy & Security › Developer Mode**, then let the phone restart. If the option isn't there, plug the iPhone in with changemylocation open, and the app makes it appear.
3. Optional, to set locations over Wi-Fi without a cable:
   - **Mac:** in Finder, select the iPhone in the sidebar and check **Show this iPhone when on Wi-Fi**.
   - **Windows:** in Apple Devices, turn on **Show this iPhone when on Wi-Fi**.

## Use

1. Search for a place, click the map, or paste coordinates. 
2. Press **Set Location**. When it says the iPhone holds the location on its own, you can disconnect.
3. To go back to your real location, press **Reset** (↺). The phone has to be reachable for this, by cable or on the same Wi-Fi. Restarting the iPhone also resets it.

**To make it move,** pick a tab:

- **Route:** choose where to start and where to go, pick **Walk** or **Drive**, then press **Start Route**.
- **Draw:** drag on the map to sketch a path, then press **Start Path**.
- **Wander:** pick a spot, then press **Start Wandering**.

The iPhone moves on its own, so you can unplug it on the way. It stays at the end of a route or path until you press **Reset** or restart it.


## FAQ

**Do I need to jailbreak my iPhone?**
No. changemylocation uses Apple's developer location simulation, the same feature Xcode uses.

**Does the iPhone have to stay connected to the computer?**
No. Once the location is set, the iPhone holds it by itself. In testing, it held for over 9 hours with the Mac asleep and the iPhone locked on battery, with no interruptions in the phone's own log.

**Can I make it look like I'm moving?**
Yes. **Route** follows real roads with up to six stops, **Draw** follows any path you sketch, and **Wander** walks slowly around one spot. You can unplug the iPhone and it keeps moving.

**Which iOS versions work?**
iOS 17 and later. It's tested on iOS 27.

**How do I get my real location back?**
Press **Reset** with the phone reachable, or restart the iPhone.

**Why does an app still show the old location?**
Some apps keep the last location they received, so close the app fully and reopen it. A few apps deliberately ignore simulated locations.

**Do I need Xcode?**
No. The Mac app talks to the iPhone directly with its own engine, so you don't need Xcode or any other developer software.

**Is it safe?**
It only changes the location your iPhone reports, and restarting the iPhone undoes it. The code is open source, so you can read exactly what it does.

## How it works

The Mac and Windows apps share one engine ([`core/`](core), Rust, built on [idevice](https://github.com/jkcoxson/idevice)). It opens Apple's developer tunnel to the iPhone, loads the phone's developer tools if a restart unloaded them, and hands the location to the iPhone's own location-simulation service (`com.apple.coredevice.locationservice`). The phone then runs the simulation itself.

## Build from source

**macOS**, which needs Swift (Xcode or the Command Line Tools) and [Rust](https://rustup.rs) with both Mac targets (`rustup target add aarch64-apple-darwin x86_64-apple-darwin`):

```sh
./build.sh          # builds changemylocation.app
./build.sh --zip    # also makes changemylocation.zip for a release
```

**Windows:** the app is in [`windows/`](windows) ([Tauri](https://tauri.app)). With [Rust](https://rustup.rs) installed, run `cargo build --release` in that folder. Release builds come from GitHub Actions ([`.github/workflows/windows.yml`](.github/workflows/windows.yml)).

## Contributing

Bug reports, ideas and pull requests are welcome. See [CONTRIBUTING.md](.github/CONTRIBUTING.md), open an [issue](https://github.com/meekwilliam/changemylocation/issues), or ask in [Discussions](https://github.com/meekwilliam/changemylocation/discussions).

## Responsible use

changemylocation is meant for developing and testing apps on devices you own. Respect the terms of the apps and services you use, many of which forbid location spoofing, and don't use it to mislead people who rely on your location. You're responsible for how you use it.

changemylocation is an independent project and isn't affiliated with or endorsed by Apple. Apple, iPhone and Xcode are trademarks of Apple Inc.

## Acknowledgements

- [idevice](https://github.com/jkcoxson/idevice), for talking to iPhones.
- [Tauri](https://tauri.app), for the Windows app, and [Sparkle](https://sparkle-project.org), for Mac updates.
- [Leaflet](https://leafletjs.com) and [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors, for the Windows map and search.

## License

changemylocation is [MIT licensed](LICENSE). `THIRD_PARTY_LICENSES.txt`, attached to each release, lists the open-source packages built into the Windows app.
