<#
.SYNOPSIS
  Lenovo IdeaPad/Yoga: Set a battery charge limit or show the current settings.
.EXAMPLE
  max-charge 60     # Enable Conservation Mode (about 60%).
  max-charge 100    # Disable Conservation Mode to allow a full charge.
  max-charge 80     # Enable Conservation Mode when the battery reaches 80%.
                    # The max-charge scheduled task runs the watcher in the background.
  max-charge        # Show the battery level and charging settings.
.NOTES
  Uses the Lenovo ACPI-Compliant Virtual Power Controller driver (\\.\EnergyDrv),
  like Lenovo Vantage and Lenovo Legion Toolkit. See AGENTS.md.
#>
param(
    [Parameter(Position = 0)]
    [ValidateRange(60, 100)]
    [int]$Limit,

    # Internal parameter for the watcher started by Task Scheduler.
    [ValidateRange(61, 99)]
    [int]$Watch
)

$ErrorActionPreference = 'Stop'

$TaskName   = 'max-charge'
$Hysteresis = 3   # Resume charging below the limit minus three percentage points.
$LogFile    = Join-Path $env:LOCALAPPDATA 'max-charge.log'

Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class LenovoEnergyDrv {
    const uint IOCTL_ENERGY_BATTERY_CHARGE_MODE = 0x831020F8;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, ref uint inBuf, uint inSize,
        out uint outBuf, uint outSize, out uint returned, IntPtr overlapped);

    static uint Send(uint value) {
        // FILE_READ_DATA | FILE_WRITE_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL
        using (var h = CreateFileW(@"\\.\EnergyDrv", 0x1 | 0x2, 0x1 | 0x2, IntPtr.Zero, 3, 0x80, IntPtr.Zero)) {
            if (h.IsInvalid)
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(),
                    "Cannot open \\\\.\\EnergyDrv (is the Lenovo ACPI VPC driver installed?)");
            uint outBuf, ret;
            if (!DeviceIoControl(h, IOCTL_ENERGY_BATTERY_CHARGE_MODE, ref value, 4, out outBuf, 4, out ret, IntPtr.Zero))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "DeviceIoControl failed");
            return outBuf;
        }
    }

    static uint Swap(uint v) {
        return (v >> 24) | ((v >> 8) & 0xFF00) | ((v << 8) & 0xFF0000) | (v << 24);
    }

    public static uint ReadRaw() { return Send(0xFF); }

    // After reversing the byte order, bit 29 indicates Conservation Mode and bit 26 indicates Rapid Charge.
    // On the Yoga Slim 7, bit 17 stays set even in Conservation Mode.
    public static bool IsConservation() { return (Swap(ReadRaw()) & (1u << 29)) != 0; }
    public static bool IsRapidCharge()  { return (Swap(ReadRaw()) & (1u << 26)) != 0; }

    public static void SetConservation(bool on) {
        if (on) { Send(0x8); Send(0x3); }   // rapid charge off, conservation on
        else    { Send(0x5); }              // conservation off

        // Update the registry so Lenovo Vantage does not restore the previous mode.
        try {
            using (var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                    @"Software\Lenovo\VantageService\AddinData\IdeaNotebookAddin", true))
                if (k != null) k.SetValue("BatteryChargeMode", on ? "Storage" : "Normal");
        } catch { }
    }
}

// The hidden window handles display, power and session events.
// Enable Conservation Mode synchronously in the message handler before
// the display turns off or Windows suspends or ends the session.
// This limits charging while the watcher cannot check the battery.
public static class SmartCharge {
    public static int Target, Hysteresis;
    public static string LogPath;
    public static readonly AutoResetEvent Wake = new AutoResetEvent(false);
    public static IntPtr Hwnd;

    // Keep a static reference so garbage collection cannot stop event delivery.
    static EventWindow window;
    static readonly object sync = new object();
    static bool displayOff, suspended, ending;
    static bool safe;          // Keep Conservation Mode on while this flag is set.
    static bool full = true;   // Skip hysteresis on the first check after startup or resume.

    const int WM_QUERYENDSESSION = 0x11, WM_ENDSESSION = 0x16, WM_POWERBROADCAST = 0x218;
    const int PBT_APMSUSPEND = 0x4, PBT_APMRESUMESUSPEND = 0x7, PBT_APMRESUMEAUTOMATIC = 0x12,
              PBT_POWERSETTINGCHANGE = 0x8013;
    static Guid GUID_CONSOLE_DISPLAY_STATE = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");

    [StructLayout(LayoutKind.Sequential)]
    struct POWERBROADCAST_SETTING { public Guid PowerSetting; public uint DataLength; public uint Data; }

    [StructLayout(LayoutKind.Sequential)]
    struct SYSTEM_POWER_STATUS {
        public byte ACLineStatus, BatteryFlag, BatteryLifePercent, SystemStatusFlag;
        public int BatteryLifeTime, BatteryFullLifeTime;
    }

    [DllImport("user32.dll")] static extern IntPtr RegisterPowerSettingNotification(IntPtr h, ref Guid g, int flags);
    [DllImport("user32.dll")] static extern IntPtr RegisterSuspendResumeNotification(IntPtr h, int flags);
    [DllImport("kernel32.dll")] static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS s);

    class EventWindow : NativeWindow {
        public EventWindow() { CreateHandle(new CreateParams { Caption = "max-charge watcher" }); }
        protected override void WndProc(ref Message m) {
            try { OnMessage(ref m); } catch (Exception e) { Log("error: " + e.Message); }
            base.WndProc(ref m);   // DefWindowProc returns TRUE for WM_QUERYENDSESSION and WM_POWERBROADCAST.
        }
    }

    public static void Start(int target, int hysteresis, string logPath) {
        Target = target; Hysteresis = hysteresis; LogPath = logPath;
        var ready = new ManualResetEvent(false);
        var t = new Thread(() => {
            window = new EventWindow();
            Hwnd = window.Handle;
            RegisterPowerSettingNotification(Hwnd, ref GUID_CONSOLE_DISPLAY_STATE, 0);
            RegisterSuspendResumeNotification(Hwnd, 0);
            ready.Set();
            Application.Run();
        });
        t.IsBackground = true;
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        ready.WaitOne();
        Log("watcher started, limit " + target + "%");
    }

    static void OnMessage(ref Message m) {
        switch (m.Msg) {
            case WM_POWERBROADCAST:
                int ev = m.WParam.ToInt32();
                if (ev == PBT_APMSUSPEND) { suspended = true; Update("sleep or hibernation"); }
                else if (ev == PBT_APMRESUMESUSPEND || ev == PBT_APMRESUMEAUTOMATIC) { suspended = false; Update("system resumed"); }
                else if (ev == PBT_POWERSETTINGCHANGE) {
                    var s = (POWERBROADCAST_SETTING)Marshal.PtrToStructure(m.LParam, typeof(POWERBROADCAST_SETTING));
                    if (s.PowerSetting == GUID_CONSOLE_DISPLAY_STATE) {
                        displayOff = s.Data == 0;   // 0 = off, 1 = on, 2 = dimmed
                        Update(displayOff ? "display off" : "display on");
                    }
                }
                break;
            case WM_QUERYENDSESSION:
                ending = true; Update("shutdown or sign-out");
                break;
            case WM_ENDSESSION:
                if (m.WParam == IntPtr.Zero) { ending = false; Update("shutdown or sign-out canceled"); }
                break;
        }
    }

    static void Update(string reason) {
        lock (sync) {
            bool safeNow = displayOff || suspended || ending;
            if (safeNow && !safe) {
                safe = true; full = true;
                if (!LenovoEnergyDrv.IsConservation()) {
                    LenovoEnergyDrv.SetConservation(true);
                    Log(reason + " -> charging paused (Conservation Mode ON)");
                }
            } else if (!safeNow && safe) {
                safe = false;
                Log(reason + " -> monitoring resumed");
                Wake.Set();
            }
        }
    }

    public static int BatteryPercent() {
        SYSTEM_POWER_STATUS s;
        return GetSystemPowerStatus(out s) ? s.BatteryLifePercent : 255;
    }

    // Stop charging at the target. Resume below the target minus hysteresis.
    // After startup or resume, allow charging up to the target on the first check.
    public static void Evaluate() {
        lock (sync) {
            if (safe) return;
            try {
                int pct = BatteryPercent();
                if (pct > 100) return;   // Unknown battery level
                bool cons = LenovoEnergyDrv.IsConservation();
                int low = full ? Target : Target - Hysteresis;
                full = false;
                if (pct >= Target && !cons) {
                    LenovoEnergyDrv.SetConservation(true);
                    Log("battery " + pct + "% >= " + Target + "% -> charging stopped (Conservation Mode ON)");
                } else if (pct < low && cons) {
                    LenovoEnergyDrv.SetConservation(false);
                    Log("battery " + pct + "% < " + low + "% -> charging allowed (Conservation Mode OFF)");
                }
            } catch (Exception e) { Log("error: " + e.Message); }
        }
    }

    public static void Log(string msg) {
        try {
            File.AppendAllText(LogPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + msg + Environment.NewLine,
                Encoding.UTF8);
        } catch { }
    }
}
'@

function Get-BatteryPercent {
    (Get-CimInstance -ClassName Win32_Battery | Select-Object -First 1).EstimatedChargeRemaining
}

function Set-Conservation([bool]$On) {
    [LenovoEnergyDrv]::SetConservation($On)   # Also updates the Lenovo Vantage registry value.
}

function Write-Log([string]$Message) {
    [SmartCharge]::LogPath = $LogFile
    [SmartCharge]::Log($Message)
}

# Return the custom limit or $null if no limit is set.
function Get-SmartLimit {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and $task.Actions[0].Arguments -match '-Watch (\d+)') { [int]$Matches[1] }
}

function Get-WatcherProcess {
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -match 'max-charge\.ps1.*-Watch' -and $_.ProcessId -ne $PID }
}

function Register-SmartLimit([int]$Target) {
    # Run the watcher without a console window. Task Scheduler retries every
    # five minutes. IgnoreNew prevents a second instance from starting.
    $psArgs  = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Watch $Target"
    $action  = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless $psArgs"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description "Limit battery charging to $Target% (max-charge.ps1)" -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
}

function Unregister-SmartLimit {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    Get-WatcherProcess | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# Check the battery every 30 seconds and as soon as the system or display wakes up.
# Exit if the task disappears or its target changes.
function Start-Watch([int]$Target) {
    [SmartCharge]::Start($Target, $Hysteresis, $LogFile)
    while ((Get-SmartLimit) -eq $Target) {
        [SmartCharge]::Evaluate()
        [void][SmartCharge]::Wake.WaitOne(30000)
    }
    [SmartCharge]::Log('watcher stopped')
}

function Show-State {
    Write-Host ("Battery:           {0}%" -f (Get-BatteryPercent))
    if ([LenovoEnergyDrv]::IsConservation()) {
        Write-Host 'Conservation Mode: ON (charging limited to about 60%)'
    } else {
        Write-Host 'Conservation Mode: OFF (charging allowed up to 100%)'
    }
    if ([LenovoEnergyDrv]::IsRapidCharge()) { Write-Host 'Rapid Charge:      ON' }
    $smart = Get-SmartLimit
    if ($smart) {
        $running = if (Get-WatcherProcess) { 'running' } else { 'NOT RUNNING' }
        Write-Host "Custom limit:      $smart% (charging resumes below $($smart - $Hysteresis)%, watcher $running)"
    }
}

if ($PSBoundParameters.ContainsKey('Watch')) {
    Start-Watch $Watch
    return
}

if ($PSBoundParameters.ContainsKey('Limit')) {
    Unregister-SmartLimit
    if ($Limit -eq 60 -or $Limit -eq 100) {
        Set-Conservation ($Limit -eq 60)
    } else {
        # Apply the initial mode before handing control to the watcher.
        Set-Conservation ((Get-BatteryPercent) -ge $Limit)
        Register-SmartLimit $Limit
        Write-Log "custom limit set to $Limit%"
        Start-Sleep -Seconds 3   # Give the watcher time to start before showing its status.
    }
    Start-Sleep -Milliseconds 300
}

Show-State
