# disk, nor and apps

the guest uses `disk.hfs`. a persistent session writes back to the image. profiles with nor also save `disk.hfs.nor`, which holds flash data tied to the system keybag. take both files when moving a disk. [session](../../engine/session/EmulationSession.swift), [block disk](../../engine/boot/BrightonBlockDisk.swift)

## editing a disk

**while stopped**, `BrightonDiskEditor` opens the volume and overlays committed hfs+ journal blocks on reads. it keeps edits in memory until `commit`, then writes a new volume beside the original and replaces the image. use `BrightonDiskTool` or `brighton_disk_apply`. [editor](../../engine/firmware/rootfs/BrightonDiskEditor.swift), [journal](../../engine/firmware/rootfs/HFSPlusJournal.swift), [abi commands](../../engine/session/BrightonDiskRuntime.swift)

**while running**, the frontend sends the archive over ssh. `brighton_ctl` works with apps on the mounted filesystem. [desktop installs](../hosts/desktop.md), [guest tools](guest-tools.md)

## where to look when a disk fails

if the disk will not mount, check its profile, size and journal. if replacing it fails, check host free space and the result of stopping the session. if the app files are present but the icon is missing, check registration and the app list refresh. [ipa installer](../../engine/firmware/rootfs/IPAInstaller.swift), [app registration](../../engine/firmware/rootfs/BrightonApplicationRegistration.swift), [editor tests](../../tests/swift/boot/BrightonDiskEditorTests.swift)
