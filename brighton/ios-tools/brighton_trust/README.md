brighton trust

the armv7 helper installs ISRG Root X1 and DigiCert global root g2 through the
ios 5 and 6 security trust-store api. cydia.saurik.com uses a RapidSSL chain to DigiCert
global root g2. hostname, validity and chain checks stay enabled.

the build checks the sha-256 of each der certificate before embedding it.
DigiCert global root g2 comes from
https://cacerts.digicert.com/DigiCertGlobalRootG2.crt; its published sha-256 is
`cb3ccbb76031e5e0138f8dd39a23f9de47ffc35e43c1144cea27d46a5ab1cb5f`.
the fingerprint is listed at
https://knowledge.digicert.com/general-information/digicert-trusted-root-authority-certificates.

```bash
BRIGHTON_IOS_TOOLCHAIN=/path/to/darwin/bin \
BRIGHTON_IOS_SDK=/path/to/iPhoneOS6.1.sdk \
bash ios-tools/brighton_trust/build.sh
```

the sdk libraries must be thin armv7 binaries on a host with 16 kb pages, because
the darwin cross linker cannot mmap a fat library's 4 kb slice offset there.
the generated swift resource is installed in stopped ios at their next start.
the ios writes installation results to `/var/log/brighton-trust.log`.

set `BRIGHTON_IOS_VERSION=5.0` and use the ios 5.1 sdk for the ipad helper.
`BRIGHTON_IOS_LINK_SDK` selects thin link inputs, `BRIGHTON_IOS_CRT` overrides its crt.
the generated `BrightonTrustResourcesIOS5.swift` uses the ios 5 loader entry.
