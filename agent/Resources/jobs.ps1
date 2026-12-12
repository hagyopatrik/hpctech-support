# HPC Tech Távsegítség - runs inside the agent's in-process PowerShell runspace.
# $sync is a synchronized Hashtable shared with the C# side:
#   Queue (ConcurrentQueue) - every message for the window / technician
#   Engine                  - engine.ps1 text (generated from hpctech-installer)
#   CatalogUrl, CatalogJson - live app list + embedded fallback
#   Busy, Cancel, JobMode, JobIds, JobTweaks
# Job-Health is read-only: it only collects data for the health report.
# Job-DriverScan only lists updates; Job-DriverInstall installs the ticked keys.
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

# ---------------- Installed-app detection (agent side) ----------------
# winget export alone misses many apps (installed by their own setup / MSI /
# OEM image, per-user installs of the signed-in user while we run elevated,
# Store apps) and Chocolatey folder names are not winget ids. Combine:
#   1. winget export + Chocolatey lib (engine's Get-InstalledIds), choco ids mapped via the catalog
#   2. Programs and Features entries of the machine AND of every user hive (HKU\S-1-5-21-*)
#   3. Store (Appx) packages for all users
# and report catalog ids only.
$script:AppxMap = @{
    'Spotify.Spotify'             = 'SpotifyAB.SpotifyMusic'
    'Microsoft.Teams'             = 'MSTeams'
    'Microsoft.VisualStudioCode'  = 'Microsoft.VisualStudioCode'
    'Microsoft.Office'            = 'Microsoft.Office.Desktop'
    'Adobe.Acrobat.Reader.64-bit' = 'AdobeAcrobatReaderCoreApp'
    'VideoLAN.VLC'                = 'VideoLAN.VLC'
    'Notepad++.Notepad++'         = 'NotepadPlusPlus'
    'Python.Python.3.13'          = 'PythonSoftwareFoundation.Python.3.13'
    'Discord.Discord'             = 'Discord'
    'Mozilla.Firefox'             = 'Mozilla.Firefox'
}

function Get-AllArpNames {
    $roots = New-Object System.Collections.ArrayList
    [void]$roots.Add('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
    [void]$roots.Add('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
    [void]$roots.Add('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
    try {
        foreach ($h in @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction Stop | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' })) {
            [void]$roots.Add("Registry::HKEY_USERS\$($h.PSChildName)\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall")
            [void]$roots.Add("Registry::HKEY_USERS\$($h.PSChildName)\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")
        }
    } catch {}
    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            try { $dn = (Get-ItemProperty -LiteralPath $key.PSPath -Name DisplayName -ErrorAction Stop).DisplayName } catch { continue }
            if ($dn) { [void]$names.Add("$dn".Trim()) }
        }
    }
    return $names
}

# Overrides the engine's Get-ArpEntries (used by the silent uninstall): also looks in
# the hives of signed-in users, so per-user installs of the customer are found even
# though the agent runs elevated (possibly as another admin account).
function Get-ArpEntries([string]$Pattern) {
    if (-not $Pattern) { return @() }
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    try {
        $roots += @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction Stop |
                    Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } |
                    ForEach-Object { "Registry::HKEY_USERS\$($_.PSChildName)\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall" })
    } catch {}
    $found = @(); $seen = @{}
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or -not $p.DisplayName) { continue }
            if ($p.SystemComponent -eq 1 -or $p.ParentKeyName) { continue }
            if (-not $p.UninstallString -and -not $p.QuietUninstallString) { continue }
            if ($p.DisplayName -notlike $Pattern) { continue }
            $sig = "$($p.DisplayName)|$($p.UninstallString)"
            if ($seen.ContainsKey($sig)) { continue }
            $seen[$sig] = $true
            $found += $p
        }
    }
    return $found
}

function Get-InstalledIdsEx {
    $found = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $raw = @()
    try { $raw = @(Get-InstalledIds) } catch {}
    $rawSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in $raw) { if ($r) { [void]$rawSet.Add("$r") } }
    $arp = $null
    try { $arp = Get-AllArpNames } catch {}
    $appx = @()
    try { $appx = @(Get-AppxPackage -AllUsers -ErrorAction Stop | ForEach-Object { "$($_.Name)" }) } catch {
        try { $appx = @(Get-AppxPackage -ErrorAction Stop | ForEach-Object { "$($_.Name)" }) } catch {}
    }
    $catalog = @($sync.Flat)
    foreach ($it in $catalog) {
        $id = "$($it.Id)"
        $hit = $rawSet.Contains($id) -or ($it.Choco -and $rawSet.Contains("$($it.Choco)"))
        if (-not $hit -and $it.Arp -and $arp) {
            foreach ($n in $arp) { if ($n -like "$($it.Arp)") { $hit = $true; break } }
        }
        if (-not $hit -and $script:AppxMap.ContainsKey($id)) {
            $pat = $script:AppxMap[$id]
            foreach ($a in $appx) { if ($a -like "$pat*") { $hit = $true; break } }
        }
        if ($hit) { [void]$found.Add($id) }
    }
    # keep non-catalog winget ids too (harmless; the console only marks catalog apps)
    foreach ($r in $rawSet) { [void]$found.Add($r) }
    return ,(@($found))
}

function Send-Ready {
    Write-Out 'Telepített programok felismerése...' 'Cyan'
    $ids = Get-InstalledIdsEx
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

# ---------------- Gépállapot-riport (read-only) ----------------
# Collects health data only: nothing on the PC is changed.
function New-HItem([string]$Section, [string]$Name, $Value, [string]$Level = 'info', [string]$Advice = '') {
    @{ Section = $Section; Name = $Name; Value = "$Value"; Level = $Level; Advice = $Advice }
}
function Format-HDate($d) { if ($d) { ([datetime]$d).ToString('yyyy.MM.dd.') } else { '-' } }
function Format-GB([double]$bytes) { '{0:N0} GB' -f ($bytes / 1GB) }

function Invoke-HCheck([string]$Section, [string]$Name, [scriptblock]$Block) {
    try { & $Block } catch { New-HItem $Section $Name 'Nem sikerült lekérdezni' 'info' }
}

function Get-HealthReport([switch]$Quick) {
    $items = New-Object System.Collections.ArrayList
    $add = { param($x) foreach ($i in @($x)) { if ($i) { [void]$items.Add($i) } } }
    $machine = @{ Pc = $env:COMPUTERNAME }
    $isLaptop = $false
    $isWin10 = $false
    $script:HIsWin10 = $false

    # ---- Rendszer ----
    Write-Out ' Rendszer...' 'Gray'
    $os = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch {}
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $machine.Manufacturer = "$($cs.Manufacturer)".Trim(); $machine.Model = "$($cs.Model)".Trim()
        $isLaptop = ($cs.PCSystemType -eq 2)
    } catch {}
    try {
        $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
        $machine.Serial = "$($bios.SerialNumber)".Trim()
        $machine.Bios = ("$($bios.SMBIOSBIOSVersion) ($(Format-HDate $bios.ReleaseDate))").Trim()
    } catch {}
    & $add (Invoke-HCheck 'Rendszer' 'Windows' {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $build = [int]$cv.CurrentBuild
        $cap = "$($os.Caption)".Trim()
        $script:HIsWin10 = ($build -lt 22000)
        $txt = "$cap $($cv.DisplayVersion) (build $build.$($cv.UBR))"
        $machine.Os = $txt
        if ($build -lt 22000) {
            New-HItem 'Rendszer' 'Windows' $txt 'bad' 'A Windows 10 támogatása 2025. október 14-én megszűnt, biztonsági frissítést már nem kap. Windows 11-re frissítés (vagy gépcsere) javasolt.'
        } else { New-HItem 'Rendszer' 'Windows' $txt 'ok' }
    })
    $isWin10 = [bool]$script:HIsWin10
    & $add (Invoke-HCheck 'Rendszer' 'Telepítés dátuma' { New-HItem 'Rendszer' 'Telepítés dátuma' (Format-HDate $os.InstallDate) 'info' })
    & $add (Invoke-HCheck 'Rendszer' 'Utolsó újraindítás' {
        $days = [int]((Get-Date) - $os.LastBootUpTime).TotalDays
        $v = "$(Format-HDate $os.LastBootUpTime) ($days napja)"
        if ($days -ge 14) { New-HItem 'Rendszer' 'Utolsó újraindítás' $v 'warn' 'Régóta nem volt újraindítva. Egy újraindítás sok lassulást és frissítési hibát megold.' }
        else { New-HItem 'Rendszer' 'Utolsó újraindítás' $v 'ok' }
    })
    & $add (Invoke-HCheck 'Rendszer' 'Függő újraindítás' {
        $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                   (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        if ($pending) { New-HItem 'Rendszer' 'Függő újraindítás' 'Igen' 'warn' 'Frissítések várnak újraindításra.' }
        else { New-HItem 'Rendszer' 'Függő újraindítás' 'Nincs' 'ok' }
    })
    if (-not $Quick) {
        & $add (Invoke-HCheck 'Rendszer' 'Windows aktiválás' {
            $lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f'" -ErrorAction Stop |
                   Select-Object -First 1
            if ($lic -and $lic.LicenseStatus -eq 1) { New-HItem 'Rendszer' 'Windows aktiválás' 'Aktiválva' 'ok' }
            else { New-HItem 'Rendszer' 'Windows aktiválás' 'Nincs aktiválva' 'bad' 'A Windows nincs aktiválva. Érvényes licenc szükséges.' }
        })
    }
    if ($sync.Cancel) { return $null }

    # ---- Hardver ----
    Write-Out ' Hardver...' 'Gray'
    & $add (Invoke-HCheck 'Hardver' 'Processzor' {
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        $machine.Cpu = "$($cpu.Name)".Trim()
        New-HItem 'Hardver' 'Processzor' ("$($cpu.Name)".Trim() + " ($($cpu.NumberOfCores) mag / $($cpu.NumberOfLogicalProcessors) szál)") 'info'
    })
    & $add (Invoke-HCheck 'Hardver' 'Memória (RAM)' {
        $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
        $total = ($mods | Measure-Object -Property Capacity -Sum).Sum
        $gb = [math]::Round($total / 1GB)
        $machine.Ram = "$gb GB"
        $slots = 0
        try { $slots = (Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Measure-Object -Property MemoryDevices -Sum).Sum } catch {}
        $speed = ($mods | Where-Object { $_.Speed } | Select-Object -First 1).Speed
        $v = "$gb GB ($($mods.Count) modul" + $(if ($slots -gt 0) { ", $slots foglalatból" } else { '' }) + $(if ($speed) { ", $speed MHz" } else { '' }) + ')'
        if ($gb -lt 8) {
            $adv = 'Kevés a memória a mai programokhoz, ez lassuláshoz vezet. RAM-bővítés javasolt (legalább 16 GB).'
            if ($slots -gt $mods.Count) { $adv += ' Van szabad memóriafoglalat.' }
            New-HItem 'Hardver' 'Memória (RAM)' $v $(if ($gb -lt 6) { 'bad' } else { 'warn' }) $adv
        } else { New-HItem 'Hardver' 'Memória (RAM)' $v 'ok' }
    })
    & $add (Invoke-HCheck 'Hardver' 'TPM / Secure Boot' {
        $tpm = $null; $sb = $null
        try { $t = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop; if ($t) { $tpm = ("$($t.SpecVersion)" -split ',')[0].Trim() } } catch {}
        try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop } catch {}
        $v = 'TPM ' + $(if ($tpm) { $tpm } else { 'nincs' }) + ' · Secure Boot ' + $(if ($sb -eq $true) { 'be' } elseif ($sb -eq $false) { 'ki' } else { 'nem támogatott' })
        if ($isWin10 -and (-not $tpm -or $tpm -lt '2.0')) {
            New-HItem 'Hardver' 'TPM / Secure Boot' $v 'warn' 'A Windows 11-hez TPM 2.0 kell; ez a gép hivatalosan nem frissíthető.'
        } else { New-HItem 'Hardver' 'TPM / Secure Boot' $v 'info' }
    })
    & $add (Invoke-HCheck 'Hardver' 'Eszközkezelő hibák' {
        $bad = @(Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.ConfigManagerErrorCode -and @(22, 45) -notcontains $_.ConfigManagerErrorCode })
        if ($bad.Count) {
            $names = ($bad | Select-Object -First 5 | ForEach-Object { if ($_.Name) { $_.Name } else { $_.DeviceID } }) -join '; '
            New-HItem 'Hardver' 'Eszközkezelő hibák' "$($bad.Count) eszköz: $names" 'warn' 'Hiányzó vagy hibás illesztőprogram. Illesztőprogram-frissítés javasolt.'
        } else { New-HItem 'Hardver' 'Eszközkezelő hibák' 'Nincs' 'ok' }
    })
    if ($sync.Cancel) { return $null }

    # ---- Tárolók ----
    Write-Out ' Tárolók...' 'Gray'
    $sysDisk = $null
    try { $sysDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop | Get-Disk -ErrorAction Stop).Number } catch {}
    $predict = @{}
    try { foreach ($p in @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop)) { $predict["$($p.InstanceName)"] = [bool]$p.PredictFailure } } catch {}
    try {
        foreach ($d in @(Get-PhysicalDisk -ErrorAction Stop | Where-Object { "$($_.BusType)" -notin @('USB', 'SD', 'MMC', 'File Backed Virtual') })) {
            $name = "$($d.FriendlyName)".Trim()
            $media = "$($d.MediaType)"; if ($media -eq 'Unspecified') { $media = '' }
            $parts = @((Format-GB $d.Size), $media, "$($d.BusType)") | Where-Object { $_ }
            $level = 'ok'; $adv = @()
            $rc = $null
            try { $rc = $d | Get-StorageReliabilityCounter -ErrorAction Stop } catch {}
            if ($rc) {
                if ($rc.Wear -ne $null -and $rc.Wear -gt 0) { $parts += "kopás $($rc.Wear)%" }
                if ($rc.Temperature) { $parts += "$($rc.Temperature) °C" }
                if ($rc.PowerOnHours) { $parts += "$('{0:N0}' -f $rc.PowerOnHours) üzemóra" }
                if ($rc.Wear -ge 80) { $level = 'bad'; $adv += 'Az SSD élettartama végéhez közeledik, csere javasolt.' }
                elseif ($rc.Wear -ge 50) { $level = 'warn'; $adv += 'Az SSD kopása jelentős, érdemes figyelni.' }
                if ($rc.Temperature -ge 60) { if ($level -eq 'ok') { $level = 'warn' }; $adv += 'Magas a meghajtó hőmérséklete.' }
                if ($rc.ReadErrorsUncorrected -gt 0) { $level = 'bad'; $adv += 'Javíthatatlan olvasási hibák. Adatmentés és csere javasolt.' }
            }
            if ("$($d.HealthStatus)" -ne 'Healthy') {
                $level = 'bad'; $adv += 'A meghajtó hibát jelez (SMART). Azonnali adatmentés és csere javasolt!'
            }
            if ($media -eq 'HDD' -and "$($d.DeviceId)" -eq "$sysDisk") {
                if ($level -eq 'ok') { $level = 'warn' }
                $adv += 'A Windows hagyományos merevlemezen (HDD) fut. SSD-re cserélve a gép többszörösen gyorsabb lenne.'
            }
            [void]$items.Add((New-HItem 'Tárolók' $name ($parts -join ' · ') $level ($adv -join ' ')))
        }
    } catch { [void]$items.Add((New-HItem 'Tárolók' 'Meghajtók' 'Nem sikerült lekérdezni' 'info')) }
    if ($predict.Values -contains $true) {
        [void]$items.Add((New-HItem 'Tárolók' 'SMART előrejelzés' 'Meghibásodás várható' 'bad' 'Legalább egy meghajtó közeli meghibásodást jelez. Azonnali adatmentés és csere javasolt!'))
    }
    try {
        foreach ($v in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
            if (-not $v.Size) { continue }
            $pct = [math]::Round(100 * $v.FreeSpace / $v.Size)
            $txt = "$(Format-GB $v.FreeSpace) szabad / $(Format-GB $v.Size) ($pct%)"
            $isSys = ($v.DeviceID -eq $env:SystemDrive)
            if ($pct -lt 10 -or ($isSys -and $v.FreeSpace -lt 10GB)) { $l = 'bad'; $a = 'Nagyon kevés a szabad hely, ez lassulást és frissítési hibákat okoz. Takarítás vagy nagyobb meghajtó javasolt.' }
            elseif ($pct -lt 20 -or ($isSys -and $v.FreeSpace -lt 25GB)) { $l = 'warn'; $a = 'Fogy a szabad hely, takarítás javasolt.' }
            else { $l = 'ok'; $a = '' }
            [void]$items.Add((New-HItem 'Tárolók' "Meghajtó $($v.DeviceID)" $txt $l $a))
        }
    } catch {}
    if ($sync.Cancel) { return $null }

    # ---- Akkumulátor ----
    $batt = $null
    try { $batt = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1 } catch {}
    if ($batt) {
        $isLaptop = $true
        Write-Out ' Akkumulátor...' 'Gray'
        & $add (Invoke-HCheck 'Akkumulátor' 'Akkumulátor állapota' {
            $xmlPath = Join-Path $env:TEMP ('hpctech-battery-' + [guid]::NewGuid().ToString('N') + '.xml')
            Start-Process -FilePath powercfg.exe -ArgumentList '/batteryreport', '/xml', '/output', "`"$xmlPath`"" -WindowStyle Hidden -Wait
            [xml]$x = Get-Content -LiteralPath $xmlPath -Raw -ErrorAction Stop
            Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue
            $b = @($x.BatteryReport.Batteries.Battery)[0]
            $design = [double]$b.DesignCapacity; $full = [double]$b.FullChargeCapacity
            if ($design -le 0) { throw 'no capacity' }
            $pct = [math]::Round(100 * $full / $design)
            $v = "$pct% az eredeti kapacitásból ($('{0:N0}' -f $full) / $('{0:N0}' -f $design) mWh)"
            if ($b.CycleCount) { $v += ", $($b.CycleCount) ciklus" }
            if ($pct -lt 60) { New-HItem 'Akkumulátor' 'Akkumulátor állapota' $v 'bad' 'Az akkumulátor erősen elhasználódott, csere javasolt.' }
            elseif ($pct -lt 80) { New-HItem 'Akkumulátor' 'Akkumulátor állapota' $v 'warn' 'Az akkumulátor kapacitása érezhetően csökkent.' }
            else { New-HItem 'Akkumulátor' 'Akkumulátor állapota' $v 'ok' }
        })
    }
    if ($sync.Cancel) { return $null }

    # ---- Biztonság ----
    Write-Out ' Biztonság...' 'Gray'
    & $add (Invoke-HCheck 'Biztonság' 'Vírusvédelem' {
        $others = @()
        try { $others = @(Get-CimInstance -Namespace root\SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop | Where-Object { $_.displayName -notmatch 'Windows Defender|Microsoft Defender' } | ForEach-Object { "$($_.displayName)" }) } catch {}
        $mp = $null
        try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch {}
        if ($mp -and $mp.AntivirusEnabled -and $mp.RealTimeProtectionEnabled) {
            $age = [int]$mp.AntivirusSignatureAge
            if ($age -gt 7) { New-HItem 'Biztonság' 'Vírusvédelem' "Microsoft Defender – a vírusdefiníciók $age naposak" 'warn' 'A vírusdefiníciók elavultak.' }
            else { New-HItem 'Biztonság' 'Vírusvédelem' 'Microsoft Defender – aktív, naprakész' 'ok' }
        } elseif ($others.Count) {
            New-HItem 'Biztonság' 'Vírusvédelem' ($others -join ', ') 'ok'
        } else {
            New-HItem 'Biztonság' 'Vírusvédelem' 'Nincs aktív vírusvédelem' 'bad' 'A gépen nem fut valós idejű vírusvédelem!'
        }
    })
    & $add (Invoke-HCheck 'Biztonság' 'Tűzfal' {
        $off = @(Get-NetFirewallProfile -ErrorAction Stop | Where-Object { -not $_.Enabled } | ForEach-Object { "$($_.Name)" })
        if ($off.Count) { New-HItem 'Biztonság' 'Tűzfal' ('Kikapcsolva: ' + ($off -join ', ')) 'warn' 'A Windows tűzfal egyes profiljai ki vannak kapcsolva.' }
        else { New-HItem 'Biztonság' 'Tűzfal' 'Bekapcsolva' 'ok' }
    })
    & $add (Invoke-HCheck 'Biztonság' 'Meghajtótitkosítás (BitLocker)' {
        $vol = $null
        try { $vol = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$($env:SystemDrive)'" -ErrorAction Stop } catch {}
        if (-not $vol) { New-HItem 'Biztonság' 'Meghajtótitkosítás (BitLocker)' 'Nem elérhető ezen a kiadáson' 'info' }
        elseif ($vol.ProtectionStatus -eq 1) { New-HItem 'Biztonság' 'Meghajtótitkosítás (BitLocker)' 'Bekapcsolva' 'ok' 'Ellenőrizd, hogy a helyreállítási kulcs el van-e mentve.' }
        elseif ($isLaptop) { New-HItem 'Biztonság' 'Meghajtótitkosítás (BitLocker)' 'Kikapcsolva' 'warn' 'Laptopnál javasolt a titkosítás: elvesztés vagy lopás esetén így nem férnek hozzá az adatokhoz.' }
        else { New-HItem 'Biztonság' 'Meghajtótitkosítás (BitLocker)' 'Kikapcsolva' 'info' }
    })
    & $add (Invoke-HCheck 'Biztonság' 'Felhasználói fiókok felügyelete (UAC)' {
        $lua = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction Stop).EnableLUA
        if ($lua -eq 0) { New-HItem 'Biztonság' 'Felhasználói fiókok felügyelete (UAC)' 'Kikapcsolva' 'bad' 'Az UAC ki van kapcsolva, így bármely program rendszergazdai joggal futhat.' }
        else { New-HItem 'Biztonság' 'Felhasználói fiókok felügyelete (UAC)' 'Bekapcsolva' 'ok' }
    })
    if ($sync.Cancel) { return $null }

    # ---- Frissítések ----
    Write-Out ' Frissítések...' 'Gray'
    $pendingTitles = @()
    & $add (Invoke-HCheck 'Frissítések' 'Utolsó Windows-frissítés' {
        $last = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if (-not $last) { throw 'none' }
        $days = [int]((Get-Date) - $last.InstalledOn).TotalDays
        $v = "$(Format-HDate $last.InstalledOn) ($days napja, $($last.HotFixID))"
        if ($days -gt 90) { New-HItem 'Frissítések' 'Utolsó Windows-frissítés' $v 'bad' 'Hónapok óta nem települt frissítés. Valószínűleg elakadt a Windows Update.' }
        elseif ($days -gt 45) { New-HItem 'Frissítések' 'Utolsó Windows-frissítés' $v 'warn' 'Régen települt frissítés.' }
        else { New-HItem 'Frissítések' 'Utolsó Windows-frissítés' $v 'ok' }
    })
    & $add (Invoke-HCheck 'Frissítések' 'Függő frissítések' {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $searcher.Online = $false        # last scan's cached result: fast, no download
        $res = $searcher.Search('IsInstalled=0 and IsHidden=0')
        $sw = 0; $drv = 0
        foreach ($u in $res.Updates) {
            if ($u.Type -eq 2) { $drv++ } else { $sw++ }
            $script:HPending += , "$($u.Title)"
        }
        $v = "$sw Windows-frissítés, $drv illesztőprogram (utolsó keresés alapján)"
        if ($sw -gt 0) { New-HItem 'Frissítések' 'Függő frissítések' $v 'warn' 'Telepítetlen Windows-frissítések vannak.' }
        else { New-HItem 'Frissítések' 'Függő frissítések' $v 'ok' }
    })
    if ($script:HPending) { $pendingTitles = @($script:HPending | Select-Object -First 30) }
    if ($sync.Cancel) { return $null }

    # ---- Stabilitás (30 nap) ----
    Write-Out ' Eseménynapló (30 nap)...' 'Gray'
    $since = (Get-Date).AddDays(-30)
    $countEv = {
        param($log, $provider, $ids)
        try { @(Get-WinEvent -FilterHashtable @{ LogName = $log; ProviderName = $provider; Id = $ids; StartTime = $since } -ErrorAction Stop).Count } catch { 0 }
    }
    & $add (Invoke-HCheck 'Stabilitás (30 nap)' 'Kékhalál (BSOD)' {
        $n = & $countEv 'System' 'Microsoft-Windows-WER-SystemErrorReporting' @(1001)
        if ($n -ge 3) { New-HItem 'Stabilitás (30 nap)' 'Kékhalál (BSOD)' "$n alkalom" 'bad' 'Ismétlődő rendszerösszeomlás: hardver- vagy illesztőprogram-hiba valószínű.' }
        elseif ($n -ge 1) { New-HItem 'Stabilitás (30 nap)' 'Kékhalál (BSOD)' "$n alkalom" 'warn' 'Előfordult rendszerösszeomlás.' }
        else { New-HItem 'Stabilitás (30 nap)' 'Kékhalál (BSOD)' 'Nem volt' 'ok' }
    })
    & $add (Invoke-HCheck 'Stabilitás (30 nap)' 'Váratlan leállás' {
        $n = & $countEv 'System' 'Microsoft-Windows-Kernel-Power' @(41)
        if ($n -ge 3) { New-HItem 'Stabilitás (30 nap)' 'Váratlan leállás' "$n alkalom" 'warn' 'A gép többször nem szabályosan állt le (áramszünet, lefagyás, tápegység).' }
        else { New-HItem 'Stabilitás (30 nap)' 'Váratlan leállás' $(if ($n) { "$n alkalom" } else { 'Nem volt' }) $(if ($n) { 'info' } else { 'ok' }) }
    })
    & $add (Invoke-HCheck 'Stabilitás (30 nap)' 'Lemezhibák' {
        $n = (& $countEv 'System' 'disk' @(7, 51, 153)) + (& $countEv 'System' 'Ntfs' @(55))
        if ($n -gt 0) { New-HItem 'Stabilitás (30 nap)' 'Lemezhibák' "$n bejegyzés" 'bad' 'A rendszer lemezhibákat naplózott. Adatmentés és a meghajtó ellenőrzése javasolt.' }
        else { New-HItem 'Stabilitás (30 nap)' 'Lemezhibák' 'Nem volt' 'ok' }
    })
    & $add (Invoke-HCheck 'Stabilitás (30 nap)' 'Hardverhibák (WHEA)' {
        $n = & $countEv 'System' 'Microsoft-Windows-WHEA-Logger' @(1, 17, 18, 19, 20, 46, 47)
        if ($n -gt 0) { New-HItem 'Stabilitás (30 nap)' 'Hardverhibák (WHEA)' "$n bejegyzés" 'warn' 'A processzor, a memória vagy a PCIe-eszközök hibát jeleztek.' }
        else { New-HItem 'Stabilitás (30 nap)' 'Hardverhibák (WHEA)' 'Nem volt' 'ok' }
    })
    & $add (Invoke-HCheck 'Stabilitás (30 nap)' 'Programösszeomlások' {
        $n = & $countEv 'Application' 'Application Error' @(1000)
        New-HItem 'Stabilitás (30 nap)' 'Programösszeomlások' $(if ($n) { "$n alkalom" } else { 'Nem volt' }) $(if ($n -ge 20) { 'warn' } else { 'info' })
    })
    if ($sync.Cancel) { return $null }

    # ---- Teljesítmény ----
    Write-Out ' Teljesítmény...' 'Gray'
    & $add (Invoke-HCheck 'Teljesítmény' 'Processzor-terhelés most' {
        $samples = @()
        for ($k = 0; $k -lt 3; $k++) {
            $samples += (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
            Start-Sleep -Milliseconds 700
        }
        $cpu = [math]::Round(($samples | Measure-Object -Average).Average)
        if ($cpu -ge 85) { New-HItem 'Teljesítmény' 'Processzor-terhelés most' "$cpu%" 'bad' 'A processzor tartósan túlterhelt. Nézd meg a sokat használó folyamatokat.' }
        elseif ($cpu -ge 60) { New-HItem 'Teljesítmény' 'Processzor-terhelés most' "$cpu%" 'warn' 'Magas a processzor terhelése.' }
        else { New-HItem 'Teljesítmény' 'Processzor-terhelés most' "$cpu%" 'ok' }
    })
    & $add (Invoke-HCheck 'Teljesítmény' 'Memóriahasználat most' {
        $os2 = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $usedPct = [math]::Round(100 * ($os2.TotalVisibleMemorySize - $os2.FreePhysicalMemory) / $os2.TotalVisibleMemorySize)
        $v = "$usedPct% ($('{0:N1}' -f (($os2.TotalVisibleMemorySize - $os2.FreePhysicalMemory) / 1MB)) / $('{0:N1}' -f ($os2.TotalVisibleMemorySize / 1MB)) GB)"
        if ($usedPct -ge 90) { New-HItem 'Teljesítmény' 'Memóriahasználat most' $v 'bad' 'Elfogyott a memória, a gép a lemezre lapoz, ez erős lassulást okoz. Programok bezárása vagy RAM-bővítés.' }
        elseif ($usedPct -ge 80) { New-HItem 'Teljesítmény' 'Memóriahasználat most' $v 'warn' 'Magas a memóriahasználat.' }
        else { New-HItem 'Teljesítmény' 'Memóriahasználat most' $v 'ok' }
    })
    & $add (Invoke-HCheck 'Teljesítmény' 'Legtöbb erőforrást használó folyamatok' {
        $cores = [Environment]::ProcessorCount
        # formatted perf counters need a previous sample: prime, wait, then read
        $null = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop
        $null = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 1500
        $procs = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop |
                   Where-Object { $_.Name -ne '_Total' -and $_.Name -ne 'Idle' -and $_.IDProcess -ne 0 })
        $byCpu = $procs | Sort-Object PercentProcessorTime -Descending | Select-Object -First 5 |
                 Where-Object { $_.PercentProcessorTime -gt 0 } |
                 ForEach-Object { '{0} {1}%' -f ($_.Name -replace '#\d+$', ''), [math]::Round($_.PercentProcessorTime / $cores) }
        $byRam = $procs | Sort-Object WorkingSetPrivate -Descending | Select-Object -First 5 |
                 ForEach-Object { '{0} {1:N0} MB' -f ($_.Name -replace '#\d+$', ''), ($_.WorkingSetPrivate / 1MB) }
        $v = 'CPU: ' + $(if ($byCpu) { ($byCpu -join ', ') } else { 'nincs jelentős terhelés' }) + ' | RAM: ' + ($byRam -join ', ')
        New-HItem 'Teljesítmény' 'Legtöbb erőforrást használó folyamatok' $v 'info'
    })
    & $add (Invoke-HCheck 'Teljesítmény' 'Lemezaktivitás most' {
        $d = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop
        $busy = [math]::Min(100, [int]$d.PercentDiskTime)
        $v = "$busy% foglalt · sor: $($d.CurrentDiskQueueLength)"
        if ($busy -ge 90) { New-HItem 'Teljesítmény' 'Lemezaktivitás most' $v 'warn' 'A meghajtó folyamatosan dolgozik (HDD-n ez tipikus lassulási ok).' }
        else { New-HItem 'Teljesítmény' 'Lemezaktivitás most' $v 'ok' }
    })
    & $add (Invoke-HCheck 'Teljesítmény' 'Automatikusan induló programok' {
        $n = @(Get-CimInstance Win32_StartupCommand -ErrorAction Stop).Count
        if ($n -gt 15) { New-HItem 'Teljesítmény' 'Automatikusan induló programok' "$n db" 'warn' 'Sok program indul a Windows-szal, ez lassítja az indulást. Gépgyorsítás javasolt.' }
        else { New-HItem 'Teljesítmény' 'Automatikusan induló programok' "$n db" 'ok' }
    })
    if (-not $Quick) {
        & $add (Invoke-HCheck 'Teljesítmény' 'Ideiglenes fájlok' {
            $sum = 0
            foreach ($p in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp'), (Join-Path $env:SystemRoot 'SoftwareDistribution\Download'))) {
                if ($p -and (Test-Path -LiteralPath $p)) {
                    $sum += (Get-ChildItem -LiteralPath $p -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                }
            }
            $gb = [math]::Round($sum / 1GB, 1)
            if ($gb -ge 5) { New-HItem 'Teljesítmény' 'Ideiglenes fájlok' "$gb GB" 'warn' 'Sok ideiglenes fájl gyűlt össze, ezek biztonságosan törölhetők.' }
            else { New-HItem 'Teljesítmény' 'Ideiglenes fájlok' "$gb GB" 'ok' }
        })
    }

    $machine.Type = $(if ($isLaptop) { 'Laptop' } else { 'Asztali gép' })
    return @{
        Generated = (Get-Date).ToString('yyyy.MM.dd. HH:mm')
        Machine   = $machine
        Items     = @($items)
        Pending   = @($pendingTitles)
    }
}

function Job-Health {
    Write-Out 'Gépállapot felmérése (csak lekérdezés, semmi nem változik a gépen)...' 'Cyan'
    Send-UI @{ T = 'progress'; Done = 0; Total = 1; Name = 'Gépállapot felmérése' }
    $script:HPending = @()
    $r = Get-HealthReport
    if (-not $r) { Write-Out 'Felmérés megszakítva.' 'Yellow'; return }
    $bad = @($r.Items | Where-Object { $_.Level -eq 'bad' }).Count
    $warn = @($r.Items | Where-Object { $_.Level -eq 'warn' }).Count
    Write-Out "Felmérés kész: $bad súlyos, $warn figyelmeztetés." $(if ($bad) { 'Yellow' } else { 'Green' })
    Send-UI @{ T = 'health'; Report = $r }
}

# ---------------- Illesztőprogram-frissítések ----------------
# Job-DriverScan lists available driver / BIOS / firmware updates from Windows
# Update (any PC) and the vendor tool (Dell, Lenovo, HP). Job-DriverInstall
# installs only the items the technician ticked, by their scan keys.
$script:DriverCache = New-Object System.Collections.ArrayList
$script:DrvNotes = New-Object System.Collections.ArrayList

function Get-DrvProp($o, [string]$Name) {
    if ($o -and $o.PSObject.Properties[$Name]) { return "$($o.$Name)".Trim() }
    return ''
}
function Get-DrvVersionFromTitle([string]$t) {
    $m = [regex]::Matches($t, '\d+(\.\d+){2,}')
    if ($m.Count) { return $m[$m.Count - 1].Value }
    return ''
}
function Get-DrvKind([string]$text) {
    if ($text -match 'BIOS|UEFI') { return 'bios' }
    if ($text -match 'Firmware') { return 'firmware' }
    if ($text -match 'Application|Software|Utility|Alkalmaz') { return 'app' }
    return 'driver'
}
function Format-DrvSize($bytes) {
    try { $b = [double]$bytes } catch { return '' }
    if ($b -le 0) { return '' }
    if ($b -lt 1MB) { return '<1 MB' }
    return ('{0:N0} MB' -f ($b / 1MB))
}
function New-DrvItem([string]$Source, [string]$Name, [string]$Kind, [string]$Category, [string]$Current, [string]$New,
                     [string]$Date, $Size, [bool]$Installable, $Ref) {
    $key = '{0}:{1}' -f ($Source.ToLower() -replace '[^a-z]', ''), $script:DriverCache.Count
    [void]$script:DriverCache.Add(@{ Key = $key; Source = $Source; Kind = $Kind; Name = $Name; Ref = $Ref; Installable = $Installable })
    return @{ Key = $key; Source = $Source; Name = $Name; Kind = $Kind; Category = $Category; Current = $Current; New = $New
              Date = $Date; Size = (Format-DrvSize $Size); Installable = $Installable }
}
function Add-DrvNote([string]$Text) { [void]$script:DrvNotes.Add($Text); Write-Out "  $Text" 'Yellow' }

function Invoke-DrvProcess([string]$File, [string[]]$Arguments, [int]$TimeoutMin = 30) {
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -WindowStyle Hidden -PassThru -ErrorAction Stop
    if (-not $p.WaitForExit($TimeoutMin * 60000)) { try { $p.Kill() } catch {}; throw "időtúllépés ($TimeoutMin perc)" }
    return $p.ExitCode
}
function Invoke-DrvDownload([string]$Url) {
    $dir = Join-Path $env:TEMP 'hpctech-drivers'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $name = [IO.Path]::GetFileName(([uri]$Url).AbsolutePath)
    $file = Join-Path $dir $name
    Write-Out "  Letöltés: $name" 'Gray'
    (New-Object Net.WebClient).DownloadFile($Url, $file)
    return $file
}

# ---- Windows Update ----
function Get-WuDriverUpdates {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $criteria = "IsInstalled=0 and Type='Driver' and IsHidden=0"
    $res = $null
    try { $searcher.ServerSelection = 2; $res = $searcher.Search($criteria) }   # 2 = Windows Update, not WSUS
    catch { $searcher.ServerSelection = 0; $res = $searcher.Search($criteria) }

    $installed = @{}
    try {
        foreach ($d in @(Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop)) {
            $hw = "$($d.HardWareID)".ToLower()
            if ($hw -and -not $installed.ContainsKey($hw)) { $installed[$hw] = "$($d.DriverVersion)" }
        }
    } catch {}

    foreach ($u in $res.Updates) {
        $hw = "$($u.DriverHardwareID)".ToLower()
        $cur = ''; if ($hw -and $installed.ContainsKey($hw)) { $cur = $installed[$hw] }
        $kind = 'driver'; if ("$($u.DriverClass)" -match 'Firmware') { $kind = 'firmware' }
        $date = ''; try { if ($u.DriverVerDate) { $date = ([datetime]$u.DriverVerDate).ToString('yyyy.MM.dd.') } } catch {}
        $size = 0; try { $size = $u.MaxDownloadSize } catch {}
        New-DrvItem 'Windows Update' "$($u.Title)" $kind "$($u.DriverClass)" $cur (Get-DrvVersionFromTitle "$($u.Title)") $date $size $true $u
    }
}

function Install-WuDriver($d) {
    $u = $d.Ref
    $session = New-Object -ComObject Microsoft.Update.Session
    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    if (-not $u.EulaAccepted) { $u.AcceptEula() }
    [void]$coll.Add($u)
    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll
    $dr = $dl.Download()
    if ($dr.ResultCode -ne 2 -and $dr.ResultCode -ne 3) { Write-Out "  Letöltés sikertelen (kód: $($dr.ResultCode))" 'Red'; return 'Failed' }
    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
    try { $inst.ForceQuiet = $true } catch {}
    $ir = $inst.Install()
    if ($ir.ResultCode -eq 2 -or $ir.ResultCode -eq 3) { if ($ir.RebootRequired) { return 'Reboot' }; return 'OK' }
    Write-Out "  Telepítés sikertelen (kód: $($ir.ResultCode), HResult: $('0x{0:X8}' -f $ir.HResult))" 'Red'
    return 'Failed'
}

# ---- Dell (Dell Command Update) ----
function Get-DcuCli {
    foreach ($p in @("$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe", "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe")) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}
function Get-DellUpdates {
    $cli = Get-DcuCli
    if (-not $cli) {
        $app = $sync.Flat | Where-Object { $_.Id -eq 'Dell.CommandUpdate' } | Select-Object -First 1
        if ($app) {
            Write-Out '  A Dell Command Update hiányzik, telepítés...' 'Gray'
            [void](Install-App $app)
            $cli = Get-DcuCli
            if ($cli) { Add-DrvNote 'A kereséshez telepítve lett a Dell Command Update.' }
        }
    }
    if (-not $cli) { Add-DrvNote 'Dell Command Update nem érhető el, ezért csak a Windows Update-es lista készült el.'; return }
    $dir = Join-Path $env:TEMP ('hpctech-dcu-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $code = Invoke-DrvProcess $cli @('/scan', '-silent', "-report=`"$dir`"") 20
    $xmlFile = Get-ChildItem -LiteralPath $dir -Filter '*.xml' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $xmlFile) {
        if ($code -ne 0 -and $code -ne 500) { Add-DrvNote "Dell Command Update keresési hiba (kód: $code)." }
        return
    }
    [xml]$x = Get-Content -LiteralPath $xmlFile.FullName -Raw
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($u in @($x.updates.update)) {
        if (-not $u) { continue }
        $file = Get-DrvProp $u 'file'
        $cat = @((Get-DrvProp $u 'category'), (Get-DrvProp $u 'urgency')) | Where-Object { $_ }
        New-DrvItem 'Dell' (Get-DrvProp $u 'name') (Get-DrvKind (Get-DrvProp $u 'type')) ($cat -join ' · ') '' (Get-DrvProp $u 'version') `
            (Get-DrvProp $u 'date') (Get-DrvProp $u 'bytes') ([bool]$file) @{ File = $file }
    }
}
function Install-DellUpdate($d) {
    $f = "$($d.Ref.File)"
    $url = $(if ($f -match '^https?://') { $f } else { 'https://downloads.dell.com/' + $f.TrimStart('/') })
    $exe = Invoke-DrvDownload $url
    $code = Invoke-DrvProcess $exe @('/s', "/l=`"$exe.log`"")
    Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
    switch ($code) {
        0 { return 'OK' }
        2 { return 'Reboot' }
        6 { return 'Reboot' }
        3 { return 'Already' }
    }
    Write-Out "  A Dell csomag hibakóddal tért vissza: $code" 'Red'
    return 'Failed'
}

# ---- Lenovo (LSUClient) ----
function Import-GalleryModule([string]$Name) {
    if (-not (Get-Module -ListAvailable -Name $Name)) {
        Write-Out "  $Name modul telepítése (PowerShell Gallery)..." 'Gray'
        $nuget = Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' }
        if (-not $nuget) { Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers -ErrorAction Stop | Out-Null }
        Install-Module -Name $Name -Repository PSGallery -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
        Add-DrvNote "A kereséshez telepítve lett a(z) $Name PowerShell-modul."
    }
    Import-Module $Name -ErrorAction Stop
}
function Get-LenovoUpdates {
    Import-GalleryModule 'LSUClient'
    foreach ($p in @(Get-LSUpdate -ErrorAction Stop)) {
        if (-not $p) { continue }
        $title = Get-DrvProp $p 'Title'
        $type = Get-DrvProp $p 'Type'
        $cat = Get-DrvProp $p 'Category'
        $date = Get-DrvProp $p 'ReleaseDate'
        try { if ($date) { $date = ([datetime]$p.ReleaseDate).ToString('yyyy.MM.dd.') } } catch {}
        New-DrvItem 'Lenovo' $title (Get-DrvKind "$type $cat $title") $cat '' (Get-DrvProp $p 'Version') $date 0 $true $p
    }
}
function Install-LenovoUpdate($d) {
    $p = $d.Ref
    $null = $p | Save-LSUpdate -ErrorAction Stop
    $r = @($p | Install-LSUpdate -ErrorAction Stop) | Select-Object -First 1
    if ($r -and $r.PSObject.Properties['Success'] -and -not $r.Success) {
        Write-Out "  Sikertelen (kód: $(Get-DrvProp $r 'ExitCode'))" 'Red'
        return 'Failed'
    }
    if ((Get-DrvProp $r 'PendingAction') -match 'REBOOT|SHUTDOWN') { return 'Reboot' }
    return 'OK'
}

# ---- HP (HP Image Assistant) ----
function Initialize-Hpia {
    $root = Join-Path $env:ProgramData 'HPCTech\HPIA'
    $exe = Join-Path $root 'HPImageAssistant.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    Write-Out '  HP Image Assistant letöltése...' 'Gray'
    $base = 'https://ftp.hp.com/pub/caps-softpaq/cmit/'
    $page = (Invoke-WebRequest -Uri ($base + 'HPIA.html') -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).Content
    $m = [regex]::Match($page, 'href="([^"]*hp-hpia-[\d.]+\.exe)"', 'IgnoreCase')
    if (-not $m.Success) { throw 'a HP Image Assistant letöltési linkje nem található' }
    $url = $m.Groups[1].Value
    if ($url -notmatch '^https?://') { $url = $base + $url.TrimStart('/') }
    $setup = Invoke-DrvDownload $url
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $code = Invoke-DrvProcess $setup @('/s', '/e', '/f', "`"$root`"") 10
    Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $exe)) { throw "a HP Image Assistant kicsomagolása nem sikerült (kód: $code)" }
    Add-DrvNote 'A kereséshez letöltésre került a HP Image Assistant (ProgramData\HPCTech\HPIA).'
    return $exe
}
function Get-HpUpdates {
    $exe = Initialize-Hpia
    $rep = Join-Path $env:TEMP ('hpctech-hpia-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $rep -Force | Out-Null
    Write-Out '  HP Image Assistant elemzés (több percig is tarthat)...' 'Gray'
    $code = Invoke-DrvProcess $exe @('/Operation:Analyze', '/Category:All', '/Selection:All', '/Action:List', '/Silent', "/ReportFolder:`"$rep`"") 30
    $xmlFile = Get-ChildItem -LiteralPath $rep -Filter '*.xml' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $xmlFile) { Add-DrvNote "HP Image Assistant: nincs riport (kód: $code)."; return }
    [xml]$x = Get-Content -LiteralPath $xmlFile.FullName -Raw
    $kinds = @{ BIOS = 'bios'; Drivers = 'driver'; Firmware = 'firmware'; Software = 'app' }
    foreach ($sec in @('BIOS', 'Firmware', 'Drivers', 'Software')) {
        $node = $x.HPIA.Recommendations.$sec
        if (-not $node) { continue }
        foreach ($r in @($node.Recommendation)) {
            if (-not $r) { continue }
            $id = "$($r.Solution.Softpaq.Id)".Trim()
            $name = "$($r.Solution.Softpaq.Name)".Trim(); if (-not $name) { $name = Get-DrvProp $r 'TargetComponent' }
            New-DrvItem 'HP' $name $kinds[$sec] (Get-DrvProp $r 'TargetComponent') (Get-DrvProp $r 'TargetVersion') (Get-DrvProp $r 'ReferenceVersion') `
                '' 0 ([bool]($id -match '^sp\d+$')) @{ Id = $id }
        }
    }
}
function Install-HpSoftpaq($d) {
    $n = [int](("$($d.Ref.Id)") -replace '\D', '')
    $lo = [int]([math]::Floor(($n - 1) / 500) * 500 + 1)
    $exe = Invoke-DrvDownload ("https://ftp.hp.com/pub/softpaq/sp{0}-{1}/sp{2}.exe" -f $lo, ($lo + 499), $n)
    $code = Invoke-DrvProcess $exe @('/s')
    Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
    if ($code -eq 0) { return 'OK' }
    if ($code -eq 3010 -or $code -eq 1641) { return 'Reboot' }
    Write-Out "  A SoftPaq hibakóddal tért vissza: $code" 'Red'
    return 'Failed'
}

# ---- jobs ----
function Test-OnBattery {
    try { $b = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1; if ($b -and $b.BatteryStatus -eq 1) { return $true } } catch {}
    return $false
}
function Suspend-BitLockerOnce {
    if ($script:BlSuspended) { return }
    $script:BlSuspended = $true
    try {
        $vol = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$($env:SystemDrive)'" -ErrorAction Stop
        if ($vol -and $vol.ProtectionStatus -eq 1) {
            $code = Invoke-DrvProcess "$env:SystemRoot\System32\manage-bde.exe" @('-protectors', '-disable', $env:SystemDrive, '-RebootCount', '1') 2
            if ($code -eq 0) { Write-Out '  BitLocker felfüggesztve a következő újraindításig (BIOS-frissítés miatt).' 'Yellow' }
            else { Write-Out "  [!] BitLocker felfüggesztése nem sikerült (kód: $code)." 'Yellow' }
        }
    } catch {}
}

function Job-DriverScan {
    $script:DriverCache = New-Object System.Collections.ArrayList
    $script:DrvNotes = New-Object System.Collections.ArrayList
    $items = New-Object System.Collections.ArrayList
    $mf = "$($sync.Manufacturer)"
    Write-Out 'Illesztőprogram-frissítések keresése (csak lekérdezés)...' 'Cyan'

    Send-UI @{ T = 'progress'; Done = 0; Total = 2; Name = 'Windows Update' }
    Write-Out ' Windows Update (1-3 percig is tarthat)...' 'Gray'
    try { foreach ($i in @(Get-WuDriverUpdates)) { if ($i) { [void]$items.Add($i) } } }
    catch { Add-DrvNote "Windows Update: a keresés nem sikerült ($($_.Exception.Message))." }
    if ($sync.Cancel) { Write-Out 'Keresés megszakítva.' 'Yellow'; return }

    Send-UI @{ T = 'progress'; Done = 1; Total = 2; Name = "Gyártói frissítések ($mf)" }
    $vendor = $null
    if ($mf -match 'Dell') { $vendor = 'Dell' } elseif ($mf -match 'Lenovo') { $vendor = 'Lenovo' } elseif ($mf -match 'HP|Hewlett') { $vendor = 'HP' }
    if ($vendor) {
        Write-Out " $vendor gyártói frissítések..." 'Gray'
        try {
            $found = switch ($vendor) { 'Dell' { @(Get-DellUpdates) } 'Lenovo' { @(Get-LenovoUpdates) } 'HP' { @(Get-HpUpdates) } }
            foreach ($i in @($found)) { if ($i -is [hashtable]) { [void]$items.Add($i) } }
        } catch { Add-DrvNote "$($vendor): a gyártói keresés nem sikerült ($($_.Exception.Message))." }
    } else {
        Add-DrvNote "A gyártóhoz ($mf) nincs parancssoros frissítő, ezért csak a Windows Update-es lista érhető el."
    }
    Write-Out "Keresés kész: $($items.Count) elérhető frissítés." 'Green'
    Send-UI @{ T = 'drivers'; Items = @($items); Notes = @($script:DrvNotes) }
}

function Job-DriverInstall {
    $sel = @(foreach ($k in @($sync.JobIds)) { $script:DriverCache | Where-Object { $_.Key -eq "$k" } | Select-Object -First 1 })
    $sel = @($sel | Where-Object { $_ })
    # BIOS / firmware last
    $sel = @(@($sel | Where-Object { @('bios', 'firmware') -notcontains $_.Kind }) + @($sel | Where-Object { @('bios', 'firmware') -contains $_.Kind }))
    $n = $sel.Count; $i = 0
    $results = New-Object System.Collections.ArrayList
    $script:BlSuspended = $false
    foreach ($d in $sel) { Send-UI @{ T = 'driver'; Key = $d.Key; Status = 'Queued' } }
    foreach ($d in $sel) {
        if ($sync.Cancel) { Send-UI @{ T = 'driver'; Key = $d.Key; Status = 'Cancelled' }; continue }
        Send-UI @{ T = 'progress'; Done = $i; Total = $n; Name = $d.Name }
        Send-UI @{ T = 'driver'; Key = $d.Key; Status = 'Running' }
        Write-Out ''
        Write-Out " [$($d.Source)] $($d.Name)" 'White'
        $st = 'Failed'
        try {
            if (-not $d.Installable) { $st = 'Skipped' }
            elseif (@('bios', 'firmware') -contains $d.Kind -and (Test-OnBattery)) {
                Write-Out '  [!] A gép akkumulátorról megy: BIOS/firmware csak töltőre dugva frissíthető.' 'Yellow'
                $st = 'Skipped'
            } else {
                if ($d.Kind -eq 'bios') { Suspend-BitLockerOnce }
                $st = switch ($d.Source) {
                    'Windows Update' { Install-WuDriver $d }
                    'Dell'           { Install-DellUpdate $d }
                    'Lenovo'         { Install-LenovoUpdate $d }
                    'HP'             { Install-HpSoftpaq $d }
                    default          { 'Skipped' }
                }
                $st = "$(@($st)[-1])"
            }
        } catch { Write-Out "  [!!] $($_.Exception.Message)" 'Red'; $st = 'Failed' }
        $i++
        $color = 'Green'; if ($st -eq 'Failed') { $color = 'Red' } elseif ($st -ne 'OK' -and $st -ne 'Already') { $color = 'Yellow' }
        Write-Out "  -> $st" $color
        Send-UI @{ T = 'driver'; Key = $d.Key; Status = $st }
        [void]$results.Add(@{ Name = $d.Name; Status = $st; Via = $d.Source })
    }
    Send-UI @{ T = 'done'; Results = @($results) }
}

# ---------------- Gépgyorsítás: automatikusan induló programok + takarítás ----------------
# Startup entries are switched on/off exactly like Task Manager does it: via the
# StartupApproved registry values (byte 0x02 = enabled, 0x03 = disabled). The Run
# entry / shortcut itself is never deleted, so everything is reversible.
$script:StartupSources = @(
    @{ Hive = 'HKCU'; Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run'; Scope = 'Felhasználó' },
    @{ Hive = 'HKLM'; Run = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run'; Scope = 'Minden felhasználó' },
    @{ Hive = 'HKLM'; Run = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run32'; Scope = 'Minden felhasználó (32 bites)' }
)
function Get-ApprovedPath([string]$Hive, [string]$Sub) { "$($Hive):\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$Sub" }

function Get-StartupEnabled([string]$Hive, [string]$Sub, [string]$Name) {
    try {
        $v = (Get-ItemProperty -LiteralPath (Get-ApprovedPath $Hive $Sub) -Name $Name -ErrorAction Stop).$Name
        if ($v -is [byte[]] -and $v.Length -gt 0) { return (($v[0] -band 1) -eq 0) }
    } catch {}
    return $true
}
function Get-ExeFromCommand([string]$cmd) {
    $c = [Environment]::ExpandEnvironmentVariables($cmd.Trim())
    if ($c.StartsWith('"')) { $e = $c.IndexOf('"', 1); if ($e -gt 1) { return $c.Substring(1, $e - 1) } }
    $m = [regex]::Match($c, '^(.+?\.(exe|cmd|bat|com|lnk))\b', 'IgnoreCase')
    if ($m.Success) { return $m.Groups[1].Value }
    return ($c -split '\s+')[0]
}
function Get-Publisher([string]$exe) {
    try { if ($exe -and (Test-Path -LiteralPath $exe)) { return "$((Get-Item -LiteralPath $exe).VersionInfo.CompanyName)".Trim() } } catch {}
    return ''
}

function Get-StartupItems {
    $items = New-Object System.Collections.ArrayList
    foreach ($src in $script:StartupSources) {
        try { $props = Get-ItemProperty -LiteralPath $src.Run -ErrorAction Stop } catch { continue }
        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -like 'PS*') { continue }
            $cmd = "$($p.Value)"
            if (-not $cmd) { continue }
            $exe = Get-ExeFromCommand $cmd
            [void]$items.Add(@{
                Key = "$($src.Hive)|$($src.Approved)|$($p.Name)"; Name = $p.Name; Command = $cmd; Scope = $src.Scope
                Publisher = (Get-Publisher $exe); Enabled = (Get-StartupEnabled $src.Hive $src.Approved $p.Name)
            })
        }
    }
    foreach ($f in @(@{ Dir = [Environment]::GetFolderPath('Startup'); Hive = 'HKCU'; Scope = 'Felhasználó (Indítópult mappa)' },
                     @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Hive = 'HKLM'; Scope = 'Minden felhasználó (Indítópult mappa)' })) {
        if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $f.Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
            $target = $file.FullName
            if ($file.Extension -eq '.lnk') {
                try { $target = (New-Object -ComObject WScript.Shell).CreateShortcut($file.FullName).TargetPath } catch {}
            }
            [void]$items.Add(@{
                Key = "$($f.Hive)|StartupFolder|$($file.Name)"; Name = [IO.Path]::GetFileNameWithoutExtension($file.Name); Command = $target
                Scope = $f.Scope; Publisher = (Get-Publisher $target); Enabled = (Get-StartupEnabled $f.Hive 'StartupFolder' $file.Name)
            })
        }
    }
    return @($items | Sort-Object { -not $_.Enabled }, { $_.Name })
}

function Send-StartupList {
    $list = @(Get-StartupItems)
    $on = @($list | Where-Object { $_.Enabled }).Count
    Write-Out "Automatikusan induló programok: $($list.Count) db, ebből $on bekapcsolva." 'Gray'
    Send-UI @{ T = 'startup'; Items = $list }
}

function Job-StartupList {
    Write-Out 'Automatikusan induló programok lekérdezése...' 'Cyan'
    Send-StartupList
}

function Job-StartupSet([bool]$Enable) {
    $known = @{}; foreach ($it in @(Get-StartupItems)) { $known[$it.Key] = $it }
    $results = New-Object System.Collections.ArrayList
    foreach ($k in @($sync.JobIds)) {
        $it = $known["$k"]
        if (-not $it) { Write-Out "  Ismeretlen tétel: $k" 'Yellow'; continue }
        $parts = "$k" -split '\|', 3
        $path = Get-ApprovedPath $parts[0] $parts[1]
        try {
            if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
            $bytes = New-Object byte[] 12
            if ($Enable) { $bytes[0] = 2 } else {
                $bytes[0] = 3
                [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()).CopyTo($bytes, 4)
            }
            New-ItemProperty -LiteralPath $path -Name $parts[2] -PropertyType Binary -Value $bytes -Force | Out-Null
            Write-Out ("  {0}: {1}" -f $it.Name, $(if ($Enable) { 'bekapcsolva' } else { 'kikapcsolva' })) 'Green'
            [void]$results.Add(@{ Name = $it.Name; Status = 'OK'; Via = 'startup' })
        } catch {
            Write-Out "  [!!] $($it.Name): $($_.Exception.Message)" 'Red'
            [void]$results.Add(@{ Name = $it.Name; Status = 'Failed'; Via = 'startup' })
        }
    }
    Send-StartupList
    Send-UI @{ T = 'done'; Results = @($results) }
}
function Job-StartupOff { Job-StartupSet $false }
function Job-StartupOn { Job-StartupSet $true }

function Remove-OldFiles([string]$Path, [int]$MinAgeHours = 24) {
    # Deletes files older than MinAgeHours under Path (in-use files are skipped); returns bytes freed
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 0 }
    $limit = (Get-Date).AddHours(-$MinAgeHours)
    $freed = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue)) {
        if ($sync.Cancel) { break }
        if ($f.LastWriteTime -gt $limit) { continue }
        try { $len = $f.Length; Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $freed += $len } catch {}
    }
    foreach ($d in @(Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
        try { if (-not (Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction Stop | Select-Object -First 1)) { Remove-Item -LiteralPath $d.FullName -Force -ErrorAction Stop } } catch {}
    }
    return $freed
}

function Job-Cleanup {
    Write-Out 'Ideiglenes fájlok takarítása (csak 1 napnál régebbi, nem használt fájlok)...' 'Cyan'
    $drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction SilentlyContinue
    $before = $(if ($drive) { [double]$drive.FreeSpace } else { 0 })
    $win = $env:SystemRoot
    $steps = @(
        @{ Name = 'Felhasználói ideiglenes fájlok'; Path = $env:TEMP },
        @{ Name = 'Windows ideiglenes fájlok'; Path = (Join-Path $win 'Temp') },
        @{ Name = 'Hibajelentések (WER)'; Path = (Join-Path $env:ProgramData 'Microsoft\Windows\WER') },
        @{ Name = 'Windows Update letöltések'; Path = (Join-Path $win 'SoftwareDistribution\Download'); Wu = $true },
        @{ Name = 'Kézbesítésoptimalizálás gyorsítótár'; Do = 'DO' }
    )
    $details = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($s in $steps) {
        if ($sync.Cancel) { break }
        Send-UI @{ T = 'progress'; Done = $i; Total = $steps.Count; Name = $s.Name }
        $freed = 0
        try {
            if ($s.Do -eq 'DO') {
                if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
                    $sz = 0; try { $sz = [double](Get-DOConfig -ErrorAction Stop).CacheSizeBytes } catch {}
                    Delete-DeliveryOptimizationCache -Force -ErrorAction Stop | Out-Null
                    $freed = $sz
                }
            } elseif ($s.Wu) {
                $svc = @('wuauserv', 'bits') | ForEach-Object { Get-Service $_ -ErrorAction SilentlyContinue } | Where-Object { $_.Status -eq 'Running' }
                foreach ($x in $svc) { try { Stop-Service $x.Name -Force -ErrorAction Stop } catch {} }
                $freed = Remove-OldFiles $s.Path 0
                foreach ($x in $svc) { try { Start-Service $x.Name -ErrorAction Stop } catch {} }
            } else {
                $freed = Remove-OldFiles $s.Path 24
            }
        } catch { Write-Out "  [!] $($s.Name): $($_.Exception.Message)" 'Yellow' }
        $mb = [math]::Round($freed / 1MB)
        Write-Out ("  {0}: {1:N0} MB" -f $s.Name, $mb) 'Gray'
        [void]$details.Add(@{ Name = $s.Name; MB = $mb })
        $i++
    }
    $drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction SilentlyContinue
    $after = $(if ($drive) { [double]$drive.FreeSpace } else { 0 })
    $total = [math]::Max(0, [math]::Round(($after - $before) / 1MB))
    $free = $(if ($drive) { [math]::Round($after / 1GB, 1) } else { 0 })
    Write-Out ("Takarítás kész: kb. {0:N0} MB felszabadult, {1} GB szabad a {2} meghajtón." -f $total, $free, $env:SystemDrive) 'Green'
    Send-UI @{ T = 'cleanup'; FreedMB = $total; FreeGB = $free; Details = @($details) }
    Send-UI @{ T = 'done'; Results = @(@{ Name = 'Ideiglenes fájlok takarítása'; Status = 'OK'; Via = "$total MB" }) }
}

# Used by the CI self-test: everything except winget.
function Job-SelfTest {
    $catalog = Get-AgentCatalog
    $sync.Flat = $catalog.Flat
    $missing = @('Install-App', 'Uninstall-App', 'Update-All', 'Get-Tweaks', 'Invoke-Tweak', 'Initialize-Winget', 'Get-InstalledIds', 'Get-InstalledIdsEx',
                 'Invoke-SilentArpUninstall', 'Test-OemMatch', 'New-RestorePoint', 'Get-HealthReport',
                 'Job-DriverScan', 'Job-DriverInstall', 'Job-StartupList', 'Job-StartupOff', 'Job-StartupOn', 'Job-Cleanup', 'Get-WuDriverUpdates', 'Get-DellUpdates', 'Get-LenovoUpdates', 'Get-HpUpdates') | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    $health = 0
    try { $script:HPending = @(); $hr = Get-HealthReport -Quick; if ($hr) { $health = @($hr.Items).Count } } catch { Write-Out "health: $($_.Exception.Message)" 'Red' }
    $detected = -1
    try { $detected = @(Get-InstalledIdsEx).Count } catch { Write-Out "detect: $($_.Exception.Message)" 'Red' }
    $startup = -1
    try { $startup = @(Get-StartupItems).Count } catch { Write-Out "startup: $($_.Exception.Message)" 'Red' }
    Send-UI @{ T = 'selftest'; Apps = $catalog.Flat.Count; Tweaks = @(Get-Tweaks).Count; Health = $health; Startup = $startup; Detected = $detected; Missing = @($missing) }
}
