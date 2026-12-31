<#
.SYNOPSIS
    llama-share manager: runs llama-server (router mode) and serves the web GUI that controls it.

.DESCRIPTION
    Started by Install-LlamaShare.ps1 (and by its autostart entry). Windows PowerShell 5.1, no modules.

    - Keeps data\config.json (models + per-model settings) and generates data\presets.ini from it.
    - Reads the admin token and API key from .env in the install folder.
    - Runs ONE llama-server in router mode. It starts one child llama-server per model and
      advertises all of them on one port.
    - Serves the GUI and its JSON API. Every /api call needs the admin token,
      unless the installer was told to run without security (secure = false in config.json).

    The network loop is single threaded and never blocks on a client. Long work (downloads,
    test prompts) runs in background runspaces; only this loop changes the configuration.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [string]$StopEvent   # set by the Windows service (service.cs) when it has to stop
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::Expect100Continue = $false
[Net.ServicePointManager]::DefaultConnectionLimit = 32

$InstallDir  = [IO.Path]::GetFullPath($InstallDir)
$DataDir     = Join-Path $InstallDir 'data'
$ConfigPath  = Join-Path $DataDir 'config.json'
$EnvPath     = Join-Path $InstallDir '.env'
$PresetPath  = Join-Path $DataDir 'presets.ini'
$PidPath     = Join-Path $DataDir 'llama-server.pid'
$ManagerLog  = Join-Path $DataDir 'manager.log'
$ServerOut   = Join-Path $DataDir 'llama-server.out.log'
$ServerErr   = Join-Path $DataDir 'llama-server.err.log'
$ServerExe   = Join-Path $InstallDir 'bin\llama-server.exe'
$WebDir      = Join-Path $PSScriptRoot 'web'
$ClientFile  = Join-Path $PSScriptRoot 'llama_share_client.py'
$Utf8        = New-Object Text.UTF8Encoding($false)
$Invariant   = [Globalization.CultureInfo]::InvariantCulture

if ((Test-Path -LiteralPath $ManagerLog) -and (Get-Item -LiteralPath $ManagerLog).Length -gt 1MB) {
    Move-Item -LiteralPath $ManagerLog -Destination "$ManagerLog.old" -Force
}
function Write-Log([string]$Text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Text
    [IO.File]::AppendAllText($ManagerLog, $line + "`r`n", $Utf8)
}

# ---------------------------------------------------------------------------
# Settings a model may have. Only these keys can reach llama-server: flags such as --tools,
# --log-file or --mcp-servers-config would let a GUI user run commands or write files.
# ---------------------------------------------------------------------------
$Schema = @(
    @{ key='ctx-size';          group='Main';     type='int';   min=0;    max=10000000; label='Context length (tokens)'; hint='empty = what the model supports, reduced to fit memory' }
    @{ key='temp';              group='Main';     type='float'; min=0;    max=5;        label='Temperature'; hint='default 0.8' }
    @{ key='n-gpu-layers';      group='Main';     type='text';  pattern='^(auto|all|\d{1,5})$'; label='GPU layers'; hint='auto, all, or a number; 0 = CPU only' }
    @{ key='n-predict';         group='Main';     type='int';   min=-1;   max=10000000; label='Max tokens per answer'; hint='-1 = no limit' }
    @{ key='reasoning';         group='Main';     type='enum';  values=@('auto','on','off'); label='Thinking' }
    @{ key='sleep-idle-seconds';group='Main';     type='int';   min=-1;   max=604800;   label='Free memory after idle (s)'; hint='-1 = never' }
    @{ key='load-on-startup';   group='Main';     type='bool';  label='Load when the server starts' }
    @{ key='top-k';             group='Sampling'; type='int';   min=0;    max=1000000;  label='Top K'; hint='default 40' }
    @{ key='top-p';             group='Sampling'; type='float'; min=0;    max=1;        label='Top P'; hint='default 0.95' }
    @{ key='min-p';             group='Sampling'; type='float'; min=0;    max=1;        label='Min P'; hint='default 0.05' }
    @{ key='repeat-penalty';    group='Sampling'; type='float'; min=0;    max=10;       label='Repeat penalty'; hint='default 1.0' }
    @{ key='presence-penalty';  group='Sampling'; type='float'; min=-10;  max=10;       label='Presence penalty'; hint='default 0' }
    @{ key='frequency-penalty'; group='Sampling'; type='float'; min=-10;  max=10;       label='Frequency penalty'; hint='default 0' }
    @{ key='seed';              group='Sampling'; type='int';   min=-1;   max=2147483647; label='Seed'; hint='-1 = random' }
    @{ key='parallel';          group='Performance'; type='int'; min=-1;  max=256;      label='Parallel requests'; hint='-1 = auto' }
    @{ key='threads';           group='Performance'; type='int'; min=-1;  max=1024;     label='CPU threads'; hint='-1 = auto' }
    @{ key='batch-size';        group='Performance'; type='int'; min=1;   max=65536;    label='Batch size'; hint='default 2048' }
    @{ key='ubatch-size';       group='Performance'; type='int'; min=1;   max=65536;    label='Micro-batch size'; hint='default 512' }
    @{ key='flash-attn';        group='Performance'; type='enum'; values=@('auto','on','off'); label='Flash attention' }
    @{ key='cache-type-k';      group='Performance'; type='enum'; values=@('f32','f16','bf16','q8_0','q5_1','q5_0','q4_1','q4_0'); label='KV cache type K' }
    @{ key='cache-type-v';      group='Performance'; type='enum'; values=@('f32','f16','bf16','q8_0','q5_1','q5_0','q4_1','q4_0'); label='KV cache type V' }
    @{ key='n-cpu-moe';         group='Performance'; type='int'; min=0;   max=10000;    label='MoE layers kept on CPU' }
    @{ key='load-mode';         group='Performance'; type='enum'; values=@('auto','none','mmap','mlock','mmap+mlock','dio'); label='Load mode' }
    @{ key='fit';               group='Performance'; type='enum'; values=@('on','off'); label='Auto-fit to memory' }
    @{ key='device';            group='Performance'; type='text'; pattern='^[A-Za-z0-9,_.-]{1,100}$'; label='Devices'; hint='e.g. CUDA0 or none' }
    @{ key='split-mode';        group='Performance'; type='enum'; values=@('none','layer','row','tensor'); label='Multi-GPU split' }
    @{ key='tensor-split';      group='Performance'; type='text'; pattern='^\d+(\.\d+)?(,\d+(\.\d+)?)*$'; label='Tensor split'; hint='e.g. 3,1' }
    @{ key='main-gpu';          group='Performance'; type='int'; min=0;   max=64;       label='Main GPU' }
    @{ key='context-shift';     group='Performance'; type='bool'; label='Context shift' }
    @{ key='reasoning-budget';  group='Template'; type='int';   min=-1;   max=10000000; label='Thinking token budget'; hint='-1 = no limit' }
    @{ key='chat-template';     group='Template'; type='text';  pattern='^[A-Za-z0-9._-]{1,60}$'; label='Built-in chat template'; hint='e.g. chatml; empty = from the model' }
    @{ key='chat-template-kwargs'; group='Template'; type='json'; label='Template options (JSON)'; hint='{"enable_thinking": false}' }
    @{ key='embedding';         group='Template'; type='bool';  label='Embedding model' }
    @{ key='pooling';           group='Template'; type='enum';  values=@('none','mean','cls','last','rank'); label='Embedding pooling' }
)
$SchemaByKey = @{}
foreach ($s in $Schema) { $SchemaByKey[$s.key] = $s }

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
function Get-Prop($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

function Write-FileAtomic([string]$Path, [string]$Text) {
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, $Text, $Utf8)
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
    else { [IO.File]::Move($tmp, $Path) }
}

function Invoke-Json([string]$Method, [string]$Url, $Body, [string]$Bearer, [int]$TimeoutMs) {
    $r = [Net.HttpWebRequest]::Create($Url)
    $r.Method = $Method
    $r.Timeout = $TimeoutMs; $r.ReadWriteTimeout = $TimeoutMs
    $r.UserAgent = 'llama-share'
    if ($Url.StartsWith("$ServerBase/")) { $r.Proxy = $null }
    if ($Bearer) { $r.Headers['Authorization'] = "Bearer $Bearer" }
    try {
        if ($null -ne $Body) {
            $bytes = $Utf8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10 -Compress))
            $r.ContentType = 'application/json'
            $r.ContentLength = $bytes.Length
            $s = $r.GetRequestStream(); $s.Write($bytes, 0, $bytes.Length); $s.Close()
        }
        $resp = $r.GetResponse()
    } catch {
        $we = $_.Exception
        while ($we -and -not ($we -is [Net.WebException])) { $we = $we.InnerException }
        if ($we -and $we.Response) {
            $sr = New-Object IO.StreamReader($we.Response.GetResponseStream(), $Utf8)
            $text = $sr.ReadToEnd(); $sr.Close()
            $msg = $text
            try { $msg = (ConvertFrom-Json $text).error.message } catch { }
            if (-not $msg) { $msg = $text }
            throw "HTTP $([int]$we.Response.StatusCode): $msg"
        }
        throw
    }
    $sr = New-Object IO.StreamReader($resp.GetResponseStream(), $Utf8)
    try { return (ConvertFrom-Json $sr.ReadToEnd()) } finally { $sr.Close() }
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
function Read-EnvFile([string]$Path) {
    # NAME=value lines. The same function is in Install-LlamaShare.ps1.
    $values = @{}
    if (-not [IO.File]::Exists($Path)) { return $values }
    foreach ($line in [IO.File]::ReadAllLines($Path, $Utf8)) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') { $values[$Matches[1]] = $Matches[2].Trim('"', "'") }
    }
    return $values
}

function Read-Config {
    $keys = Read-EnvFile $EnvPath
    $raw = ConvertFrom-Json ([IO.File]::ReadAllText($ConfigPath, $Utf8))
    $models = New-Object Collections.ArrayList
    foreach ($m in @(Get-Prop $raw 'models' @())) {
        $set = [ordered]@{}
        $rawSet = Get-Prop $m 'settings'
        if ($rawSet) { foreach ($p in $rawSet.PSObject.Properties) { $set[$p.Name] = [string]$p.Value } }
        [void]$models.Add(@{
            id = [string]$m.id; path = [string]$m.path; mmproj = [string](Get-Prop $m 'mmproj' '')
            aliases = [string](Get-Prop $m 'aliases' ''); enabled = [bool](Get-Prop $m 'enabled' $true)
            source = [string](Get-Prop $m 'source' ''); settings = $set
        })
    }
    $secure = [bool](Get-Prop $raw 'secure' $true)   # anything but a plain false keeps the token and key required
    if ($secure -and -not ($keys['LLAMA_SHARE_ADMIN_TOKEN'] -and $keys['LLAMA_SHARE_API_KEY'])) {
        throw "LLAMA_SHARE_ADMIN_TOKEN or LLAMA_SHARE_API_KEY is missing in $EnvPath. Run the installer again."
    }
    return @{
        bindAddress = [string]$raw.bindAddress; port = [int]$raw.port; guiPort = [int]$raw.guiPort
        apiKey = [string]$keys['LLAMA_SHARE_API_KEY']; adminToken = [string]$keys['LLAMA_SHARE_ADMIN_TOKEN']; modelsDir = [string]$raw.modelsDir
        build = [string](Get-Prop $raw 'build' ''); backend = [string](Get-Prop $raw 'backend' '')
        llamaDir = [string](Get-Prop $raw 'llamaDir' '')
        modelsMax = [int](Get-Prop $raw 'modelsMax' 4); memoryMargin = [int](Get-Prop $raw 'memoryMargin' 0)
        secure = $secure
        hfToken = [string](Get-Prop $raw 'hfToken' ''); allowedHosts = @(Get-Prop $raw 'allowedHosts' @())
        models = $models
    }
}

function Save-Config($c) {
    # The keys belong in .env only.
    $copy = $c.Clone(); $copy.Remove('apiKey'); $copy.Remove('adminToken')
    Write-FileAtomic $ConfigPath (ConvertTo-Json -InputObject $copy -Depth 8)
}

function Get-PresetText($c) {
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('; Generated by llama-share from config.json. Edits here are overwritten.')
    [void]$sb.AppendLine('version = 1')
    foreach ($m in $c.models) {
        if (-not $m.enabled) { continue }
        [void]$sb.AppendLine()
        [void]$sb.AppendLine("[$($m.id)]")
        [void]$sb.AppendLine("model = $($m.path)")
        if ($m.mmproj)  { [void]$sb.AppendLine("mmproj = $($m.mmproj)") }
        if ($m.aliases) { [void]$sb.AppendLine("alias = $($m.aliases)") }
        foreach ($k in $m.settings.Keys) { [void]$sb.AppendLine("$k = $($m.settings[$k])") }
    }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# Validation. User mistakes are thrown as "USER: ..." and become HTTP 400.
# ---------------------------------------------------------------------------
function Stop-User([string]$Text) { throw "USER: $Text" }

function Test-ModelName([string]$Name) { return ($Name -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$' -and $Name -ne 'default') }

function ConvertTo-Settings($Raw) {
    $out = [ordered]@{}
    if ($null -eq $Raw) { return $out }
    foreach ($p in $Raw.PSObject.Properties) {
        $def = $SchemaByKey[$p.Name]
        if (-not $def) { Stop-User "Unknown setting '$($p.Name)'." }
        $v = $p.Value
        if ($v -is [bool]) { $v = $v.ToString().ToLowerInvariant() }
        $v = ([Convert]::ToString($v, $Invariant)).Trim()
        if ($v -eq '') { continue }
        if ($v -match '[\r\n;#]') { Stop-User "$($def.label): the characters ; and # and line breaks are not allowed." }
        $ok = $true
        switch ($def.type) {
            'int'   { $ok = $v -match '^-?\d{1,10}$' }
            'float' { $ok = $v -match '^-?\d{1,6}(\.\d{1,8})?$' }
            'bool'  { $ok = @('true', 'false') -ccontains $v }
            'enum'  { $ok = $def.values -ccontains $v }
            'text'  { $ok = $v -match $def.pattern }
            'json'  { try { $ok = ((ConvertFrom-Json $v) -is [Management.Automation.PSCustomObject]) -and $v.StartsWith('{') } catch { $ok = $false } }
        }
        if (-not $ok) { Stop-User "$($def.label): '$v' is not valid." }
        if ($def.type -eq 'int' -or $def.type -eq 'float') {
            $n = [double]::Parse($v, $Invariant)
            if ($n -lt $def.min -or $n -gt $def.max) { Stop-User "$($def.label) must be between $($def.min) and $($def.max)." }
        }
        $out[$p.Name] = $v
    }
    return $out
}

function Assert-LocalPath([string]$Path) {
    # UNC paths would make this machine authenticate to whatever host the path names.
    if ($Path -notmatch '^[A-Za-z]:[\\/]') { Stop-User 'Use a full path on the server, such as D:\models\file.gguf. Network paths (\\host\share) are not accepted; map a drive instead.' }
    return [IO.Path]::GetFullPath($Path)
}

function Resolve-Gguf([string]$Path) {
    $full = Assert-LocalPath $Path.Trim().Trim('"')
    if ([IO.Path]::GetExtension($full) -ne '.gguf') { Stop-User 'The file must end in .gguf.' }
    if ($full -match '[;#\r\n]') { Stop-User 'llama.cpp cannot read paths that contain ; or # from its preset file. Rename the file or folder.' }
    if (-not [IO.File]::Exists($full)) { Stop-User "File not found on the server: $full" }
    $fs = [IO.File]::Open($full, 'Open', 'Read', 'ReadWrite')
    try { $b = New-Object byte[] 4; $n = $fs.Read($b, 0, 4) } finally { $fs.Close() }
    if ($n -ne 4 -or [Text.Encoding]::ASCII.GetString($b) -cne 'GGUF') { Stop-User 'That file is not a GGUF model.' }
    if ($full -match '-(\d{5})-of-\d{5}\.gguf$' -and $Matches[1] -ne '00001') { Stop-User 'This model is split into parts; choose the -00001-of- part.' }
    return $full
}

function Get-ShardPaths([string]$Path) {
    if ($Path -match '^(.*)-00001-of-(\d{5})\.gguf$') {
        $base = $Matches[1]; $count = $Matches[2]
        return @(1..[int]$count | ForEach-Object { '{0}-{1:D5}-of-{2}.gguf' -f $base, $_, $count })
    }
    return @($Path)
}

function Find-Model($c, [string]$Id) {
    foreach ($m in $c.models) { if ($m.id -eq $Id) { return $m } }
    Stop-User "There is no model named '$Id'."
}

function Assert-Config($c) {
    $seen = @{}
    $startup = 0
    foreach ($m in $c.models) {
        if (-not (Test-ModelName $m.id)) { Stop-User "'$($m.id)' is not a valid name. Use letters, digits, dot, dash and underscore." }
        $names = @($m.id)
        if ($m.aliases) { $names += $m.aliases.Split(',') }
        foreach ($n in $names) {
            if (-not (Test-ModelName $n)) { Stop-User "'$n' is not a valid name or alias." }
            if ($seen[$n]) { Stop-User "The name '$n' is used twice." }
            $seen[$n] = $true
        }
        if ($m.enabled -and $m.settings['load-on-startup'] -eq 'true') { $startup++ }
    }
    if ($c.modelsMax -gt 0 -and $startup -gt $c.modelsMax) { Stop-User "$startup models are set to load at startup, but only $($c.modelsMax) may be loaded at once." }
}

function New-ModelId([string]$Path) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Path) -replace '-00001-of-\d{5}$', ''
    $base = ($base -replace '[^A-Za-z0-9._-]+', '-').Trim('-', '.', '_')
    if (-not $base -or $base -eq 'default') { $base = 'model' }
    if ($base.Length -gt 80) { $base = $base.Substring(0, 80) }
    $used = @{}
    foreach ($m in $Config.models) { $used[$m.id] = $true; foreach ($a in $m.aliases.Split(',')) { $used[$a] = $true } }
    $id = $base; $i = 2
    while ($used[$id]) { $id = "$base-$i"; $i++ }
    return $id
}

# ---------------------------------------------------------------------------
# llama-server process
# ---------------------------------------------------------------------------
try { $Config = Read-Config } catch { Write-Log "cannot start: $($_.Exception.Message)"; exit 1 }
$Srv = @{ proc = $null; wanted = $true; error = ''; restarts = 0; startedAt = [DateTime]::MinValue; retryAt = [DateTime]::MinValue
          models = @(); polledAt = [DateTime]::MinValue; ready = $false; live = @{} }
$Jobs = New-Object Collections.ArrayList
$ServerBase = "http://$(if (@('0.0.0.0','::','*') -contains $Config.bindAddress) { '127.0.0.1' } else { $Config.bindAddress }):$($Config.port)"

function Get-LanAddresses {
    $list = @()
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up' -or $nic.NetworkInterfaceType -eq 'Loopback') { continue }
        $props = $nic.GetIPProperties()
        $hasGateway = @($props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0' }).Count -gt 0
        foreach ($a in $props.UnicastAddresses) {
            if ($a.Address.AddressFamily -ne 'InterNetwork') { continue }
            $ip = $a.Address.ToString()
            if ($ip -like '169.254.*') { continue }
            $rank = 2
            if (@('Ethernet', 'Wireless80211', 'GigabitEthernet') -contains [string]$nic.NetworkInterfaceType) { $rank = 1 }
            if ($rank -eq 1 -and $hasGateway) { $rank = 0 }
            $list += [pscustomobject]@{ ip = $ip; rank = $rank }
        }
    }
    return @($list | Sort-Object rank | ForEach-Object { $_.ip })
}

function Get-HostNames { return @($env:COMPUTERNAME.ToLowerInvariant(), ($env:COMPUTERNAME.ToLowerInvariant() + '.local')) + @($Config.allowedHosts) }

function Stop-LeftoverServer {
    # A previous manager that was killed can leave its llama-server behind.
    if (-not (Test-Path -LiteralPath $PidPath)) { return }
    try {
        $old = Get-Process -Id ([int][IO.File]::ReadAllText($PidPath)) -ErrorAction Stop
        if ($old.Path -eq $ServerExe) { $old.Kill(); [void]$old.WaitForExit(10000); Write-Log "stopped leftover llama-server pid $($old.Id)" }
    } catch { }
    Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue
}

function Start-Llama {
    if ($Srv.proc -and -not $Srv.proc.HasExited) { return }
    Write-FileAtomic $PresetPath (Get-PresetText $Config)
    foreach ($f in $ServerOut, $ServerErr) { if (Test-Path -LiteralPath $f) { Move-Item -LiteralPath $f -Destination "$f.old" -Force -ErrorAction SilentlyContinue } }

    # Only pages served by this llama-server may call it from a browser.
    $origins = @(@('localhost', '127.0.0.1') + @(Get-LanAddresses) + @(Get-HostNames) | Select-Object -Unique | ForEach-Object { "http://${_}:$($Config.port)" }) -join ','
    $serverArgs = @(
        '--models-preset', ('"' + $PresetPath + '"'), '--host', $Config.bindAddress, '--port', $Config.port,
        '--models-max', $Config.modelsMax, '--models-memory-margin', $Config.memoryMargin, '--cors-origins', $origins
    )
    $Srv.error = ''; $Srv.models = @(); $Srv.ready = $false; $Srv.live = @{}; $Srv.startedAt = Get-Date
    $Srv.proc = Start-Process -FilePath $ServerExe -ArgumentList $serverArgs -WorkingDirectory $DataDir -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $ServerOut -RedirectStandardError $ServerErr
    [void]$Srv.proc.Handle   # keeps ExitCode readable after exit
    [IO.File]::WriteAllText($PidPath, [string]$Srv.proc.Id)
    Write-Log "started llama-server pid $($Srv.proc.Id) on $($Config.bindAddress):$($Config.port)"
}

function Stop-Llama {
    if ($Srv.proc -and -not $Srv.proc.HasExited) {
        $Srv.proc.Kill()   # its child servers notice and exit too
        [void]$Srv.proc.WaitForExit(10000)
        Write-Log 'stopped llama-server'
    }
    $Srv.proc = $null; $Srv.models = @(); $Srv.ready = $false; $Srv.live = @{}
    Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue
}

function Get-LogTail([string]$Path, [int]$Lines) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $start = [Math]::Max(0, $fs.Length - 60000)
        [void]$fs.Seek($start, 'Begin')
        $text = (New-Object IO.StreamReader($fs, $Utf8)).ReadToEnd()
    } finally { $fs.Close() }
    return (@($text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last $Lines) -join "`n")
}

function Watch-Llama {
    if (-not $Srv.wanted) { return }
    if ($Srv.proc -and -not $Srv.proc.HasExited) {
        if ($Srv.restarts -gt 0 -and ((Get-Date) - $Srv.startedAt).TotalMinutes -gt 5) { $Srv.restarts = 0 }
        return
    }
    if ($Srv.proc) {
        $Srv.error = "llama-server exited with code $($Srv.proc.ExitCode).`n" + (Get-LogTail $ServerErr 6) + (Get-LogTail $ServerOut 6)
        Write-Log $Srv.error
        $Srv.proc = $null; $Srv.ready = $false; $Srv.models = @()
        $Srv.restarts++
        $Srv.retryAt = (Get-Date).AddSeconds([Math]::Min(60, [Math]::Pow(2, $Srv.restarts)))
    }
    if ((Get-Date) -ge $Srv.retryAt) {
        $lastError = $Srv.error
        try { Start-Llama; $Srv.error = $lastError } catch { $Srv.error = $_.Exception.Message; $Srv.retryAt = (Get-Date).AddSeconds(30) }
    }
}

function Update-ServerView([switch]$Force) {
    if (-not $Srv.proc -or $Srv.proc.HasExited) { $Srv.ready = $false; $Srv.models = @(); return }
    if (-not $Force -and ((Get-Date) - $Srv.polledAt).TotalMilliseconds -lt 900) { return }
    try {
        $list = @((Invoke-Json 'GET' "$ServerBase/v1/models" $null $Config.apiKey 3000).data)
        $Srv.ready = $true; $Srv.error = ''
        $live = @{}; $view = @()
        foreach ($m in $list) {
            $status = [string]$m.status.value
            $item = @{ id = [string]$m.id; status = $status; failed = [bool](Get-Prop $m.status 'failed' $false)
                       trainedContext = (Get-Prop $m 'context_length'); live = $null }
            if ($status -eq 'loaded') {
                # What the running child really uses, read back from the server itself.
                $sig = @($m.status.args) -join ' '
                $known = $Srv.live[$item.id]
                if ($known -and $known.sig -eq $sig) { $live[$item.id] = $known }
                else {
                    try {
                        $p = Invoke-Json 'GET' "$ServerBase/props?model=$([Uri]::EscapeDataString($item.id))&autoload=false" $null $Config.apiKey 3000
                        $g = $p.default_generation_settings
                        $live[$item.id] = @{ sig = $sig; values = [ordered]@{
                            'ctx-size' = (Get-Prop $g 'n_ctx'); 'temp' = [Math]::Round([double]$g.params.temperature, 4)
                            'top-k' = $g.params.top_k; 'top-p' = [Math]::Round([double]$g.params.top_p, 4); 'min-p' = [Math]::Round([double]$g.params.min_p, 4)
                            'repeat-penalty' = [Math]::Round([double]$g.params.repeat_penalty, 4); 'n-predict' = $g.params.n_predict
                            'parallel' = (Get-Prop $p 'total_slots') } }
                    } catch { }
                }
                if ($live[$item.id]) { $item.live = $live[$item.id].values }
            }
            $view += $item
        }
        $Srv.live = $live; $Srv.models = $view
    } catch { $Srv.ready = $false }
    $Srv.polledAt = Get-Date
}

function Set-Models([scriptblock]$Change) {
    # Applies a model change; if llama-server refuses it, everything goes back to how it was.
    $before = [IO.File]::ReadAllText($ConfigPath, $Utf8)
    $wasLoaded = @($Srv.models | Where-Object { $_.status -eq 'loaded' } | ForEach-Object { $_.id })
    try {
        & $Change | Out-Null
        Assert-Config $Config
        Save-Config $Config
        Write-FileAtomic $PresetPath (Get-PresetText $Config)
        if ($Srv.ready) {
            # Reloads the preset file. Only models whose settings changed are unloaded.
            [void](Invoke-Json 'GET' "$ServerBase/v1/models?reload=1" $null $Config.apiKey 60000)
        }
    } catch {
        $err = $_.Exception.Message
        Write-FileAtomic $ConfigPath $before
        $script:Config = Read-Config
        Write-FileAtomic $PresetPath (Get-PresetText $Config)
        if ($Srv.ready) { try { [void](Invoke-Json 'GET' "$ServerBase/v1/models?reload=1" $null $Config.apiKey 60000) } catch { } }
        if ($err -like 'USER: *') { throw $err }
        Stop-User "llama-server did not accept the change, so it was undone: $err"
    }
    Update-ServerView -Force
    # A model that was in use comes straight back with its new settings.
    foreach ($m in $Srv.models) {
        if ($m.status -eq 'unloaded' -and $wasLoaded -contains $m.id) {
            try { [void](Invoke-Json 'POST' "$ServerBase/models/load" @{ model = $m.id } $Config.apiKey 5000) } catch { }
        }
    }
    $Srv.polledAt = [DateTime]::MinValue
}

# ---------------------------------------------------------------------------
# Background jobs
# ---------------------------------------------------------------------------
$DownloadScript = {
    param($job)
    $ErrorActionPreference = 'Stop'
    function Open-Url([string]$url, [long]$from) {
        # Redirects are followed by hand so the token is only ever sent to huggingface.co.
        for ($i = 0; $i -lt 6; $i++) {
            $u = [Uri]$url
            if ($u.Scheme -ne 'https') { throw 'Refusing a download that is not https.' }
            $r = [Net.HttpWebRequest]::Create($u)
            $r.AllowAutoRedirect = $false; $r.UserAgent = 'llama-share'; $r.Timeout = 30000; $r.ReadWriteTimeout = 60000
            if ($from -gt 0) { $r.AddRange($from) }
            if ($job.token -and $u.Host -eq 'huggingface.co') { $r.Headers['Authorization'] = 'Bearer ' + $job.token }
            $resp = $r.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -lt 300 -or $code -ge 400) { return $resp }
            $url = (New-Object Uri($u, $resp.Headers['Location'])).AbsoluteUri
            $resp.Close()
        }
        throw 'Too many redirects.'
    }
    try {
        foreach ($f in $job.files) {
            if ([IO.File]::Exists($f.dest) -and (New-Object IO.FileInfo($f.dest)).Length -eq $f.size) { $job.done += $f.size; continue }
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($f.dest))
            $part = $f.dest + '.part'
            $base = $job.done
            for ($try = 1; ; $try++) {
                $have = 0; if ([IO.File]::Exists($part)) { $have = (New-Object IO.FileInfo($part)).Length }
                if ($have -gt $f.size) { [IO.File]::Delete($part); $have = 0 }
                if ($have -eq $f.size) { break }
                try {
                    $resp = Open-Url $f.url $have
                    if ([int]$resp.StatusCode -ne 206) { $have = 0 }
                    $mode = 'Create'; if ($have -gt 0) { $mode = 'Append' }
                    $in = $resp.GetResponseStream()
                    $out = [IO.File]::Open($part, $mode, 'Write', 'Read')
                    try {
                        $buf = New-Object byte[] 1048576
                        $job.done = $base + $have
                        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                            if ($job.cancel) { throw 'CANCEL' }
                            $out.Write($buf, 0, $n)
                            $job.done += $n
                            if ($job.done - $base -gt $f.size) { throw 'The server sent more data than expected.' }
                        }
                    } finally { $out.Close(); $in.Close(); $resp.Close() }
                } catch {
                    if ($job.cancel -or $try -ge 5) { throw }
                    $we = $_.Exception; while ($we -and -not ($we -is [Net.WebException])) { $we = $we.InnerException }
                    if ($we -and $we.Response -and @(401, 403, 404) -contains [int]$we.Response.StatusCode) {
                        throw "Hugging Face answered $([int]$we.Response.StatusCode). For a gated or private model, accept its terms on the website and save a Hugging Face token under Server."
                    }
                    Start-Sleep -Seconds (2 * $try)
                }
            }
            $job.done = $base + $f.size
            if ($f.sha256) {
                $job.state = 'verifying'
                $sha = [Security.Cryptography.SHA256]::Create()
                $s = [IO.File]::OpenRead($part)
                try { $hash = [BitConverter]::ToString($sha.ComputeHash($s)).Replace('-', '').ToLowerInvariant() } finally { $s.Close() }
                if ($hash -ne $f.sha256) { [IO.File]::Delete($part); throw "Checksum mismatch for $([IO.Path]::GetFileName($f.dest)); the file was deleted." }
                $job.state = 'running'
            }
            if ([IO.File]::Exists($f.dest)) { [IO.File]::Delete($f.dest) }
            [IO.File]::Move($part, $f.dest)
        }
        $job.state = 'finished'
    } catch {
        if ($job.cancel) { $job.state = 'cancelled' }
        else { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; $job.error = $e.Message; $job.state = 'failed' }
    }
}

$TestScript = {
    param($job)
    try {
        $utf8 = New-Object Text.UTF8Encoding($false)
        $r = [Net.HttpWebRequest]::Create($job.url)
        $r.Method = 'POST'; $r.Timeout = 900000; $r.ReadWriteTimeout = 900000; $r.Proxy = $null
        $r.ContentType = 'application/json'; $r.Headers['Authorization'] = 'Bearer ' + $job.token
        $bytes = $utf8.GetBytes($job.body)
        $s = $r.GetRequestStream(); $s.Write($bytes, 0, $bytes.Length); $s.Close()
        $sr = New-Object IO.StreamReader($r.GetResponse().GetResponseStream(), $utf8)
        $d = ConvertFrom-Json $sr.ReadToEnd(); $sr.Close()
        $msg = $d.choices[0].message
        $job.result = [string]$msg.content
        if (-not $job.result -and $msg.reasoning_content) { $job.result = '(still thinking when the token limit was reached) ' + $msg.reasoning_content }
        if ($d.timings) { $job.speed = [Math]::Round([double]$d.timings.predicted_per_second, 1) }
        $job.state = 'finished'
    } catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        $job.error = $e.Message
        if ($e -is [Net.WebException] -and $e.Response) { try { $job.error = (New-Object IO.StreamReader($e.Response.GetResponseStream())).ReadToEnd() } catch { } }
        $job.state = 'failed'
    }
}

function Start-Job2([scriptblock]$Script, [hashtable]$Job) {
    $j = [hashtable]::Synchronized($Job)
    $j.id = [Guid]::NewGuid().ToString('N'); $j.state = 'running'; $j.error = ''; $j.cancel = $false; $j.handled = $false; $j.at = Get-Date
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($Script.ToString()).AddArgument($j)
    $j.ps = $ps; $j.async = $ps.BeginInvoke()
    # Keep the list short: drop the oldest ones that are over.
    foreach ($o in @($Jobs | Where-Object { $_.handled } | Sort-Object { $_.at } -Descending | Select-Object -Skip 8)) { $Jobs.Remove($o) }
    [void]$Jobs.Add($j)
    return $j.id
}

function Complete-Jobs {
    foreach ($j in @($Jobs)) {
        if ($j.handled -or -not $j.async.IsCompleted) { continue }
        $j.handled = $true
        try { $j.ps.Dispose() } catch { }
        if ($j.state -eq 'running') { $j.state = 'failed'; $j.error = 'The job stopped unexpectedly.' }
        if ($j.kind -eq 'download') {
            Write-Log "download $($j.name): $($j.state) $($j.error)"
            if ($j.state -eq 'finished') {
                try { Add-Model $j.modelPath $j.mmprojPath '' @{} $j.source } catch { $j.state = 'failed'; $j.error = $_.Exception.Message -replace '^USER: ', '' }
            }
        }
        $j.Remove('token')
    }
}

function Add-Model([string]$Path, [string]$Mmproj, [string]$Id, $Settings, [string]$Source) {
    $full = Resolve-Gguf $Path
    foreach ($m in $Config.models) { if ($m.path -eq $full -and -not $Id) { Stop-User "That file is already in the list as '$($m.id)'. Give the new entry its own name to add it twice." } }
    $mm = ''; if ($Mmproj) { $mm = Resolve-Gguf $Mmproj }
    foreach ($s in (Get-ShardPaths $full)) { if (-not [IO.File]::Exists($s)) { Stop-User "A part of this split model is missing: $s" } }
    if (-not $Id) { $Id = New-ModelId $full }
    Set-Models { [void]$Config.models.Add(@{ id = $Id; path = $full; mmproj = $mm; aliases = ''; enabled = $true; source = $Source; settings = $Settings }) }
}

# ---------------------------------------------------------------------------
# Hugging Face
# ---------------------------------------------------------------------------
function Resolve-HfUrl([string]$Text) {
    $t = $Text.Trim()
    if ($t -match '^(?:https?://)?(?:www\.)?(?:huggingface\.co|hf\.co)/(.+)$') { $t = $Matches[1] }
    elseif ($t -match '^[a-z]+://') { Stop-User 'Only huggingface.co addresses are accepted.' }
    $t = [Uri]::UnescapeDataString(($t -split '[?#]')[0]).Trim('/')
    if ($t -notmatch '^([A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9][A-Za-z0-9._-]*)(?::([A-Za-z0-9._-]+))?(?:/(blob|resolve|tree|raw)/([A-Za-z0-9][A-Za-z0-9._-]*)(?:/(.+))?)?$') {
        Stop-User 'That is not a Hugging Face model address. Examples: https://huggingface.co/user/model-GGUF, a link to one .gguf file, or user/model-GGUF:Q4_K_M'
    }
    $r = @{ repo = "$($Matches[1])/$($Matches[2])"; quant = [string]$Matches[3]; kind = [string]$Matches[4]; rev = 'main'; path = [string]$Matches[6] }
    if ($Matches[5]) { $r.rev = $Matches[5] }
    if ($r.repo -match '\.\.') { Stop-User 'That is not a Hugging Face model address.' }
    return $r
}

function Get-HfFiles($Ref) {
    try { $tree = Invoke-Json2Hf "https://huggingface.co/api/models/$($Ref.repo)/tree/$($Ref.rev)?recursive=true" }
    catch {
        if ($_.Exception.Message -match 'HTTP 40[134]') { Stop-User "Hugging Face does not show '$($Ref.repo)'. Check the address; for a gated or private model, save a Hugging Face token under Server." }
        Stop-User "Hugging Face could not be reached: $($_.Exception.Message)"
    }
    $files = @{}
    foreach ($f in $tree) {
        if ($f.type -ne 'file' -or $f.path -notmatch '\.gguf$' -or $f.path -match '(^|/)\.\.?(/|$)') { continue }
        $files[[string]$f.path] = @{ path = [string]$f.path; size = [long]$f.size; sha256 = [string](Get-Prop (Get-Prop $f 'lfs') 'oid' '') }
    }
    return $files
}

function Invoke-Json2Hf([string]$Url) { return (Invoke-Json 'GET' $Url $null $Config.hfToken 20000) }

function Get-HfChoices([string]$Text) {
    $ref = Resolve-HfUrl $Text
    $files = Get-HfFiles $ref
    $models = @(); $projectors = @()
    foreach ($p in ($files.Keys | Sort-Object)) {
        $leaf = $p.Split('/')[-1]
        if ($leaf -match 'mmproj') { $projectors += @{ path = $p; size = $files[$p].size }; continue }
        # Importance data and draft models cannot answer on their own.
        if ($leaf -match 'imatrix' -or $leaf -match '^(mtp|dspark|dflash\d*|eagle3|lilicorr)-') { continue }
        if ($leaf -match '-(\d{5})-of-\d{5}\.gguf$' -and $Matches[1] -ne '00001') { continue }
        $size = [long]0; foreach ($s in (Get-ShardPaths $p)) { if ($files.ContainsKey($s)) { $size += $files[$s].size } }
        $models += @{ path = $p; size = $size; parts = @(Get-ShardPaths $p).Count }
    }
    if (-not $models) { Stop-User "'$($ref.repo)' has no .gguf files. Look for a repository whose name ends in GGUF." }
    $selected = ''
    if (@('blob', 'resolve', 'raw') -contains $ref.kind) {
        $want = $ref.path -replace '-\d{5}-of-(\d{5}\.gguf)$', '-00001-of-$1'
        $selected = [string](@($models | Where-Object { $_.path -ceq $want } | ForEach-Object { $_.path })[0])
        if (-not $selected) { Stop-User "'$($ref.path)' was not found in $($ref.repo), or it is not a model file." }
    } else {
        if ($ref.kind -eq 'tree' -and $ref.path) { $models = @($models | Where-Object { $_.path.StartsWith($ref.path.TrimEnd('/') + '/') }) }
        $order = @('Q4_K_M', 'Q4_K', 'Q8_0'); if ($ref.quant) { $order = @($ref.quant) }
        foreach ($q in $order) {
            $hit = @($models | Where-Object { $_.path -match ('(^|[^A-Za-z0-9])' + [regex]::Escape($q) + '([^A-Za-z0-9]|$)') })
            if ($hit) { $selected = $hit[0].path; break }
        }
        if ($ref.quant -and -not $selected) { Stop-User "No '$($ref.quant)' file in $($ref.repo)." }
        if (-not $models) { Stop-User "No .gguf files under $($ref.path)." }
        if (-not $selected) { $selected = $models[0].path }
    }
    return @{ repo = $ref.repo; rev = $ref.rev; models = $models; projectors = $projectors; selected = $selected }
}

function Start-HfDownload([string]$Repo, [string]$Rev, [string]$Path, [string]$Mmproj) {
    $ref = Resolve-HfUrl "$Repo/tree/$Rev"
    $files = Get-HfFiles $ref
    $wanted = @(Get-ShardPaths $Path); if ($Mmproj) { $wanted += $Mmproj }
    $root = Join-Path $Config.modelsDir ($ref.repo -replace '/', '__')
    $list = @(); $total = [long]0
    foreach ($w in $wanted) {
        $f = $files[$w]
        if (-not $f) { Stop-User "'$w' is not in $($ref.repo)." }
        $safe = @($w.Split('/') | ForEach-Object { ($_ -replace '[^A-Za-z0-9._-]', '_').TrimEnd('.') })
        $dest = [IO.Path]::GetFullPath((Join-Path $root ($safe -join '\')))
        if (-not $dest.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { Stop-User 'Unsafe file name in the repository.' }
        if ($dest.Length -gt 245) { Stop-User "The path would be too long for Windows: $dest" }
        foreach ($j in $Jobs) { if (-not $j.handled -and $j.kind -eq 'download' -and @($j.files | ForEach-Object { $_.dest }) -contains $dest) { Stop-User 'That file is already downloading.' } }
        $url = "https://huggingface.co/$($ref.repo)/resolve/$($ref.rev)/" + (@($w.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
        $list += @{ url = $url; dest = $dest; size = $f.size; sha256 = $f.sha256 }
        $total += $f.size
        if ([IO.File]::Exists("$dest.part")) { $total -= (New-Object IO.FileInfo("$dest.part")).Length }
        if ([IO.File]::Exists($dest)) { $total -= (New-Object IO.FileInfo($dest)).Length }
    }
    $free = (New-Object IO.DriveInfo([IO.Path]::GetPathRoot($root))).AvailableFreeSpace
    if ($total + 500MB -gt $free) { Stop-User "Not enough disk space: $([Math]::Round($total / 1GB, 1)) GB needed, $([Math]::Round($free / 1GB, 1)) GB free on $([IO.Path]::GetPathRoot($root))" }
    $mmDest = ''; if ($Mmproj) { $mmDest = $list[-1].dest }
    $sum = [long]0; foreach ($f in $list) { $sum += $f.size }
    return (Start-Job2 $DownloadScript @{ kind = 'download'; name = $Path.Split('/')[-1]; source = "$($ref.repo)"; files = $list; total = $sum; done = [long]0
                                          token = $Config.hfToken; modelPath = $list[0].dest; mmprojPath = $mmDest })
}

# ---------------------------------------------------------------------------
# Folder browser: shows folder names and .gguf files only, never file contents
# ---------------------------------------------------------------------------
function Get-Listing([string]$Path) {
    if (-not $Path) {
        $places = @(@{ name = "Downloaded models ($($Config.modelsDir))"; path = $Config.modelsDir })
        foreach ($p in @("$env:USERPROFILE\.lmstudio\models", "$env:USERPROFILE\.cache\huggingface\hub", 'C:\llama.cpp\models', $env:LLAMA_CACHE_USER, "$env:USERPROFILE\Downloads")) {
            if ($p -and (Test-Path -LiteralPath $p)) { $places += @{ name = $p; path = $p } }
        }
        foreach ($d in [IO.DriveInfo]::GetDrives()) { if ($d.IsReady) { $places += @{ name = $d.Name; path = $d.Name } } }
        return @{ path = ''; parent = $null; folders = $places; files = @() }
    }
    $full = Assert-LocalPath $Path
    if (-not [IO.Directory]::Exists($full)) { Stop-User "Folder not found on the server: $full" }
    $folders = @(); $files = @()
    try {
        $dir = New-Object IO.DirectoryInfo($full)
        foreach ($d in $dir.GetDirectories()) {
            if ($d.Attributes -band [IO.FileAttributes]::System) { continue }
            $folders += @{ name = $d.Name; path = $d.FullName }
        }
        foreach ($f in $dir.GetFiles('*.gguf')) {
            if ($f.Name -match '-(\d{5})-of-\d{5}\.gguf$' -and $Matches[1] -ne '00001') { continue }
            $size = [long]0; foreach ($s in (Get-ShardPaths $f.FullName)) { if ([IO.File]::Exists($s)) { $size += (New-Object IO.FileInfo($s)).Length } }
            $files += @{ name = $f.Name; path = $f.FullName; size = $size }
        }
    } catch [UnauthorizedAccessException] { Stop-User 'Windows does not allow this account to open that folder.' }
    $parent = ''; if ($dir.Parent) { $parent = $dir.Parent.FullName }
    return @{ path = $full; parent = $parent; folders = $folders; files = $files }
}

# ---------------------------------------------------------------------------
# API
# ---------------------------------------------------------------------------
function Get-State {
    Update-ServerView
    $byId = @{}; foreach ($v in $Srv.models) { $byId[$v.id] = $v }
    $models = @()
    foreach ($m in $Config.models) {
        $v = $byId[$m.id]
        $status = 'offline'; if (-not $m.enabled) { $status = 'disabled' } elseif ($v) { $status = $v.status; if ($v.failed -and $status -eq 'unloaded') { $status = 'failed' } }
        $trained = $null; $liveValues = $null
        if ($v) { $trained = $v.trainedContext; $liveValues = $v.live }
        $models += @{ id = $m.id; path = $m.path; mmproj = $m.mmproj; aliases = $m.aliases; enabled = $m.enabled; source = $m.source; settings = $m.settings
                      status = $status; trainedContext = $trained; live = $liveValues
                      deletable = $m.path.StartsWith($Config.modelsDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) }
    }
    $jobView = @()
    foreach ($j in $Jobs) { $jobView += @{ id = $j.id; kind = $j.kind; name = $j.name; state = $j.state; error = $j.error; done = $j.done; total = $j.total; result = $j.result; speed = $j.speed; model = $j.model } }
    $state = 'stopped'
    if ($Srv.proc -and -not $Srv.proc.HasExited) { $state = 'starting'; if ($Srv.ready) { $state = 'running' } } elseif ($Srv.wanted) { $state = 'error' }
    return @{
        server = @{ secure = $Config.secure; state = $state; error = $Srv.error; port = $Config.port; bindAddress = $Config.bindAddress; build = $Config.build; backend = $Config.backend
                    modelsMax = $Config.modelsMax; memoryMargin = $Config.memoryMargin; hasHfToken = [bool]$Config.hfToken; modelsDir = $Config.modelsDir
                    host = $env:COMPUTERNAME.ToLowerInvariant(); addresses = @(Get-LanAddresses); installDir = $InstallDir }
        models = $models; jobs = $jobView
    }
}

function Invoke-Api([string]$Route, $Query, $Body) {
    switch -CaseSensitive ($Route) {
        'GET /api/state'   { return (Get-State) }
        'GET /api/schema'  { return @{ settings = $Schema } }
        'GET /api/connect' { return @{ apiKey = $(if ($Config.secure) { $Config.apiKey } else { '' }) } }
        'GET /api/browse'  { return (Get-Listing ([string]$Query['path'])) }
        'GET /api/log'     { return @{ text = ((Get-LogTail $ServerOut 200) + "`n" + (Get-LogTail $ServerErr 200)).Trim() } }
        'POST /api/models/add' {
            Add-Model ([string](Get-Prop $Body 'path' '')) ([string](Get-Prop $Body 'mmproj' '')) ([string](Get-Prop $Body 'id' '')) (ConvertTo-Settings (Get-Prop $Body 'settings')) 'local file'
            return @{ ok = $true }
        }
        'POST /api/models/update' {
            $m = Find-Model $Config ([string]$Body.id)
            $settings = ConvertTo-Settings (Get-Prop $Body 'settings')
            $mm = [string](Get-Prop $Body 'mmproj' ''); if ($mm) { $mm = Resolve-Gguf $mm }
            $newId = [string](Get-Prop $Body 'newId' $m.id)
            $aliases = (@(([string](Get-Prop $Body 'aliases' '')).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ',')
            $enabled = [bool](Get-Prop $Body 'enabled' $true)
            Set-Models { $m.id = $newId; $m.aliases = $aliases; $m.mmproj = $mm; $m.enabled = $enabled; $m.settings = $settings }
            return @{ ok = $true }
        }
        'POST /api/models/remove' {
            $m = Find-Model $Config ([string]$Body.id)
            $delete = [bool](Get-Prop $Body 'deleteFile' $false)
            $inside = $m.path.StartsWith($Config.modelsDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
            if ($delete -and -not $inside) { Stop-User 'Only files in the download folder can be deleted from here.' }
            Set-Models { $Config.models.Remove($m) }
            if ($delete -and -not @($Config.models | Where-Object { $_.path -eq $m.path })) {
                foreach ($f in (Get-ShardPaths $m.path)) {
                    for ($i = 0; $i -lt 10 -and [IO.File]::Exists($f); $i++) { try { [IO.File]::Delete($f) } catch { Start-Sleep -Milliseconds 300 } }
                    if ([IO.File]::Exists($f)) { Stop-User "The model was removed from the list, but Windows would not delete $f" }
                }
            }
            return @{ ok = $true }
        }
        'POST /api/models/load' {
            $m = Find-Model $Config ([string]$Body.id)
            [void](Invoke-Json 'POST' "$ServerBase/models/load" @{ model = $m.id } $Config.apiKey 10000)
            $Srv.polledAt = [DateTime]::MinValue; return @{ ok = $true }
        }
        'POST /api/models/unload' {
            $m = Find-Model $Config ([string]$Body.id)
            [void](Invoke-Json 'POST' "$ServerBase/models/unload" @{ model = $m.id } $Config.apiKey 15000)
            $Srv.polledAt = [DateTime]::MinValue; return @{ ok = $true }
        }
        'POST /api/server' {
            $action = [string]$Body.action
            if ($action -eq 'stop' -or $action -eq 'restart') { $Srv.wanted = $false; Stop-Llama; $Srv.error = '' }
            if ($action -eq 'start' -or $action -eq 'restart') { $Srv.wanted = $true; $Srv.restarts = 0; Start-Llama }
            return @{ ok = $true }
        }
        'POST /api/settings' {
            $max = [int](Get-Prop $Body 'modelsMax' $Config.modelsMax); $margin = [int](Get-Prop $Body 'memoryMargin' $Config.memoryMargin)
            if ($max -lt 0 -or $max -gt 64) { Stop-User 'Models loaded at once must be between 0 and 64.' }
            if ($margin -lt 0 -or $margin -gt 1000000) { Stop-User 'The memory margin must be 0 or more.' }
            $token = Get-Prop $Body 'hfToken'
            if ($null -ne $token -and $token -ne '' -and $token -notmatch '^hf_[A-Za-z0-9]{10,200}$') { Stop-User 'A Hugging Face token starts with hf_.' }
            $restart = ($max -ne $Config.modelsMax -or $margin -ne $Config.memoryMargin)
            $old = $Config.modelsMax, $Config.memoryMargin
            $Config.modelsMax = $max; $Config.memoryMargin = $margin
            try { Assert-Config $Config } catch { $Config.modelsMax, $Config.memoryMargin = $old; throw }
            if ($null -ne $token) { $Config.hfToken = [string]$token }
            Save-Config $Config
            if ($restart -and $Srv.wanted) { Stop-Llama; Start-Llama }
            return @{ ok = $true; restarted = $restart }
        }
        'POST /api/hf/inspect'  { return (Get-HfChoices ([string]$Body.url)) }
        'POST /api/hf/download' { return @{ job = (Start-HfDownload ([string]$Body.repo) ([string]$Body.rev) ([string]$Body.path) ([string](Get-Prop $Body 'mmproj' ''))) } }
        'POST /api/jobs/cancel' { foreach ($j in $Jobs) { if ($j.id -eq [string]$Body.id) { $j.cancel = $true } }; return @{ ok = $true } }
        'POST /api/test' {
            $m = Find-Model $Config ([string]$Body.id)
            $prompt = [string](Get-Prop $Body 'prompt' ''); if (-not $prompt.Trim()) { Stop-User 'Type a prompt first.' }
            # No sampling values are sent, so the answer uses the model's saved settings.
            $json = ConvertTo-Json -Compress -Depth 5 -InputObject @{ model = $m.id; max_tokens = 512; messages = @(@{ role = 'user'; content = $prompt }) }
            return @{ job = (Start-Job2 $TestScript @{ kind = 'test'; name = $m.id; model = $m.id; url = "$ServerBase/v1/chat/completions"; token = $Config.apiKey; body = $json }) }
        }
        'POST /api/shutdown' { $script:Running = $false; return @{ ok = $true } }
        default { return $null }
    }
}

# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
$StaticFiles = @{
    '/'           = @((Join-Path $WebDir 'index.html'), 'text/html; charset=utf-8')
    '/app.js'     = @((Join-Path $WebDir 'app.js'), 'text/javascript; charset=utf-8')
    '/style.css'  = @((Join-Path $WebDir 'style.css'), 'text/css; charset=utf-8')
    '/llama_share_client.py' = @($ClientFile, 'text/x-python; charset=utf-8')
}
$Reasons = @{ 200 = 'OK'; 400 = 'Bad Request'; 401 = 'Unauthorized'; 403 = 'Forbidden'; 404 = 'Not Found'; 413 = 'Payload Too Large'; 500 = 'Internal Server Error' }

function Send-Response($Client, [int]$Status, [string]$Type, [byte[]]$Bytes) {
    $head = "HTTP/1.1 $Status $($Reasons[$Status])`r`nContent-Type: $Type`r`nContent-Length: $($Bytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n" +
            "X-Content-Type-Options: nosniff`r`nX-Frame-Options: DENY`r`nReferrer-Policy: no-referrer`r`n" +
            "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`r`n`r`n"
    $h = [Text.Encoding]::ASCII.GetBytes($head)
    $s = $Client.GetStream()
    $s.Write($h, 0, $h.Length); $s.Write($Bytes, 0, $Bytes.Length); $s.Flush()
}
function Send-Json($Client, [int]$Status, $Data) {
    Send-Response $Client $Status 'application/json; charset=utf-8' ($Utf8.GetBytes((ConvertTo-Json -InputObject $Data -Depth 10 -Compress)))
}

function Test-Token([string]$Given) {
    $a = $Utf8.GetBytes($Given); $b = $Utf8.GetBytes($Config.adminToken)
    if ($a.Length -ne $b.Length) { return $false }
    $diff = 0; for ($i = 0; $i -lt $a.Length; $i++) { $diff = $diff -bor ($a[$i] -bxor $b[$i]) }
    return ($diff -eq 0)
}

function Test-HostHeader([string]$HostHeader) {
    # A page that rebinds its own DNS name to this machine arrives with that foreign name here.
    $name = ($HostHeader -replace ':\d+$', '').ToLowerInvariant()
    if ($name -match '^\d{1,3}(\.\d{1,3}){3}$' -or $name -eq 'localhost') { return $true }
    return (@(Get-HostNames) -contains $name)
}

function Invoke-Request($Client, [string]$Method, [string]$Target, $Headers, [string]$BodyText) {
    $hostHeader = [string]$Headers['host']
    if (-not (Test-HostHeader $hostHeader)) { Send-Json $Client 403 @{ error = "This server does not answer to the name '$hostHeader'." }; return }
    $origin = [string]$Headers['origin']
    if ($origin -and $origin -ne "http://$hostHeader") { Send-Json $Client 403 @{ error = 'Requests from other websites are refused.' }; return }

    $path, $qs = $Target.Split([char[]]'?', 2)
    if ($Method -eq 'GET' -and $StaticFiles.ContainsKey($path)) {
        $f = $StaticFiles[$path]
        Send-Response $Client 200 $f[1] ([IO.File]::ReadAllBytes($f[0])); return
    }
    if (-not $path.StartsWith('/api/')) { Send-Json $Client 404 @{ error = 'Not found' }; return }
    if ($Config.secure -and -not (Test-Token ([string]$Headers['authorization'] -replace '^Bearer ', ''))) { Send-Json $Client 401 @{ error = 'Wrong or missing admin token.' }; return }

    try {
        $query = @{}
        if ($qs) { foreach ($pair in $qs.Split('&')) { $k, $v = $pair.Split([char[]]'=', 2); $query[$k] = [Uri]::UnescapeDataString(([string]$v).Replace('+', ' ')) } }
        $body = $null
        if ($BodyText) { try { $body = ConvertFrom-Json $BodyText } catch { Stop-User 'The request body is not valid JSON.' } }
        $result = Invoke-Api "$Method $path" $query $body
        if ($null -eq $result) { Send-Json $Client 404 @{ error = 'Not found' } } else { Send-Json $Client 200 $result }
    } catch {
        $msg = $_.Exception.Message
        if ($msg -like 'USER: *') { Send-Json $Client 400 @{ error = $msg.Substring(6) } }
        else { Write-Log "$Method $path failed: $msg $($_.ScriptStackTrace)"; Send-Json $Client 500 @{ error = $msg } }
    }
}

$MaxHead = 16384; $MaxBody = 262144
function Read-Connection($c) {
    # Takes whatever has arrived. Returns $true once the connection is dealt with.
    $sock = $c.client.Client
    $buf = New-Object byte[] 16384
    while ($sock.Available -gt 0) {
        $n = $c.client.GetStream().Read($buf, 0, $buf.Length)
        $c.data.Write($buf, 0, $n)
        if ($c.data.Length -gt $MaxHead + $MaxBody) { Send-Json $c.client 413 @{ error = 'Request too large' }; return $true }
    }
    if ($c.need -lt 0) {
        $text = [Text.Encoding]::GetEncoding(28591).GetString($c.data.ToArray())
        $end = $text.IndexOf("`r`n`r`n")
        if ($end -lt 0) { return ($text.Length -gt $MaxHead -or ($sock.Poll(0, 'SelectRead') -and $sock.Available -eq 0)) }
        $lines = $text.Substring(0, $end) -split "`r`n"
        if ($lines[0] -notmatch '^([A-Z]+) (/\S*) HTTP/1\.[01]$') { return $true }
        $c.method = $Matches[1]; $c.target = $Matches[2]
        foreach ($l in ($lines | Select-Object -Skip 1)) { $i = $l.IndexOf(':'); if ($i -gt 0) { $c.headers[$l.Substring(0, $i).Trim().ToLowerInvariant()] = $l.Substring($i + 1).Trim() } }
        $len = 0; [void][int]::TryParse([string]$c.headers['content-length'], [ref]$len)
        if ($len -lt 0 -or $len -gt $MaxBody) { Send-Json $c.client 413 @{ error = 'Request too large' }; return $true }
        $c.bodyAt = $end + 4; $c.need = $c.bodyAt + $len
    }
    if ($c.data.Length -lt $c.need) { return ($sock.Poll(0, 'SelectRead') -and $sock.Available -eq 0) }
    $bodyText = $Utf8.GetString($c.data.ToArray(), $c.bodyAt, $c.need - $c.bodyAt)
    Invoke-Request $c.client $c.method $c.target $c.headers $bodyText
    return $true
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
# The API key goes to llama-server through the environment, so it is not in the process list.
$env:LLAMA_CACHE_USER = $env:LLAMA_CACHE
foreach ($v in @(Get-ChildItem env: | Where-Object { $_.Name -like 'LLAMA_ARG_*' })) { Remove-Item "env:$($v.Name)" }
# Without security it is removed, also when Windows has one set: llama-server then asks for no key.
$env:LLAMA_API_KEY = $(if ($Config.secure) { $Config.apiKey } else { $null })
# An empty private cache keeps unrelated cached models out of the list, and the dead endpoint
# stops API-key holders from making this machine download models through POST /models.
$env:LLAMA_CACHE = Join-Path $DataDir 'empty-cache'
$env:MODEL_ENDPOINT = 'http://127.0.0.1:9/'
$env:HF_ENDPOINT = 'http://127.0.0.1:9/'
[void][IO.Directory]::CreateDirectory($env:LLAMA_CACHE)
[void][IO.Directory]::CreateDirectory($Config.modelsDir)

# One manager per install folder. A second start must not disturb the first one's llama-server.
$sha = [Security.Cryptography.SHA256]::Create()
$tag = [BitConverter]::ToString($sha.ComputeHash($Utf8.GetBytes($InstallDir.ToLowerInvariant())), 0, 8) -replace '-'
$isFirst = $false
try { $mutex = New-Object Threading.Mutex($true, "Global\LlamaShare-$tag", [ref]$isFirst) } catch { }
if (-not $isFirst) { Write-Log 'already running; this second copy exits'; exit 0 }
Stop-LeftoverServer

# llama-server is started with inheritable handles. Without this it would also inherit our open
# sockets and keep the GUI port busy after a crash of this process.
Add-Type -Namespace LlamaShare -Name Native -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);'
function Protect-Socket($Socket) { [void][LlamaShare.Native]::SetHandleInformation($Socket.Handle, 1, 0) }

$listenOn = [Net.IPAddress]::Any
if ($Config.bindAddress -ne '0.0.0.0') { $listenOn = [Net.IPAddress]::Parse($Config.bindAddress) }
$listener = New-Object Net.Sockets.TcpListener($listenOn, $Config.guiPort)
$listener.ExclusiveAddressUse = $true
try { $listener.Start(); Protect-Socket $listener.Server } catch { Write-Log "cannot listen on port $($Config.guiPort): $($_.Exception.Message)"; exit 1 }
Write-Log "GUI on $($Config.bindAddress):$($Config.guiPort), manager pid $PID"

$stopSignal = $null
if ($StopEvent) { $stopSignal = [Threading.EventWaitHandle]::OpenExisting($StopEvent) }
$Running = $true
$conns = New-Object Collections.ArrayList
$nextTick = Get-Date
try {
    while ($Running) {
        $busy = $false
        while ($listener.Pending() -and $conns.Count -lt 64) {
            $cl = $listener.AcceptTcpClient(); Protect-Socket $cl.Client; $cl.SendTimeout = 5000; $cl.ReceiveTimeout = 2000; $cl.NoDelay = $true
            [void]$conns.Add(@{ client = $cl; at = Get-Date; data = (New-Object IO.MemoryStream); need = -1; bodyAt = 0; method = ''; target = ''; headers = @{} })
            $busy = $true
        }
        foreach ($c in @($conns)) {
            $over = $false
            try { $over = Read-Connection $c } catch { $over = $true }
            if ($over) { $busy = $true }
            if ($over -or ((Get-Date) - $c.at).TotalSeconds -gt 15) { $c.client.Close(); $conns.Remove($c) }
        }
        if ((Get-Date) -ge $nextTick) {
            try { Complete-Jobs; Watch-Llama } catch { Write-Log "tick: $($_.Exception.Message)" }
            $nextTick = (Get-Date).AddMilliseconds(500)
        }
        if ($stopSignal -and $stopSignal.WaitOne(0)) { $Running = $false }
        if (-not $busy) { Start-Sleep -Milliseconds 15 }
    }
} finally {
    foreach ($j in $Jobs) { $j.cancel = $true }
    $listener.Stop()
    Stop-Llama
    Write-Log 'manager stopped'
}
