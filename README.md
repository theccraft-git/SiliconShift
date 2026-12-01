<p align="center">
  <img src="docs/icon.png" width="120" height="120" alt="SiliconShift">
</p>

<h1 align="center">SiliconShift</h1>

<p align="center">Apple's devices on your iPhone and iPad: HomePod, HomeView, Apple Watch, Apple TV and the Mac.</p>

<p align="center"><sub>The icon is temporary: SiliconShift uses Henge's until it has its own.</sub></p>

<p align="center">
  <a href="#install">Install</a>
  ·
  <a href="#devices">Devices</a>
  ·
  <a href="docs/vphone-transfer.md">Move a device from vphone</a>
  ·
  <a href="https://github.com/theccraft-git/SiliconShift/releases">Releases</a>
</p>

<p align="center">
  <a href="https://github.com/theccraft-git/SiliconShift/releases"><img src="https://img.shields.io/github/v/release/MakrSas/siliconshift?include_prereleases&style=flat-square&color=2E6BFF&labelColor=111111" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/MakrSas/siliconshift?style=flat-square&color=2E6BFF&labelColor=111111" alt="GPL-2.0-or-later"></a>
</p>

SiliconShift is a fork of [Monolith](https://github.com/MakrSas/Monolith) and [Henge](https://github.com/Leviidev/Henge). It keeps everything Henge does for macOS
and adds Apple's other devices, the ones [vphone](https://github.com/Lakr233/vphone-cli) builds on a Mac,
running on the phone in SiliconShift's own emulator.

Those devices are guests in the **SiliconShift** line: the HomePod mini, the HomeView and the iOS phone
guest — the `iPhone17,3` and friends from the vphone research devices — on the cloudOS boot chain, with the
device's own userland patched by vphone. The Apple Watch and Apple TV are in the line too, but still not
offered in the Install tab; iPadOS is not a phone guest.

**This is a beta.** HomePod mini, HomeView and iPhone install and run on the phone; read [Known issues](#known-issues)
before you start.

## Devices

| Device | On the phone | Notes |
| --- | --- | --- |
| **HomePod mini** | Installs in the app | The top surface is the screen: touch to play or pause, + and − for volume. It shows up as an AirPlay speaker on your Wi-Fi. |
| **HomeView** | Installs in the app | Pull down from the top-right corner for Control Center. The **Apps** button under the screen opens any app. |
| **iPhone** | Installs in the app | **SiliconShift**: iOS as the phone guest — the cloudOS boot chain with the device's own IPSW userland patched with vphone's `standard` preset, the same pipeline as HomePod mini and HomeView. The install restores the phone in SiliconShift's own engine and runs it: the Apple security HVC the restore OS sends through the secure monitor is served by the hypervisor, so the restore finishes instead of dying on the guest panic. Touch the screen. Home, the side button and volume are under it. |
| **Apple Watch** | Move from vphone | The Digital Crown and side button are under the screen. Installing in the app is not ready yet. |
| **Apple TV** | Move from vphone | Installing in the app is not ready yet. |
| **Mac** | Installs in the app | Henge's macOS support, unchanged: see [macOS](#macos). |

### Installing on the phone, no Mac needed

Open the **Install** tab, pick HomePod mini, HomeView or iPhone, choose a release and a name, and keep SiliconShift open
with the phone plugged in. SiliconShift:

1. downloads Apple's firmware for the device and the cloudOS it borrows its boot chain from (progress shows
   size, speed and time left; downloads are kept for the next install);
2. patches the boot chain and kernel;
3. restores the device in its own engine;
4. installs vphone's additions (its guest agent, launch daemons, patches) into the device's disk.

vphone's pipeline runs inside the app: the macOS tools it relies on (`diskutil`, `mount_apfs`, `aa`,
`codesign`, …) are answered by SiliconShift's own code, including a clean-room APFS reader and writer (`apfs/`).

If an install fails after the restore, or SiliconShift is closed, the restored device is kept: **Retry the last
steps** finishes it without a new download or restore. **Settings → Storage** lists what SiliconShift keeps, with
sizes, so you can delete downloads and leftovers.

### Moving a device from vphone on a Mac

A device that runs in vphone can be packed on the Mac with `tools/export_vphone.sh` and brought to the phone
through Finder or the Files app. See [docs/vphone-transfer.md](docs/vphone-transfer.md).

## Install

Sideload `SiliconShift.ipa` from [Releases](https://github.com/MakrSas/siliconshift/releases) with SideStore or
AltStore. Its bundle identifier is `com.siliconshift.app`, so it installs beside Henge and Monolith.

- **iOS or iPadOS 17 or later**, on an A14 or M1 chip or newer. Tested on an iPhone 15.
- **JIT is required**: StikDebug, the StikJIT helper built into SiliconShift (iOS 26 or later), TrollStore, or a
  jailbreak. SiliconShift pairs for JIT as *SiliconShift*, so it does not disturb Henge's or Monolith's pairing.
- **Storage**: about 20 GB free while a HomePod or HomeView installs, about 28 GB for an iPhone; a Mac needs about 43 GB.
- **Memory**: sign with the increased memory limit entitlement if your certificate has it.

## Known issues

- The **iPhone install** used to stop with *The device stopped during the restore (guest panic)* and the
  installer reporting **Code=3**: the Apple security HVC the restore OS sends through the secure monitor was
  left unserved, so the guest hit the debugger trap and the restore never finished. The hypervisor now serves
  that call, and the panic text is read from the guest RAM, so from engine build `0.3.0 (110) 1e8c7f81328f`
  (commit `004641a`) the iPhone restores and boots.
- **HomeView**: Settings and Control Center open, then close; app icons show as placeholders; Liquid Glass
  lowers the frame rate.
- **HomePod**: AirPlay connects, but there is no sound yet.
- **Apple Watch and Apple TV** cannot be installed in the app yet (shown as *Soon*): move them from
  vphone instead. iPadOS is not offered yet.
- After an install, **quit and reopen SiliconShift before starting the device**: the install keeps memory the
  device then needs.
- A device's **first start takes several minutes**.
- Everything in [Henge's known limits](https://github.com/Leviidev/Henge#known-limits) for macOS applies.

## macOS

Everything Henge does is here: download macOS, install it on the device, and use it, with its own JIT, its own
virtual GPU replayed on Metal, a Magic Trackpad 2 on the touch screen, keyboard and mouse on iPad, an external
display, copy and paste and a shared folder with the Mac, Instant Resume, and Mac apps without macOS. See
[Henge's README](https://github.com/Leviidev/Henge#readme) and [docs/architecture.md](docs/architecture.md).

## Building

On a Mac with Xcode 27 or later and `xcodegen`. Like Henge, SiliconShift takes StikJIT, on-device pairing,
libslirp and glib from a built [Husk](https://github.com/Leviidev/Husk) checkout at `~/Documents/Coding/Husk`
(set `HUSK` to use another path). Device installs (iPhone and HomePod) need vphone's resources.
`package_ipa.sh` downloads `VPhone.bundle` 2.19.0 when it is not already present. Set `VPHONE_RESOURCES`
to a `VPhone.bundle/Contents/Resources` directory to use another build.

```bash
ios/scripts/fetch_deps.sh
tools/build_ios_restore.sh
make ios-lib
ios/scripts/package_ipa.sh
```
That produces `~/Desktop/SiliconShift.ipa`. `make` builds the engine for the Mac (`build/hengevm`), `make test`
runs its tests, and `build/apfs` is the APFS tool.

## Credits

- [Monolith](https://github.com/MakrSas/Monolith) by MakrSas and its contributors: the upstream fork that integrated on-device vphone restoration, clean-room APFS tooling, and non-Mac Apple guests into the app.
- [Henge](https://github.com/Leviidev/Henge) by Leviidev and its contributors: the emulator, macOS support and
  the app this is built on. Their history is kept in this repository.
- [vphone](https://github.com/Lakr233/vphone-cli) by Lakr233 and its contributors: the device firmware
  pipeline, patches and guest agent SiliconShift runs on the phone (`third_party/vphone-patcher`).

## Licence

GPL-2.0-or-later, as Henge. The shipped binary is a combined GPL work (usbmuxd, Husk) and cannot go on the App
Store. See [docs/licensing.md](docs/licensing.md).

The devices' firmware, macOS and the boot ROMs are Apple's and are not part of SiliconShift: it downloads them
from Apple when you install.
