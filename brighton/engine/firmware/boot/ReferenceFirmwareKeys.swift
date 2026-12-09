import Foundation

/// AES key/IV for decrypting components of Brighton's reference
/// firmwares (iPod4,1 / iOS 6.1.6 / 10B500, and iPad1,1 / iOS 5.1.1 / 9B206)
///
/// **Source and scope, explicitly:** these values are not derived,
/// guessed, or extracted by Brighton. They're copied from TheAppleWiki's
/// publicly-published, CC BY-SA-licensed firmware key research,
/// specifically "Keys:BrightonMaps 10B500 (iPod4,1)"
/// (https://theapplewiki.com/wiki/Keys:BrightonMaps_10B500_(iPod4,1)),
/// for this one exact, decade-old, end-of-life firmware build. Using
/// this here was an explicit decision, not a default: Brighton's own
/// project brief says not to implement cryptographic bypasses or
/// circumvent Apple's security mechanisms, and this, using a key the
/// security research community already extracted and published for an
/// obsolete device, purely to parse/emulate firmware Brighton's owner
/// already legitimately possesses, was confirmed as the intended
/// exception rather than assumed. It does not generalize: a different
/// firmware needs its own published key (or has none, and simply can't
/// be decrypted by Brighton). The owner extended the exception to iPad1,1
/// 9B206 on 2026-10-09, whose keys come from the ipsw.me keys api
/// (`/v4/keys/ipsw/iPad1,1/9B206`) for the same kind of decade-old firmware
///
/// Correctness here isn't an assumption either, decrypting the
/// kernelcache with this key and then running it through `AppleLZSS`
/// reproduces that container's own embedded Adler-32 checksum exactly,
/// and the result is confirmed by `file(1)` as a valid `Mach-O
/// executable arm_v7`
enum ReferenceFirmwareKeys {
    struct ComponentKey {
        let key: Data
        let iv: Data
    }

    /// what one firmware needs decrypted
    struct KeySet {
        let kernelcache: ComponentKey
        let deviceTree: ComponentKey
        let appleLogo: ComponentKey
        let rootFilesystem: Data
    }

    static func keys(for device: BrightonDevice) -> KeySet {
        if device == .iPodTouch3 { return iPodTouch3 }
        return device == .iPad1 ? iPad1 : iPodTouch4
    }

    // published research: https://theapplewiki.com/wiki/Keys:Northstar_7C145_(iPod3,1)
    static let iPodTouch3 = KeySet(
        kernelcache: ComponentKey(
            key: Data(hex: "b5cad03239fb583c706b685d331a0b614df85803dc63fb1d68580b510577f1eb"),
            iv: Data(hex: "faa718b1c6dc3319fa0df19c3c41e880")),
        deviceTree: ComponentKey(
            key: Data(hex: "65daafbec249d58f8f2d78589f66877113bb79e3ba912ccf18d9941bf0f64a74"),
            iv: Data(hex: "eb6f0478ac0b4a902cce8bebf77afa8a")),
        appleLogo: ComponentKey(
            key: Data(hex: "944f693cea373bc909edf482a0a1f2f749c8cb7658e6b2e790678605dbddfce2"),
            iv: Data(hex: "a0477fb8cc00e9109b53b628370c3cdb")),
        rootFilesystem: Data(hex: "de14c16e21ad5bb12fe572ca9400d29a4443ff208ec49c120ad72d6c3269fd5553047cdd"))

    static let iPodTouch4 = KeySet(kernelcache: kernelcache, deviceTree: deviceTree, appleLogo: appleLogo, rootFilesystem: rootFilesystem)

    /// iPad1,1 9B206: the kernelcache decrypts to a `complzss` container whose Adler-32 matches
    /// and a `Mach-O executable arm_v7`, the device tree to readable `K48AP` / `iPad1,1`
    /// properties; the root filesystem key is `vfdecrypt`'s 36 byte AES and HMAC-SHA1 pair
    static let iPad1 = KeySet(
        kernelcache: ComponentKey(
            key: Data(hex: "fc6733108c9bd4b2179257102f81998089437c2c58cbdb8752fd40a442bd9434"),
            iv: Data(hex: "140984858e5c7fe245a43596f5370a0e")),
        deviceTree: ComponentKey(
            key: Data(hex: "50208af7c2de617854635fb4fc4eaa8cddab0e9035ea25abf81b0fa8b0b5654f"),
            iv: Data(hex: "e0a3aa63dae431e573c9827dd3636dd1")),
        appleLogo: ComponentKey(
            key: Data(hex: "91ec6f799f12ce876fbe8bbf8de0b998fcf358ca5001af7f3016a7d782576617"),
            iv: Data(hex: "4237068c8dd229ab98c63c5ef8d229bc")),
        rootFilesystem: Data(hex: "f7bb9fd8aa3102484ab9c847dacfd3d73f1f430acb49ed7a422226f2410acee17664c91b"))

    private static let kernelcache = ComponentKey(
        key: Data(hex: "9ad44a5686bfb9604cf9a519fd6b6ad3e443184d00052fc2291d442363f94863"),
        iv: Data(hex: "d8ab4ff8b9e5c9af89b7c77842eb80bb")
    )

    /// Verified the same way as `kernelcache`: decrypting
    /// `DeviceTree.n81ap.img3`'s DATA payload with this key/IV yields
    /// readable Apple DeviceTree property strings ("device-tree",
    /// "model", "iPod4,1", "N81AP", ...), confirmed directly against
    /// the actual reference firmware file via `openssl enc -d
    /// -aes-256-cbc` before writing any decryption code
    private static let deviceTree = ComponentKey(
        key: Data(hex: "fd12079909ae24b2f8140720854608d12c066def4dc07b66f142259d2970426c"),
        iv: Data(hex: "830c518baddc2e82ad27de186a56e451")
    )

    /// the root filesystem disk image's `encrcdsa` key (16-byte AES key
    /// followed by the 20-byte HMAC-SHA1 key), from the same TheAppleWiki
    /// page's "Root Filesystem" entry. Verified the same way: decrypting
    /// `058-2543-001.dmg` with it yields a UDIF image whose `koly` trailer
    /// and HFSX partition table parse, and whose volume mounts.
    /// `applelogo@2x.s5l8930x.img3`, the logo iBoot draws before the
    /// kernel starts. from the ipsw.me keys api for this build, whose
    /// kernelcache and device tree entries match the two keys above; the
    /// decrypted iBootIm's own adler-32 checks it
    private static let appleLogo = ComponentKey(
        key: Data(hex: "8d9f7126748e6912b60b74bd0d669614e23d1adf523bfa2f6af00c276891412e"),
        iv: Data(hex: "4070df5cdaba5b0cec11767d0dc62b41")
    )

    private static let rootFilesystem = Data(hex: "7fc7156c452e9c6d05983c5286c2ffd51a305c4bd61a7a5161a567b3b5ef88e1ff786ee9")
}
