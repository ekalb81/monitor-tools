# Reports whether Ctrl+Alt+1 and Ctrl+Alt+2 can be registered right now. Each key is registered and released
# immediately, so nothing stays bound. RegistrationError 0 means free; 1409 means another program owns the key
# (the running Monitor Tools tray counts). It never invokes a profile.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class MonitorHotkeyProbe {
    [DllImport("user32.dll", SetLastError=true)] static extern bool RegisterHotKey(IntPtr h, int id, uint m, uint k);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr h, int id);
    public static int Check(uint key) {
        if (!RegisterHotKey(IntPtr.Zero, 31001, 0x4003, key)) return Marshal.GetLastWin32Error();
        UnregisterHotKey(IntPtr.Zero, 31001); return 0;
    }
}
'@
foreach ($key in @(0x31, 0x32)) {
    [pscustomobject]@{ Hotkey = ('Ctrl+Alt+' + [char]$key); RegistrationError = [MonitorHotkeyProbe]::Check($key) }
}
