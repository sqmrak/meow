# native host libraries

the swift engine imports the c modules through headers and `module.modulemap`. swiftpm, desktop and android builds share these sources. [package.swift](../../Package.swift), [desktop build driver](../../build.py)

- [core/host](../../core/host) handles host memory, files and disks on posix and windows.
- [core/crypto](../../core/crypto) wraps the host aes and hash implementations.
- [core/compression](../../core/compression) wraps zlib inflate. a separate swift decoder reads the kernelcache's apple lzss format.
- [core/jit](../../core/jit) allocates executable memory and enters generated code.
- [core/rust](../../core/rust) builds the static library for cpu and mmu hot paths. its c header defines the interface to swift and generated code.
- [core/net](../../core/net) handles lwip and host sockets.

when changing a c interface, check types, buffer sizes and errors on both sides. for a failure on one os, check its system calls and link inputs first. [linux](../../linux/README.md), [macos](../../macos/README.md), [windows](../../windows/README.md)
