# HPC Tech Távsegítség - runs inside the agent's in-process PowerShell runspace.
# $sync is a synchronized Hashtable shared with the C# side:
#   Queue (ConcurrentQueue) - every message for the window / technician
#   Engine                  - engine.ps1 text (generated from hpctech-installer)
#   CatalogUrl, CatalogJson - live app list + embedded fallback
#   Busy, Cancel, JobMode, JobIds, JobTweaks
# Job-Health is read-only: it only collects data for the health report.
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

# Used by the CI self-test: everything except winget.
function Job-SelfTest {
    $catalog = Get-AgentCatalog
    $sync.Flat = $catalog.Flat
    $missing = @('Install-App', 'Uninstall-App', 'Update-All', 'Get-Tweaks', 'Invoke-Tweak', 'Initialize-Winget', 'Get-InstalledIds',
                 'Invoke-SilentArpUninstall', 'Test-OemMatch', 'New-RestorePoint', 'Get-HealthReport') | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    $health = 0
    try { $script:HPending = @(); $hr = Get-HealthReport -Quick; if ($hr) { $health = @($hr.Items).Count } } catch { Write-Out "health: $($_.Exception.Message)" 'Red' }
    Send-UI @{ T = 'selftest'; Apps = $catalog.Flat.Count; Tweaks = @(Get-Tweaks).Count; Health = $health; Missing = @($missing) }
}
