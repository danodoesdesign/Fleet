<p align="center">
  <a href="docs/hero.gif">
    <picture>
      <source media="(prefers-reduced-motion: no-preference)" srcset="docs/hero.gif">
      <img src="docs/hero.png" width="100%" alt="Fleet starts opening the same URL on a simulated iPad Pro and iPhone 14 Pro. Both devices change from Connected to In use.">
    </picture>
  </a>
</p>

# Fleet

Fleet coordinates actions across iPhones, iPads and Android devices from the Mac menu bar.

## Features

- See which devices are here and which are away, each with one short line about how it's doing.
- Set a device up with a checklist that shows only the next step and moves on when it sees the step done.
- Create your own one-click actions that open an app on a chosen device.
- Select multiple devices, open the same URL on each and check individual results.
- Use the menu, command-line client or MCP bridge with the same device reservations.

## Run it yourself

Use macOS 26 or later and Xcode 26 or later. Swift Package Manager fetches [BarKit](https://github.com/danodoesdesign/BarKit) the first time you build. Run these commands inside `Fleet`.

```sh
sh scripts/build-local.sh
open build/Fleet.app
```

Use Add device to enrol a test device. Apple devices use Xcode tools. iPhones and iPads from before iOS 17 also need `libimobiledevice` and `ideviceinstaller` from Homebrew. Android needs platform-tools and USB debugging or wireless pairing. Local Network access enables wireless discovery. Automation requires Appium and a matching driver. Physical iOS automation also needs WebDriverAgent signing.

## Local development

Open `Package.swift` in Xcode or use Swift 6.2 or later. `Package.resolved` pins the BarKit version. The local build bundles `DeviceFleetCLI` and `DeviceFleetMCP` in `Contents/Helpers`. These tests use simulated devices.

```sh
swift build
swift test
```
