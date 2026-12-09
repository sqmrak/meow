# ios

root filesystem recipe 20 on ios 6.1.6 (10b500).

## recipes

- 16: host clock through the gateway, the boot console ends when ios draws its own frames
- 17: cydia 1.1.27 and apt, installed by dpkg on first boot (`/var/log/brighton-cydia.log`)
- 18: cydia stashing off, root and `/var` share one ram disk
- 19: mozilla root bundle (121 roots) in the ios trust store
- 20: custom status bar name

the status bar shows `Brighton` on 7C145, 9B206 and 10B500. brighton sets the name when it prepares a disk and updates older disks when they start.

## ipod touch 3

iPod3,1 on 3.1.1 (7C145) uses QuartzCore’s native gles compositor on the host gpu. the s5l8922 device tree leaves usb otg, tv-out and sgx unmatched: otg panics without endpoint hardware, tv-out blocks `IOServiceClose`, and sgx waits on an unimplemented submission. the usb phy remains available to the charger and pmu. the verified 7C145 lockdownd patch selects its built-in activated path, matching the activation-free startup of the other adapters. code-directory hashes are updated after patching.

m2 reads its two display windows through h2p page tables. window enable bits belong to the controller, strides count pixels, and h2p page entries contain dram offsets. the system compositor and eagl applications use the host gl driver (see [ios-gl.md](../graphics/ios-gl.md#ios-3)). shared iosurfaces stay on the gpu through application drawing, composition and presentation; a cpu read lock copies pixels back only when needed. networking, ssh, cydia and certificate preparation are available. the iOS 3 programs use the 3.1 startup object and apis exported by 7C145. uart0 is exposed as `uart.debug` instead of the accessory port; netd creates utun and installs the guest gateway and default routes because this configd ignores OverridePrimary.

7C145 gpio status lives in seven banks at `0x800`, each pin's bit 4 masks its interrupt. cpu sleep stops at the kernel's terminal `_ml_arm_sleep` loop. home and sleep wake the cpu through the low reset vector that the kernel saved at the start of dram; the guest restores its own state and display. the sleep profile checks the kernel symbols and instruction bytes before use. host testing reaches the gpu-rendered lock screen again after home. disk editing, resizing and repair preserve the unjournaled hfs+ root. checked on an android phone.

the opt-in display test uses a prepared directory with `kernel.macho`, `tree.bin` and `disk.hfs`. it writes through a private disk mapping and checks software output, automatic display sleep and home wake:

```bash
BRIGHTON_IOS3_INPUT=/path/to/prepared-ipod3 swift test --build-system native --jobs 4 \
    --filter BrightonIOS3BootTests.testSoftwareDisplaySleepsAndWakes
```


the gpu test copies the supplied disk into a new output directory. it checks successive visible 320 × 480 gpu frames, cpu sleep, home wake, a fresh post-wake frame, context teardown and the storage flush:

```bash
BRIGHTON_IOS3_INPUT=/path/to/prepared-ipod3 BRIGHTON_IOS3_GL_OUTPUT=/path/to/new-output make ios3-gl-test
```


the support probe copies a prepared disk, installs the matching additions and boots it. with the optional pinned cydia stage it checks an authenticated ssh login, `brighton_ctl apps`, ipa installation and removal, application registration, completion of dpkg bootstrap and the guest logs. it saves `interface.ppm` beside its disposable disk:

```bash
python3 -B scripts/stage_cydia.py /path/to/cydia-stage
BRIGHTON_IOS3_INPUT=/path/to/prepared-ipod3 \
BRIGHTON_IOS3_SUPPORT_OUTPUT=/path/to/new-disposable-directory \
BRIGHTON_CYDIA_STAGE=/path/to/cydia-stage \
swift test --build-system native --jobs 4 --filter BrightonIOS3SupportTests
```

cydia's pam preinst calls `move.sh` even with `/.cydia_no_stash`. on 7C145 its `setnsfpn` cannot load `_open_dprotected_np`. a local dpkg diversion makes `move.sh` honor that marker on the unified root; the original remains at `move.brighton-original.sh`, where dpkg installs subsequent package versions. no package archive or checksum is changed. the trust helper installed 121 roots without failures in the host probe; this does not add newer tls protocols to the old guest libraries.

the audio clock hook for 7C145 (`BrightonIOSAudio`) checks the entry bytes and the 64-bit rate argument. the host probe (`tests/ios/audio_quality`, built with `BRIGHTON_IOS_VERSION=3.1`) plays a stereo caf through AudioToolbox and the host i2s queue receives 44100 hz samples with no dropped frames. 7C145 system sounds keep only the right channel on its mono speaker route, so both host channels carry the 500 hz tone and the 1000 hz left tone is absent. playback was checked on a phone.

the fast boot recipe for 7C145 stores the 23 files in `ios-tools/prebuilt/boot_read_files_ios3.txt` without compression. its activation patch already skips setup. the list option stores localized settings and uikit resources without hfs compression.

the iOS 3 network reaches applications. 7C145 ipmonitor ignores `OverridePrimary` and ranks only services with a setup entity, so netd also publishes `Setup:/Network/Service/dev.brighton.netd` and its `Interface` (`utun0`, ethernet). configd then elects the service primary and publishes `State:/Network/Global/IPv4` and `Global/DNS` with `10.0.2.3`. before this, `getaddrinfo` failed with EAI_NONAME and applications reported no connection. the host probe resolves `example.com` and receives `HTTP/1.1 200 OK` over plain http. https pages such as `www.apple.com` end in safari's "could not establish a secure connection": the 7C145 tls stack speaks tls 1.0 with old ciphers, which current servers refuse, and the installed roots do not change that.

7C145 uses the `SBFakeCarrier` field of `/private/var/mobile/Library/Preferences/com.apple.springboard.plist` for the status bar name.

remaining iOS 3 gaps: the wi-fi row. settings shows `No Wi-Fi`. MobileWiFi talks to the WiFiManager plugin of configd (`/System/Library/SystemConfiguration/WiFiManager.bundle`), which looks for an io80211 controller, and a boot with a hook on libSystem `ioctl` shows the guest asking only `lo0` and `utun0` for their media type. the configd entity and `ioctl` answer of ipod touch 4 therefore do not reach it. the final decision inside the settings bundle is not traced. a likely fix is a MobileWiFi adapter like the ipad one, with the entry points of this firmware's dyld cache. usb otg, tv-out and sgx hardware remain unimplemented, gl is served by the host driver instead of sgx. ssh and cydia bootstrap verification does not establish that every third-party application or cydia repository supports iOS 3.

android settings can show the boot logo or the boot log. the choice is saved, and both modes switch to the normal ios display when boot ends.

preparation preserves the firmware's fonts, keyboards, dictionaries and voice resources. the old language removal option (bit 64) is ignored, including saved choices. updating brighton does not restore resources deleted from an existing disk.

apt methods run through `ios-tools/aptwrap`: a transfer with no data for 30 seconds is killed and reported. cydia starts without `repo666.ultrasn0w.com`, which answers 410 with a gzip body and stalls apt.

## network

`ios-tools/brighton_netd` moves ipv4 between a utun interface and `/dev/uart.debug` (uart2) as slip frames. the host side is `core/net` (lwip, host sockets, dns through getaddrinfo). ios `10.0.2.15`, gateway `10.0.2.2`, dns `10.0.2.3`. netd publishes the service to configd with `OverridePrimary`, so ios routes through it.

meow's 10B500 desktop guest starts `brighton_netd_desktop.bin` instead. the daemon reserves control unit 64 and the desktop adapter gives that link the bsd interface `en0` at allocation. guest vpns can allocate `utun0` and route their upstream traffic through `en0`. the packet transport remains ipv4 over the debug uart. the desktop launch edits the guest's launchd job while the disk is stopped. launching the same disk without the desktop helper selects the stock network daemon again.

build the guest helper with `./ios-tools/brighton_netd/build.sh --desktop` and the iOS 6.1 sdk and cross-toolchain overrides used by the stock daemon. rebuild the desktop executable with `make desktop`. for a direct desktop launch, pass the helper path after `KERNEL TREE DISK`.

`core/net` forwards host tcp ports to the ios. the app opens a loopback port for its terminal and one for other clients (default 2222), set in settings.

## time and zone

netd asks the gateway for the host clock every 3 s and sets the ios clock. the zone is chosen when the disk is prepared: the app sends the android zone id and the current utc offset. the firmware's zone data is from 2013, so a zone that gives another offset today (moscow is utc+4 there) becomes the fixed `Etc/GMT` zone of the device offset. a disk keeps the zone it was prepared with.

## wi-fi

settings lists a wifi interface when configd has `State:/Network/Interface/en0/AirPort` with `POWER` as an array holding the number 1 and `SSID_STR`, `en0` is in the `Interfaces` list, and `ioctl(SIOCGIFMEDIA)` on `en0` answers with the ieee 802.11 media type. netd publishes the first two, and `BrightonIOSWiFi` answers the ioctl from a hook on libsystem_kernel `ioctl`. the name shown is `Brighton`. this path belongs to ipod touch 4 on 10b500.


both devices use the host's default ip network through `BrightonNetworkLink` and `core/net`. no android radio selection, location permission or process network binding is needed. mobile data and host wi-fi follow the same path.

ipad 1 on 9b206 uses `BrightonIOS5WiFi` and `/usr/lib/libbrighton_wifi.dylib` to adapt native MobileWiFi objects and callbacks to that link. `BrightonHostNetwork` exposes one virtual open network named `Brighton`. scans return this interface; association accepts only this name, without credentials. guest power changes only the guest interface. the ios 5 netd publishes its state in configd and withdraws routes while it is off. callbacks run on the caller's ios run loop. the firmware adapter still checks the 9b206 entry bytes before calling its private device constructor.

existing ipad disks receive the driver and netd through the disk editor before boot; their matching nor remains beside the disk. newly prepared disks can disable networking explicitly. old disks retain their previous networking behavior when their preparation marker lacks that choice.

ios 5 keeps the flash keys for its system keybag in `disk.hfs.nor`. brighton saves changes to this file during a persistent run. a disk with an existing keybag needs its matching nor to start.

`BrightonGuestServices` selects firmware hooks, available preparation options and guest programs. cydia, ssh and the control program use one installation path with matching ios 5 or ios 6 binaries. device descriptions keep hardware details such as the panel, uart and nor. add firmware-specific apis in the adapter rather than branching on device models in session code.

the ipad network probe copies the supplied disk and nor into `.build/`, then runs native MobileWiFi against host fixtures. it checks password storage, scan and association callbacks, configd's primary route and dns, a gateway udp reply and a tcp forward. it needs the rebuilt ios 5 tools and the same sdk and link sdk overrides as their build scripts:

```bash
export BRIGHTON_IOS_TOOLCHAIN=/path/to/darwin/bin
export BRIGHTON_IOS_SDK=/path/to/iPhoneOS5.1.sdk
ios-tools/brighton_netd/build_ios5.sh
ios-tools/brighton_wifi/build.sh
BRIGHTON_WIFI_IPAD=/path/to/prepared-ipad make ios-wifi-test
```

the probe has the `apple` keychain group used by preferences for wi-fi passwords. production clients keep their original entitlements. netd writes startup and transport failures to `/var/log/brighton-netd.log` and syslog.

## disk

both devices root on `md0`, a one megabyte placeholder in the device tree, and serve it from the disk file. `BrightonBlockDisk` stops the kernel's memory device at the instructions that bound a transfer to the placeholder (`mdevioctl` capacity, `mdevstrategy`, `mdevrw`) and moves the bytes between the file and the buffer the kernel mapped. the file is 1 to 16 GiB, the same on the ipod (10b500) and the ipad (9b206). the two kernels are built from the same `memdev.c`: the stops do the same work and only the addresses and the registers the compiler picked differ, so each firmware has a `BrightonBlockDisk.Profile`, selected by the signatures of its instructions (`BrightonBlockDisk.profile(for:)`). a kernel with no profile keeps its disk in a 1 GiB physical window (`IOSMemoryLayout.externalDiskBase`), which is how the synthetic kernels of the host tests run.

`BRIGHTON_KERNEL_10B500` and `BRIGHTON_KERNEL_9B206` name the prepared `kernel.macho` files for `BrightonDiskTests.testEachFirmwareKernelSelectsItsOwnProfile`. an ipad disk made before the profile existed is the same hfs file, resizing it rebuilds the volume as on the ipod and keeps `disk.hfs.nor`.

host disk reads apply committed hfs+ journal blocks before reading catalogs and files. this includes pre-boot repairs, stopped app installs and resizing. a stop can leave those blocks only in the journal; rewriting the older catalog would lose them. the overlay validates checksums, transaction bounds and byte order, and leaves the original disk unchanged until the existing atomic commit. a corrupt journal stops the edit with an error. the on-disk fields follow apple’s [journal header and block lists](https://github.com/apple-oss-distributions/hfs/blob/main/core/hfs_journal.h).

the cydia install action in settings works on stopped 7c145, 9b206 and 10b500 disks. `BrightonDiskEditor.installCydia` selects apt, ssh and control binaries by the disk build, preserves preparation choices and skips disks already staged.

## ipad additions

the ipad supports all preparation options. the cydia install action in settings works on every supported ios disk:

- stages the same packages as the ipod, which dpkg installs on the first boot (`/var/log/brighton-cydia.log`). the ios 5 build of apt's http wrapper (`ios-tools/aptwrap/build_ios5.sh`) replaces the ios 6 one, which the ios 5 dyld cannot start
- installs dropbear, scp and `/usr/libexec/brighton_ctl` built for ios 5, so the terminal and the install path work on the ipad as on the ipod
- removes the three shogakukan japanese dictionaries and their thesaurus (81 MiB) when the disk has less than 128 MiB to spare after the stock root. a stock 9b206 root fills a 1 GiB disk and leaves 53 MiB, so only a 1 GiB ipad loses them
- preserves other choices and writes the cydia bit into `/private/etc/brighton-preparation.plist`

ios 5 certificates use an armv7 helper with `LC_UNIXTHREAD`, built with `BRIGHTON_IOS_VERSION=5.0 ios-tools/brighton_trust/build.sh`. the same security trust-store api installs the pinned roots; tls checks remain enabled. the status name patch checks the 9b206 SpringBoard instructions and updates its signature hashes.

ios 5 raw `Shared.artwork` and `Shared~ipad.artwork` do not have the indexed ios 6 artwork format. the lists option stores their pixels without hfs compression. fast boot stores the boot files present in this firmware without compression and uses its own migration/setup preferences. it does not copy the ios 6 snapshot, keychain or application databases into the ipad.

stopped installs update the ios 5 MobileInstallation map while keeping its user entries and metadata. preparation seeds that map before the bootstrap can call `uicache`; deleting it on ios 5 can leave a bundle installed without a home-screen icon. existing ipad disks receive the same registration repair at the next start.

verified in a copied 9b206 guest: cydia bootstrap completes and the trust helper installs 121 roots without errors. the host gl tests exercise the label surfaces from the reported log (`GL_LUMINANCE_ALPHA`, element words `0x01010002` and `0x01010102`), including alpha and padded rows. checked on an android phone.

## install without stopping

`.ipa` and `.deb` go into the running ios from the disk screen of the app. `BrightonHotInstall` logs in over the forwarded ssh port (root, the host key trusted on first use like the terminal's), uploads the file to `/private/var/mobile/Media/Brighton/Inbox`, runs `brighton_ctl install-ipa` or `install-deb` there, and removes the file. an ipa is copied into `/Applications`, a deb goes through dpkg, and both run the native `uicache` as mobile to register their bundles. a stopped device keeps the old paths: the disk editor for an ipa, the inbox that boots install for a deb.

needs an ios with cydia (bash, cat, dpkg) and ssh. ipod disks prepared before the control program existed get it when they start next. both devices use the host network service for the forward. host check: `java -cp jsch.jar:classes dev.brighton.BrightonHotInstallProbe PORT FILE` against `BRIGHTON_UI_SSH_PORT`, run on an ipad (9b206) and an ipod (10b500) with an ipa and a deb. the error replies were checked too: a wrong password, a file that is no deb or ipa.

## audio

output reads the pcm width from i2s txcon bits 5:6. ios 6 plays signed 16-bit stereo at 44100 hz into `AudioTrack`. the side switch mutes this ios only. the AudioServices bridge forwards vibration patterns and cancellation to the android vibrator.

ios audio mixes with android music. brighton does not request audio focus, and returning to its activity does not restart audio output.

```bash
BRIGHTON_IOS_TOOLCHAIN=/path/to/darwin/bin BRIGHTON_IOS_SDK=/path/to/iPhoneOS6.1.sdk \
    tests/ios/audio_quality/build.sh /path/to/audio-quality-probe
BRIGHTON_AUDIO_QUALITY_IOS=/path/to/disposable-ios \
BRIGHTON_AUDIO_QUALITY_PROBE=/path/to/audio-quality-probe \
    swift test --build-system native --configuration release \
    --filter BrightonAudioTests.testRealIOSPreservesSystemSoundFrequencies
```

## touch and rotation

multitouch n1 is modeled with its firmware download protocol. reset gpio 20 changes from `0x202` to `0x200` on wake, and output-enable changes reach the reset boundary. the accelerometer is a lis331dlh on `i2c2` address `0x19`. the app feeds the phone's accelerometer to the chip (`brighton_session_acceleration`, milli-g in the ipod's axes, negated android readings), so iOS picks its own orientation. a phone without one sends fixed quarter turns instead. the picture is drawn turned by the display rotation. landscape with a running ios shows the screen edge to edge with floating home and sleep keys in the side bars, any other state keeps the ipod body.

## ssh

dropbear starts from launchd on port 22. host keys are made on the first connection. the terminal in the app pins the host key on first use and refuses a changed one.

## probes

`BrightonCydiaLifecycle` keeps cydia 1.1.27's background state on iOS 6. its original callback exits when CoreFoundation is below 1000. the hook checks the complete non-pie method and literal pool, then follows its existing date and `saveState` path. package installation exits and suspension safety checks remain in cydia. ios files and signatures are not edited.

when android recreates its display surface, the renderer queues the last ios EGLImage again. a static iOS screen can return without waiting for another ios frame.

```bash
BRIGHTON_PREPARED_IOS="$PWD/.reference-firmware/prepared" \
    swift test --build-system native --filter BrightonPreparationTests
BRIGHTON_REPOSITORY_IOS=/path/to/disposable-ios \
    swift test --build-system native --filter BrightonCydiaTests.testRepositoryTransportInDisposableIOS
BRIGHTON_UI_IOS=/path/to/ios BRIGHTON_UI_PROBE=/path/to/out \
    swift test --build-system native --filter BrightonIOSUITests
```

the ui probe writes `frame.ppm` and takes touch, home and power events from `input.json`.
