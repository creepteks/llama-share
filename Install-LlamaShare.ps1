<#
.SYNOPSIS
    Installs a LAN llama.cpp server with a web GUI on this Windows machine.

.DESCRIPTION
    Run it on the machine that will run the models:

        powershell -ExecutionPolicy Bypass -File .\Install-LlamaShare.ps1

    1. Looks for a llama.cpp that is already installed and asks whether to use it. If there is
       none, or you prefer, picks a build for this machine's GPU (override with -Backend).
    2. Downloads the official release from github.com/ggml-org/llama.cpp and checks its SHA-256.
       Also asks for the folder where your models are, or should be downloaded to, and saves it
       for the whole machine in the LLAMA_CACHE environment variable. And it asks whether to run
       securely, or without an admin token and API key.
    3. Installs the manager (web GUI). The first time it creates an API key and an admin token and
       writes them to .env in the install folder. After that it asks whether to reuse them.
    4. Opens the two ports in Windows Firewall for the local subnet only. This asks for
       administrator rights in a separate window. Skip it with -NoFirewall.
    5. Adds an autostart entry, or installs a Windows service if you choose that, starts
       everything and prints the addresses.

    What it changes on this machine: the install folder, the models folder, the LLAMA_CACHE
    environment variable, one Startup shortcut (or one scheduled task with -AutoStart Boot, or one
    service with -AutoStart Service) and one firewall rule. It does not change PATH or any Claude setting. Running it again updates
    llama.cpp and keeps your models and settings. -Uninstall removes it.

.PARAMETER InstallDir
    Install folder; it also holds the .env file. Default: LlamaShare in your local app data folder.
    Skips the question that a service installation asks.
.PARAMETER ModelsDir
    Folder with your models, and where downloads go. Skips the question.
.PARAMETER LlamaDir
    Folder of an existing llama.cpp (the one holding llama-server.exe) to use. Skips the question.
.PARAMETER Download
    Download llama.cpp even if one is already installed. Skips the question.
.PARAMETER Security
    On: the GUI needs the admin token and the API needs the API key. Off: neither needs anything,
    so everyone who can reach the ports has full control. Skips the question.
.PARAMETER Keys
    Reuse or Regenerate the admin token and API key from an earlier run. Skips the question.
.PARAMETER NoEnvironment
    Do not set LLAMA_CACHE.
.PARAMETER Backend
    auto, cuda13, cuda12, vulkan, rocm, sycl or cpu.
.PARAMETER Tag
    A llama.cpp build such as b13368. Default: the build behind the latest stable release.
.PARAMETER AutoStart
    Logon (default): starts when you sign in. Boot: starts without anyone signed in, needs
    administrator rights once. Service: installs the Windows service LlamaShare, which starts with
    Windows and runs under its own account; needs administrator rights. None: start it yourself
    with Start-LlamaShare.cmd. Skips the question about the service.
.PARAMETER BindAddress
    0.0.0.0 (default) serves the LAN. 127.0.0.1 keeps it on this machine.
.PARAMETER RemoveData
    With -Uninstall: also delete settings, keys and downloaded models.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'LlamaShare'),
    [string]$ModelsDir,
    [string]$LlamaDir,
    [switch]$Download,
    [ValidateSet('On', 'Off')][string]$Security,
    [ValidateSet('Reuse', 'Regenerate')][string]$Keys,
    [switch]$NoEnvironment,
    [ValidateSet('auto', 'cuda13', 'cuda12', 'vulkan', 'rocm', 'sycl', 'cpu')][string]$Backend = 'auto',
    [ValidatePattern('^(b\d+)?$')][string]$Tag = '',
    [ValidateRange(1, 65535)][int]$Port = 8080,
    [ValidateRange(1, 65535)][int]$GuiPort = 8081,
    [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')][string]$BindAddress = '0.0.0.0',
    [ValidateSet('Logon', 'Boot', 'Service', 'None')][string]$AutoStart = 'Logon',
    [switch]$NoFirewall,
    [switch]$NoStart,
    [switch]$Uninstall,
    [switch]$RemoveData
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$RuleName = 'LlamaShare'
$TaskName = 'LlamaShare'
$ServiceName = 'LlamaShare'

function Test-ClosingWindow {
    # True when the window belongs to this script alone ("Run with PowerShell"), so it closes at the end.
    try {
        $line = [Environment]::CommandLine
        if ([Console]::IsInputRedirected -or $line -match '-NoExit|-NonInteractive' -or $line -notlike "*$(Split-Path -Leaf $PSCommandPath)*") { return $false }
        Add-Type -Namespace LlamaShare -Name Window -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetConsoleProcessList(uint[] ids, uint count);'
        return ([LlamaShare.Window]::GetConsoleProcessList((New-Object 'uint32[]' 4), 4) -eq 1)
    } catch { return $false }
}

# Keep an error readable when the window would close with it.
trap {
    if (Test-ClosingWindow) {
        Write-Host "`n$($_.Exception.Message)" -ForegroundColor Red
        [void](Read-Host 'llama-share setup stopped. Press Enter to close this window')
    }
    break
}

if ($env:OS -ne 'Windows_NT') { throw 'This installer is for a Windows server. Mac and Linux computers use the GUI in a browser; see README.md.' }
if ($PSVersionTable.PSVersion.Major -lt 5) { throw 'Windows PowerShell 5.1 or newer is needed.' }
if (-not [Environment]::Is64BitOperatingSystem) { throw '64-bit Windows is needed.' }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Get-FullPath([string]$Path) { return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path).TrimEnd('\') }
function Read-Answer([string]$Question, [string]$Default) {
    # Without a person to ask (-NonInteractive) the default is taken.
    try { $a = "$(Read-Host "$Question [$Default]")".Trim().Trim('"') } catch { return $Default }
    if ($a) { return $a }
    return $Default
}

function Get-ServiceDir {
    # The install folder of the service, or $null when it is not installed.
    $s = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($s -and $s.PathName -match '^"(.+)\\app\\LlamaShareService\.exe"') { return $Matches[1] }
    return $null
}

# ---------------------------------------------------------------------------
# Windows service or not, and the install folder
# ---------------------------------------------------------------------------
$dirGiven = $PSBoundParameters.ContainsKey('InstallDir')
$serviceDir = Get-ServiceDir
# An update or uninstall finds the folder of the service by itself.
if ($serviceDir -and -not $dirGiven -and -not (Test-Path -LiteralPath (Join-Path $InstallDir 'data\config.json'))) { $InstallDir = $serviceDir }
if (-not $Uninstall) {
    if (-not $PSBoundParameters.ContainsKey('AutoStart')) {
        Write-Host "`nWindows service" -ForegroundColor Cyan
        Write-Host '  As a service, llama-share starts with Windows and runs without anyone signed in. This needs'
        Write-Host '  administrator rights. Otherwise it starts when you sign in.'
        $default = 'N'; if ($serviceDir -and (-not $dirGiven -or $serviceDir -eq (Get-FullPath $InstallDir))) { $default = 'Y' }
        do { $pick = Read-Answer '  Install as a Windows service? (Y/N)' $default } until ($pick -match '^(y|yes|n|no)$')
        if ($pick -match '^y') { $AutoStart = 'Service' }
    }
    if ($AutoStart -eq 'Service' -and -not $dirGiven) {
        if ($serviceDir) { $InstallDir = $serviceDir }
        Write-Host '  The install folder holds the programs, the settings and the .env file with the keys.'
        $pick = [Environment]::ExpandEnvironmentVariables((Read-Answer '  Install folder' $InstallDir))
        if ($pick -ne $InstallDir) { $InstallDir = $pick; $dirGiven = $true }
    }
}
$InstallDir = Get-FullPath $InstallDir
if ($InstallDir -notmatch '^[A-Za-z]:\\.') { throw 'Choose a folder on a local drive, not a whole drive or a network path.' }
$DataDir     = Join-Path $InstallDir 'data'
$ConfigPath  = Join-Path $DataDir 'config.json'
$EnvPath     = Join-Path $InstallDir '.env'
$BinDir      = Join-Path $InstallDir 'bin'
$AppDir      = Join-Path $InstallDir 'app'
$ManagerPath = Join-Path $AppDir 'manager.ps1'
$ServiceExe  = Join-Path $AppDir 'LlamaShareService.exe'
$Icacls      = Join-Path $env:SystemRoot 'System32\icacls.exe'
$StartCmd    = Join-Path $InstallDir 'Start-LlamaShare.cmd'
$Shortcut    = Join-Path ([Environment]::GetFolderPath('Startup')) 'LlamaShare.lnk'
$PowerShell  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$ManagerArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -InstallDir "{1}"' -f $ManagerPath, $InstallDir
$Utf8        = New-Object Text.UTF8Encoding($false)
if (-not $Uninstall -and $AutoStart -eq 'Service') {
    if ($serviceDir -and $serviceDir -ne $InstallDir) { throw "The service already runs from $serviceDir. Use that folder, or uninstall that copy first." }
    if (-not $serviceDir -and (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) { throw "Another program already has a service named $ServiceName." }
    if ((New-Object IO.DriveInfo($InstallDir.Substring(0, 3))).DriveType -eq 'Network') { throw 'A service cannot use a mapped network drive. Choose an install folder on a local drive.' }
}

function Write-Step([string]$Text) { Write-Host "`n$Text" -ForegroundColor Cyan }

function Read-EnvFile([string]$Path) {
    # NAME=value lines. The same function is in app\manager.ps1.
    $values = @{}
    if (-not [IO.File]::Exists($Path)) { return $values }
    foreach ($line in [IO.File]::ReadAllLines($Path, $Utf8)) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') { $values[$Matches[1]] = $Matches[2].Trim('"', "'") }
    }
    return $values
}

function Read-Keys([string]$Dir) {
    # The keys of an install: from .env, or from config.json, where versions before .env kept them.
    $found = @{ adminToken = ''; apiKey = '' }
    $file = Join-Path $Dir 'data\config.json'
    if (Test-Path -LiteralPath $file) {
        $c = ConvertFrom-Json ([IO.File]::ReadAllText($file, $Utf8))
        $found.adminToken = "$($c.adminToken)"; $found.apiKey = "$($c.apiKey)"
    }
    $e = Read-EnvFile (Join-Path $Dir '.env')
    if ($e['LLAMA_SHARE_ADMIN_TOKEN']) { $found.adminToken = $e['LLAMA_SHARE_ADMIN_TOKEN'] }
    if ($e['LLAMA_SHARE_API_KEY']) { $found.apiKey = $e['LLAMA_SHARE_API_KEY'] }
    return $found
}

function Get-LocalConfig {
    if (Test-Path -LiteralPath $ConfigPath) { return (ConvertFrom-Json ([IO.File]::ReadAllText($ConfigPath, $Utf8))) }
    return $null
}

function Save-LocalConfig($Config) {
    # The keys belong in .env only.
    foreach ($k in 'apiKey', 'adminToken') { $Config.PSObject.Properties.Remove($k) }
    [IO.File]::WriteAllText($ConfigPath, (ConvertTo-Json -InputObject $Config -Depth 8), $Utf8)
}

function New-Secret {
    $b = New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    return ([BitConverter]::ToString($b) -replace '-').ToLowerInvariant()
}

function Protect-Path([string]$Path, [string]$Inherit) {
    # Only this account, SYSTEM and administrators (and the service, see Set-ServiceAccess) may read it.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & $Icacls $Path /inheritance:r /grant:r "*${sid}:${Inherit}F" "*S-1-5-18:${Inherit}F" "*S-1-5-32-544:${Inherit}F" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not protect $Path." }
}

function Save-Keys($New) {
    # Protected while still empty, and written only when something changes. Other lines stay.
    if (-not (Test-Path -LiteralPath $EnvPath)) { [IO.File]::WriteAllText($EnvPath, '') }
    Protect-Path $EnvPath ''
    $e = Read-EnvFile $EnvPath
    if ($e['LLAMA_SHARE_ADMIN_TOKEN'] -ceq $New.adminToken -and $e['LLAMA_SHARE_API_KEY'] -ceq $New.apiKey) { return }
    $lines = @([IO.File]::ReadAllLines($EnvPath, $Utf8) | Where-Object { $_ -notmatch '^\s*LLAMA_SHARE_(ADMIN_TOKEN|API_KEY)\s*=' })
    if (-not $lines) { $lines = @('# llama-share secrets. Keep this file private. Restart llama-share after a change.') }
    $lines += "LLAMA_SHARE_ADMIN_TOKEN=$($New.adminToken)", "LLAMA_SHARE_API_KEY=$($New.apiKey)"
    [IO.File]::WriteAllText($EnvPath, (($lines -join "`r`n") + "`r`n"), $Utf8)
}

function Invoke-Manager($Config, [string]$AdminToken, [string]$Method, [string]$Path) {
    $h = $Config.bindAddress; if ($h -eq '0.0.0.0') { $h = '127.0.0.1' }
    $r = [Net.HttpWebRequest]::Create("http://${h}:$($Config.guiPort)$Path")
    $r.Method = $Method; $r.Proxy = $null; $r.Timeout = 5000
    $r.Headers['Authorization'] = "Bearer $AdminToken"
    if ($Method -eq 'POST') { $r.ContentLength = 0 }
    $sr = New-Object IO.StreamReader($r.GetResponse().GetResponseStream(), $Utf8)
    try { return (ConvertFrom-Json $sr.ReadToEnd()) } finally { $sr.Close() }
}

function Get-OwnProcess([string]$Dir = $InstallDir) {
    # Only processes that belong to that install folder.
    $escaped = [regex]::Escape((Join-Path $Dir 'app\manager.ps1'))
    $bin = (Join-Path $Dir 'bin') + '\'
    return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='llama-server.exe'" | Where-Object {
        ($_.Name -eq 'llama-server.exe' -and $_.ExecutablePath -and $_.ExecutablePath.StartsWith($bin, [StringComparison]::OrdinalIgnoreCase)) -or
        ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match "-File `"$escaped`"" -and $_.ProcessId -ne $PID)
    })
}

function Test-Admin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ManagerMutex([string]$Dir) {
    # The manager holds this mutex while it runs (same name as in manager.ps1). Unlike its command
    # line, it can be noticed from a normal terminal even when the manager runs as administrator.
    $hash = [Security.Cryptography.SHA256]::Create().ComputeHash($Utf8.GetBytes($Dir.ToLowerInvariant()))
    $tag = [BitConverter]::ToString($hash, 0, 8) -replace '-'
    foreach ($name in 'LlamaShare', 'LlamaLan') {
        try { [Threading.Mutex]::OpenExisting("Global\$name-$tag").Dispose(); return $true }
        catch [UnauthorizedAccessException] { return $true }   # it exists, but belongs to an elevated process
        catch { }
    }
    return $false
}

function Test-BinInUse([string]$Dir) {
    # Windows refuses to open a program or DLL for writing while a process has it loaded.
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $Dir 'bin'), (Join-Path $Dir 'app') -Recurse -File -ErrorAction SilentlyContinue | Where-Object { '.exe', '.dll' -contains $_.Extension })) {
        try { [IO.File]::Open($f.FullName, 'Open', 'ReadWrite', 'ReadWrite, Delete').Dispose() }
        catch [IO.IOException] { return $true }
        catch { }
    }
    return $false
}

function Test-ServiceActive([string]$Dir) {
    if ((Get-ServiceDir) -ne $Dir) { return $false }
    return ((Get-Service -Name $ServiceName).Status -ne 'Stopped')
}

function Test-Running([string]$Dir) {
    # Get-OwnProcess alone is not enough: without administrator rights Windows hides the path and
    # command line of processes that run as administrator.
    return ((Test-ServiceActive $Dir) -or (Test-ManagerMutex $Dir) -or (Test-BinInUse $Dir) -or [bool]@(Get-OwnProcess $Dir))
}

function Get-StopScript([string]$Dir) {
    # The same choice of processes as Get-OwnProcess, for an elevated window. The manager goes first.
    $manager = '-File "{0}"' -f (Join-Path $Dir 'app\manager.ps1').Replace("'", "''")
    $server = (Join-Path $Dir 'bin\llama-server.exe').Replace("'", "''")
    # A service must be stopped as one, or Windows starts it again.
    $service = ''; if (Test-ServiceActive $Dir) { $service = "Stop-Service -Name '$ServiceName' -Force -ErrorAction SilentlyContinue; " }
    return "${service}Get-CimInstance Win32_Process | Where-Object { (`$_.Name -eq 'powershell.exe' -and ([string]`$_.CommandLine).IndexOf('$manager', [StringComparison]::OrdinalIgnoreCase) -ge 0) -or `$_.ExecutablePath -eq '$server' } | " +
           "Sort-Object Name -Descending | ForEach-Object { Stop-Process -Id `$_.ProcessId -Force -ErrorAction SilentlyContinue }"
}

function Stop-Existing([string]$Dir = $InstallDir) {
    if (-not (Test-Running $Dir)) { return }
    Write-Host '  Stopping the running copy...'
    if (Test-ServiceActive $Dir) { try { Stop-Service -Name $ServiceName -Force -WarningAction SilentlyContinue } catch { } }
    # Asking the manager itself needs no administrator rights, even when it runs as administrator.
    $file = Join-Path $Dir 'data\config.json'
    if (Test-Path -LiteralPath $file) {
        try { [void](Invoke-Manager (ConvertFrom-Json ([IO.File]::ReadAllText($file, $Utf8))) (Read-Keys $Dir).adminToken 'POST' '/api/shutdown') } catch { }
    }
    for ($i = 0; $i -lt 30 -and (Test-Running $Dir); $i++) { Start-Sleep -Milliseconds 500 }
    foreach ($p in @(Get-OwnProcess $Dir)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    if ((Test-Running $Dir) -and -not (Test-Admin)) {
        [void](Invoke-Elevated (Get-StopScript $Dir) 'Stopping the copy that runs as administrator')
        Start-Sleep -Milliseconds 500
    }
    if (Test-Running $Dir) { throw "Files in $(Join-Path $Dir 'bin') are still in use, or the manager is still running. Close every program that uses that folder, or restart the machine, and run this again." }
}

function Invoke-Elevated([string]$Script, [string]$What) {
    # Runs only this small piece with administrator rights.
    $wrapped = "`$ErrorActionPreference='Stop'; try { $Script; exit 0 } catch { Write-Host `$_; Start-Sleep 8; exit 1 }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapped))
    try {
        $o = @{ FilePath = $PowerShell; ArgumentList = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"; Wait = $true; PassThru = $true }
        if (Test-Admin) { $o.NoNewWindow = $true } else { Write-Host "  $What needs administrator rights. Windows will ask."; $o.Verb = 'RunAs' }
        $p = Start-Process @o
        if ($p.ExitCode -eq 0) { return $true }
    } catch { }
    Write-Warning "$What was not done. To do it later, run this in PowerShell as administrator:"
    Write-Host "  $Script"
    return $false
}

function Get-FirewallScript([int[]]$Ports) {
    # Any profile, because home networks are often marked Public; only the local subnet may connect.
    return "Remove-NetFirewallRule -Name '$RuleName' -ErrorAction SilentlyContinue; " +
           "New-NetFirewallRule -Name '$RuleName' -DisplayName 'llama-share (local subnet only)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $($Ports -join ',') -RemoteAddress LocalSubnet -Profile Any | Out-Null"
}

function Get-TaskScript {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Replace("'", "''")
    $a = $ManagerArgs.Replace("'", "''")
    return "`$a = New-ScheduledTaskAction -Execute '$PowerShell' -Argument '$a'; `$t = New-ScheduledTaskTrigger -AtStartup; " +
           "`$p = New-ScheduledTaskPrincipal -UserId '$user' -LogonType S4U -RunLevel Limited; " +
           "`$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1); " +
           "Register-ScheduledTask -TaskName '$TaskName' -Action `$a -Trigger `$t -Principal `$p -Settings `$s -Force | Out-Null"
}

function Get-ServiceSid {
    # Windows derives the SID of NT SERVICE\<name> from the name.
    $hash = [Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::Unicode.GetBytes($ServiceName.ToUpperInvariant()))
    return 'S-1-5-80-' + (@(0..4 | ForEach-Object { [BitConverter]::ToUInt32($hash, 4 * $_) }) -join '-')
}

function Set-ServiceAccess($Config, [switch]$Remove) {
    # The service runs as NT SERVICE\LlamaShare, which has no access to your folders by itself.
    $sid = Get-ServiceSid
    $access = @(@($InstallDir, '(OI)(CI)RX'), @($DataDir, '(OI)(CI)F'), @($EnvPath, 'R'), @($Config.modelsDir, '(OI)(CI)M'))
    foreach ($m in @($Config.models)) {
        foreach ($f in $m.path, $m.mmproj) {
            if ($f -and -not $f.StartsWith($Config.modelsDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $access += , @(($f -replace '-00001-of-(\d{5}\.gguf)$', '-*-of-$1'), 'R') }
        }
    }
    $failed = @()
    foreach ($a in $access) {
        if (-not (Test-Path -Path ($a[0] -replace '([\[\]`])', '`$1'))) { continue }
        if ($Remove) { & $Icacls $a[0] /remove "*$sid" | Out-Null; continue }
        & $Icacls $a[0] /grant:r "*${sid}:$($a[1])" | Out-Null
        if ($LASTEXITCODE -ne 0) { $failed += "& '$Icacls' '$($a[0].Replace("'", "''"))' /grant:r '*${sid}:$($a[1])'; if (`$LASTEXITCODE) { throw 'icacls failed' }" }
    }
    if ($failed) { [void](Invoke-Elevated ($failed -join '; ') 'Giving the service access to the models') }
}

function Build-Service {
    $csc = @('Framework64', 'FrameworkArm64', 'Framework' | ForEach-Object { Join-Path $env:SystemRoot "Microsoft.NET\$_\v4.0.30319\csc.exe" } | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $csc) { throw 'The .NET Framework 4 compiler (csc.exe) was not found; it is needed to install the service.' }
    $out = @(& $csc[0] /nologo /target:exe "/out:$ServiceExe" '/reference:System.ServiceProcess.dll' (Join-Path $AppDir 'service.cs'))
    if ($LASTEXITCODE -ne 0) { throw "Could not build the service program: $($out -join ' ')" }
}

function Get-ServiceScript {
    # New-Service would run it as LocalSystem. Your account can change these programs, so the service
    # gets its own account without special privileges, and is removed again if that fails.
    # The last entry of the access list lets your account start and stop the service.
    $path = ('"{0}" "{1}"' -f $ServiceExe, $InstallDir).Replace("'", "''")
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $sddl = "D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)(A;;CCLCSWRPWPLOCRRC;;;$me)"
    $a = $ManagerArgs.Replace("'", "''")
    return "`$n = '$ServiceName'; `$new = -not (Get-Service `$n -ErrorAction SilentlyContinue); " +
           "if (`$new) { New-Service `$n -BinaryPathName '$path' -DisplayName 'llama-share' -StartupType Manual | Out-Null }; " +
           "function sc1 { sc.exe @args | Out-Null; if (`$LASTEXITCODE) { throw `"sc.exe `$args failed (`$LASTEXITCODE)`" } }; " +
           "try { sc1 config `$n obj= `"NT SERVICE\`$n`" start= delayed-auto; sc1 privs `$n SeChangeNotifyPrivilege; " +
           "sc1 failure `$n reset= 86400 actions= restart/60000; sc1 sdset `$n '$sddl' } " +
           "catch { if (`$new) { sc.exe delete `$n | Out-Null }; throw }; " +
           "Get-ScheduledTask '$TaskName' -ErrorAction SilentlyContinue | Where-Object { `$_.Actions[0].Arguments -eq '$a' } | Unregister-ScheduledTask -Confirm:`$false"
}

function Start-Manager {
    # From an administrator terminal the manager would inherit those rights. It does not need them,
    # and a normal terminal could not stop it later. A one-time task starts it with normal rights.
    if (Test-Admin) {
        $once = "$TaskName-start-$PID"
        try {
            $a = New-ScheduledTaskAction -Execute $PowerShell -Argument $ManagerArgs -WorkingDirectory $InstallDir
            $p = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
            $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
            [void](Register-ScheduledTask -TaskName $once -Action $a -Principal $p -Settings $s -Force)
            Start-ScheduledTask -TaskName $once
            for ($i = 0; $i -lt 20 -and -not (Test-ManagerMutex $InstallDir); $i++) { Start-Sleep -Milliseconds 500 }
        } catch { }
        # Removing the task does not stop what it started.
        Unregister-ScheduledTask -TaskName $once -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-ManagerMutex $InstallDir) { return }
        Write-Host '  Could not start with normal rights; starting as administrator instead.'
    }
    Start-Process -FilePath $PowerShell -ArgumentList $ManagerArgs -WorkingDirectory $InstallDir -WindowStyle Hidden
}

function Test-Registered([string]$What) {
    if ($What -eq 'rule') { return [bool](Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue) }
    return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)
}

function New-StartupShortcut([string]$Path) {
    $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($Path)
    $lnk.TargetPath = $PowerShell; $lnk.Arguments = $ManagerArgs; $lnk.WorkingDirectory = $InstallDir; $lnk.WindowStyle = 7
    $lnk.Save()
}

function Remove-StartupShortcut {
    if (-not (Test-Path -LiteralPath $Shortcut)) { return }
    # Leave it alone when it belongs to a copy in another folder.
    if ((New-Object -ComObject WScript.Shell).CreateShortcut($Shortcut).Arguments -eq $ManagerArgs) { Remove-Item -LiteralPath $Shortcut -Force }
}

function Test-FolderName([string]$Path) { return ($Path -match '^[A-Za-z]:\\[^;#*?"<>|]+$') }

function Get-LlamaVersion([string]$Dir) {
    # Returns the version line when this llama-server can run several models (router mode), else $null.
    $exe = Join-Path $Dir 'llama-server.exe'
    try {
        $version = @(cmd /c "`"$exe`" --version 2>&1")
        if ($LASTEXITCODE -ne 0) { return $null }
        if (-not (@(cmd /c "`"$exe`" --help 2>&1") -match '--models-preset')) { return $null }
    } catch { return $null }
    return "$($version -match 'version' | Select-Object -First 1)".Trim()
}

function Find-LlamaCpp([string]$Previous) {
    $dirs = @($Previous)
    foreach ($c in @(Get-Command llama-server.exe -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $item = Get-Item -LiteralPath $c.Source -ErrorAction SilentlyContinue
        # winget puts a link on PATH; the DLLs are next to the file it points to.
        $real = if ($item -and $item.LinkType -and $item.Target) { @($item.Target)[0] } else { $c.Source }
        $dirs += Split-Path -Parent $real
    }
    $dirs += 'C:\llama.cpp', (Join-Path $env:ProgramFiles 'llama.cpp'), (Join-Path $env:USERPROFILE 'llama.cpp'),
             (Join-Path $env:USERPROFILE 'scoop\apps\llama.cpp\current')
    $winget = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    $dirs += @(Get-ChildItem -Path $winget -Directory -Filter 'ggml.llamacpp*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $seen = @{}
    foreach ($d in $dirs) {
        if (-not $d) { continue }
        $d = $d.TrimEnd('\')
        # Skip our own copy, package-manager shims, and the private copies inside Ollama and Docker.
        if ($seen[$d] -or $d -eq $BinDir -or $d -match '\\(shims|Ollama|\.docker)(\\|$)') { continue }
        $seen[$d] = $true
        if (-not (Test-Path -LiteralPath (Join-Path $d 'llama-server.exe'))) { continue }
        $v = Get-LlamaVersion $d
        if ($v) { [pscustomobject]@{ Dir = $d; Version = $v } }
        else { Write-Host "  Found $d, but it does not run or is too old to serve several models." }
    }
}

function Find-NewModels([string]$Dir, $Known) {
    $paths = @{}; $names = @{}
    foreach ($m in @($Known)) {
        $paths["$($m.path)"] = $true; $names["$($m.id)"] = $true
        foreach ($a in "$($m.aliases)".Split(',')) { $names[$a] = $true }
    }
    $all = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter '*.gguf' -ErrorAction SilentlyContinue)
    foreach ($f in $all) {
        # Projectors, draft models and the later parts of a split model are not models of their own.
        if ($f.Name -match 'mmproj|^(mtp|dspark|dflash)-') { continue }
        if ($f.Name -match '-(\d{5})-of-\d{5}\.gguf$' -and $Matches[1] -ne '00001') { continue }
        if ($paths[$f.FullName] -or $f.FullName -match '[;#]') { continue }
        try {
            $s = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
            try { $b = New-Object byte[] 4; $n = $s.Read($b, 0, 4) } finally { $s.Close() }
        } catch { continue }
        if ($n -ne 4 -or [Text.Encoding]::ASCII.GetString($b) -cne 'GGUF') { continue }
        $base = ($f.BaseName -replace '-00001-of-\d{5}$', '' -replace '[^A-Za-z0-9._-]+', '-').Trim('-', '.', '_')
        if (-not $base -or $base -eq 'default') { $base = 'model' }
        if ($base.Length -gt 80) { $base = $base.Substring(0, 80) }
        $id = $base; $i = 2
        while ($names[$id]) { $id = "$base-$i"; $i++ }
        $names[$id] = $true
        # A projector belongs to a model only when the folder holds exactly one of each.
        $beside = @($all | Where-Object { $_.DirectoryName -eq $f.DirectoryName })
        $projectors = @($beside | Where-Object { $_.Name -match 'mmproj' })
        $mm = ''
        if ($projectors.Count -eq 1 -and @($beside | Where-Object { $_.Name -notmatch 'mmproj' }).Count -eq 1) { $mm = $projectors[0].FullName }
        [pscustomobject]@{ id = $id; path = $f.FullName; mmproj = $mm; aliases = ''; enabled = $true; source = 'local'; settings = @{} }
    }
}

# ---------------------------------------------------------------------------
# Upgrade from the old name. The project used to be called LlamaLan.
# ---------------------------------------------------------------------------
$OldDir = ''
$legacyDir = Join-Path $env:LOCALAPPDATA 'LlamaLan'
if (-not $dirGiven -and -not (Test-Path -LiteralPath $ConfigPath) -and
    (Test-Path -LiteralPath (Join-Path $legacyDir 'data\config.json'))) { $OldDir = $legacyDir }
elseif (Test-Path -LiteralPath (Join-Path $InstallDir 'Start-LlamaLan.cmd')) { $OldDir = $InstallDir }

function Convert-OldPath([string]$Path) {
    if ($OldDir -and $Path.StartsWith($OldDir + '\', [StringComparison]::OrdinalIgnoreCase)) { return $InstallDir + $Path.Substring($OldDir.Length) }
    return $Path
}

function Move-OldInstall {
    # Settings, keys and downloaded models carry over, so clients keep working.
    Write-Host "  Upgrading the LlamaLan install in $OldDir"
    Stop-Existing $OldDir
    [void][IO.Directory]::CreateDirectory($InstallDir)
    if ($OldDir -ne $InstallDir) {
        foreach ($name in 'data', 'models') {
            $from = Join-Path $OldDir $name; $to = Join-Path $InstallDir $name
            if (-not (Test-Path -LiteralPath $from)) { continue }
            if ((Test-Path -LiteralPath $to) -and -not (Get-ChildItem -LiteralPath $to -Force)) { Remove-Item -LiteralPath $to -Force }
            if (Test-Path -LiteralPath $to) { throw "Both $from and $to exist. Move one of them away and run this again." }
            Move-Item -LiteralPath $from -Destination $to
        }
        $c = Get-LocalConfig
        $c.modelsDir = Convert-OldPath $c.modelsDir
        foreach ($m in @($c.models)) { $m.path = Convert-OldPath $m.path; if ($m.mmproj) { $m.mmproj = Convert-OldPath $m.mmproj } }
        [IO.File]::WriteAllText($ConfigPath, (ConvertTo-Json -InputObject $c -Depth 8), $Utf8)
        foreach ($name in 'bin', 'app') {
            $d = Join-Path $OldDir $name
            if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
        }
    }
    $cmd = Join-Path $OldDir 'Start-LlamaLan.cmd'
    if (Test-Path -LiteralPath $cmd) { Remove-Item -LiteralPath $cmd -Force }
    if (-not (Get-ChildItem -LiteralPath $OldDir -Force)) { Remove-Item -LiteralPath $OldDir -Force }
    $link = Join-Path ([Environment]::GetFolderPath('Startup')) 'LlamaLan.lnk'
    if (Test-Path -LiteralPath $link) {
        $target = (New-Object -ComObject WScript.Shell).CreateShortcut($link).Arguments
        if ($target.IndexOf((Join-Path $OldDir 'app\manager.ps1'), [StringComparison]::OrdinalIgnoreCase) -ge 0) { Remove-Item -LiteralPath $link -Force }
    }
}

# ---------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------
if ($Uninstall) {
    if ($OldDir) { throw 'This is still a LlamaLan install. Run this once without -Uninstall to upgrade it, then uninstall.' }
    if (-not (Get-LocalConfig)) { throw "There is no llama-share installation in $InstallDir." }
    Stop-Existing
    Remove-StartupShortcut
    $undo = @()
    if ($serviceDir -eq $InstallDir) {
        Set-ServiceAccess (Get-LocalConfig) -Remove
        $undo += "sc.exe delete $ServiceName | Out-Null; if (`$LASTEXITCODE) { throw 'Could not delete the service' }"
    }
    if (-not $NoFirewall -and (Test-Registered 'rule')) { $undo += "Remove-NetFirewallRule -Name '$RuleName'" }
    if (Test-Registered 'task') { $undo += "Unregister-ScheduledTask -TaskName '$TaskName' -Confirm:`$false" }
    if ($undo) { [void](Invoke-Elevated ($undo -join '; ') 'Removing the service, firewall rule or startup task') }
    foreach ($d in $BinDir, $AppDir) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
    if (Test-Path -LiteralPath $StartCmd) { Remove-Item -LiteralPath $StartCmd -Force }
    $note = " Settings, keys (.env) and models are still in $InstallDir; run this again with -Uninstall -RemoveData to delete them."
    if ($RemoveData) {
        $note = ''
        Remove-Item -LiteralPath $DataDir -Recurse -Force
        if (Test-Path -LiteralPath $EnvPath) { Remove-Item -LiteralPath $EnvPath -Force }
        # Only the default models folder is ours to delete; a folder you chose may hold other files.
        $own = Join-Path $InstallDir 'models'
        if (Test-Path -LiteralPath $own) { Remove-Item -LiteralPath $own -Recurse -Force }
        if (-not (Get-ChildItem -LiteralPath $InstallDir -Force)) { Remove-Item -LiteralPath $InstallDir -Force }
    }
    if ([Environment]::GetEnvironmentVariable('LLAMA_CACHE', 'Machine')) { $note += ' The LLAMA_CACHE environment variable was left in place.' }
    Write-Host "llama-share was removed.$note" -ForegroundColor Green
    if (Test-ClosingWindow) { [void](Read-Host 'Press Enter to close this window') }
    return
}

# ---------------------------------------------------------------------------
# 1. Which llama.cpp and which models folder
# ---------------------------------------------------------------------------
$source = Join-Path $PSScriptRoot 'app'
$client = Join-Path $PSScriptRoot 'client\llama_share_client.py'
foreach ($f in (Join-Path $source 'manager.ps1'), (Join-Path $source 'service.cs'), (Join-Path $source 'web\index.html'), $client) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Missing $f. Copy the whole llama-share folder, not only this script." }
}
if ($AppDir -eq $source) { throw "$InstallDir holds the installer itself. Choose another install folder." }
$old = Get-LocalConfig
if ($OldDir -and $OldDir -ne $InstallDir) {
    # Not moved yet: that happens after the new programs are in place.
    $old = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $OldDir 'data\config.json'), $Utf8))
    $old.modelsDir = Convert-OldPath $old.modelsDir
    foreach ($m in @($old.models)) { $m.path = Convert-OldPath $m.path }
}
if ($old) {
    # An update keeps what was chosen before unless it is given again.
    if (-not $PSBoundParameters.ContainsKey('Port'))        { $Port = $old.port }
    if (-not $PSBoundParameters.ContainsKey('GuiPort'))     { $GuiPort = $old.guiPort }
    if (-not $PSBoundParameters.ContainsKey('BindAddress')) { $BindAddress = $old.bindAddress }
    if (-not $PSBoundParameters.ContainsKey('Backend') -and $old.backend) { $Backend = $old.backend }
}
if ($Port -eq $GuiPort) { throw 'The server and the GUI need two different ports.' }
if ($InstallDir -match '[;#]') { throw 'llama.cpp cannot handle ; or # in these folder names.' }
if ($LlamaDir -and $Download) { throw 'Give -LlamaDir or -Download, not both.' }

Write-Step 'Looking for an existing llama.cpp'
$previous = if ($old) { "$($old.llamaDir)" } else { '' }
if ($LlamaDir) {
    $LlamaDir = Get-FullPath $LlamaDir
    if (-not (Test-Path -LiteralPath (Join-Path $LlamaDir 'llama-server.exe'))) { throw "There is no llama-server.exe in $LlamaDir." }
    if ($LlamaDir -eq $BinDir) { throw "$BinDir is this installer's own copy. Use -Download to update it." }
    if (-not (Get-LlamaVersion $LlamaDir)) { throw "The llama-server in $LlamaDir does not run or is too old to serve several models. Use -Download." }
} else {
    $found = @(Find-LlamaCpp $previous)
    if ($old -and -not $previous) { Write-Host "  This installer's own copy: build $($old.build)" }
    if (-not $found) { Write-Host '  No other llama.cpp found.' }
    for ($i = 0; $i -lt $found.Count; $i++) { Write-Host "  [$($i + 1)] $($found[$i].Dir)  ($($found[$i].Version))" }
    if ($found -and -not $Download) {
        Write-Host '  [D] Download the latest official build'
        # An update repeats the earlier choice; a first install prefers what is already there.
        $default = '1'
        if ($old -and (-not $previous -or $found[0].Dir -ne $previous)) { $default = 'D' }
        do { $pick = Read-Answer '  Which llama.cpp should be used?' $default }
        until ($pick -eq 'D' -or ($pick -match '^\d{1,3}$' -and [int]$pick -ge 1 -and [int]$pick -le $found.Count))
        if ($pick -ne 'D') { $LlamaDir = $found[[int]$pick - 1].Dir }
    }
}
if ($LlamaDir) { Write-Host "  Using $LlamaDir" }

Write-Step 'Models folder'
if (-not $ModelsDir) {
    $default = Join-Path $InstallDir 'models'
    $candidates = @($(if ($old) { $old.modelsDir }),
        [Environment]::GetEnvironmentVariable('LLAMA_CACHE', 'User'),
        [Environment]::GetEnvironmentVariable('LLAMA_CACHE', 'Machine'))
    foreach ($c in $candidates) { if ($c -and (Test-FolderName $c)) { $default = $c; break } }
    Write-Host '  Where are your models, or where should they be downloaded to?'
    do {
        $ModelsDir = Read-Answer '  Models folder' $default
        $ok = Test-FolderName $ModelsDir
        if (-not $ok) { Write-Host '  Give a full path on a local or mapped drive, such as D:\models, without ; or #.' }
    } until ($ok)
}
$ModelsDir = Get-FullPath $ModelsDir
if (-not (Test-FolderName $ModelsDir)) { throw 'The models folder must be a folder on a local or mapped drive, without ; or # in its name.' }
if ($AutoStart -eq 'Service' -and (New-Object IO.DriveInfo($ModelsDir.Substring(0, 3))).DriveType -eq 'Network') { throw 'A service cannot use a mapped network drive. Choose a models folder on a local drive.' }
[void][IO.Directory]::CreateDirectory($ModelsDir)
Write-Host "  $ModelsDir"
$newModels = @(Find-NewModels $ModelsDir $(if ($old) { $old.models }))
if ($newModels) {
    Write-Host "  Models in this folder that are not in the list yet:"
    foreach ($m in $newModels) { Write-Host "    $($m.path)" }
    # On an update with the same folder they may have been removed on purpose.
    $default = 'Y'; if ($old -and $old.modelsDir -eq $ModelsDir) { $default = 'N' }
    if ((Read-Answer '  Add them to the list? (Y/N)' $default) -notmatch '^y') { $newModels = @() }
}

Write-Step 'Security'
if (-not $Security) {
    Write-Host '  Secure:     the web admin panel needs an admin token, and the API needs an API key.'
    Write-Host '  Not secure: no token or key. Anyone who can reach this machine can use the models, change'
    Write-Host '              settings, download and delete models, and stop the server.'
    # An update repeats the earlier choice; installs from before this question were secure.
    $default = 'Y'; if ($old -and $old.secure -eq $false) { $default = 'N' }
    do { $pick = Read-Answer '  Run llama-share securely? (Y/N)' $default } until ($pick -match '^(y|yes|n|no)$')
    $Security = if ($pick -match '^y') { 'On' } else { 'Off' }
}
$secure = $Security -eq 'On'
if ($secure) { Write-Host '  Secure: admin token and API key are required.' }
else { Write-Host '  Not secure: no admin token or API key is required.' -ForegroundColor Yellow }

# Created once, then kept in .env. Only an explicit answer replaces them.
$secrets = Read-Keys $(if ($OldDir) { $OldDir } else { $InstallDir })
$newKeys = $false
if ($secrets.adminToken -or $secrets.apiKey) {
    Write-Step 'Admin token and API key'
    if (-not $Keys) {
        Write-Host '  They exist from an earlier run. With new ones, every program that uses the API key and every'
        Write-Host '  saved GUI link needs the new values.'
        do { $pick = Read-Answer '  Reuse the existing keys, or generate new ones? (R = reuse, N = new)' 'R' } until ($pick -match '^(r|reuse|n|new)$')
        $Keys = if ($pick -match '^r') { 'Reuse' } else { 'Regenerate' }
    }
    $newKeys = $Keys -eq 'Regenerate'
    if ($newKeys) { Write-Host '  New keys will be generated.' } else { Write-Host '  Reusing the existing keys.' }
}

if (-not $LlamaDir) {
Write-Step 'Choosing a llama.cpp build'
$arch = 'x64'
if ((Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture -eq 12) { $arch = 'arm64' }
if ($Backend -eq 'auto') {
    $gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name })
    Write-Host "  Graphics: $($gpus -join ', ')"
    $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    $driver = 0
    if ($smi) {
        # stderr is dropped inside cmd: PowerShell 5.1 would turn it into errors.
        $line = @(cmd /c "`"$($smi.Source)`" --query-gpu=driver_version --format=csv,noheader 2>nul")[0]
        if ("$line" -match '^(\d+)\.') { $driver = [int]$Matches[1] }
    }
    if ($driver -ge 580) { $Backend = 'cuda13' }
    elseif ($driver -ge 528 -and $arch -eq 'x64') { $Backend = 'cuda12' }
    elseif ($gpus -match 'NVIDIA|AMD|Radeon|Intel|Adreno') { $Backend = 'vulkan' }
    else { $Backend = 'cpu' }
}
Write-Host "  Build type: $Backend ($arch)"

$api = 'https://api.github.com/repos/ggml-org/llama.cpp/releases'
$gh = @{ 'User-Agent' = 'llama-share-installer' }
if (-not $Tag) {
    # The stable release only holds a text file that names the build with the binaries.
    $latest = Invoke-RestMethod -Uri "$api/latest" -Headers $gh
    $pointer = $latest.assets | Where-Object { $_.name -eq 'nightly-tag.txt' } | Select-Object -First 1
    if ($pointer) {
        $raw = (Invoke-WebRequest -Uri $pointer.browser_download_url -Headers $gh -UseBasicParsing).Content
        if ($raw -is [byte[]]) { $raw = [Text.Encoding]::ASCII.GetString($raw) }
        $found = $raw.Trim()
    } else { $found = $latest.tag_name }
    if ($found -notmatch '^b\d+$') { throw "Unexpected build name '$found'. Pass one yourself with -Tag bNNNNN." }
    $Tag = $found
}
$release = Invoke-RestMethod -Uri "$api/tags/$Tag" -Headers $gh
$pattern = @{ cuda13 = 'cuda-13\.\d+'; cuda12 = 'cuda-12\.\d+'; vulkan = 'vulkan'; rocm = 'rocm-[\d.]+'; sycl = 'sycl'; cpu = 'cpu' }[$Backend]
$assets = @($release.assets | Where-Object { $_.name -match "^llama-$Tag-bin-win-$pattern-$arch\.zip$" } | Select-Object -First 1)
if (-not $assets) {
    $have = @($release.assets | Where-Object { $_.name -match "bin-win.*$arch" } | ForEach-Object { $_.name }) -join "`n  "
    throw "Build $Tag has no $Backend download for $arch. It has:`n  $have"
}
if ($Backend -like 'cuda*') {
    $rt = @($release.assets | Where-Object { $_.name -match "^cudart-llama-bin-win-$pattern-$arch\.zip$" } | Select-Object -First 1)
    if (-not $rt) { throw "Build $Tag has no matching CUDA runtime download." }
    $assets += $rt
}
}

# ---------------------------------------------------------------------------
# 2. Download, check, unpack
# ---------------------------------------------------------------------------
$need = 0; foreach ($a in $assets) { $need += $a.size }
$free = (New-Object IO.DriveInfo([IO.Path]::GetPathRoot($InstallDir))).AvailableFreeSpace
if ($need * 4 -gt $free) { throw "Not enough free space for $InstallDir." }
[void][IO.Directory]::CreateDirectory($InstallDir)
$staging = Join-Path $InstallDir 'bin.new'
$tmp = Join-Path $InstallDir 'download.tmp'
foreach ($d in $staging, $tmp) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }; [void][IO.Directory]::CreateDirectory($d) }

if ($LlamaDir) { Write-Step 'Copying llama.cpp' } else { Write-Step "Downloading llama.cpp $Tag" }
try {
    if ($LlamaDir) {
        # A copy, so the original stays untouched. Running the installer again copies it again.
        Get-ChildItem -LiteralPath $LlamaDir -File | Where-Object { $_.Name -like 'llama*.exe' -or $_.Extension -eq '.dll' } |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $staging }
    } else { foreach ($a in $assets) {
        Write-Host "  $($a.name) ($([Math]::Round($a.size / 1MB)) MB)"
        $zip = Join-Path $tmp $a.name
        Invoke-WebRequest -Uri $a.browser_download_url -OutFile $zip -Headers $gh -UseBasicParsing
        if ("$($a.digest)" -notmatch '^sha256:([0-9a-fA-F]{64})$') { throw "GitHub gives no checksum for $($a.name)." }
        $want = $Matches[1]
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $want) { throw "The checksum of $($a.name) does not match. Nothing was installed." }
        Write-Host '  Checksum OK'
        Expand-Archive -LiteralPath $zip -DestinationPath $staging -Force
        Remove-Item -LiteralPath $zip -Force
    } }
    $exe = Join-Path $staging 'llama-server.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'There is no llama-server.exe in what was installed.' }
    $version = @(cmd /c "`"$exe`" --version 2>&1")
    if ($LASTEXITCODE -ne 0) { throw "llama-server does not start on this machine (code $LASTEXITCODE). Try -Backend cpu, or install the Microsoft Visual C++ Redistributable." }
    Write-Host "  $($version -match 'version' | Select-Object -First 1)"
    foreach ($l in @(cmd /c "`"$exe`" --list-devices 2>nul")) { if ("$l".Trim()) { Write-Host "  $l" } }

    if ($OldDir) { Move-OldInstall }
    Stop-Existing
    # Renaming works for the whole folder or not at all, so a failure never leaves half of the old build.
    $oldBin = Join-Path $InstallDir 'bin.old'
    if (Test-Path -LiteralPath $oldBin) { Remove-Item -LiteralPath $oldBin -Recurse -Force }
    if (Test-Path -LiteralPath $BinDir) { [IO.Directory]::Move($BinDir, $oldBin) }
    try { [IO.Directory]::Move($staging, $BinDir) }
    catch {
        if (Test-Path -LiteralPath $oldBin) { [IO.Directory]::Move($oldBin, $BinDir) }
        throw
    }
    if (Test-Path -LiteralPath $oldBin) { Remove-Item -LiteralPath $oldBin -Recurse -Force -ErrorAction SilentlyContinue }
} finally {
    foreach ($d in $staging, $tmp) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue } }
}

# ---------------------------------------------------------------------------
# 3. Manager and configuration
# ---------------------------------------------------------------------------
Write-Step 'Installing the manager'
if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force }
Copy-Item -LiteralPath $source -Destination $AppDir -Recurse
Copy-Item -LiteralPath $client -Destination $AppDir
$startLine = "start `"`" /min `"$PowerShell`" $($ManagerArgs.Replace('%', '%%'))"
if ($AutoStart -eq 'Service') { Build-Service; $startLine = "net start $ServiceName || pause" }
[IO.File]::WriteAllText($StartCmd, "@echo off`r`n$startLine`r`n", [Text.Encoding]::Default)

[void][IO.Directory]::CreateDirectory($DataDir)
Protect-Path $DataDir '(OI)(CI)'   # it may hold a Hugging Face token
# The keys stay in .env without security too, so turning it on again brings the same ones back.
foreach ($k in 'adminToken', 'apiKey') { if ($newKeys -or -not $secrets[$k]) { $secrets[$k] = New-Secret } }
Save-Keys $secrets
Write-Host "  The admin token and API key are in $EnvPath"
$config = Get-LocalConfig   # read again: the manager was running until a moment ago
if (-not $config) {
    $config = [pscustomobject]@{ modelsMax = 4; memoryMargin = 0; hfToken = ''; allowedHosts = @(); models = @() }
}
$build = $Tag; $usedBackend = $Backend
if ($LlamaDir) { $build = 'existing'; $usedBackend = '' }
$values = @{ secure = $secure; bindAddress = $BindAddress; port = $Port; guiPort = $GuiPort; modelsDir = $ModelsDir; build = $build; backend = $usedBackend; llamaDir = "$LlamaDir" }
foreach ($k in $values.Keys) { $config | Add-Member -NotePropertyName $k -NotePropertyValue $values[$k] -Force }
if ($newModels) { $config.models = @(@($config.models) + $newModels | Where-Object { $_ }) }
Save-LocalConfig $config

# ---------------------------------------------------------------------------
# 4. System-wide models folder, firewall and autostart
# ---------------------------------------------------------------------------
if (-not $NoEnvironment) {
    Write-Step 'Saving the models folder system-wide (LLAMA_CACHE)'
    # The account's own value wins over the machine's, so both are set.
    [Environment]::SetEnvironmentVariable('LLAMA_CACHE', $ModelsDir, 'User')
    $env:LLAMA_CACHE = $ModelsDir
    if ([Environment]::GetEnvironmentVariable('LLAMA_CACHE', 'Machine') -eq $ModelsDir) { Write-Host '  Already set.' }
    else {
        $set = "[Environment]::SetEnvironmentVariable('LLAMA_CACHE', '$($ModelsDir.Replace("'", "''"))', 'Machine')"
        if (Invoke-Elevated $set 'Setting LLAMA_CACHE for all users') { Write-Host '  Set for all users. Terminals that are already open need to be reopened.' }
        else { Write-Host '  It is set for your account only.' }
    }
}
if ($OldDir -and (Get-ScheduledTask -TaskName 'LlamaLan' -ErrorAction SilentlyContinue)) {
    if (-not $PSBoundParameters.ContainsKey('AutoStart') -and $AutoStart -ne 'Service') { $AutoStart = 'Boot' }
    [void](Invoke-Elevated "Unregister-ScheduledTask -TaskName 'LlamaLan' -Confirm:`$false" 'Removing the old startup task')
}
if (-not $NoFirewall -and $OldDir -and (Get-NetFirewallRule -Name 'LlamaLan' -ErrorAction SilentlyContinue)) {
    [void](Invoke-Elevated "Remove-NetFirewallRule -Name 'LlamaLan'" 'Removing the old firewall rule')
}
if (-not $NoFirewall -and $BindAddress -ne '127.0.0.1') {
    Write-Step 'Opening the firewall for the local subnet'
    if (Invoke-Elevated (Get-FirewallScript @($Port, $GuiPort)) 'Opening the firewall') { Write-Host "  Ports $Port and $GuiPort are open to the local subnet." }
}
$later = 'It does not start by itself after a restart.'
if ($serviceDir -eq $InstallDir -and $AutoStart -ne 'Service') {
    if (Invoke-Elevated "sc.exe delete $ServiceName | Out-Null; if (`$LASTEXITCODE) { throw 'Could not delete the service' }" 'Removing the service') { Set-ServiceAccess $config -Remove }
}
if ($AutoStart -eq 'Service') {
    Write-Step 'Installing the Windows service'
    if (-not (Invoke-Elevated (Get-ServiceScript) 'Installing the service')) { throw 'The service was not installed, and llama-share is not running. Run the installer again and allow administrator rights, or choose not to install a service.' }
    Set-ServiceAccess $config
    Remove-StartupShortcut
    $later = 'It is the Windows service LlamaShare and starts with Windows.'
    Write-Host "  Service $ServiceName, running from $InstallDir"
} elseif (-not $PSBoundParameters.ContainsKey('AutoStart') -and (Test-Registered 'task')) {
    $later = 'It also starts with Windows.'
    Write-Host '  Keeping the startup task from before.'
} elseif ($AutoStart -eq 'Logon') {
    New-StartupShortcut $Shortcut
    $later = 'It stops when you sign out and starts again when you sign in.'
    Write-Host '  Starts when you sign in.'
} else {
    Remove-StartupShortcut
    if ($AutoStart -eq 'Boot' -and (Invoke-Elevated (Get-TaskScript) 'Creating the startup task')) {
        $later = 'It also starts with Windows.'
        Write-Host '  Starts with Windows.'
    }
}

# ---------------------------------------------------------------------------
# 5. Start
# ---------------------------------------------------------------------------
$state = $null
if (-not $NoStart) {
    Write-Step 'Starting'
    foreach ($p in $Port, $GuiPort) {
        if (Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue) { throw "Port $p is already used by another program. Run the installer again with a different -Port or -GuiPort." }
    }
    if ($AutoStart -eq 'Service') {
        $started = $false; try { Start-Service -Name $ServiceName -WarningAction SilentlyContinue; $started = $true } catch { }
        if (-not $started -and -not (Invoke-Elevated "Start-Service -Name '$ServiceName'" 'Starting the service')) { throw "The service did not start. See $DataDir\service.log and the System log in Event Viewer." }
    } else { Start-Manager }
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 700
        try { $state = Invoke-Manager $config $secrets.adminToken 'GET' '/api/state'; if ($state.server.state -eq 'running') { break } } catch { }
    }
    if (-not $state) { throw "The manager did not start. See manager.log$(if ($AutoStart -eq 'Service') { ' and service.log' }) in $DataDir" }
    if ($state.server.state -ne 'running') { throw "llama-server did not start: $($state.server.error) See $DataDir\llama-server.err.log" }
    Write-Host '  Running.' -ForegroundColor Green
}

$address = $BindAddress
if ($BindAddress -eq '0.0.0.0') {
    $address = $env:COMPUTERNAME
    if ($state -and @($state.server.addresses)) { $address = @($state.server.addresses)[0] }
}
$link = "http://${address}:$GuiPort/"
$linkNote = 'No admin token is needed: anyone who can reach this address controls the server.'
$keyNote = 'not needed (if a program insists on one, type anything)'
if ($secure) {
    $link += "#token=$($secrets.adminToken)"
    $linkNote = 'Anyone with that link controls the server, so keep it private.'
    $keyNote = $secrets.apiKey
}
if ($state) {
    $now = @"
=== llama-share is installed and running ===

It runs in the background without a window. There is nothing else to start, and you can close
this window. $later
  To stop it completely:  "Quit manager" under Server in the GUI
  To start it again:      $StartCmd
"@
} else {
    $now = @"
=== llama-share is installed but not running ===

  To start it:  $StartCmd
$later
"@
}
Write-Host @"

$now

Open the GUI from any computer on your network (Windows, Mac or Linux):
  $link

  $linkNote

For other programs:
  Address (OpenAI style)     http://${address}:$Port/v1
  Address (Anthropic style)  http://${address}:$Port
  API key                    $keyNote

Next: add a model in the GUI, then open "Connect" there to use it next to Claude.
"@
if (Test-ClosingWindow) {
    if ($state) {
        [void](Read-Host "`nPress Enter to open the GUI. This window closes, llama-share keeps running")
        Start-Process $link
    } else { [void](Read-Host "`nPress Enter to close this window") }
}
