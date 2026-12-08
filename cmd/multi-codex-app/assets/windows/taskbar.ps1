param(
    [Parameter(Mandatory=$true)][string]$Exe,
    [Parameter(Mandatory=$true)][string]$Root,
    [Parameter(Mandatory=$true)][string]$ProfileID,
    [Parameter(Mandatory=$true)][string]$ProfileName,
    [Parameter(Mandatory=$true)][string]$UserData,
    [Parameter(Mandatory=$true)][string]$Icon,
    [Parameter(Mandatory=$true)][string]$Launcher
)
$ErrorActionPreference = 'Stop'

Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class MultiCodexTaskbar {
    [StructLayout(LayoutKind.Sequential)]
    struct Key {
        public Guid Format;
        public uint ID;
        public Key(uint id) { Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); ID = id; }
    }
    [StructLayout(LayoutKind.Explicit, Size=24)]
    struct Value {
        [FieldOffset(0)] public ushort Type;
        [FieldOffset(8)] public IntPtr Text;
    }
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface Store {
        uint GetCount();
        void GetAt(uint index, out Key key);
        void GetValue(ref Key key, out Value value);
        void SetValue(ref Key key, ref Value value);
        void Commit();
    }
    [DllImport("shell32.dll", PreserveSig=false)]
    static extern void SHGetPropertyStoreForWindow(IntPtr window, ref Guid id, [MarshalAs(UnmanagedType.Interface)] out Store store);
    [DllImport("shell32.dll", CharSet=CharSet.Unicode)]
    static extern IntPtr CommandLineToArgvW(string commandLine, out int count);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr buffer);
    [DllImport("ole32.dll")]
    static extern int PropVariantClear(ref Value value);
    delegate bool EnumWindow(IntPtr window, IntPtr unused);
    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumWindow callback, IntPtr unused);
    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")]
    static extern IntPtr GetWindow(IntPtr window, uint command);
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    static extern IntPtr LoadImage(IntPtr instance, string file, uint type, int cx, int cy, uint flags);
    [DllImport("user32.dll")]
    static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr wParam, IntPtr lParam,
        uint flags, uint timeout, out IntPtr result);

    public static bool Matches(string commandLine, string userData) {
        int count;
        var buffer = CommandLineToArgvW(commandLine, out count);
        if (buffer == IntPtr.Zero) return false;
        try {
            bool matches = false;
            for (int i = 1; i < count; i++) {
                var arg = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer, i * IntPtr.Size));
                if (arg.StartsWith("--type=", StringComparison.Ordinal)) return false;
                if (arg.Equals("--user-data-dir=" + userData, StringComparison.OrdinalIgnoreCase)) matches = true;
            }
            return matches;
        } finally { LocalFree(buffer); }
    }

    public static IntPtr[] Windows(uint pid) {
        var windows = new List<IntPtr>();
        EnumWindows(delegate(IntPtr window, IntPtr unused) {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            if (owner == pid && IsWindowVisible(window) && GetWindow(window, 4) == IntPtr.Zero) windows.Add(window);
            return true;
        }, IntPtr.Zero);
        return windows.ToArray();
    }

    static void Write(Store store, uint id, string text) {
        var key = new Key(id);
        var value = new Value { Type = 31, Text = Marshal.StringToCoTaskMemUni(text) };
        try { store.SetValue(ref key, ref value); }
        finally { PropVariantClear(ref value); }
    }

    public static string Read(IntPtr window, uint id) {
        var iid = typeof(Store).GUID;
        Store store;
        SHGetPropertyStoreForWindow(window, ref iid, out store);
        try {
            var key = new Key(id);
            Value value;
            store.GetValue(ref key, out value);
            try { return value.Type == 31 ? Marshal.PtrToStringUni(value.Text) : ""; }
            finally { PropVariantClear(ref value); }
        } finally { Marshal.ReleaseComObject(store); }
    }

    public static void Set(IntPtr window, string appID, string title, string icon, string command) {
        var iid = typeof(Store).GUID;
        Store store;
        SHGetPropertyStoreForWindow(window, ref iid, out store);
        try {
            Write(store, 2, command);
            Write(store, 3, icon);
            Write(store, 4, title);
            Write(store, 5, appID);
        } finally { Marshal.ReleaseComObject(store); }
    }

    public static IntPtr LoadIcon(string file, int size) {
        var icon = LoadImage(IntPtr.Zero, file, 1, size, size, 0x10);
        if (icon == IntPtr.Zero) throw new InvalidOperationException("Could not load profile icon: " + file);
        return icon;
    }

    public static IntPtr CurrentIcon(IntPtr window, int size) {
        IntPtr icon;
        SendMessageTimeout(window, 0x007F, (IntPtr)size, IntPtr.Zero, 2, 250, out icon);
        return icon;
    }

    public static void ApplyIcon(IntPtr window, int size, IntPtr icon) {
        if (CurrentIcon(window, size) == icon) return;
        IntPtr previous;
        SendMessageTimeout(window, 0x0080, (IntPtr)size, icon, 2, 250, out previous);
    }
}
'@

$sha = [Security.Cryptography.SHA256]::Create()
try {
    $prefix = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Root.ToUpperInvariant()))).Replace('-', '').Substring(0, 16)
} finally { $sha.Dispose() }
$appID = "MultiCodex.Desktop.$prefix.Profile$ProfileID"
$lock = [Threading.Mutex]::new($false, "Local\$appID")
try { $owned = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (!$owned) { $lock.Dispose(); return }
try {
    $exeName = [IO.Path]::GetFileName($Exe).Replace("'", "''")
    $deadline = (Get-Date).AddSeconds(40)
    do {
        $target = Get-CimInstance Win32_Process -Filter "Name='$exeName'" | Where-Object {
            $_.ExecutablePath -eq $Exe -and $_.CommandLine -and [MultiCodexTaskbar]::Matches($_.CommandLine, $UserData)
        } | Sort-Object CreationDate | Select-Object -First 1
        if (!$target) { Start-Sleep -Milliseconds 500 }
    } until ($target -or (Get-Date) -ge $deadline)
    if (!$target) { return }
    $process = Get-Process -Id $target.ProcessId -ErrorAction SilentlyContinue
    if (!$process) { return }
    # The helper stays alive to own the HICONs and apply them to recreated windows.
    $smallIcon = [MultiCodexTaskbar]::LoadIcon($Icon, 16)
    $largeIcon = [MultiCodexTaskbar]::LoadIcon($Icon, 32)
    $command = '"{0}" --root "{1}" launch {2}' -f $Launcher, $Root, $ProfileID
    $seen = @()
    while (!$process.HasExited) {
        $windows = @([MultiCodexTaskbar]::Windows($process.Id))
        foreach ($window in $windows) {
            try {
                [MultiCodexTaskbar]::ApplyIcon($window, 0, $smallIcon)
                [MultiCodexTaskbar]::ApplyIcon($window, 1, $largeIcon)
                if ($window -notin $seen -or [MultiCodexTaskbar]::Read($window, 5) -ne $appID) {
                    [MultiCodexTaskbar]::Set($window, $appID, $ProfileName, "$Icon,0", $command)
                }
            } catch [Runtime.InteropServices.COMException] {
                # A window may have closed between enumeration and the Shell call.
            }
        }
        $seen = $windows
        Start-Sleep -Seconds 2
    }
} finally {
    $lock.ReleaseMutex()
    $lock.Dispose()
}
