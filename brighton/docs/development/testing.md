# module tests

run these from the brighton checkout. after `make rust`, use `swift test --build-system native --filter ClassName` to run a single swift test class. `make test` needs an arm64 host to execute generated code. [build](../hosts/build.md), [makefile](../../Makefile)

- `make abi-test` calls the engine from c.
- `make net-test` checks the network link with local sockets.
- `make frame-test` checks frame copies and pixel conversion.
- `make ios-ctl-test` checks the guest zip and tzif readers.
- `make pvrtc-test` and `make ios-gl-format-test` check texture decoding and format mappings.
- `make ios-gl-test` checks the gl backend through egl and gles.
- `ARMv7CPUTests` and `ThumbExecutionTests` check arm and thumb execution.
- `TranslationCacheEvictionTests` and `TLBRetryExecutionTests` check invalidation and access retries.
- `BrightonPreparationTests`, `BrightonDiskEditorTests` and `HFSPlusJournalTests` check guest setup and disk edits.
- `./scripts/test_android_host.sh` runs java tests without launching the android ui.

for `BrightonDeviceBootTests.testBootLog`, set `BRIGHTON_BOOT_IOS` to a prepared guest directory. for `make ios-wifi-test`, set `BRIGHTON_WIFI_IPAD` to a prepared ios 5.1.1 directory and have the guest probe toolchain ready. both tests boot the guest. check the screen, egl and app installs in the frontend. [boot test](../hosts/build.md#boot-test), [guest probes](../../tests/ios), [logs](diagnostics.md)
