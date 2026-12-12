<p align="center"><img src="Assets/logo.png" alt="Mac Fan Scope logo" width="128"></p>

# Mac Fan Scope

A small native macOS fan monitor and controller, built with SwiftUI. Tested on an M4 Mac mini (Mac16,10).

![Mac Fan Scope dashboard showing live fan RPM, temperature history, and sensor readings](Assets/dashboard.jpg)

- **Monitor:** live fan RPM and its reported range, CPU/GPU/memory-proximity sensors (°C/°F), macOS thermal state, and a compact RPM/temperature history.
- **Control:** Automatic, Fixed RPM, or Sensor-based (a two-temperature linear ramp or a graph with up to eight points). Named presets are recalled as a visible pending choice and never applied on their own. The app starts in Automatic; the chosen mode stays active while the app runs, even with the window closed, and Quit or a crash hands the fan back to macOS.
- **Safety:** increases are never blocked; lowering the fan is refused on a hot Mac; a temperature safety floor based on the hottest sensor applies to every plan; the app never overrides another controller that holds the fan in Manual.
- **Keep Awake:** an optional work session that holds off idle sleep.

Fan control uses the app's own signed helper (installed with Apple's Service Management and approved in System Settings). Without it, the monitor works unchanged and writes nothing.

## Quick Start

Download the [source ZIP](https://github.com/poplislive/mac-fan-scope/archive/refs/heads/main.zip) and unzip it. In Terminal, type `cd` followed by a space, drag the extracted `mac-fan-scope-main` folder into Terminal, and press Return. If you need Apple's build tools, run `xcode-select --install` and finish the installation first.

### Monitoring

```zsh
/bin/zsh setup.sh
```

This builds and opens Mac Fan Scope from `~/Applications`. Monitoring works without an Apple developer account.

If your startup disk is low on space, set `TMPDIR` to an existing folder on another APFS volume before running either setup command.

### Fan control

Fan control supports the M4 Mac mini (`Mac16,10`) and requires administrator approval for the signed helper. You can use **a free Xcode Personal Team** for local fan control. First-time helper enrollment, a measured fan curve response, and return to Automatic on quit were verified on macOS 27.2.1 using a separate test helper alongside an existing installation.

Open **Xcode → Settings → Apple Accounts**, sign in, and select **Personal Team**. If you need a signing identity, open **Manage Certificates** and create an **Apple Development** certificate. [Apple’s Personal Team guide](https://developer.apple.com/help/account/basics/about-your-developer-account/#enable-a-personal-team-in-xcode)

Run the fan control setup command in Terminal from the extracted source folder.

```zsh
/bin/zsh setup.sh --fan-control
```

Setup installs the signed build in `/Applications`. In the app, choose **Controls → Enable Fan Controller**. When approval is needed, Mac Fan Scope opens **System Settings → General → Login Items & Extensions**. Approve Mac Fan Scope there, then click **Reconnect** in the app.

If you have multiple Apple Development identities, use `security find-identity -v -p codesigning` to find the right certificate hash. Then run `MACFANSCOPE_SIGN_IDENTITY="YOUR_CERTIFICATE_HASH" /bin/zsh setup.sh --fan-control` with that hash. To replace or switch builds, quit Mac Fan Scope and move the old app aside before running setup again.

## Fan controls

![Mac Fan Scope curve editor showing Balanced active and a six-point Custom curve pending](Assets/curve-editor.jpg)

Switching between Sensors and Controls keeps pending RPM and curve edits for the current app session. Controls validates each edit before Apply and previews the estimated target, including the temperature safety floor. Use a named preset to keep a plan across launches.

**Active now** shows the name of the preset whose settings the helper confirms. An edited curve appears as **Custom** in **Your selection** while pending. The active label updates after Apply succeeds. Restoring the original curve settings restores the preset label.

For a ready-to-use curve, open **Controls → Sensor-based** and choose **Quiet**, **Balanced**, or **Performance**. All three follow the hottest monitored sensor. Quiet ramps gently, Balanced is more aggressive at warm temperatures, and Performance reaches the hardware maximum at 80°C. The estimated targets show what each preset would request at the current temperature. At 95°C or hotter, the safety floor brings all three to the hardware maximum. Click **Apply Sensor-based** when the preview matches what you want.

In **Graph**, drag a point left or right to change its temperature and up or down to change its speed. Dragging respects neighboring points and edits the pending selection until you press Apply. The point selector and steppers are available for precise edits. 0% is the hardware minimum and 100% is the hardware maximum. **Linear** retains the two-temperature editor, including for previously saved curves. The app reads existing presets and stores newer edits separately so the prior build can still read its presets. The helper still enforces the temperature safety floor and limits how quickly speed can fall.

## Build and run

With Xcode or the Command Line Tools selected, in an APFS checkout:

    /bin/zsh build.sh
    open ".build/Mac Fan Scope.app"

That build is monitor-only and ad hoc signed. For fan control, `Controller/package-local-helper.sh` builds the signed helper and needs `MACFANSCOPE_BUILD_DIR` (a new APFS directory) and `MACFANSCOPE_SIGN_IDENTITY` (your Apple Development identity). For an app-only change, set `MACFANSCOPE_REUSE_HELPER` to an already-approved signed helper binary; it is copied byte for byte instead of rebuilt. The app and helper must speak the same protocol version (currently 6); an updated app restarts an older helper once through Service Management. For an exFAT checkout set `MACFANSCOPE_BUILD_DIR` to an existing APFS directory. `--snapshot` prints a JSON reading.

After an older helper is unregistered, the app attempts registration up to five times, two seconds apart. If those attempts fail, open Controls and use **Enable Fan Controller**.

Software checks (no hardware touched):

    xcrun swiftc Sources/FanPolicy.swift Sources/FanPresets.swift Sources/FanSession.swift Tests/main.swift -o /path/to/checks && /path/to/checks
    xcrun clang -Wall -Wextra -Werror -O2 Controller/Controller.c Sources/FanRead.c -framework IOKit -o /path/to/ctl && /path/to/ctl --self-test

The first runs 94 checks covering graph and linear curves, preset labels, control input, fan policy, and helper recovery with a fake fan. The second runs 17 simulated controller checks.

`Assets/AppIcon.icns` and `Assets/logo.png` are generated by `Tools/make-icon.swift`.

## Status and limits

Hardware checks on the M4 Mac mini confirmed Fixed RPM, graph curves, preset selection and editing, and return to Automatic from the controls and on Quit. In a closed-window test, a custom graph continued to adjust measured fan speed in Manual for 49 seconds. The first firmware sample after Quit showed Automatic. Earlier tests also covered return to Automatic from the menu bar, via ⇧⌘A, and after an app crash.

Hardware checks still open include sleep/wake, helper restart recovery, a cool-Mac decrease, a failed fan write, and takeover by another controller. Software checks cover recovery after helper restart, cool decreases, write failures, and takeover. The helper refuses any model other than Mac16,10. The AppleSMC interface is undocumented and may change between macOS versions. Use at your own risk. Builds are signed for local development only. See [Controller/README.md](Controller/README.md) for the design.

## Project structure

<!-- readme-monitor:start:project-structure hash=b16c58b3da7c -->
Top-level layout of the default branch:

```text
Assets/
Controller/
Sources/
Tests/
Tools/
build.sh
LICENSE
README.md
setup.sh
```
<!-- readme-monitor:end:project-structure -->

## Recent changes

<!-- readme-monitor:start:recent-changes hash=475c20f2d5fb -->
No releases have been published yet. See the [commit history](https://github.com/poplislive/mac-fan-scope/commits/main) for changes.
<!-- readme-monitor:end:recent-changes -->

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 PopLisLive.

## Credits and references

Not affiliated with Apple or CrystalIDEA. The UI takes feature inspiration from [Macs Fan Control](https://crystalidea.com/macs-fan-control); no vendor binaries, assets, or decompiled code are included, and its privileged helper is never used. The public [Stats sensor list](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift) (MIT) and [SMCKit](https://github.com/beltex/SMCKit/blob/master/SMCKit/SMC.swift) (MIT) informed hardware interoperability; the code here is independently written. The app icon is original artwork under the same MIT license.
