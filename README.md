# Mac Fan Scope

A small native macOS dashboard for fan RPM and temperature telemetry. Tested on an M4 Mac mini.

- Live speed for the first fan, its reported operating range, and macOS thermal pressure.
- CPU, GPU, and memory-proximity sensors with Celsius and Fahrenheit display.
- No daemon, networking, administrator access, or writes to fan settings.
- Missing readings are labeled unavailable. This app is not a thermal safety tool.

## Build and run

With Xcode or the Xcode Command Line Tools selected, run these commands in an APFS checkout:

    /bin/zsh build.sh
    open ".build/Mac Fan Scope.app"

The build is ad hoc signed for local use, not notarized for distribution. For an exFAT checkout, set MACFANSCOPE_BUILD_DIR to an existing directory on APFS for build products. For a one-time JSON snapshot, pass --snapshot to the executable inside the app bundle.

## Scope and references

This release is a **read-only monitor**. It does not include fixed RPM, fan curves, or system performance controls. The AppleSMC interface is undocumented by Apple and readings may vary across machines and macOS versions. Only the M4 Mac mini has been tested.

The independently implemented UI takes feature inspiration from [Macs Fan Control](https://crystalidea.com/macs-fan-control). The public [Stats sensor list](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift) and [SMCKit read protocol](https://github.com/beltex/SMCKit/blob/master/SMCKit/SMC.swift) informed hardware interoperability. No vendor binaries, assets, or decompiled code are included. Not affiliated with Apple or CrystalIDEA.
