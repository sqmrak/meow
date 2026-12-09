# firmware preparation

`scripts/prepare_ios.py` prepares an ipsw on the host. `BrightonIOSPrep` passes the extracted components and resources to `BrightonIOSPreparation.prepare`. on android, `BrightonFirmware` and `BrightonIOSFiles` handle preparation and staging. the native code calls the same swift engine through the abi. [setup script](../../scripts/prepare_ios.py), [cli](../../tools/ios-prep/main.swift), [engine](../../engine/firmware/BrightonIOSPreparation.swift)

## from ipsw to disk

1. `IMG3Container` extracts the payload. `FirmwareDecryption` decrypts it when needed. `AppleLZSS` unpacks the kernelcache. the engine checks for an arm mach-o and writes `kernel.macho`.
2. the engine checks the device tree structure and matches it against the firmware profile before writing `tree.bin`.
3. the engine decrypts the root filesystem in chunks. `UDIFDiskImage` reads volume bytes and `HFSPlusVolume` parses the filesystem.
4. `RootFilesystemRecipe` adds files for the selected ios version and setup options. after writing `disk.hfs`, the engine reopens it and checks that it can read `launchd` and `fstab`.

if an image fails to open, check the firmware version, input file and format. if the volume opens, check the recipe and the files it adds. [boot formats](../../engine/firmware/boot), [hfs+ and recipes](../../engine/firmware/rootfs), [ios versions](ios.md#recipes)
