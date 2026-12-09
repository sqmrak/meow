# session and c abi

`BrightonRuntime.swift` exports the functions in `brighton_session.h`. the host gets a token when it creates a session and passes it back on later calls. `EmulationSession` owns the cpu, memory, devices, disk, audio and network. [abi header](../../core/session/brighton_session.h), [runtime](../../engine/session/BrightonRuntime.swift), [session](../../engine/session/EmulationSession.swift)

## lifecycle

- `create` reads the mach-o kernel and device tree, opens the disk and returns the session token. `create_with_memory` takes the ram size in mib.
- `start` starts the emulation thread once per session. the frontend sends input, orientation and acceleration, then reads frames and audio through the abi.
- `stop` ends execution between cpu chunks and reports the result of flushing a persistent disk. if the flush fails, call `stop` again.
- `destroy` releases the session. when changing shutdown, check the abi and frontend error paths so that a failed flush can still be retried.

## guest clock

the host's monotonic clock sets the guest time budget for both active execution and wfi. the interpreter checks between instructions and dbt checks between blocks. if the guest falls more than 250 ms behind, the session discards the backlog. springboard uses guest time for its transitions.

the session cuts the next cpu chunk short when a button release is due. a pending home release reaches the guest before it waits for the next device event.

## reading state

read state with `brighton_session_snapshot`. frames, pcm, logs and counters have separate calls. check the c header for buffer sizes and return codes. when changing a signature, update the swift export, desktop caller, jni and abi check together. [desktop caller](../../tools/desktop/main.c), [jni](../../app/native/android/brighton_jni.c), [abi test](../../tests/session_abi.c)

if the session ended, start with its state and error message. after stopping, check the flush result. if the screen is blank, check the frame source and whether the frontend presented it. [logs](../development/diagnostics.md), [display](../graphics/media.md)
