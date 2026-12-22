# AudioAnchor

<img src="assets/icon.png" width="128" height="128" alt="AudioAnchor icon">

A Mac menu bar app that keeps your Mac's sound in your AirPods, not out loud from the speakers.

When your iPhone takes over your AirPods, your Mac falls back to its built-in speakers. Anything you play on your Mac comes out loud while you're still wearing your AirPods. AudioAnchor mutes the speakers, and switches to your AirPods as soon as they come back.

It also keeps your output and microphone on the devices you pick. Plug in a display or an audio interface and macOS switches the output to it; connect AirPods and the microphone moves to them too. AudioAnchor switches them back.

**[Download the latest version](https://github.com/wata/AudioAnchor/releases/latest)** — signed and notarized, with automatic updates.

<img src="screenshots/screenshot-1.png" width="295" alt="AudioAnchor menu">

## Features

- **Keeps your Mac quiet while your AirPods are elsewhere**: when another device such as your iPhone takes your anchored AirPods, AudioAnchor mutes the output your Mac falls back to. When the AirPods come back to your Mac, it switches to them and unmutes the output. It also unmutes it when you put them in the case or when you choose Disable or Quit. Outputs that were already muted are left alone.
- **Anchor to one output device**: pick it from the menu bar. When another output starts playing or the list of devices changes, AudioAnchor switches the output back to your device.
- **Anchor the microphone too**: pick an input device the same way, for example to keep a USB or webcam mic after it is unplugged and plugged back in, or to keep the built-in mic when AirPods connect.
- **Sound effects follow too**: both the main output and the output for alerts and sound effects are switched.
- **Tells you how to get them back**: while your AirPods are in use by another device and something on your Mac tries to play, the menu bar icon gets a warning badge. The menu shows which app is playing and which output is muted. Select your AirPods again in Control Center > Sound to get them back. If an app on your Mac keeps an output open, macOS won't take the AirPods back on its own, so this is the way to get them.
- **Disable anytime** from the menu, without losing your choice. While disabled, choosing a device in the menu still switches to it once.
- Launch at Login.
- Free and open source. No account, no analytics.

## Requirements

macOS 13 or later.

## Usage

Download the latest pre-built application binary from Releases page and move it to `/Applications`. AudioAnchor checks for updates automatically, and you can also choose Check for Updates... from its menu.

Or install it with [Homebrew](https://brew.sh):

```sh
brew install --cask wata/tap/audioanchor
```

Click the anchor icon in the menu bar and choose a device under Output or Input. Choose it again to stop anchoring. Devices are matched by name. macOS may ask for Bluetooth access the first time, to check whether your AirPods are connected.

AudioAnchor only sets the system-wide default output and input. It does not route individual apps to different devices.

If you are using 0.1.x, it will not update to 1.0 or later automatically. Please download the latest version from Releases page manually.

## Development

- `./scripts/install.sh` builds a Release build and replaces `/Applications/AudioAnchor.app` with it (`--no-launch` to skip launching).
- `./scripts/release.sh <version> [--notes <file>]` bumps the version, builds a notarized zip, updates `appcast-v1.xml`, publishes a GitHub Release, and updates the Homebrew cask. Use `--no-publish` to stop before committing.

## License

MIT
