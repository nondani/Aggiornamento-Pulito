<#
    Aggiornamento Pulito
    Aggiorna le applicazioni installate tramite winget (e i driver tramite
    Windows Update) e rimuove i file inutili
    lasciati indietro (installer scaricati, file temporanei, rapporti errori,
    icone nuove sul Desktop, cache degli aggiornamenti, Cestino).

    Avvio: doppio clic su "Avvia Aggiornamento Pulito.bat"
#>
param([switch]$NoHide, [ValidateSet('Auto', 'Light', 'Dark')][string]$Theme = 'Auto')

$ErrorActionPreference = 'Stop'
$script:Self = $PSCommandPath

# ---------------------------------------------------------------- console nascosta
Add-Type -Name Win -Namespace Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr h, int n);
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int attr, ref int val, int size);
'@
if (-not $NoHide) { [void][Native.Win]::ShowWindow([Native.Win]::GetConsoleWindow(), 0) }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, Microsoft.VisualBasic

Add-Type -TypeDefinition @'
using System.ComponentModel;
public class ObsItem : INotifyPropertyChanged {
    public event PropertyChangedEventHandler PropertyChanged;
    protected void Notify(string n) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }
}
public class UpdateItem : ObsItem {
    private bool _sel = true;
    public bool Selected { get { return _sel; } set { _sel = value; Notify("Selected"); } }
    public string Name { get; set; }
    public string Id { get; set; }
    public string Version { get; set; }
    public string Available { get; set; }
    public bool SelfUpdate { get; set; }
    public string Note { get; set; }
    public string Kind { get; set; }
    public string IdText { get; set; }
}
public class CleanItem : ObsItem {
    private bool _sel; private string _size = "-"; private long _bytes;
    public string Key { get; set; }
    public string Name { get; set; }
    public string Desc { get; set; }
    public bool Enabled { get; set; }
    public bool Selected { get { return _sel; } set { _sel = value; Notify("Selected"); } }
    public string SizeText { get { return _size; } set { _size = value; Notify("SizeText"); } }
    public long Bytes { get { return _bytes; } set { _bytes = value; Notify("Bytes"); } }
}
'@

# ---------------------------------------------------------------- stato condiviso
$LogDir = Join-Path $PSScriptRoot 'Registro'
try { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null } catch { $LogDir = [IO.Path]::GetTempPath() }

$sync = [hashtable]::Synchronized(@{
    Queue   = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    Busy    = $false
    Cancel  = $false
    IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    LogFile = Join-Path $LogDir ('{0:yyyy-MM-dd}.log' -f (Get-Date))
    # app che winget non può aggiornare (installer non adatto) e che si aggiornano da sole
    SkipFile = Join-Path $env:LOCALAPPDATA 'AggiornamentoPulito\si-aggiornano-da-sole.txt'
})

# ---------------------------------------------------------------- libreria (UI + thread di lavoro)
$WorkerLib = {
    function Send-Msg([string]$Type, $Data) {
        $sync.Queue.Enqueue([pscustomobject]@{ Type = $Type; Data = $Data })
    }
    function Write-Log([string]$Text, [string]$Level = 'info') {
        Send-Msg 'log' ([pscustomobject]@{ Text = $Text; Level = $Level })
        try { Add-Content -LiteralPath $sync.LogFile -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text) -Encoding UTF8 } catch { }
    }
    function Set-Progress([double]$Value, [string]$Text) {
        Send-Msg 'progress' ([pscustomobject]@{ Value = $Value; Text = $Text })
    }
    function Format-Size([double]$Bytes) {
        if ($Bytes -ge 1GB) { '{0:N2} GB' -f ($Bytes / 1GB) }
        elseif ($Bytes -ge 1MB) { '{0:N1} MB' -f ($Bytes / 1MB) }
        elseif ($Bytes -ge 1KB) { '{0:N0} KB' -f ($Bytes / 1KB) }
        else { '{0:N0} B' -f $Bytes }
    }

    # Esegue winget e restituisce le righe di output (senza barre di avanzamento se -Echo).
    function Invoke-Winget([string[]]$Arguments, [switch]$Echo) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'winget'
        $psi.Arguments = ($Arguments -join ' ')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $p = [Diagnostics.Process]::Start($psi)
        $errTask = $p.StandardError.ReadToEndAsync()
        $lines = New-Object System.Collections.Generic.List[string]
        $bar = '[' + [char]0x2588 + [char]0x2592 + [char]0x2593 + [char]0x2591 + ']'
        $last = ''
        while ($null -ne ($l = $p.StandardOutput.ReadLine())) {
            $lines.Add($l)
            if ($Echo) {
                $t = $l.Trim()
                if ($t -and $t -ne $last -and $t -notmatch $bar -and $t -notmatch '^[-\\|/]$' -and $t -notmatch '^\d+\s*%$') {
                    Write-Log "    $t"
                    $last = $t
                }
            }
        }
        $p.WaitForExit()
        [void]$errTask.Wait(2000)
        [pscustomobject]@{ ExitCode = $p.ExitCode; Lines = $lines }
    }

    # Legge la tabella di "winget upgrade" (funziona con qualsiasi lingua di Windows).
    function Get-AvailableUpdates {
        $r = Invoke-Winget @('upgrade', '--accept-source-agreements', '--disable-interactivity')
        $lines = $r.Lines
        $items = New-Object System.Collections.Generic.List[object]
        $dash = -1
        for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^-{10,}\s*$') { $dash = $i; break } }
        if ($dash -lt 1) { return , $items.ToArray() }
        $header = $lines[$dash - 1]
        $starts = @([regex]::Matches($header, '\S+') | ForEach-Object { $_.Index })
        if ($starts.Count -lt 4) { return , $items.ToArray() }
        for ($i = $dash + 1; $i -lt $lines.Count; $i++) {
            $ln = $lines[$i]
            if ([string]::IsNullOrWhiteSpace($ln) -or $ln.Length -le $starts[3]) { break }
            $cols = for ($c = 0; $c -lt $starts.Count; $c++) {
                $s = $starts[$c]
                $e = if ($c + 1 -lt $starts.Count) { [Math]::Min($starts[$c + 1], $ln.Length) } else { $ln.Length }
                if ($s -ge $ln.Length) { '' } else { $ln.Substring($s, $e - $s).Trim() }
            }
            $items.Add([pscustomobject]@{ Name = $cols[0]; Id = $cols[1]; Version = $cols[2]; Available = $cols[3] })
        }
        return , $items.ToArray()
    }

    # Elimina (o misura, con -Measure) il contenuto di una cartella.
    # Non segue mai collegamenti/junction e salta i file in uso.
    function Invoke-CleanPath {
        param([string]$Path, [double]$MinAgeHours = 0, [string[]]$Exclude = @(), [switch]$Measure)
        $res = @{ Bytes = [int64]0; Files = 0; Skipped = 0 }
        if (-not $Path -or -not [IO.Directory]::Exists($Path)) { return $res }
        $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
        $root = [IO.Path]::GetPathRoot($full).TrimEnd('\')
        if ($full.Length -lt 8 -or $full -eq $root -or $full -eq $env:windir -or $full -eq $env:USERPROFILE -or $full -eq $env:ProgramData) { return $res }
        $cut = (Get-Date).AddHours(-$MinAgeHours)
        $walk = {
            param($dir, $isRoot)
            try { $entries = [IO.Directory]::GetFileSystemEntries($dir) } catch { return }
            foreach ($e in $entries) {
                if ($isRoot -and ($Exclude -contains [IO.Path]::GetFileName($e))) { continue }
                try { $attr = [IO.File]::GetAttributes($e) } catch { continue }
                if ($attr -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($attr -band [IO.FileAttributes]::Directory) {
                    & $walk $e $false
                    if (-not $Measure) {
                        try {
                            if ($MinAgeHours -le 0 -or [IO.Directory]::GetLastWriteTime($e) -lt $cut) { [IO.Directory]::Delete($e, $false) }
                        } catch { }
                    }
                } else {
                    $fi = New-Object IO.FileInfo $e
                    if ($MinAgeHours -gt 0 -and $fi.LastWriteTime -gt $cut) { continue }
                    if ($Measure) { $res.Bytes += $fi.Length; $res.Files++ }
                    else {
                        try {
                            $len = $fi.Length
                            if ($attr -band [IO.FileAttributes]::ReadOnly) { $fi.Attributes = [IO.FileAttributes]::Normal }
                            $fi.Delete()
                            $res.Bytes += $len; $res.Files++
                        } catch { $res.Skipped++ }
                    }
                }
            }
        }
        & $walk $full $true
        return $res
    }

    function Get-CleanCategories {
        $la = $env:LOCALAPPDATA
        $tmp = [IO.Path]::GetTempPath().TrimEnd('\')
        $win = $env:windir
        $pd = $env:ProgramData
        @(
            @{ Key = 'winget'; Admin = $false; Default = $true
               Name = 'Installer e log di winget'
               Desc = 'File di installazione scaricati dagli aggiornamenti.'
               Paths = @(@{ Path = "$tmp\WinGet" }, @{ Path = "$la\Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir" }) }
            @{ Key = 'usertemp'; Admin = $false; Default = $true
               Name = 'File temporanei utente'
               Desc = 'Cartella TEMP, solo file più vecchi di 24 ore.'
               Paths = @(@{ Path = $tmp; MinAge = 24; Exclude = @('WinGet') }) }
            @{ Key = 'wintemp'; Admin = $true; Default = $true
               Name = 'File temporanei di Windows'
               Desc = 'C:\Windows\Temp, solo file più vecchi di 24 ore.'
               Paths = @(@{ Path = "$win\Temp"; MinAge = 24 }) }
            @{ Key = 'crash'; Admin = $false; Default = $true
               Name = 'Dump e rapporti errori'
               Desc = 'Rapporti lasciati dalle app che si sono chiuse in modo anomalo.'
               Paths = @(@{ Path = "$la\CrashDumps" }, @{ Path = "$la\Microsoft\Windows\WER\ReportArchive" }, @{ Path = "$la\Microsoft\Windows\WER\ReportQueue" },
                         @{ Path = "$pd\Microsoft\Windows\WER\ReportArchive" }, @{ Path = "$pd\Microsoft\Windows\WER\ReportQueue" }) }
            @{ Key = 'delivery'; Admin = $true; Default = $true
               Name = 'Cache Ottimizzazione recapito'
               Desc = 'Copie di aggiornamenti di Windows e dello Store già installati.'
               Paths = @(@{ Path = "$win\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache" }) }
            @{ Key = 'wu'; Admin = $true; Default = $false
               Name = 'Download di Windows Update'
               Desc = 'Pacchetti di aggiornamento già scaricati. Ferma per pochi secondi Windows Update.'
               Paths = @(@{ Path = "$win\SoftwareDistribution\Download" }) }
            @{ Key = 'recycle'; Admin = $false; Default = $false
               Name = 'Cestino'
               Desc = 'Svuota il Cestino. Non si può annullare.'
               Paths = @() }
        )
    }

    function Get-RecycleBinSize {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $sum = [int64]0
        foreach ($d in [IO.DriveInfo]::GetDrives()) {
            if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady) { continue }
            $sum += (Invoke-CleanPath -Path (Join-Path $d.RootDirectory.FullName ('$Recycle.Bin\' + $sid)) -Measure).Bytes
        }
        $sum
    }

    function Measure-Category($Cat) {
        if ($Cat.Key -eq 'recycle') { return Get-RecycleBinSize }
        $sum = [int64]0
        foreach ($p in $Cat.Paths) {
            $sum += (Invoke-CleanPath -Path $p.Path -MinAgeHours ([double]$p.MinAge) -Exclude $p.Exclude -Measure).Bytes
        }
        $sum
    }

    function Clear-Category($Cat) {
        $before = Measure-Category $Cat
        $skipped = 0
        switch ($Cat.Key) {
            'recycle' {
                try { Clear-RecycleBin -Force -ErrorAction Stop } catch { }
            }
            'delivery' {
                try { Delete-DeliveryOptimizationCache -Force -ErrorAction Stop | Out-Null }
                catch { foreach ($p in $Cat.Paths) { $skipped += (Invoke-CleanPath -Path $p.Path).Skipped } }
            }
            'wu' {
                $svc = 'wuauserv', 'bits'
                try { Stop-Service -Name $svc -Force -ErrorAction Stop } catch { Write-Log "    Impossibile fermare Windows Update: $($_.Exception.Message)" 'warn' }
                foreach ($p in $Cat.Paths) { $skipped += (Invoke-CleanPath -Path $p.Path).Skipped }
                try { Start-Service -Name $svc -ErrorAction Stop } catch { }
            }
            default {
                foreach ($p in $Cat.Paths) {
                    $skipped += (Invoke-CleanPath -Path $p.Path -MinAgeHours ([double]$p.MinAge) -Exclude $p.Exclude).Skipped
                }
            }
        }
        $after = Measure-Category $Cat
        @{ Bytes = [Math]::Max([int64]0, $before - $after); Skipped = $skipped }
    }

    function Send-Sizes {
        $data = foreach ($c in Get-CleanCategories) {
            if ($c.Admin -and -not $sync.IsAdmin) { [pscustomobject]@{ Key = $c.Key; Bytes = -1 } }
            else { [pscustomobject]@{ Key = $c.Key; Bytes = [int64](Measure-Category $c) } }
        }
        Send-Msg 'sizes' @($data)
    }

    function Invoke-Cleanup([string[]]$Keys) {
        $cats = @(Get-CleanCategories | Where-Object { $Keys -contains $_.Key -and (-not $_.Admin -or $sync.IsAdmin) })
        if (-not $cats.Count) { Write-Log 'Nessuna voce di pulizia selezionata.'; return }
        Write-Log '--- Pulizia ---'
        $total = [int64]0
        for ($i = 0; $i -lt $cats.Count; $i++) {
            $c = $cats[$i]
            Set-Progress (100 * $i / $cats.Count) "Pulizia: $($c.Name)"
            $r = Clear-Category $c
            $total += $r.Bytes
            $note = if ($r.Skipped) { " ($($r.Skipped) file in uso lasciati al loro posto)" } else { '' }
            Write-Log ("{0}: liberati {1}{2}" -f $c.Name, (Format-Size $r.Bytes), $note)
        }
        Write-Log ("Pulizia completata: liberati {0} in totale." -f (Format-Size $total)) 'ok'
    }

    function Get-DesktopShortcuts {
        $dirs = @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory')) |
            Where-Object { $_ -and [IO.Directory]::Exists($_) }
        @(foreach ($d in $dirs) {
            Get-ChildItem -LiteralPath $d -File -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in '.lnk', '.url' } | ForEach-Object { $_.FullName }
        })
    }

    function Get-WingetCodeText([int]$Code) {
        switch ('0x{0:X8}' -f $Code) {
            '0x8A15002B' { 'nessun aggiornamento applicabile (forse già aggiornata)' }
            '0x8A150011' { 'il file scaricato non corrisponde (hash errato)' }
            '0x8A150101' { "l'applicazione è in uso: chiudila e riprova" }
            '0x8A150109' { 'serve un riavvio per completare' }
            default { 'codice ' + ('0x{0:X8}' -f $Code) }
        }
    }

    # Elenco "Id <TAB> versione offerta da winget" delle app che si aggiornano da sole.
    # Se winget offre poi una versione diversa, l'app torna a essere proposta normalmente.
    function Get-SelfUpdateList {
        $map = @{}
        try {
            if (Test-Path -LiteralPath $sync.SkipFile) {
                foreach ($l in [IO.File]::ReadAllLines($sync.SkipFile)) {
                    $p = $l.Split("`t")
                    if ($p.Count -ge 2 -and $p[0]) { $map[$p[0]] = $p[1] }
                }
            }
        } catch { }
        $map
    }
    function Set-SelfUpdateEntry([string]$Id, [string]$Available) {
        $map = Get-SelfUpdateList
        if ($Available) { $map[$Id] = $Available } else { $map.Remove($Id) }
        try {
            [void](New-Item -ItemType Directory -Path (Split-Path $sync.SkipFile) -Force)
            [IO.File]::WriteAllLines($sync.SkipFile, [string[]]@($map.Keys | Sort-Object | ForEach-Object { "$_`t$($map[$_])" }))
        } catch { }
    }

    # ---- driver: gli stessi che Windows propone in Windows Update > Aggiornamenti facoltativi
    function Search-DriverUpdates([string]$Criteria = "IsInstalled=0 and Type='Driver' and IsHidden=0") {
        $s = New-Object -ComObject Microsoft.Update.Session
        $s.ClientApplicationID = 'Aggiornamento Pulito'
        $r = $s.CreateUpdateSearcher().Search($Criteria)
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($u in $r.Updates) { $list.Add($u) }
        [pscustomobject]@{ Session = $s; Updates = $list }
    }

    function Get-DriverUpdates([string]$Criteria) {
        $items = New-Object System.Collections.Generic.List[object]
        try { $found = if ($Criteria) { Search-DriverUpdates $Criteria } else { Search-DriverUpdates } }
        catch { Write-Log ("Ricerca driver non riuscita: {0}" -f $_.Exception.Message) 'warn'; return , $items.ToArray() }
        if (-not $found.Updates.Count) { return , $items.ToArray() }

        # versione installata: dal dispositivo che ha lo stesso ID hardware
        $current = @{}
        try {
            $ver = @{}
            foreach ($d in Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop) { if ($d.DeviceID -and $d.DriverVersion) { $ver[$d.DeviceID] = $d.DriverVersion } }
            foreach ($e in Get-CimInstance Win32_PnPEntity -ErrorAction Stop) {
                if (-not $ver.ContainsKey([string]$e.DeviceID)) { continue }
                foreach ($h in @($e.HardwareID) + @($e.CompatibleID)) {
                    if ($h -and -not $current.ContainsKey($h.ToLower())) { $current[$h.ToLower()] = $ver[[string]$e.DeviceID] }
                }
            }
        } catch { }

        foreach ($u in $found.Updates) {
            $hw = ([string]$u.DriverHardwareID).ToLower()
            $new = if ($u.Title -match '(\d+(\.\d+){1,3})\s*$') { $Matches[1] } else { try { '{0:dd/MM/yyyy}' -f [datetime]$u.DriverVerDate } catch { '-' } }
            $cls = switch -Regex ([string]$u.DriverClass) {
                '^Display' { 'video' } '^Net' { 'di rete' } '^Media|^AudioEndpoint' { 'audio' } '^Bluetooth' { 'Bluetooth' }
                '^Printer' { 'stampante' } '^HIDClass|^Mouse|^Keyboard' { 'periferica' } '^Firmware' { 'firmware' }
                '^System' { 'di sistema' } '^Camera|^Image' { 'fotocamera' } default { '' }
            }
            $items.Add([pscustomobject]@{
                Kind      = 'driver'
                Name      = $(if ($u.DriverModel) { [string]$u.DriverModel } else { [string]$u.Title })
                Id        = [string]$u.Identity.UpdateID
                Version   = $(if ($hw -and $current[$hw]) { $current[$hw] } else { '-' })
                Available = $new
                Note      = "Driver $cls".Trim()
                IdText    = $(if ($u.DriverManufacturer) { [string]$u.DriverManufacturer } else { 'Windows Update' })
            })
        }
        return , $items.ToArray()
    }

    function Get-WuErrorText($Err) {
        $ex = $Err.Exception
        while ($ex.InnerException -and $ex -isnot [Runtime.InteropServices.COMException]) { $ex = $ex.InnerException }
        if ($ex -isnot [Runtime.InteropServices.COMException]) { return $Err.Exception.Message.Trim() }
        $h = '0x{0:X8}' -f $ex.HResult
        switch ($h) {
            '0x80070005' { 'servono i permessi di amministratore' }
            '0x80240044' { 'servono i permessi di amministratore' }
            '0x8024001E' { 'Windows Update è stato interrotto' }
            '0x80240016' { 'Windows Update sta già installando altro: riprova tra poco' }
            default { "$($ex.Message.Trim()) ($h)" }
        }
    }

    function Install-DriverUpdates($Drivers, [int]$Done, [int]$Total) {
        $res = @{ Ok = 0; Fail = 0; Reboot = $false }
        Set-Progress -1 'Collegamento a Windows Update...'
        try { $found = Search-DriverUpdates }
        catch { Write-Log ("Windows Update non risponde: {0}" -f (Get-WuErrorText $_)) 'error'; $res.Fail = $Drivers.Count; return $res }
        $byId = @{}
        foreach ($u in $found.Updates) { $byId[[string]$u.Identity.UpdateID] = $u }

        foreach ($d in $Drivers) {
            if ($sync.Cancel) { Write-Log 'Aggiornamenti interrotti su richiesta.' 'warn'; break }
            Set-Progress (100 * $Done / $Total) ("Aggiornamento {0} di {1}: driver {2}" -f ($Done + 1), $Total, $d.Name)
            $Done++
            Write-Log ("Aggiorno il driver {0} ({1} -> {2})..." -f $d.Name, $d.Version, $d.Available)
            $u = $byId[[string]$d.Id]
            if (-not $u) { Write-Log '    Windows Update non lo propone più (forse è già installato).' 'warn'; continue }
            try {
                if (-not $u.EulaAccepted) { $u.AcceptEula() }
                $coll = New-Object -ComObject Microsoft.Update.UpdateColl
                [void]$coll.Add($u)
                if (-not $u.IsDownloaded) {
                    Write-Log '    Download in corso...'
                    $dl = $found.Session.CreateUpdateDownloader()
                    $dl.Updates = $coll
                    $r = $dl.Download()
                    if ($r.ResultCode -notin 2, 3) { throw "download non riuscito (codice $($r.ResultCode))" }
                }
                Write-Log '    Installazione in corso...'
                $in = $found.Session.CreateUpdateInstaller()
                try { $in.ForceQuiet = $true } catch { }
                $in.Updates = $coll
                $ur = $in.Install().GetUpdateResult(0)
                if ($ur.ResultCode -in 2, 3) {
                    $res.Ok++
                    if ($ur.RebootRequired) { $res.Reboot = $true; Write-Log "$($d.Name): driver installato, serve un riavvio per completare." 'warn' }
                    else { Write-Log "$($d.Name): driver aggiornato." 'ok' }
                } else { throw ('installazione non riuscita (0x{0:X8})' -f $ur.HResult) }
            } catch {
                $res.Fail++
                Write-Log ("{0}: driver non aggiornato ({1})." -f $d.Name, (Get-WuErrorText $_)) 'error'
            }
        }
        $res
    }

    function Invoke-Updates($Packages, $Opt) {
        $ok = 0; $fail = 0; $self = 0; $removedIcons = 0; $reboot = $false
        if ($Opt.RestorePoint) {
            Set-Progress -1 'Creazione punto di ripristino...'
            Write-Log 'Creo un punto di ripristino...'
            try {
                $w = $null
                Checkpoint-Computer -Description 'Aggiornamento Pulito' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop -WarningVariable w -WarningAction SilentlyContinue
                if ($w) { Write-Log "Punto di ripristino non creato: $($w[0])" 'warn' } else { Write-Log 'Punto di ripristino creato.' 'ok' }
            } catch { Write-Log "Punto di ripristino non creato: $($_.Exception.Message)" 'warn' }
        }

        $iconsBefore = Get-DesktopShortcuts
        $apps = @($Packages | Where-Object { $_.Kind -ne 'driver' })
        $drivers = @($Packages | Where-Object { $_.Kind -eq 'driver' })
        $n = $Packages.Count
        for ($i = 0; $i -lt $apps.Count; $i++) {
            if ($sync.Cancel) { Write-Log 'Aggiornamenti interrotti su richiesta.' 'warn'; break }
            $pkg = $apps[$i]
            Set-Progress (100 * $i / $n) ("Aggiornamento {0} di {1}: {2}" -f ($i + 1), $n, $pkg.Name)
            Write-Log ("Aggiorno {0} ({1} -> {2})..." -f $pkg.Name, $pkg.Version, $pkg.Available)
            if ($pkg.Id.Contains([string][char]0x2026)) { Write-Log '    ID troncato da winget: aggiornamento saltato.' 'warn'; $fail++; continue }
            $r = Invoke-Winget @('upgrade', '--id', $pkg.Id, '--exact', '--silent',
                '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') -Echo
            $code = '0x{0:X8}' -f $r.ExitCode
            if ($r.ExitCode -eq 0) { $ok++; Write-Log "$($pkg.Name): aggiornata." 'ok'; Set-SelfUpdateEntry $pkg.Id $null }
            elseif ($code -eq '0x8A150109') { $ok++; Write-Log "$($pkg.Name): aggiornata, serve un riavvio per completare." 'warn'; Set-SelfUpdateEntry $pkg.Id $null }
            elseif ($code -eq '0x8A15002B') {
                # winget ha la versione nuova solo per un tipo di installazione diverso da quello presente sul PC
                $self++
                Set-SelfUpdateEntry $pkg.Id $pkg.Available
                Write-Log ("{0}: winget non ha un installer adatto a come è installata sul PC. Si aggiorna da sola: aprila e scaricherà la versione nuova." -f $pkg.Name) 'warn'
            }
            else { $fail++; Write-Log ("{0}: non aggiornata ({1})." -f $pkg.Name, (Get-WingetCodeText $r.ExitCode)) 'error' }
        }

        if ($drivers.Count -and -not $sync.Cancel) {
            $d = Install-DriverUpdates $drivers $apps.Count $n
            $ok += $d.Ok; $fail += $d.Fail; $reboot = $d.Reboot
        }

        if ($Opt.Shortcuts) {
            $new = @(Get-DesktopShortcuts | Where-Object { $iconsBefore -notcontains $_ })
            foreach ($f in $new) {
                try {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f, 'OnlyErrorDialogs', 'SendToRecycleBin')
                    $removedIcons++
                    Write-Log ("Icona nuova sul Desktop spostata nel Cestino: {0}" -f [IO.Path]::GetFileName($f))
                } catch { Write-Log ("Icona non rimossa: {0}" -f [IO.Path]::GetFileName($f)) 'warn' }
            }
        }
        $sum = "Aggiornamenti completati: $ok riusciti"
        if ($self) { $sum += ", $self da aggiornare aprendo l'app" }
        if ($fail) { $sum += ", $fail non riusciti" }
        Write-Log ($sum + '.') $(if ($fail) { 'warn' } else { 'ok' })
        if ($reboot) { Write-Log 'Riavvia il PC per completare l''aggiornamento dei driver.' 'warn' }

        if ($Opt.AutoClean -and -not $sync.Cancel) { Invoke-Cleanup $Opt.CleanKeys }
    }
}
. $WorkerLib

# ---------------------------------------------------------------- interfaccia
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Aggiornamento Pulito" Width="1160" Height="760" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="{DynamicResource BgBrush}"
        FontFamily="Segoe UI" FontSize="13" Foreground="{DynamicResource TextBrush}">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Background" Value="{DynamicResource BtnBrush}"/>
      <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource BtnBorderBrush}"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{DynamicResource AccentBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{DynamicResource CardBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource CardBorderBrush}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="16"/>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="box" Width="16" Height="16" CornerRadius="3" BorderThickness="1" VerticalAlignment="Center"
                      BorderBrush="{DynamicResource CheckBorderBrush}" Background="{DynamicResource CheckBgBrush}">
                <Path x:Name="mark" Data="M2.5,7 L5.5,10 L11.5,3.5" Stroke="White" StrokeThickness="2" Visibility="Collapsed"/>
              </Border>
              <ContentPresenter x:Name="cp" Margin="8,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="HasContent" Value="False"><Setter TargetName="cp" Property="Visibility" Value="Collapsed"/></Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="box" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Background" Value="{DynamicResource AccentBrush}"/>
                <Setter TargetName="box" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
                <Setter TargetName="mark" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="MinWidth" Value="10"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb"><Border CornerRadius="4" Margin="2" Background="{DynamicResource ScrollThumbBrush}"/></ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="10"/>
          <Setter Property="MinHeight" Value="10"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Grid Background="Transparent">
                  <Track x:Name="PART_Track" IsDirectionReversed="False">
                    <Track.Thumb>
                      <Thumb>
                        <Thumb.Template>
                          <ControlTemplate TargetType="Thumb"><Border CornerRadius="4" Margin="2" Background="{DynamicResource ScrollThumbBrush}"/></ControlTemplate>
                        </Thumb.Template>
                      </Thumb>
                    </Track.Thumb>
                  </Track>
                </Grid>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style TargetType="GridViewColumnHeader">
      <Setter Property="Foreground" Value="{DynamicResource SubTextBrush}"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="GridViewColumnHeader">
            <Grid>
              <Border Background="{DynamicResource HeaderBrush}" BorderBrush="{DynamicResource CardBorderBrush}" BorderThickness="0,0,1,1" Padding="8,6">
                <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
              </Border>
              <Thumb x:Name="PART_HeaderGripper" HorizontalAlignment="Right" Width="8" Margin="0,0,-4,0" Cursor="SizeWE">
                <Thumb.Template><ControlTemplate TargetType="Thumb"><Border Background="Transparent"/></ControlTemplate></Thumb.Template>
              </Thumb>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ListViewItem">
      <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListViewItem">
            <Border x:Name="bd" Background="Transparent" Padding="0,3">
              <GridViewRowPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="{DynamicResource HoverBrush}"/></Trigger>
              <Trigger Property="IsSelected" Value="True"><Setter TargetName="bd" Property="Background" Value="{DynamicResource SelectBrush}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <DataTrigger Binding="{Binding SelfUpdate}" Value="True"><Setter Property="Opacity" Value="0.6"/></DataTrigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid Margin="20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="120"/>
    </Grid.RowDefinitions>

    <!-- Intestazione -->
    <DockPanel Grid.Row="0" Margin="0,0,0,16">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
        <Border x:Name="AdminBadge" CornerRadius="10" Padding="10,3" Margin="0,0,10,0" VerticalAlignment="Center">
          <TextBlock x:Name="AdminText" FontSize="12" FontWeight="SemiBold"/>
        </Border>
        <Button x:Name="BtnAdmin" Content="Riavvia come amministratore"/>
        <Button x:Name="BtnLog" Content="Apri registro" Margin="8,0,0,0"/>
      </StackPanel>
      <StackPanel>
        <TextBlock Text="Aggiornamento Pulito" FontSize="24" FontWeight="SemiBold"/>
        <TextBlock Text="Aggiorna le tue applicazioni e togli di mezzo quello che resta dopo." Foreground="{DynamicResource SubTextBrush}"/>
      </StackPanel>
    </DockPanel>

    <!-- Contenuto -->
    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="5*"/>
        <ColumnDefinition Width="16"/>
        <ColumnDefinition Width="3*"/>
      </Grid.ColumnDefinitions>

      <Border Grid.Column="0" Style="{StaticResource Card}">
        <DockPanel>
          <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
            <Button x:Name="BtnScan" DockPanel.Dock="Right" Content="Cerca aggiornamenti"/>
            <StackPanel>
              <TextBlock Text="1. Aggiornamenti disponibili" FontSize="16" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtUpdCount" Text="Ricerca in corso..." Foreground="{DynamicResource SubTextBrush}" TextWrapping="Wrap" Margin="0,0,10,0"/>
            </StackPanel>
          </DockPanel>
          <StackPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
            <CheckBox x:Name="ChkShortcuts" IsChecked="True" Margin="0,3" Content="Togli le icone nuove che gli aggiornamenti mettono sul Desktop"/>
            <CheckBox x:Name="ChkAutoClean" IsChecked="True" Margin="0,3" Content="Al termine esegui la pulizia selezionata a destra"/>
            <CheckBox x:Name="ChkRestore" IsChecked="False" Margin="0,3" Content="Crea un punto di ripristino prima di aggiornare"/>
            <Button x:Name="BtnUpdate" Style="{StaticResource Accent}" Content="Aggiorna selezionati" HorizontalAlignment="Right" Margin="0,10,0,0"/>
          </StackPanel>
          <CheckBox x:Name="ChkAll" DockPanel.Dock="Top" Content="Seleziona tutti" IsChecked="True" Margin="4,0,0,8"/>
          <ListView x:Name="ListUpdates" Background="{DynamicResource CardBrush}" Foreground="{DynamicResource TextBrush}"
                    BorderBrush="{DynamicResource CardBorderBrush}">
            <ListView.View>
              <GridView>
                <GridViewColumn Width="34">
                  <GridViewColumn.CellTemplate>
                    <DataTemplate><CheckBox IsChecked="{Binding Selected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"/></DataTemplate>
                  </GridViewColumn.CellTemplate>
                </GridViewColumn>
                <GridViewColumn Header="Applicazione / driver" Width="220">
                  <GridViewColumn.CellTemplate>
                    <DataTemplate>
                      <StackPanel>
                        <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                        <TextBlock x:Name="note" Text="{Binding Note}" FontSize="11" Foreground="{DynamicResource SubTextBrush}" TextTrimming="CharacterEllipsis"/>
                      </StackPanel>
                      <DataTemplate.Triggers>
                        <DataTrigger Binding="{Binding Note}" Value="{x:Null}"><Setter TargetName="note" Property="Visibility" Value="Collapsed"/></DataTrigger>
                      </DataTemplate.Triggers>
                    </DataTemplate>
                  </GridViewColumn.CellTemplate>
                </GridViewColumn>
                <GridViewColumn Header="Versione attuale" Width="110" DisplayMemberBinding="{Binding Version}"/>
                <GridViewColumn Header="Nuova versione" Width="110" DisplayMemberBinding="{Binding Available}"/>
                <GridViewColumn Header="ID / produttore" Width="150" DisplayMemberBinding="{Binding IdText}"/>
              </GridView>
            </ListView.View>
          </ListView>
        </DockPanel>
      </Border>

      <Border Grid.Column="2" Style="{StaticResource Card}">
        <DockPanel>
          <StackPanel DockPanel.Dock="Top" Margin="0,0,0,10">
            <TextBlock Text="2. Pulizia" FontSize="16" FontWeight="SemiBold"/>
            <TextBlock x:Name="TxtCleanTotal" Text="Analisi in corso..." Foreground="{DynamicResource SubTextBrush}"/>
          </StackPanel>
          <DockPanel DockPanel.Dock="Bottom" Margin="0,12,0,0" LastChildFill="False">
            <Button x:Name="BtnClean" DockPanel.Dock="Right" Style="{StaticResource Accent}" Content="Pulisci ora"/>
            <Button x:Name="BtnMeasure" DockPanel.Dock="Right" Content="Analizza" Margin="0,0,8,0"/>
          </DockPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <ItemsControl x:Name="ListClean">
              <ItemsControl.ItemTemplate>
                <DataTemplate>
                  <Border BorderBrush="{DynamicResource RowSepBrush}" BorderThickness="0,0,0,1" Padding="2,8">
                    <Grid>
                      <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                      </Grid.ColumnDefinitions>
                      <CheckBox Grid.Column="0" VerticalAlignment="Top" Margin="0,2,10,0" IsEnabled="{Binding Enabled}"
                                IsChecked="{Binding Selected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"/>
                      <StackPanel Grid.Column="1">
                        <TextBlock Text="{Binding Name}" FontWeight="SemiBold"/>
                        <TextBlock Text="{Binding Desc}" Foreground="{DynamicResource SubTextBrush}" FontSize="12" TextWrapping="Wrap"/>
                      </StackPanel>
                      <TextBlock Grid.Column="2" Text="{Binding SizeText}" Margin="10,0,4,0" Foreground="{DynamicResource SubTextBrush}" VerticalAlignment="Top"/>
                    </Grid>
                  </Border>
                </DataTemplate>
              </ItemsControl.ItemTemplate>
            </ItemsControl>
          </ScrollViewer>
        </DockPanel>
      </Border>
    </Grid>

    <!-- Avanzamento -->
    <DockPanel Grid.Row="2" Margin="0,16,0,8">
      <Button x:Name="BtnCancel" DockPanel.Dock="Right" Content="Interrompi" IsEnabled="False" Margin="12,0,0,0"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="TxtStatus" Text="Pronto" Margin="0,0,0,4"/>
        <ProgressBar x:Name="Progress" Height="6" Minimum="0" Maximum="100" Foreground="{DynamicResource AccentBrush}"
                     Background="{DynamicResource ProgressBgBrush}" BorderThickness="0"/>
      </StackPanel>
    </DockPanel>

    <!-- Registro -->
    <TextBox x:Name="LogBox" Grid.Row="3" IsReadOnly="True" FontFamily="Consolas" FontSize="12"
             VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" TextWrapping="NoWrap"
             Background="{DynamicResource LogBgBrush}" Foreground="{DynamicResource TextBrush}"
             BorderBrush="{DynamicResource CardBorderBrush}" Padding="8"/>
  </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'AdminBadge', 'AdminText', 'BtnAdmin', 'BtnLog', 'BtnScan', 'TxtUpdCount', 'ChkShortcuts', 'ChkAutoClean', 'ChkRestore',
    'BtnUpdate', 'ChkAll', 'ListUpdates', 'TxtCleanTotal', 'BtnClean', 'BtnMeasure', 'ListClean', 'BtnCancel', 'TxtStatus', 'Progress', 'LogBox') {
    $ui[$n] = $window.FindName($n)
}

$UpdItems = New-Object 'System.Collections.ObjectModel.ObservableCollection[UpdateItem]'
$CleanItems = New-Object 'System.Collections.ObjectModel.ObservableCollection[CleanItem]'
$ui.ListUpdates.ItemsSource = $UpdItems
$ui.ListClean.ItemsSource = $CleanItems

# ---------------------------------------------------------------- funzioni UI
function Add-Log([string]$Text, [string]$Level = 'info') {
    $prefix = switch ($Level) { 'ok' { '[OK] ' } 'warn' { '[!]  ' } 'error' { '[X]  ' } default { '     ' } }
    $ui.LogBox.AppendText(('{0:HH:mm:ss} {1}{2}' -f (Get-Date), $prefix, $Text) + "`r`n")
    $ui.LogBox.ScrollToEnd()
}

function Update-Counts {
    $sel = @($UpdItems | Where-Object Selected).Count
    $self = @($UpdItems | Where-Object SelfUpdate).Count
    $drv = @($UpdItems | Where-Object Kind -eq 'driver').Count
    $real = $UpdItems.Count - $self
    if ($UpdItems.Count -eq 0) { $ui.TxtUpdCount.Text = 'Applicazioni e driver sono tutti aggiornati.' }
    elseif ($real -eq 0) { $ui.TxtUpdCount.Text = "Niente da aggiornare. $self si aggiornano da sole." }
    else {
        $t = "$real aggiornamenti disponibili"
        if ($drv) { $t += $(if ($drv -eq 1) { ' (1 driver)' } else { " ($drv driver)" }) }
        $t += ", $sel selezionati"
        if ($self) { $t += " · $self si aggiornano da sole" }
        $ui.TxtUpdCount.Text = $t
    }
    $total = [int64]0
    foreach ($c in $CleanItems) { if ($c.Selected -and $c.Bytes -gt 0) { $total += $c.Bytes } }
    $ui.TxtCleanTotal.Text = "Spazio recuperabile con le voci selezionate: $(Format-Size $total)"
    if (-not $sync.Busy) { $ui.BtnUpdate.IsEnabled = ($sel -gt 0) }
}

function Set-Busy([bool]$Busy) {
    $sync.Busy = $Busy
    foreach ($b in 'BtnScan', 'BtnUpdate', 'BtnClean', 'BtnMeasure', 'BtnAdmin', 'ListUpdates', 'ListClean', 'ChkAll') { $ui[$b].IsEnabled = -not $Busy }
    $ui.BtnCancel.IsEnabled = $Busy
    if (-not $Busy) {
        $ui.Progress.IsIndeterminate = $false; $ui.Progress.Value = 0; $ui.TxtStatus.Text = 'Pronto'
        $ui.BtnAdmin.IsEnabled = -not $sync.IsAdmin
        Update-Counts
    }
}

$script:Job = $null
function Start-Task([string]$Kind, [string]$Action, [hashtable]$Params = @{}) {
    if ($sync.Busy) { return }
    $sync.Cancel = $false
    Set-Busy $true
    $ui.Progress.IsIndeterminate = $true
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('P', $Params)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $code = "`$ErrorActionPreference = 'Continue'`n" + $WorkerLib.ToString() + "`n" +
        "try {`n$Action`n} catch { Write-Log ('Errore: ' + `$_.Exception.Message + ' [' + `$_.InvocationInfo.Line.Trim() + ']') 'error' } finally { Send-Msg 'done' '$Kind' }"
    [void]$ps.AddScript($code)
    $script:Job = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }
}

function Get-SelectedCleanKeys { @($CleanItems | Where-Object { $_.Selected -and $_.Enabled } | ForEach-Object Key) }

function Confirm-Recycle([string[]]$Keys) {
    if ($Keys -notcontains 'recycle') { return $true }
    $item = $CleanItems | Where-Object Key -eq 'recycle'
    $r = [Windows.MessageBox]::Show("Il Cestino verrà svuotato definitivamente ($($item.SizeText)).`nI file non potranno essere recuperati. Continuare?",
        'Svuota Cestino', 'YesNo', 'Warning')
    return ($r -eq 'Yes')
}

# ---------------------------------------------------------------- voci di pulizia
foreach ($c in Get-CleanCategories) {
    $it = New-Object CleanItem
    $it.Key = $c.Key; $it.Name = $c.Name
    $it.Enabled = (-not $c.Admin) -or $sync.IsAdmin
    $it.Desc = if ($it.Enabled) { $c.Desc } else { $c.Desc + ' (richiede amministratore)' }
    $it.Selected = $c.Default -and $it.Enabled
    $it.add_PropertyChanged({ param($s, $e) if ($e.PropertyName -eq 'Selected') { Update-Counts } })
    $CleanItems.Add($it)
}

# ---------------------------------------------------------------- stato amministratore
if ($sync.IsAdmin) {
    $ui.AdminText.Text = 'Amministratore'
    $ui.BtnAdmin.Visibility = 'Collapsed'
} else {
    $ui.AdminText.Text = 'Utente standard'
    $ui.BtnAdmin.ToolTip = 'Evita le richieste di conferma per ogni app, permette di aggiornare i driver e sblocca tutte le voci di pulizia.'
}

# ---------------------------------------------------------------- tema chiaro / scuro (segue Windows)
$Palettes = @{
    Light = @{
        BgBrush = '#F4F5F7'; CardBrush = '#FFFFFF'; CardBorderBrush = '#E1E4E8'; TextBrush = '#1F2328'; SubTextBrush = '#57606A'
        BtnBrush = '#FFFFFF'; BtnBorderBrush = '#D0D7DE'; AccentBrush = '#2563EB'; RowSepBrush = '#EEF0F2'; LogBgBrush = '#FFFFFF'
        ProgressBgBrush = '#E1E4E8'; HeaderBrush = '#F6F8FA'; ScrollThumbBrush = '#C4CAD0'; CheckBgBrush = '#FFFFFF'
        CheckBorderBrush = '#8C959F'; HoverBrush = '#F1F4F7'; SelectBrush = '#DBEAFE'
        AdminOkBg = '#DCFCE7'; AdminOkFg = '#166534'; AdminNoBg = '#FEF3C7'; AdminNoFg = '#92400E'
    }
    Dark = @{
        BgBrush = '#1B1D21'; CardBrush = '#24272C'; CardBorderBrush = '#34383E'; TextBrush = '#E6E8EB'; SubTextBrush = '#9BA3AE'
        BtnBrush = '#2E3238'; BtnBorderBrush = '#454B53'; AccentBrush = '#3B82F6'; RowSepBrush = '#30343A'; LogBgBrush = '#1F2226'
        ProgressBgBrush = '#34383E'; HeaderBrush = '#2A2E33'; ScrollThumbBrush = '#4A5058'; CheckBgBrush = '#2E3238'
        CheckBorderBrush = '#6B737D'; HoverBrush = '#2C3036'; SelectBrush = '#1E3A5F'
        AdminOkBg = '#163A24'; AdminOkFg = '#86EFAC'; AdminNoBg = '#3D2C0C'; AdminNoFg = '#FCD34D'
    }
}

function Get-SystemDark {
    if ($Theme -ne 'Auto') { return ($Theme -eq 'Dark') }
    try { (Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop) -eq 0 }
    catch { $false }
}

function Set-TitleBar {
    $h = (New-Object Windows.Interop.WindowInteropHelper $window).Handle
    if ($h -eq [IntPtr]::Zero) { return }
    $v = [int][bool]$script:IsDark
    [void][Native.Win]::DwmSetWindowAttribute($h, 20, [ref]$v, 4)   # DWMWA_USE_IMMERSIVE_DARK_MODE
}

$script:IsDark = $null
function Set-Theme([bool]$Dark) {
    if ($script:IsDark -is [bool] -and $script:IsDark -eq $Dark) { return }
    $script:IsDark = $Dark
    $pal = if ($Dark) { $Palettes.Dark } else { $Palettes.Light }
    $brush = @{}
    foreach ($k in $pal.Keys) {
        $b = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString($pal[$k]))
        $b.Freeze()
        $b = [Windows.Media.Brush]$b.psobject.BaseObject
        $brush[$k] = $b
        $window.Resources[$k] = $b
    }
    # angolo tra le barre di scorrimento e altri elementi di sistema
    $window.Resources[[Windows.SystemColors]::ControlBrushKey] = $brush.CardBrush
    if ($sync.IsAdmin) { $ui.AdminBadge.Background = $brush.AdminOkBg; $ui.AdminText.Foreground = $brush.AdminOkFg }
    else { $ui.AdminBadge.Background = $brush.AdminNoBg; $ui.AdminText.Foreground = $brush.AdminNoFg }
    Set-TitleBar
}

Set-Theme (Get-SystemDark)
$window.Add_SourceInitialized({ Set-TitleBar })
$script:ThemeTick = 0

# ---------------------------------------------------------------- eventi
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(150)
$timer.Add_Tick({
    # ogni 2 secondi circa controlla se il tema di Windows è cambiato
    if ((++$script:ThemeTick % 13) -eq 0) { Set-Theme (Get-SystemDark) }
    $msg = $null
    while ($sync.Queue.TryDequeue([ref]$msg)) {
        try {
            switch ($msg.Type) {
                'log' { Add-Log $msg.Data.Text $msg.Data.Level }
                'progress' {
                    $ui.TxtStatus.Text = $msg.Data.Text
                    if ($msg.Data.Value -lt 0) { $ui.Progress.IsIndeterminate = $true }
                    else { $ui.Progress.IsIndeterminate = $false; $ui.Progress.Value = $msg.Data.Value }
                }
                'updates' {
                    $UpdItems.Clear()
                    $selfMap = Get-SelfUpdateList
                    # prima quelle da aggiornare, in fondo quelle che si aggiornano da sole
                    $list = foreach ($u in $msg.Data) {
                        $isDrv = $u.Kind -eq 'driver'
                        [pscustomobject]@{ U = $u; Drv = $isDrv; Self = (-not $isDrv -and $selfMap.ContainsKey($u.Id) -and $selfMap[$u.Id] -eq $u.Available) }
                    }
                    # ordine: app, poi driver, in fondo le app che si aggiornano da sole
                    foreach ($e in ($list | Sort-Object Self, Drv, { $_.U.Name })) {
                        $u = $e.U
                        $it = New-Object UpdateItem
                        $it.Name = $u.Name; $it.Id = $u.Id; $it.Version = $u.Version; $it.Available = $u.Available
                        $it.SelfUpdate = $e.Self
                        $it.Kind = if ($e.Drv) { 'driver' } else { 'app' }
                        $it.IdText = if ($e.Drv) { $u.IdText } else { $u.Id }
                        if ($e.Self) {
                            $it.Note = 'Si aggiorna da sola: aprila'
                            $it.Selected = $false
                        } elseif ($e.Drv -and -not $sync.IsAdmin) {
                            $it.Note = $u.Note + ' · serve amministratore'
                            $it.Selected = $false
                        } else {
                            if ($e.Drv) { $it.Note = $u.Note }
                            $it.Selected = [bool]$ui.ChkAll.IsChecked
                        }
                        $it.add_PropertyChanged({ Update-Counts })
                        $UpdItems.Add($it)
                    }
                    Update-Counts
                }
                'sizes' {
                    foreach ($s in $msg.Data) {
                        $it = $CleanItems | Where-Object Key -eq $s.Key
                        if (-not $it) { continue }
                        if ($s.Bytes -lt 0) { $it.Bytes = 0; $it.SizeText = '-' }
                        else { $it.Bytes = $s.Bytes; $it.SizeText = Format-Size $s.Bytes }
                    }
                    Update-Counts
                }
                'done' {
                    if ($script:Job) {
                        try { [void]$script:Job.PS.EndInvoke($script:Job.Handle) } catch { }
                        $script:Job.PS.Dispose(); $script:Job.RS.Dispose(); $script:Job = $null
                    }
                    Set-Busy $false
                    if ($msg.Data -eq 'update') { Start-Task 'refresh' $RefreshAction }
                }
            }
        } catch { Add-Log "Errore interfaccia: $($_.Exception.Message)" 'error' }
    }
})

$RefreshAction = @'
Set-Progress -1 'Ricerca aggiornamenti...'
Write-Log 'Cerco aggiornamenti con winget...'
$u = Get-AvailableUpdates
Write-Log ("Trovati {0} aggiornamenti di applicazioni." -f $u.Count)
Set-Progress -1 'Ricerca driver...'
Write-Log 'Cerco driver nuovi con Windows Update...'
$d = Get-DriverUpdates
Write-Log ("Trovati {0} aggiornamenti di driver." -f $d.Count)
Send-Msg 'updates' (@($u) + @($d))
Set-Progress -1 'Analisi spazio...'
Send-Sizes
'@

$ui.BtnScan.Add_Click({ Start-Task 'refresh' $RefreshAction })
$ui.BtnMeasure.Add_Click({ Start-Task 'measure' "Set-Progress -1 'Analisi spazio...'; Send-Sizes; Write-Log 'Analisi completata.'" })

$ui.BtnClean.Add_Click({
    $keys = Get-SelectedCleanKeys
    if (-not $keys.Count) { Add-Log 'Seleziona almeno una voce di pulizia.' 'warn'; return }
    if (-not (Confirm-Recycle $keys)) { return }
    Start-Task 'clean' 'Invoke-Cleanup $P.Keys; Send-Sizes' @{ Keys = $keys }
})

$ui.BtnUpdate.Add_Click({
    $pk = @($UpdItems | Where-Object Selected | ForEach-Object { @{ Name = $_.Name; Id = $_.Id; Version = $_.Version; Available = $_.Available; Kind = $_.Kind } })
    if (-not $sync.IsAdmin -and ($pk | Where-Object { $_.Kind -eq 'driver' })) {
        Add-Log 'I driver si possono aggiornare solo come amministratore: premi "Riavvia come amministratore". Per ora li salto.' 'warn'
        $pk = @($pk | Where-Object { $_.Kind -ne 'driver' })
    }
    if (-not $pk.Count) { return }
    $keys = Get-SelectedCleanKeys
    $auto = [bool]$ui.ChkAutoClean.IsChecked
    if ($auto -and -not (Confirm-Recycle $keys)) { return }
    if (-not $sync.IsAdmin) {
        Add-Log 'Suggerimento: avviando come amministratore Windows non chiederà conferma per ogni applicazione.'
    }
    $opt = @{
        Shortcuts    = [bool]$ui.ChkShortcuts.IsChecked
        RestorePoint = [bool]$ui.ChkRestore.IsChecked -and $sync.IsAdmin
        AutoClean    = $auto
        CleanKeys    = $keys
    }
    if ($ui.ChkRestore.IsChecked -and -not $sync.IsAdmin) { Add-Log 'Il punto di ripristino richiede i permessi di amministratore: saltato.' 'warn' }
    Start-Task 'update' 'Invoke-Updates $P.Packages $P.Opt' @{ Packages = $pk; Opt = $opt }
})

$ui.BtnCancel.Add_Click({
    $sync.Cancel = $true
    $ui.BtnCancel.IsEnabled = $false
    Add-Log "Interruzione richiesta: termino l'operazione in corso e mi fermo." 'warn'
})

$ui.ChkAll.Add_Click({
    $v = [bool]$ui.ChkAll.IsChecked
    # "Seleziona tutti" non spunta le app che si aggiornano da sole (si possono comunque spuntare a mano)
    # né i driver se non si è amministratore
    foreach ($i in $UpdItems) { $i.Selected = $v -and -not $i.SelfUpdate -and ($sync.IsAdmin -or $i.Kind -ne 'driver') }
})

$ui.BtnAdmin.Add_Click({
    try {
        if ($env:AP_EXE -and (Test-Path -LiteralPath $env:AP_EXE)) {
            # Avviata dal file .exe: riavvia l'.exe stesso con i permessi di amministratore
            Start-Process -FilePath $env:AP_EXE -Verb RunAs
        } else {
            Start-Process powershell.exe -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$script:Self`"")
        }
        $window.Close()
    } catch { Add-Log 'Avvio come amministratore annullato.' 'warn' }
})

$ui.BtnLog.Add_Click({ if (Test-Path -LiteralPath $sync.LogFile) { Start-Process notepad.exe -ArgumentList "`"$($sync.LogFile)`"" } else { Start-Process explorer.exe $LogDir } })

$window.Add_Closing({
    param($s, $e)
    if ($sync.Busy) {
        $r = [Windows.MessageBox]::Show("Un'operazione è ancora in corso. Chiudere comunque?", 'Aggiornamento Pulito', 'YesNo', 'Question')
        if ($r -ne 'Yes') { $e.Cancel = $true } else { $sync.Cancel = $true }
    }
})

$window.Add_Loaded({
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Add-Log 'winget non trovato. Installa "Programma di installazione app" dal Microsoft Store.' 'error'
        $ui.BtnScan.IsEnabled = $false; $ui.BtnUpdate.IsEnabled = $false
        Start-Task 'measure' 'Send-Sizes'
        return
    }
    Start-Task 'refresh' $RefreshAction
})

$timer.Start()
[void]$window.ShowDialog()
$timer.Stop()
