# HPC Tech Távsegítség - runs inside the agent's in-process PowerShell runspace.
# $sync is a synchronized Hashtable shared with the C# side:
#   Queue (ConcurrentQueue) - every message for the window / technician
#   Engine                  - engine.ps1 text (generated from hpctech-installer)
#   CatalogUrl, CatalogJson - live app list + embedded fallback
#   Busy, Cancel, JobMode, JobIds, JobTweaks
# Only the Job-* functions below are ever called by the C# side.

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

. ([scriptblock]::Create($sync.Engine))

function Send-UI([hashtable]$Msg) { $sync.Queue.Enqueue($Msg) }
function Write-Out([string]$Text, [string]$Color = 'Gray') { Send-UI @{ T = 'log'; Text = $Text; Color = $Color } }
$script:CaptureNative = $true

function Get-AgentCatalog {
    $data = $null
    if ($sync.CatalogUrl) {
        try {
            $resp = Invoke-WebRequest -Uri $sync.CatalogUrl -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            $data = $resp.Content | ConvertFrom-Json
        } catch {
            Write-Out " [!] Online app list unavailable, using the built-in one." 'Yellow'
        }
    }
    if (-not $data) { $data = $sync.CatalogJson | ConvertFrom-Json }

    $flat  = New-Object System.Collections.ArrayList
    $index = 0
    foreach ($cat in $data.categories) {
        foreach ($app in $cat.apps) {
            $index++
            $src = 'winget'
            if ($app.source) { $src = "$($app.source)" }
            [void]$flat.Add([pscustomobject]@{
                Num           = $index
                Name          = "$($app.name)"
                Id            = "$($app.id)"
                Source        = $src
                Choco         = $app.choco
                NoAdmin       = [bool]$app.noAdmin
                Oem           = $app.oem
                Arp           = $app.arp
                UninstallArgs = $app.uninstallArgs
                Category      = "$($cat.name)"
            })
        }
    }
    return @{ Flat = $flat; DefaultPack = @($data.defaultPack) }
}

function Send-Ready {
    Write-Out 'Detecting installed apps...' 'Cyan'
    $ids = Get-InstalledIds
    Send-UI @{ T = 'ready'; Version = "$($script:WingetVersion)"; Installed = @($ids) }
}

function Job-Startup {
    $sync.Manufacturer = 'Unknown'; $sync.Model = ''; $os = ''
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $sync.Manufacturer = "$($cs.Manufacturer)".Trim()
        $sync.Model        = "$($cs.Model)".Trim()
    } catch {}
    try { $os = "$((Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).Caption)".Trim() } catch {}
    $script:Manufacturer = $sync.Manufacturer

    $catalog = Get-AgentCatalog
    $sync.Flat = $catalog.Flat
    $apps = @(foreach ($it in $catalog.Flat) {
        @{ Num = $it.Num; Name = $it.Name; Id = $it.Id; Choco = "$($it.Choco)"; Category = $it.Category; OemOk = [bool](Test-OemMatch $it) }
    })
    $tweaks = @(foreach ($t in (Get-Tweaks)) {
        @{ Id = $t.Id; Name = $t.Name; Desc = $t.Desc; Recommended = [bool]$t.Recommended }
    })
    Send-UI @{ T = 'info'; Pc = $env:COMPUTERNAME; Manufacturer = $sync.Manufacturer; Model = $sync.Model; Os = $os
               Catalog = $apps; Tweaks = $tweaks; DefaultPack = @($catalog.DefaultPack) }

    Write-Out 'Checking winget...' 'Cyan'
    $script:WingetVersion = Initialize-Winget
    if (-not $script:WingetExe) { Send-UI @{ T = 'fatal' }; return }
    Send-Ready
}

function Job-Refresh {
    if (-not $script:WingetExe) { $script:WingetVersion = Initialize-Winget }
    if (-not $script:WingetExe) { Send-UI @{ T = 'fatal' }; return }
    Send-Ready
}

function Job-Apps {
    $mode  = $sync.JobMode
    $items = @(foreach ($id in @($sync.JobIds)) {
        $sync.Flat | Where-Object { $_.Id -eq "$id" } | Select-Object -First 1
    })
    $items = @($items | Where-Object { $_ })
    $n = $items.Count; $i = 0; $results = @()
    foreach ($it in $items) { Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Queued' } }
    foreach ($it in $items) {
        if ($sync.Cancel) { Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Cancelled' }; continue }
        Send-UI @{ T = 'progress'; Done = $i; Total = $n; Name = $it.Name }
        Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Running' }
        if ($mode -eq 'uninstall') { $r = Uninstall-App $it } else { $r = Install-App $it }
        $i++
        Send-UI @{ T = 'status'; Num = $it.Num; Status = "$($r.Status)" }
        $results += @{ Name = "$($r.Name)"; Status = "$($r.Status)"; Via = "$($r.Via)" }
    }
    Send-UI @{ T = 'done'; Results = $results }
}

function Job-Update {
    Send-UI @{ T = 'progress'; Done = 0; Total = 1; Name = 'winget upgrade --all' }
    $results = @(foreach ($r in @(Update-All)) { @{ Name = "$($r.Name)"; Status = "$($r.Status)"; Via = "$($r.Via)" } })
    Send-UI @{ T = 'done'; Results = $results }
}

function Job-Tweaks {
    $all = @(Get-Tweaks)
    $sel = @(foreach ($t in $all) { if (@($sync.JobTweaks) -contains $t.Id) { $t } })
    Send-UI @{ T = 'progress'; Done = 0; Total = ($sel.Count + 1); Name = 'Restore point' }
    New-RestorePoint
    $results = @(); $i = 1; $explorer = $false
    foreach ($t in $sel) {
        if ($sync.Cancel) { Send-UI @{ T = 'tweak'; Id = $t.Id; Status = 'Cancelled' }; continue }
        Send-UI @{ T = 'progress'; Done = $i; Total = ($sel.Count + 1); Name = $t.Name }
        Send-UI @{ T = 'tweak'; Id = $t.Id; Status = 'Running' }
        $s = Invoke-Tweak $t
        $i++
        if ($t.Explorer -and $s -eq 'OK') { $explorer = $true }
        Send-UI @{ T = 'tweak'; Id = $t.Id; Status = "$s" }
        $results += @{ Name = $t.Name; Status = "$s"; Via = '-' }
    }
    if ($explorer) { Restart-Explorer }
    Send-UI @{ T = 'done'; Results = $results }
}

# Used by the CI self-test: everything except winget.
function Job-SelfTest {
    $catalog = Get-AgentCatalog
    $sync.Flat = $catalog.Flat
    $missing = @('Install-App', 'Uninstall-App', 'Update-All', 'Get-Tweaks', 'Invoke-Tweak', 'Initialize-Winget', 'Get-InstalledIds',
                 'Invoke-SilentArpUninstall', 'Test-OemMatch', 'New-RestorePoint') | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    Send-UI @{ T = 'selftest'; Apps = $catalog.Flat.Count; Tweaks = @(Get-Tweaks).Count; Missing = @($missing) }
}
