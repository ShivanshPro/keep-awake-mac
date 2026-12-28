<img src="docs/icon.png" alt="" width="128">

# Keep Awake

A small, free menu bar app that stops your Mac from going to sleep. Click the cup to turn it on, and click again to turn it off.

It can also keep the Mac running with the lid closed, and it turns itself off after a set time, on low battery, or when the Mac gets too hot.

**Jump to:** [Features](#features) · [Requirements](#requirements) · [Install](#install) · [Use](#use) · [Settings](#settings) · [Lid-closed mode](#lid-closed-mode) · [How the code works](#how-the-code-works) · [Uninstall](#uninstall) · [Contributing](#contributing) · [Credits](#credits) · [License](#license) · [Opening an app that isn't notarized](#opening-an-app-that-isnt-notarized)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/settings-dark.png">
  <img src="docs/settings-light.png" alt="The Keep Awake Settings window" width="504">
</picture>

## Features

- **One-click control.** A filled cup means the Mac stays awake. An empty cup means it sleeps normally.
- **Screen on or off.** Keep the screen on too, or let it turn off while the Mac keeps working.
- **Lid-closed mode.** Keep the Mac running with the lid closed, without an external monitor.
- **Timer.** Turn off automatically after 15 minutes to 24 hours.
- **Battery limit.** Turn off when the battery falls to a level you choose.
- **Heat limits.** Turn off when the battery or the chip gets too hot.
- **Live temperatures.** See the battery and chip temperatures in the menu and in Settings.
- **Open at login**, saved settings, and automatic light and dark mode.

The app is one Swift file with no dependencies. It makes no network requests and collects no data.

## Requirements

macOS 13 or later, on an Apple silicon or Intel Mac.

It was developed and tested on an Apple silicon Mac running macOS 27. The download also includes an Intel version, but that hasn't been tested, and the chip temperature will probably show as "not available" there.

## Install

1. Download **Keep-Awake.dmg** from the [latest release](https://github.com/ShivanshPro/keep-awake-mac/releases/latest).
2. Open it and drag **Keep Awake** to **Applications**.
3. Open **Keep Awake** from Applications. The cup appears in the menu bar.

The first time you open it, macOS says it can't verify the app. See [Opening an app that isn't notarized](#opening-an-app-that-isnt-notarized) for the steps.

### Build it yourself

You need Apple's Command Line Tools. To get them, run `xcode-select --install`.

```bash
git clone https://github.com/ShivanshPro/keep-awake-mac.git
cd keep-awake-mac
bash build.sh --install
```

This builds the app, copies it to the `Applications` folder in your home folder, and opens it. To build without installing, run `bash build.sh`. To make the DMG, run `bash build.sh --dmg`. Both put the result in the `build` folder.

**Can't see the cup?** On a crowded menu bar, macOS may hide it. Quit a menu bar app you don't need, or hold ⌘ Command and drag the cup to the right.

## Use

| Action | Result |
| --- | --- |
| Click the cup | Turns Keep Awake on or off |
| Right-click or Control-click the cup | Opens the menu |
| Point at the cup | Shows the status, turn-off time and temperatures |

### Settings

| Setting | Default | Choices |
| --- | --- | --- |
| Turn off after | Never | 15 minutes to 24 hours |
| Turn off when battery reaches | 10% | 5% to 90%, or Never |
| Turn off when battery heats to | 45 °C | 35 to 55 °C, or Never |
| Turn off when chip heats to | 100 °C | 60 to 105 °C, or Never |
| Keep the screen on too | On | On or off |
| Open at login | Off | On or off |

- The timer starts each time you turn Keep Awake on. Changing the time restarts it.
- The battery level limit applies only when the charger is not connected.
- The chip must stay at its limit for 1 minute, because short spikes are normal.
- After the app turns itself off, the menu shows why. It stays off until you click the cup.

## Lid-closed mode

> [!WARNING]
> Keep the Mac on a hard, open surface in this mode. Never put it in a bag, where it can overheat.

macOS normally sleeps when you close the lid, and an ordinary app can't prevent that. This mode uses the system setting `pmset disablesleep`, which needs an administrator password each time you turn it on. macOS shows the password prompt, and the app never sees the password.

Normal sleep comes back when any of these happens:

- You turn off lid-closed mode or Keep Awake.
- The app quits or crashes.
- The battery falls to your limit while the charger is not connected. If the limit is Never, this mode still stops at 10%.
- A timer or heat limit is reached.

If the Mac shuts down suddenly in this mode, the setting may stay on. You can check it with `pmset -g`: `SleepDisabled 1` means it is still on. To restore normal sleep:

```bash
sudo pmset -a disablesleep 0
```

## How the code works

| File | Purpose |
| --- | --- |
| `main.swift` | The whole app |
| `Info.plist` | App details. `LSUIElement` keeps the app out of the Dock |
| `AppIcon.icns` | The app icon |
| `build.sh` | Compiles and signs the app, and optionally installs it or makes the DMG |

`main.swift` has two classes.

### `Temperatures`

Reads the built-in sensors and reports the hottest battery sensor and the hottest chip sensor.

macOS has no public API for these readings, so the class looks up private IOKit functions (`IOHIDEventSystemClient…`) while the app runs. If a future macOS version removes them, the app shows "not available" and the heat limits stop working, but everything else continues.

### `AppDelegate`

| Part | What it does |
| --- | --- |
| `apply()` | Saves the state and holds or releases the two power assertions |
| `hold()` | Creates or releases one assertion with `IOPMAssertionCreateWithName` |
| `tick()` | Runs every 5 seconds, reads the temperatures and checks every limit |
| `reasonToStop()` | Decides whether the timer, battery or heat should turn the app off |
| `refresh()` | Updates the icon, tooltip and temperatures |
| `makeMenu()` | Builds the right-click menu from the current state |
| `buildSettings()` | Builds the Settings window with standard controls, which follow light and dark mode |
| `toggleLid()` and `helper()` | Turn lid-closed mode on and off |

**Staying awake.** The app holds a `PreventUserIdleSystemSleep` assertion while it is on, and a `PreventUserIdleDisplaySleep` assertion if the screen should stay on too. macOS drops both if the app stops. To see them, run `pmset -g assertions`.

**The lid-closed helper.** After you enter the password, `helper()` runs a short shell loop as root:

1. It turns on `disablesleep`.
2. Every 2 seconds it checks that a temporary flag file still exists, the app is still running, and the battery is above the limit stored in that file.
3. When any check fails, it turns off `disablesleep` and exits.

The app ends the mode by deleting the flag file, so no second password is needed. Because the helper is a separate process, it restores normal sleep even if the app crashes.

## Uninstall

1. Turn off **Open at Login** in the menu, then choose **Quit**.
2. Delete `Keep Awake.app` from Applications. If you built it yourself, it is in the `Applications` folder in your home folder.
3. To remove the saved settings too:

   ```bash
   defaults delete local.keepawake
   ```

## Contributing

Bug reports and pull requests are welcome. Please include your Mac model and macOS version with a bug report.

## Credits

Made by [iShivansh](https://ishivansh.com) ([GitHub](https://github.com/ShivanshPro)).

## License

[MIT](LICENSE). You are free to use, change and share it.

## Opening an app that isn't notarized

### Why macOS shows a warning

Apple checks, or "notarizes", apps from developers who pay for its Developer Program. Keep Awake is free and isn't notarized, so macOS blocks it the first time you open it. The warning means Apple hasn't checked the app. It doesn't mean macOS found a problem.

Only allow apps you trust. You can read all of this app's code here, or [build it yourself](#build-it-yourself), which avoids the warning.

### Install and open it

1. Download **Keep-Awake.dmg** from the [latest release](https://github.com/ShivanshPro/keep-awake-mac/releases/latest).
2. Double-click the DMG and drag **Keep Awake** onto **Applications**.
3. Eject the **Keep Awake** disk in Finder. You can then delete the DMG.
4. Open **Keep Awake** from Applications. macOS says it was not opened.
5. Click **Done**. Don't click **Move to Trash**.
6. Open **System Settings > Privacy & Security** and scroll down to **Security**.
7. Next to the message about Keep Awake, click **Open Anyway**.
8. Confirm, and enter your Mac password or use Touch ID if asked.

The cup appears in the menu bar. You only need to do this once for each version you download.

**On macOS 14 or earlier,** there is a shorter way: Control-click the app in Applications, choose **Open**, then click **Open** again.

### If it doesn't work

| Problem | What to do |
| --- | --- |
| There is no **Open Anyway** button | Try to open the app again, then go straight back to Privacy & Security. The button appears only for about an hour after you try |
| The app opens but there is no cup | The menu bar may be full. See the tip under [Install](#install) |
| Your Mac is managed by a company or school | An administrator may have blocked apps like this. Ask them |

### Using Terminal instead

This command removes the download mark that triggers the warning, for this app only:

```bash
xattr -dr com.apple.quarantine "/Applications/Keep Awake.app"
```

Then open the app normally. Use this only for apps you trust.
