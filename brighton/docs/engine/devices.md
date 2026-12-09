# devices and interrupts

`S5L8930XPlatform` connects devices to the physical bus and interrupt controller. the session feeds it input and runs the cpu up to the next device event. the s5l8922 profile has its own clcd, dart and cpu sleep models. [platform wiring](../../engine/platform/S5L8930XPlatform.swift), [device models](../../engine/platform)

- timers and interrupts use `S5L8930XTimer`, `S5L8930XWatchdog` and `PL192InterruptController`.
- buttons, touch and motion use `S5L8930XGPIO`, `MultitouchN1` and `LIS331DLHAccelerometer`. the path depends on the device and can go through i2c or spi.
- the display uses `S5L8930XDisplay`, dsim and dart. s5l8922 also has its own clcd and scaler.
- i2s and cdma send pcm to the session.
- `S5L8930XUART` handles serial traffic, including the guest network link.
- `SST25VF080BFlash` models nor. a persistent session saves its contents beside the disk.

if a driver hangs, follow the register write, the status change, the irq and the guest acknowledgement. compare the device's virtual time with the cpu clock. [platform tests](../../tests/swift/platform), [timers](../../engine/timers), [interrupts](../../engine/interrupts)
