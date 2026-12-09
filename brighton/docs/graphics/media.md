# display, input and audio

## framebuffer to window

`IOSFramebuffer` supplies the boot screen. `DisplayScanout` reads the controller's window settings, translates addresses through dart where needed and builds a bgra8 frame. the abi reports the panel size and copies a full frame into the frontend buffer. `core/display` converts pixels, compares frames and schedules presentation. [swift display](../../engine/display), [c helpers](../../core/display), [abi](../../core/session/brighton_session.h)

`engine/gl` dispatches guest gl calls to the host backend in `app/native`. if the screen goes black, check panel power, the frame source and whether the host surface presented the frame. [opengl es](ios-gl.md)

### frames in meow

the desktop runtime polls frames on a monotonic schedule and reads input between polls. it skips expired frame deadlines. meow keeps the last texture when the pixels stay the same. the first frame is sent again after a display mode change.

## window to guest

the frontend maps touch coordinates to guest panel pixels and sends the touch id and phase through the abi. `EmulationSession` passes events to `S5L8930XPlatform`, which sends them to the touchscreen or button model. orientation and acceleration feed the virtual accelerometer. ios picks the interface orientation from it. [input events](../../engine/input), [platform](../../engine/platform/S5L8930XPlatform.swift)

## audio and vibration

the session queues pcm from i2s in `BrightonAudioBuffer`. the host reads samples through the abi. on android, `BrightonAudio` plays the stream and `BrightonAudioPacer` keeps it in step. vibration has its own `brighton_session_vibration` events. [audio buffer](../../engine/hooks/BrightonAudioBuffer.swift), [android](../hosts/android.md), [platform tests](../../tests/swift/platform)
