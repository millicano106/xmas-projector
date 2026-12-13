# XmasProjector.ps1
# Plays random .mp4 videos (forever) on the projector via VLC, blanks the main display,
# and shows two key options: log off / shut down.
# Run it once as the guest user: it installs itself to start at every login.
#   Keys on the black screen: L = log off, S = shut down, Q = quit (stay logged in).
#   Uninstall:  powershell -ExecutionPolicy Bypass -File XmasProjector.ps1 -Uninstall

param([switch]$Uninstall)

# ===================== SETTINGS =====================
$VideoFolder = 'C:\Xmas\Videos'   # folder containing the .mp4 files
$LogoffKey   = 'L'                # key to log off the user
$ShutdownKey = 'S'                # key to shut down the laptop
$QuitKey     = 'Q'                # key to quit the player and stay logged in
# ====================================================

$AppName          = 'XmasProjector'
$InstallDir       = Join-Path $env:LOCALAPPDATA $AppName
$InstalledScript  = Join-Path $InstallDir "$AppName.ps1"
$ShortcutPath     = Join-Path ([Environment]::GetFolderPath('Startup')) "$AppName.lnk"
$PowerShellExe    = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# ---------- Uninstall ----------
if ($Uninstall) {
    Remove-Item -LiteralPath $ShortcutPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'Uninstalled. Log off and on again to stop the current instance.'
    exit
}

# ---------- Self-install (when not already running from the install folder) ----------
$self = $MyInvocation.MyCommand.Path
if ($self -and ($self -ine $InstalledScript)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Copy-Item -LiteralPath $self -Destination $InstalledScript -Force

    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($ShortcutPath)
    $lnk.TargetPath       = $PowerShellExe
    $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstalledScript`""
    $lnk.WorkingDirectory = $InstallDir
    $lnk.Save()

    Write-Host "Installed. It will start automatically at login. Starting now..."
    Start-Process -FilePath $PowerShellExe -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$InstalledScript`"")
    exit
}

# ---------- Main ----------
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System.Runtime.InteropServices;
using System;
using System.Text;
public static class XmasNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);

    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int i);
    [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr h, int i, int v);

    // Finds the player's windows, un-minimizes them, removes the border and
    // puts them exactly over the given screen rectangle.
    public static int PlaceWindows(uint pid, int x, int y, int w, int hgt) {
        int count = 0;
        EnumWindows(delegate(IntPtr hw, IntPtr l) {
            uint p; GetWindowThreadProcessId(hw, out p);
            if (p != pid) return true;
            bool iconic = IsIconic(hw);
            if (!iconic && !IsWindowVisible(hw)) return true;
            if (iconic) ShowWindow(hw, 9);                       // SW_RESTORE
            int style = GetWindowLong(hw, -16);                  // GWL_STYLE
            int bare = style & ~0x00C40000;                      // no caption / thick frame
            if (bare != style) SetWindowLong(hw, -16, bare);
            SetWindowPos(hw, new IntPtr(-1), x, y, w, hgt, 0x0010 | 0x0020 | 0x0040); // topmost, no activate, frame changed, show
            count++;
            return true;
        }, IntPtr.Zero);
        return count;
    }
}
"@
[XmasNative]::SetProcessDPIAware() | Out-Null          # real pixel coordinates on scaled displays
[XmasNative]::SetThreadExecutionState([uint32]2147483651) | Out-Null  # keep PC and display awake

# Only one instance at a time
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\$AppName", [ref]$createdNew)
if (-not $createdNew) { exit }

$vlcExe = @(
    (Join-Path $env:ProgramFiles 'VideoLAN\VLC\vlc.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'VideoLAN\VLC\vlc.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

$script:vlcProc   = $null
$script:vlcBounds = $null
$script:allowClose = $false
$script:status    = 'Starting...'

function Get-Projector {
    [System.Windows.Forms.Screen]::AllScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
}

function Stop-Vlc {
    if ($script:vlcProc -and -not $script:vlcProc.HasExited) {
        try { $script:vlcProc.Kill() } catch {}
    }
    $script:vlcProc = $null
}

function Start-Vlc($screen) {
    if (-not $vlcExe) { $script:status = 'VLC not found. Install VLC and restart.'; return }
    $files = @(Get-ChildItem -LiteralPath $VideoFolder -Filter '*.mp4' -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { $script:status = "No .mp4 files found in $VideoFolder"; return }

    # Fresh playlist each start so newly added videos are picked up
    $playlist = Join-Path $InstallDir 'playlist.m3u8'
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    [IO.File]::WriteAllLines($playlist, [string[]]$files.FullName, (New-Object Text.UTF8Encoding $false))

    $b = $screen.Bounds
    $vlcArgs = @(
        '--intf=dummy', '--random', '--loop',
        '--no-video-title-show', '--no-osd',
        '--no-video-deco', '--no-embedded-video', '--video-on-top',
        '--no-keyboard-events', '--no-mouse-events',
        "--video-x=$($b.X)", "--video-y=$($b.Y)",
        "--width=$($b.Width)", "--height=$($b.Height)",
        "`"$playlist`""
    )
    $script:vlcProc   = Start-Process -FilePath $vlcExe -ArgumentList $vlcArgs -PassThru
    $script:vlcBounds = $b
    $script:status    = ''
}

# Black cover over the main display
$primary = [System.Windows.Forms.Screen]::PrimaryScreen
$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = 'None'
$form.StartPosition   = 'Manual'
$form.Bounds          = $primary.Bounds
$form.BackColor       = [System.Drawing.Color]::Black
$form.TopMost         = $true
$form.ShowInTaskbar   = $false
$form.KeyPreview      = $true
$form.Cursor          = [System.Windows.Forms.Cursors]::None

$label = New-Object System.Windows.Forms.Label
$label.Dock      = 'Fill'
$label.TextAlign = 'MiddleCenter'
$label.ForeColor = [System.Drawing.Color]::FromArgb(110, 110, 110)
$label.BackColor = [System.Drawing.Color]::Black
$label.Font      = New-Object System.Drawing.Font('Segoe UI', 28)
$form.Controls.Add($label)

function Update-Label {
    $keys = "[$($LogoffKey.ToUpper())]  Log off          [$($ShutdownKey.ToUpper())]  Shut down          [$($QuitKey.ToUpper())]  Quit"
    if ($script:status) { $label.Text = "$($script:status)`r`n`r`n$keys" } else { $label.Text = $keys }
}

$tick = {
    try {
        if (-not $form.Focused) { $form.Activate() }   # keep keyboard focus on the cover, not VLC
        $proj = Get-Projector
        if (-not $proj) {
            Stop-Vlc
            $script:status = 'Waiting for projector...'
        }
        else {
            $moved = $script:vlcBounds -and ($script:vlcBounds -ne $proj.Bounds)
            if ($moved) { Stop-Vlc }
            if (-not $script:vlcProc -or $script:vlcProc.HasExited) { Start-Vlc $proj }
            # Force the video window onto the projector, restored and borderless
            if ($script:vlcProc -and -not $script:vlcProc.HasExited) {
                $pb = $proj.Bounds
                [XmasNative]::PlaceWindows([uint32]$script:vlcProc.Id, $pb.X, $pb.Y, $pb.Width, $pb.Height) | Out-Null
            }
        }
    }
    catch { $script:status = "Error: $($_.Exception.Message)" }
    Update-Label
}

$form.Add_KeyDown({
    param($sender, $e)
    $k = $e.KeyCode.ToString()
    if ($k -ieq $LogoffKey) {
        Stop-Vlc
        Start-Process -FilePath 'shutdown.exe' -ArgumentList '/l' -WindowStyle Hidden
    }
    elseif ($k -ieq $QuitKey) {
        Stop-Vlc
        $script:allowClose = $true
        $form.Close()
    }
    elseif ($k -ieq $ShutdownKey) {
        Stop-Vlc
        Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s', '/f', '/t', '0' -WindowStyle Hidden
    }
})

# Block Alt+F4 etc. so the cover can't be closed by accident
$form.Add_FormClosing({ param($s, $e) if (-not $script:allowClose) { $e.Cancel = $true } })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick($tick)

$form.Add_Shown({ & $tick; $timer.Start() })

try {
    [System.Windows.Forms.Application]::Run($form)
}
finally {
    Stop-Vlc
    $timer.Dispose()
    [XmasNative]::SetThreadExecutionState([uint32]2147483648) | Out-Null
    $mutex.ReleaseMutex()
}
