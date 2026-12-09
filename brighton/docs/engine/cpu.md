# armv7 and translation

`ARMv7CPU` keeps the guest registers and mode state. `ARMDecoder` and `ThumbDecoder` decode instructions. vfp, neon and media instructions have their own files. [armv7 sources](../../engine/cpu/armv7)

## where instructions run

- the interpreter runs instructions against the guest cpu state. the session also uses it on hosts that cannot execute generated arm64 code.
- `DBTEngine` finds or builds an arm64 block, runs it and syncs cpu state. the block key includes the virtual address, thumb mode and physical page. writing to a code page invalidates its blocks.
- rust handles block compilation and in-place interpretation by default. when the rust compiler declines a block, the engine tries the swift translators. generated code can return to the engine to interpret an instruction.
- `TranslationQueue` builds blocks in the background. the engine checks the page against the request snapshot before installing the result.

[dbt](../../engine/cpu/dbt), [rust](../../core/rust/src), [c jit support](../../core/jit)

## debugging differences

record the pc, arm or thumb mode, cpsr and memory access type. if the bug only happens in dbt, compare with the interpreter and check the state at block exit. if it happens after a code write, check invalidation by physical page and the links between blocks. [cpu tests](../../tests/swift/cpu), [dbt tests](../../tests/swift/dbt)
