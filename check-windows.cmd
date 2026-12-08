@echo off
setlocal DisableDelayedExpansion
set "DISPLAY_CHECK_FILE=%~f0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Command "$file = [IO.File]::ReadAllText($env:DISPLAY_CHECK_FILE); $body = ($file -split '\r?\n# POWERSHELL\r?\n', 2)[1]; & ([ScriptBlock]::Create($body))"
set "result=%errorlevel%"
echo.
pause
exit /b %result%

# POWERSHELL
$ErrorActionPreference = 'Stop'
$failed = $false
function Confirm-Change([string]$question) {
    while ($true) {
        $answer = Read-Host "$question [Y/n]"
        if ($null -eq $answer) { return $false }
        if ($answer.Trim() -in @('', 'y', 'yes')) { return $true }
        if ($answer.Trim() -in @('n', 'no')) { return $false }
        Write-Host 'Введіть Y або n, чи натисніть Enter для підтвердження.'
    }
}

Write-Host 'Частота оновлення екрана'
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DisplayModeReader
{
    // DEVMODEW layout from the Windows SDK. The driver receives the entire structure.
    [StructLayout(LayoutKind.Explicit, Size = 220)]
    private struct DisplayMode
    {
        [FieldOffset(68)] public ushort Size;
        [FieldOffset(72)] public uint Fields;
        [FieldOffset(84)] public uint Orientation;
        [FieldOffset(168)] public uint BitsPerPixel;
        [FieldOffset(172)] public uint Width;
        [FieldOffset(176)] public uint Height;
        [FieldOffset(180)] public uint Flags;
        [FieldOffset(184)] public uint Frequency;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern bool EnumDisplaySettingsW(string device, int mode, ref DisplayMode settings);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int ChangeDisplaySettingsExW(string device, ref DisplayMode mode,
        IntPtr window, uint flags, IntPtr parameters);

    private const uint FrequencyField = 0x00400000;
    private const uint Test = 2;
    private const uint Save = 1;

    private static bool ReadMode(string device, int index, out DisplayMode mode)
    {
        mode = new DisplayMode();
        mode.Size = (ushort)Marshal.SizeOf(typeof(DisplayMode));
        return EnumDisplaySettingsW(device, index, ref mode);
    }

    private static DisplayMode CurrentMode(string device)
    {
        DisplayMode mode;
        if (!ReadMode(device, -1, out mode) || (mode.Fields & FrequencyField) == 0 ||
            mode.Frequency <= 1)
            throw new InvalidOperationException("Windows не повідомила частоту.");
        return mode;
    }

    public static uint CurrentFrequency(string device)
    {
        return CurrentMode(device).Frequency;
    }

    public static uint MaximumFrequency(string device)
    {
        DisplayMode current = CurrentMode(device);
        uint best = current.Frequency;
        DisplayMode candidate;
        for (int index = 0; ReadMode(device, index, out candidate); index++)
        {
            if (candidate.Width != current.Width || candidate.Height != current.Height ||
                candidate.BitsPerPixel != current.BitsPerPixel || candidate.Flags != current.Flags ||
                candidate.Orientation != current.Orientation || candidate.Frequency <= best)
                continue;

            DisplayMode trial = current;
            trial.Frequency = candidate.Frequency;
            if (ChangeDisplaySettingsExW(device, ref trial, IntPtr.Zero, Test, IntPtr.Zero) == 0)
                best = candidate.Frequency;
        }
        return best;
    }

    public static void SetFrequency(string device, uint hz)
    {
        DisplayMode mode = CurrentMode(device);
        mode.Frequency = hz;
        int result = ChangeDisplaySettingsExW(device, ref mode, IntPtr.Zero, Test, IntPtr.Zero);
        if (result == 0)
            result = ChangeDisplaySettingsExW(device, ref mode, IntPtr.Zero, Save, IntPtr.Zero);
        if (result != 0)
            throw new InvalidOperationException("Код Windows: " + result);
        if (CurrentFrequency(device) != hz)
            throw new InvalidOperationException("Windows не підтвердила нову частоту.");
    }
}
'@
    $screens = [System.Windows.Forms.Screen]::AllScreens
    if (-not $screens.Count) { throw 'Активних екранів не знайдено.' }
    foreach ($screen in $screens) {
        $name = $screen.DeviceName -replace '^.*\\', ''
        if ($screen.Primary) { $name += ' (основний)' }
        try {
            $hz = [DisplayModeReader]::CurrentFrequency($screen.DeviceName)
            $maxHz = [DisplayModeReader]::MaximumFrequency($screen.DeviceName)
            Write-Host "  ${name}: $hz Гц (максимум для поточної роздільності: $maxHz Гц)"
            if ($maxHz -gt $hz -and (Confirm-Change "Встановити $maxHz Гц для ${name}?")) {
                [DisplayModeReader]::SetFrequency($screen.DeviceName, $maxHz)
                Write-Host "  Встановлено $maxHz Гц."
            }
        } catch {
            Write-Host "  ${name}: $($_.Exception.Message)"
            $failed = $true
        }
    }
} catch {
    Write-Host "  Не вдалося прочитати дані екрана. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Окрема мова вводу для кожного вікна програми'
try {
    $options = Get-WinLanguageBarOption
    $mode = $options.IsLegacySwitchingMode
    if ($mode -isnot [bool]) { throw 'Windows не повернула стан параметра.' }
    if ($mode) {
        Write-Host '  Увімкнено'
    } else {
        Write-Host '  Вимкнено'
        if (Confirm-Change 'Увімкнути окрему мову вводу для кожного вікна програми?') {
            $keepLanguageBar = $options.IsLegacyLanguageBar
            if ($keepLanguageBar -isnot [bool]) { throw 'Невідомий стан мовної панелі.' }
            Set-WinLanguageBarOption -UseLegacySwitchMode -UseLegacyLanguageBar:$keepLanguageBar
            if ((Get-WinLanguageBarOption).IsLegacySwitchingMode -ne $true) {
                throw 'Windows не підтвердила зміну.'
            }
            Write-Host '  Окрему мову вводу ввімкнено.'
        }
    }
} catch {
    Write-Host "  Помилка параметра мови вводу. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Таймери бездіяльності активного плану живлення'
function Format-Timeout([uint32]$seconds) {
    if ($seconds -eq 0) { return 'Ніколи' }
    $minutes = [math]::Floor($seconds / 60)
    $remainder = $seconds % 60
    if ($remainder -eq 0) { return "$minutes хв" }
    if ($minutes -eq 0) { return "$remainder с" }
    return "$minutes хв $remainder с"
}

try {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class PowerPlanReader
{
    [DllImport("powrprof.dll")]
    private static extern uint PowerGetActiveScheme(IntPtr root, out IntPtr scheme);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);

    [DllImport("powrprof.dll")]
    private static extern uint PowerReadACValueIndex(IntPtr root, ref Guid scheme,
        ref Guid subgroup, ref Guid setting, out uint value);

    [DllImport("powrprof.dll")]
    private static extern uint PowerReadDCValueIndex(IntPtr root, ref Guid scheme,
        ref Guid subgroup, ref Guid setting, out uint value);

    public static Guid ActiveScheme()
    {
        IntPtr pointer;
        uint error = PowerGetActiveScheme(IntPtr.Zero, out pointer);
        if (error != 0) throw new Win32Exception((int)error);
        try { return (Guid)Marshal.PtrToStructure(pointer, typeof(Guid)); }
        finally { LocalFree(pointer); }
    }

    public static uint ReadSeconds(Guid scheme, Guid subgroup, Guid setting, bool pluggedIn)
    {
        uint seconds;
        uint error = pluggedIn
            ? PowerReadACValueIndex(IntPtr.Zero, ref scheme, ref subgroup, ref setting, out seconds)
            : PowerReadDCValueIndex(IntPtr.Zero, ref scheme, ref subgroup, ref setting, out seconds);
        if (error != 0) throw new Win32Exception((int)error);
        return seconds;
    }
}
'@
    $scheme = [PowerPlanReader]::ActiveScheme()
    $timers = @(
        @{ Name = 'Вимкнення екрана'; Group = '7516b95f-f776-4464-8c53-06167f40cc99'; Setting = '3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e' }
        @{ Name = 'Сон дисків'; Group = '0012ee47-9041-4b5d-9b77-535fba8b1442'; Setting = '6738e2c4-e8a5-4a42-b16a-e040e769756e' }
    )
    $pending = @()
    foreach ($timer in $timers) {
        Write-Host "  $($timer.Name)"
        foreach ($pluggedIn in $true, $false) {
            $source = if ($pluggedIn) { 'Від мережі' } else { 'Від батареї' }
            try {
                $seconds = [PowerPlanReader]::ReadSeconds($scheme, $timer.Group, $timer.Setting, $pluggedIn)
                Write-Host "    ${source}: $(Format-Timeout $seconds)"
                if ($seconds -gt 0) {
                    $pending += [pscustomobject]@{ Timer = $timer; PluggedIn = $pluggedIn; Source = $source }
                }
            } catch {
                Write-Host "    ${source}: не вдалося прочитати значення. $($_.Exception.Message)"
                $failed = $true
            }
        }
    }
    if ($pending.Count -gt 0 -and (Confirm-Change 'Вимкнути таймери екрана й дисків для живлення від мережі та від батареї?')) {
        $powercfg = Join-Path $env:SystemRoot 'System32/powercfg.exe'
        $written = @()
        foreach ($item in $pending) {
            $timer = $item.Timer
            $option = if ($item.PluggedIn) { '/setacvalueindex' } else { '/setdcvalueindex' }
            & $powercfg $option $scheme.ToString() $timer.Group $timer.Setting 0
            if ($LASTEXITCODE -eq 0) {
                $written += $item
            } else {
                Write-Host "  $($timer.Name), $($item.Source): помилка запису (код $LASTEXITCODE)."
                $failed = $true
            }
        }
        if ($written.Count -gt 0) {
            if ([PowerPlanReader]::ActiveScheme() -ne $scheme) {
                throw 'Під час запису активний план змінився. Запустіть перевірку ще раз.'
            }
            & $powercfg /setactive $scheme.ToString()
            if ($LASTEXITCODE -ne 0) { throw "Помилка застосування плану (код $LASTEXITCODE)." }
            foreach ($item in $written) {
                $timer = $item.Timer
                $actual = [PowerPlanReader]::ReadSeconds($scheme, $timer.Group, $timer.Setting, $item.PluggedIn)
                Write-Host "  $($timer.Name), $($item.Source): $(Format-Timeout $actual)"
                if ($actual -ne 0) { $failed = $true }
            }
        }
    }
} catch {
    Write-Host "  Помилка плану живлення. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Журнал буфера обміну (Win+V)'
try {
    $policyKey = 'HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Microsoft\Windows\System'
    $policy = [Microsoft.Win32.Registry]::GetValue($policyKey, 'AllowClipboardHistory', $null)
    if ($null -ne $policy -and $policy -eq 0) {
        Write-Host '  Вимкнено політикою Windows.'
    } else {
        $clipboard = [Windows.ApplicationModel.DataTransfer.Clipboard, Windows.ApplicationModel.DataTransfer, ContentType=WindowsRuntime]
        if ($clipboard::IsHistoryEnabled()) {
            Write-Host '  Увімкнено'
        } else {
            Write-Host '  Вимкнено'
            if (Confirm-Change 'Увімкнути журнал буфера обміну для вашого облікового запису?') {
                $key = 'HKEY_CURRENT_USER\Software\Microsoft\Clipboard'
                [Microsoft.Win32.Registry]::SetValue($key, 'EnableClipboardHistory', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
                if ([Microsoft.Win32.Registry]::GetValue($key, 'EnableClipboardHistory', $null) -ne 1) {
                    throw 'Windows не підтвердила запис параметра.'
                }
                if ($clipboard::IsHistoryEnabled()) {
                    Write-Host '  Журнал увімкнено. Відкрити його можна клавішами Win+V.'
                } else {
                    Write-Host '  Параметр збережено, але журнал ще не активний. Натисніть Win+V і перевірте його стан.'
                    $failed = $true
                }
            }
        }
    }
} catch {
    Write-Host "  Не вдалося перевірити або ввімкнути журнал. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Формати часу'
try {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class RegionalFormats
{
    private const uint UserLocale = 0x0400;
    public const uint ShortTime = 0x0079;
    public const uint LongTime = 0x1003;
    public const uint ShortDate = 0x001f;
    public const uint FirstDayOfWeek = 0x100c;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern int GetLocaleInfoW(uint locale, uint kind, StringBuilder buffer, int length);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern bool SetLocaleInfoW(uint locale, uint kind, string value);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, UIntPtr wParam,
        string setting, uint flags, uint timeout, out UIntPtr result);

    public static string Read(uint kind)
    {
        int size = GetLocaleInfoW(UserLocale, kind, null, 0);
        if (size == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
        StringBuilder buffer = new StringBuilder(size);
        if (GetLocaleInfoW(UserLocale, kind, buffer, size) == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return buffer.ToString();
    }

    public static void Write(uint kind, string value)
    {
        if (!SetLocaleInfoW(UserLocale, kind, value))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    public static void NotifyChange()
    {
        UIntPtr result;
        // HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG
        SendMessageTimeoutW(new IntPtr(0xffff), 0x001a, UIntPtr.Zero, "intl", 2, 500, out result);
    }
}
'@
    $long = [RegionalFormats]::LongTime
    $short = [RegionalFormats]::ShortTime
    $longValue = [RegionalFormats]::Read($long)
    $shortValue = [RegionalFormats]::Read($short)
    Write-Host "  Короткий: $shortValue"
    Write-Host "  Довгий:   $longValue"
    if (($shortValue -cne 'H:mm' -or $longValue -cne 'H:mm:ss') -and
        (Confirm-Change 'Встановити короткий формат 9:40 / 14:40 і довгий 9:40:07 / 14:40:07?')) {
        try {
            if ($longValue -cne 'H:mm:ss') { [RegionalFormats]::Write($long, 'H:mm:ss') }
            if ([RegionalFormats]::Read($short) -cne 'H:mm') { [RegionalFormats]::Write($short, 'H:mm') }
        } finally {
            [RegionalFormats]::NotifyChange()
        }
        if ([RegionalFormats]::Read($short) -cne 'H:mm' -or [RegionalFormats]::Read($long) -cne 'H:mm:ss') {
            throw 'Windows не підтвердила формати часу.'
        }
        Write-Host '  Встановлено H:mm та H:mm:ss.'
    }
} catch {
    Write-Host "  Помилка форматів часу. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Перший день тижня'
try {
    $setting = [RegionalFormats]::FirstDayOfWeek
    $day = [RegionalFormats]::Read($setting)
    if ($day -notmatch '^[0-6]$') { throw 'Windows повернула невідомий номер дня тижня.' }
    $days = @('понеділок', 'вівторок', 'середа', 'четвер', "п’ятниця", 'субота', 'неділя')
    Write-Host "  $($days[[int]$day])"
    if ($day -ne '0' -and (Confirm-Change 'Зробити понеділок першим днем тижня?')) {
        [RegionalFormats]::Write($setting, '0')
        [RegionalFormats]::NotifyChange()
        if ([RegionalFormats]::Read($setting) -ne '0') { throw 'Windows не підтвердила зміну дня тижня.' }
        Write-Host '  Встановлено понеділок.'
    }
} catch {
    Write-Host "  Помилка перевірки першого дня тижня. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Короткий формат дати'
try {
    $setting = [RegionalFormats]::ShortDate
    $format = [RegionalFormats]::Read($setting)
    Write-Host "  $format"
    if ($format -cne 'dd/MM/yyyy' -and (Confirm-Change 'Встановити формат dd/MM/yyyy (наприклад, 08/12/2026)?')) {
        [RegionalFormats]::Write($setting, 'dd/MM/yyyy')
        [RegionalFormats]::NotifyChange()
        if ([RegionalFormats]::Read($setting) -cne 'dd/MM/yyyy') { throw 'Windows не підтвердила формат дати.' }
        Write-Host '  Встановлено dd/MM/yyyy.'
    }
} catch {
    Write-Host "  Помилка формату дати. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Секунди в годиннику панелі завдань'
try {
    $clockKey = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $secondsOption = 'ShowSecondsInSystemClock'
    if ([Microsoft.Win32.Registry]::GetValue($clockKey, $secondsOption, 0) -eq 1) {
        Write-Host '  Увімкнено'
    } else {
        Write-Host '  Вимкнено'
        if (Confirm-Change 'Показувати секунди в годиннику панелі завдань?') {
            [Microsoft.Win32.Registry]::SetValue($clockKey, $secondsOption, 1, [Microsoft.Win32.RegistryValueKind]::DWord)
            if ([Microsoft.Win32.Registry]::GetValue($clockKey, $secondsOption, 0) -ne 1) {
                throw 'Windows не підтвердила запис параметра.'
            }
            Write-Host '  Показ секунд увімкнено. Якщо годинник ще не оновився, вийдіть з облікового запису й увійдіть знову.'
        }
    }
} catch {
    Write-Host "  Помилка параметра секунд. $($_.Exception.Message)"
    $failed = $true
}

Write-Host
Write-Host 'Розділ Recent у меню «Пуск»'
try {
    $recentKey = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Start'
    $recentOption = 'ShowRecentSection'
    $recent = [Microsoft.Win32.Registry]::GetValue($recentKey, $recentOption, $null)
    if ($recent -is [int] -and $recent -eq 0) {
        Write-Host '  Вимкнено'
    } else {
        if ($recent -is [int] -and $recent -eq 1) {
            Write-Host '  Увімкнено'
        } elseif ($null -eq $recent) {
            Write-Host '  ShowRecentSection не задано. Поточний стан невідомий.'
        } else {
            throw 'Неочікуваний тип або значення ShowRecentSection.'
        }
        if (Confirm-Change 'Вимкнути розділ Recent для цього користувача?') {
            [Microsoft.Win32.Registry]::SetValue($recentKey, $recentOption, 0, [Microsoft.Win32.RegistryValueKind]::DWord)
            $saved = [Microsoft.Win32.Registry]::GetValue($recentKey, $recentOption, $null)
            if ($saved -isnot [int] -or $saved -ne 0) { throw 'Windows не підтвердила запис DWORD 0.' }
            Write-Host '  Збережено ShowRecentSection = 0 (вимкнено).'
        }
    }
} catch {
    Write-Host "  Помилка параметра Recent. $($_.Exception.Message)"
    $failed = $true
}

function Get-RestartSignOnPolicy($view, [string]$path, [string]$name) {
    $machine = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        $key = $machine.OpenSubKey($path)
        if ($null -ne $key) {
            try { return $key.GetValue($name, $null) } finally { $key.Dispose() }
        }
    } finally { $machine.Dispose() }
}

Write-Host
Write-Host 'Автовхід останнього користувача після перезапуску (ARSO)'
try {
    $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $name = 'DisableAutomaticRestartSignOn'
    $bits = if ([Environment]::Is64BitOperatingSystem) { 64 } else { 32 }
    $view = if ($bits -eq 64) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Registry32 }
    $policy = Get-RestartSignOnPolicy $view $path $name
    if ($policy -is [int] -and $policy -eq 1) {
        Write-Host '  Вимкнено політикою для всіх користувачів ПК.'
    } else {
        if ($null -eq $policy) {
            Write-Host '  Політику не задано. За замовчуванням Windows дозволяє такий вхід.'
        } elseif ($policy -is [int] -and $policy -eq 0) {
            Write-Host '  Дозволено політикою.'
        } else {
            throw 'Неочікуваний тип або значення DisableAutomaticRestartSignOn.'
        }
        if (Confirm-Change 'Вимкнути автовхід після перезапуску для всіх користувачів ПК?') {
            $regExe = Join-Path ([Environment]::SystemDirectory) 'reg.exe'
            $arguments = @('add', "HKLM\$path", '/v', $name, '/t', 'REG_DWORD', '/d', '1', '/f', "/reg:$bits")
            Write-Host '  Для запису системної політики потрібні права адміністратора.'
            $process = Start-Process -FilePath $regExe -ArgumentList $arguments -Verb RunAs -Wait -PassThru
            if ($process.ExitCode -ne 0) { throw "Помилка reg.exe (код $($process.ExitCode))." }
            $saved = Get-RestartSignOnPolicy $view $path $name
            if ($saved -isnot [int] -or $saved -ne 1) { throw 'Windows не підтвердила запис DWORD 1.' }
            Write-Host '  Політику збережено. Зміна діятиме з наступного перезапуску.'
        }
    }
} catch {
    Write-Host "  Помилка перевірки або зміни ARSO. $($_.Exception.Message)"
    $failed = $true
}
if ($failed) { exit 1 }
exit 0
