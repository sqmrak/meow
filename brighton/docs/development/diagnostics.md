# diagnostics

in meow, open **Settings → Brighton → Storage directory** to find the guest files.

- `brighton.log` has the ios setup and boot log. if cydia downloads fail, search for the package name.
- `brighton-install.log` has the app and package install log.

## standalone flutter app

open **More options → Logs**. the desktop console collects setup output and the runtime stderr. if it reports an unsupported frame stream, check the runtime path in settings and rebuild the runtime next to the app. if a managed disk fails to boot, check the build directory under the guest root. a prepared directory needs `kernel.macho`, `tree.bin` and `disk.hfs`.

on android, the journal comes from the current session. refresh it after a failed launch or import. the setup dialog names the stage where preparation stopped. [console guide](../hosts/flutter.md)

## android reports

the original android app wrote a text report and a csv. after a clean stop, look in `Download/Brighton/`. the app also kept the last 20 runs in `Android/data/dev.brighton/files/diagnostics/`. a run left open gets an exit reason from `ApplicationExitInfo` and the last app warnings at the next launch.

```bash
scripts/pull_report.sh
```

for a guest crash, check the kernel log and the guest crash reports saved after stop. for a blank screen, check panel state, surface events and the first failed gl calls. process launches come from `BrightonIOSLaunches.swift`. the abi exposes them through `brighton_session_launches`.

[android diagnostics](../../android/src/main/java/dev/brighton/BrightonDiagnostics.java), [report format](../../android/src/main/java/dev/brighton/BrightonReport.java), [session abi](../../core/session/brighton_session.h)
