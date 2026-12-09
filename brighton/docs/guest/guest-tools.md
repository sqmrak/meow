# guest tools

`ios-tools` holds the programs that run inside ios. the firmware recipe chooses binaries for the guest build and writes their launchd jobs. [recipes](../../engine/firmware/rootfs/RootFilesystemBuilder.swift), [resource staging](../../scripts/stage_app_resources.py)

- [brighton_netd](../../ios-tools/brighton_netd) connects the guest network interface to the uart.
- [brighton_wifi](../../ios-tools/brighton_wifi) adapts guest wi-fi on ios 5.
- [dropbear](../../ios-tools/dropbear) builds the ssh server and file transfer tools.
- [brighton_ctl](../../ios-tools/brighton_ctl) handles apps and time settings inside ios.
- [cydia](../../ios-tools/cydia) stages packages. [aptwrap](../../ios-tools/aptwrap) stops stalled apt transfers.
- [brighton_trust](../../ios-tools/brighton_trust) installs selected roots through the guest trust store.
- [keybag_bootstrap](../../ios-tools/keybag_bootstrap) sets up the keybag. [brighton_syncd](../../ios-tools/brighton_syncd) flushes the filesystem.
- [diag](../../ios-tools/diag) collects guest diagnostics. [first_boot_capture](../../ios-tools/first_boot_capture) captures first boot state.

if a helper fails to start, check the resource bundle, the install path and the launchd job. if the file is in place, check the guest log. [ios setup](ios.md), [logs](../development/diagnostics.md)
