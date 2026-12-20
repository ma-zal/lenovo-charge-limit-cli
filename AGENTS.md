# Development notes

See [README.md](README.md) for setup, commands, user-visible behavior and
troubleshooting. Keep those instructions there.

## Architecture

- [src/max-charge.cmd](src/max-charge.cmd) passes all arguments to
  `powershell.exe` with `-NoProfile -ExecutionPolicy Bypass`. It uses `%~dp0`
  to locate the script.
- [src/max-charge.ps1](src/max-charge.ps1) handles parameter validation,
  scheduled tasks and status output. It compiles inline C# with `Add-Type`
  and a reference to `System.Windows.Forms`.
- `LenovoEnergyDrv` handles device and registry access. `SmartCharge` handles
  battery checks, Windows messages and logging.

## Hardware interface

The controller (`ACPI\VPC2004`) exposes `\\.\EnergyDrv`. Lenovo Vantage and
Lenovo Legion Toolkit use the same interface. `Send` opens a shared read/write
handle and calls `DeviceIoControl` with
`IOCTL_ENERGY_BATTERY_CHARGE_MODE = 0x831020F8`. Both buffers hold one
four-byte unsigned integer.

| Input | Operation |
| --- | --- |
| `0xFF` | Read the raw state |
| `0x3` / `0x5` | Enable / disable Conservation Mode |
| `0x7` / `0x8` | Enable / disable Rapid Charge |

Reverse the byte order with `Swap` before testing bit 29 (Conservation Mode)
or bit 26 (Rapid Charge). Do not use bit 17 to detect normal mode. On the
tested laptop it stays set even in Conservation Mode.

## Lenovo Vantage integration

Route all Conservation Mode changes through `LenovoEnergyDrv.SetConservation`.
The two modes are mutually exclusive, so the enable path sends `0x8` before
`0x3`. The disable path sends only `0x5`.

`LenovoVantageService` can restore its saved mode. After the device call,
the method updates the following registry value if the parent key exists.

```text
HKCU\Software\Lenovo\VantageService\AddinData\IdeaNotebookAddin\BatteryChargeMode
```

Use `Storage` for Conservation Mode, `Normal` for normal charging and `Quick`
for Rapid Charge. Device errors raise a `Win32Exception`. Registry errors
are ignored, so check the saved value if Vantage reverses a change.

## Smart limit implementation

PowerShell reads `EstimatedChargeRemaining` from the first `Win32_Battery`
instance for the initial setting and status output. The watcher uses
`GetSystemPowerStatus` instead.

Keep these rules in `SmartCharge.Evaluate`.

- Skip evaluation while `safe` is set. Ignore readings above 100, including
  the unknown value 255.
- Use `Target` as the lower threshold when `full` is set. Otherwise use
  `Target - Hysteresis`. Clear `full` after reading a valid level and mode.
- Enable conservation at `pct >= Target` and disable it at `pct < low`.
  Preserve the current mode between thresholds and avoid redundant writes.

## Watcher lifecycle

1. `Unregister-SmartLimit` stops and removes the old task, then stops other
   PowerShell processes matching `max-charge\.ps1.*-Watch`. Keep this match
   in sync with the script name and launch arguments.
2. Apply the initial mode before registering a new task. Fixed modes skip
   registration.
3. `Register-SmartLimit` starts the task immediately. Its action runs
   `conhost.exe --headless powershell.exe` with the quoted script path and
   the internal argument `-Watch X`.
4. The action arguments are the only persistent store for the target.
   `Get-SmartLimit` parses the first action with `-Watch (\d+)`.
   `Start-Watch` exits when the task disappears or its target changes.

Keep the `max-charge` task in the current user's interactive session with
limited privileges. The repeating trigger acts as a watchdog. Keep
`MultipleInstances IgnoreNew`, an unlimited execution time, `StartWhenAvailable`,
`AllowStartIfOnBatteries` and `DontStopIfGoingOnBatteries`.

## Power events

`SmartCharge.Start` creates a hidden top-level WinForms `NativeWindow` on a
dedicated STA thread with an `Application.Run()` message loop. Keep the
`EventWindow` reference in a **static field**. Otherwise garbage collection
can stop message delivery while the watcher still appears to be running.

- `RegisterPowerSettingNotification` subscribes to `GUID_CONSOLE_DISPLAY_STATE`.
  Only value 0 sets `displayOff`. A dimmed display counts as on. Display changes
  can be the first sign of sleep on Modern Standby systems.
- `RegisterSuspendResumeNotification` delivers `WM_POWERBROADCAST` events.
  `PBT_APMSUSPEND` sets `suspended`. Both `PBT_APMRESUMESUSPEND` and
  `PBT_APMRESUMEAUTOMATIC` clear it.
- `WM_QUERYENDSESSION` sets `ending`. A canceled `WM_ENDSESSION` clears it.
  Keep the window for these messages because processes that load User32
  cannot rely on console shutdown and logoff handlers.

Keep `Update` and `Evaluate` under the same `lock (sync)`. Compute
`safe = displayOff || suspended || ending`. On entry, set `full` and apply
conservation synchronously inside the message handler. Windows gives the
handler little time before suspend. On exit, call `Wake.Set()` to interrupt
`Wake.WaitOne(30000)` so the main thread evaluates the battery immediately.

## Development and testing

- Save the PowerShell script as **UTF-8 with exactly one BOM**. Windows
  PowerShell 5.1 uses it to identify UTF-8 text.
- To test the C# code in isolation, extract the `-TypeDefinition` here-string
  and compile it with the same assembly reference. Start a fresh PowerShell
  process for each test to avoid type name conflicts.
- Record the original charging settings before hardware tests. Restore them
  afterwards. If Rapid Charge was active, disable conservation first, send
  `0x7` and restore `BatteryChargeMode` to `Quick`.
- Avoid `SC_MONITORPOWER`. It can lock the machine and trigger Modern Standby.
  To simulate suspend and resume, find the watcher's hidden window by PID
  with `EnumWindows` (class `WindowsForms10.Window.*`). A title lookup with
  `FindWindow` is unreliable. Send `SendMessage(hwnd, 0x218, 0x4, 0)` for
  suspend, then `SendMessage(hwnd, 0x218, 0x12, 0)` for resume. Check the
  log and `IsConservation()` after each message.
