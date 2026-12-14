<#
.SYNOPSIS
    Backs up, removes and recreates the Windows Recovery (WinRE) partition at the end of the system disk
    so that the OS volume (C:) can be extended. No reboot required.

.DESCRIPTION
    On many Windows Server installations the WinRE partition sits directly behind C:. When the disk is
    enlarged, the new unallocated space ends up behind the recovery partition and C: cannot be extended.

    The script moves the recovery partition to the end of the disk, completely online:
      1. Analyse the system disk and abort if the layout is not unambiguous
      2. Disable WinRE (reagentc /disable stages Winre.wim to C:\Windows\System32\Recovery)
      3. Back up Winre.wim (SHA256 verified), ReAgent.xml, partition layout and reagentc output
      4. Delete the old recovery partition (only the single recovery partition directly behind C:)
      5. Extend (or shrink) C: so that exactly -RecoverySizeMB stays free at the end of the disk
      6. Create, format and type the new recovery partition
         GPT: de94bba4-06d1-4d40-a16a-bfd50179d6ac, attributes 0x8000000000000001 / MBR: id 0x27
      7. Enable WinRE again (reagentc /enable stages Winre.wim onto the new partition)
      8. Validate the final state and return a distinct exit code

    Safety:
      - No hard-coded disk or partition numbers: system drive -> partition -> disk is discovered at runtime.
      - EFI, MSR, system, boot, active, LDM (dynamic) and extended partitions are never modified.
      - Aborts if more than one partition, or a non-recovery partition, follows the OS partition, or if
        WinRE lives on a partition other than C: or the recovery partition behind it.
      - Nothing is deleted before Winre.wim is backed up and verified.
      - Every step checks the current state first. Re-running after a failure resumes where it stopped.
      - If the target state is already reached, nothing is changed.

.PARAMETER RecoverySizeMB
    Size of the new recovery partition in MiB. Default: 2048.

.PARAMETER Analyze
    Analyse only: shows layout, WinRE state and planned steps. Makes no changes.

.PARAMETER BackupPath
    Folder for the Winre.wim backup, ReAgent.xml, layout snapshot and resume state.
    Default: %ProgramData%\RecoveryPartitionRebuild\Backup

.PARAMETER LogPath
    Log file. Default: %ProgramData%\RecoveryPartitionRebuild\Logs\RecoveryPartition_<timestamp>.log

.EXAMPLE
    .\WindowsServer_Rebuild_RecoveryPartition.ps1 -Analyze
    Shows the current layout and what would be changed. No changes.

.EXAMPLE
    .\WindowsServer_Rebuild_RecoveryPartition.ps1 -WhatIf
    Same as -Analyze, using the standard PowerShell WhatIf mechanism.

.EXAMPLE
    .\WindowsServer_Rebuild_RecoveryPartition.ps1
    Rebuilds the recovery partition with 2048 MiB after one confirmation prompt.

.EXAMPLE
    .\WindowsServer_Rebuild_RecoveryPartition.ps1 -RecoverySizeMB 1024 -Confirm:$false -Verbose
    Unattended run with a 1024 MiB recovery partition and detailed console output.

.NOTES
    Author        : Peter Sommer
    Version       : 1.0.0
    Created       : 2026-12-14
    Prerequisites : Administrative privileges, 64-bit PowerShell 5.1, Windows Server 2016 - 2025
                    (Build 14393+). Take a VM checkpoint / backup before running in production.

    Exit codes:
       0  Success, or target state already reached (no changes)
       1  Unexpected error before any change
       2  Precondition not met (no admin, unsupported OS, not enough space, image too large, ...)
       3  Ambiguous or unsupported partition layout - nothing changed
       4  Winre.wim missing or backup not verified - nothing deleted
       5  A change step failed - intermediate state, fix the cause and re-run to resume
       6  Final validation failed
       7  Cancelled by user
      10  Analyze / WhatIf: changes are required (no changes made)
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateRange(512, 32768)]
    [int]$RecoverySizeMB = 2048,

    [switch]$Analyze,

    [ValidateNotNullOrEmpty()]
    [string]$BackupPath = (Join-Path $env:ProgramData 'RecoveryPartitionRebuild\Backup'),

    [string]$LogPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

#region Constants
$GPT_RECOVERY   = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$GPT_EFI        = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$GPT_MSR        = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
$GPT_LDM        = @('{5808c8aa-7e8f-42e0-85d2-e1e90434cfb3}', '{af9b60a0-1431-4f62-bc68-3311714a69ad}')
$MBR_RECOVERY   = 0x27
$MBR_BLOCKED    = @(0x05, 0x0F, 0x42, 0xEF)   # extended, extended LBA, LDM, EFI
$RECOVERY_LABEL = 'Windows RE tools'
$TOLERANCE      = 16MB                         # alignment / rounding tolerance for the target state
$WINRE_HEADROOM = 300MB                        # free space required on the recovery partition beyond Winre.wim
$RecoveryBytes  = [int64]$RecoverySizeMB * 1MB

$EXIT_OK = 0; $EXIT_ERROR = 1; $EXIT_PRECONDITION = 2; $EXIT_AMBIGUOUS = 3; $EXIT_WIM = 4
$EXIT_CHANGE_FAILED = 5; $EXIT_VALIDATION = 6; $EXIT_CANCELLED = 7; $EXIT_PENDING = 10

$SystemLetter = $env:SystemDrive.TrimEnd(':')
$ReagentExe   = Join-Path $env:SystemRoot 'System32\reagentc.exe'
$DiskpartExe  = Join-Path $env:SystemRoot 'System32\diskpart.exe'
$SysWim       = Join-Path $env:SystemRoot 'System32\Recovery\Winre.wim'
$ReAgentXml   = Join-Path $env:SystemRoot 'System32\Recovery\ReAgent.xml'
$BackupWim    = Join-Path $BackupPath 'Winre.wim'
$BackupHash   = "$BackupWim.sha256"
$StateFile    = Join-Path $BackupPath 'state.json'

if (-not $LogPath) {
    $LogPath = Join-Path (Split-Path $BackupPath -Parent) ('Logs\RecoveryPartition_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
}
$script:LogFile          = $LogPath
$script:ChangesStarted   = $false
$script:DisabledByScript = $false
#endregion

#region Helpers
function Write-Log {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'STEP', 'OK', 'WARN', 'ERROR', 'DETAIL')][string]$Level = 'INFO'
    )
    $line = '{0} [{1,-6}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    # .NET instead of Add-Content: logging must also work under -WhatIf
    try { [System.IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine, [System.Text.Encoding]::UTF8) } catch { }
    switch ($Level) {
        'DETAIL' { Write-Verbose $Message }
        'STEP'   { Write-Host "`n==> $Message" -ForegroundColor Cyan }
        'OK'     { Write-Host "    $Message" -ForegroundColor Green }
        'WARN'   { Write-Host "    WARNING: $Message" -ForegroundColor Yellow }
        'ERROR'  { Write-Host "    ERROR: $Message" -ForegroundColor Red }
        default  { Write-Host "    $Message" }
    }
}

function Exit-Script {
    param([int]$Code, [string]$Message)
    if ($Message) {
        $level = switch ($Code) { 0 { 'OK' } 10 { 'INFO' } default { 'ERROR' } }
        Write-Log $Message -Level $level
    }
    Write-Log "Exit code: $Code | Log: $($script:LogFile)"
    exit $Code
}

function Invoke-Tool {
    param([string]$FilePath, [string[]]$ArgumentList)
    Write-Log "Run: $(Split-Path $FilePath -Leaf) $($ArgumentList -join ' ')" -Level DETAIL
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # native stderr must not throw under 'Stop' (PS 5.1)
    try {
        $output = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eap }
    foreach ($l in $output) { if ($l.Trim()) { Write-Log "  | $l" -Level DETAIL } }
    [pscustomobject]@{ ExitCode = $code; Output = $output }
}

function Invoke-DiskPart {
    param([string[]]$Commands)
    $file = Join-Path $BackupPath ('diskpart_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date))
    Set-Content -LiteralPath $file -Value $Commands -Encoding ASCII
    Write-Log "diskpart: $($Commands -join ' | ')" -Level DETAIL
    $r = Invoke-Tool $DiskpartExe @('/s', $file)
    if ($r.ExitCode -ne 0) { throw "diskpart failed (exit $($r.ExitCode)): $($r.Output -join ' ')" }
}

function Get-AlignedDown([int64]$Value) { return [int64][math]::Floor($Value / 1MB) * 1MB }
function Get-AlignedUp([int64]$Value)   { return [int64][math]::Ceiling($Value / 1MB) * 1MB }
function Format-MB([int64]$Bytes)       { return '{0:N0} MB' -f ($Bytes / 1MB) }

function Test-RecoveryType {
    param($Partition, [string]$Style)
    if ($Style -eq 'GPT') { return ([string]$Partition.GptType -eq $GPT_RECOVERY) }
    return ([int]$Partition.MbrType -eq $MBR_RECOVERY)
}

function Test-ProtectedPartition {
    param($Partition)
    if ($Partition.IsSystem -or $Partition.IsBoot -or $Partition.IsActive) { return $true }
    $g = [string]$Partition.GptType
    if ($g -and ($g -in (@($GPT_EFI, $GPT_MSR) + $GPT_LDM))) { return $true }
    if ($Partition.MbrType -and ([int]$Partition.MbrType -in $MBR_BLOCKED)) { return $true }
    return $false
}

function Read-State {
    if (-not (Test-Path -LiteralPath $StateFile)) { return $null }
    try { return (Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json) } catch { return $null }
}

function Test-BackupValid {
    if (-not (Test-Path -LiteralPath $BackupWim) -or -not (Test-Path -LiteralPath $BackupHash)) { return $false }
    $expected = (Get-Content -LiteralPath $BackupHash -Raw).Trim()
    return ((Get-FileHash -LiteralPath $BackupWim -Algorithm SHA256).Hash -eq $expected)
}

function Confirm-StagedImage {
    # Ensures Winre.wim is present in System32\Recovery; restores it from the verified backup if needed (resume)
    if (Test-Path -LiteralPath $SysWim) { return }
    if (Test-BackupValid) {
        Copy-Item -LiteralPath $BackupWim -Destination $SysWim -Force
        Write-Log "Winre.wim restored from verified backup to $SysWim (resume)" -Level WARN
        return
    }
    Exit-Script $EXIT_WIM "Winre.wim not found in $SysWim and no verified backup in $BackupPath. No partition was deleted by this step."
}
#endregion

#region Discovery
function Get-WinReState {
    $r = Invoke-Tool $ReagentExe @('/info')
    if ($r.ExitCode -ne 0) { throw "reagentc /info failed (exit $($r.ExitCode)): $($r.Output -join ' ')" }
    # The location line is language independent: \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE
    $m = [regex]::Match(($r.Output -join "`n"), 'harddisk(\d+)\\partition(\d+)[^\r\n]*', 'IgnoreCase')
    $xmlState = -1
    if (Test-Path -LiteralPath $ReAgentXml) {
        try { [xml]$x = Get-Content -LiteralPath $ReAgentXml -Raw; $xmlState = [int]$x.WindowsRE.InstallState.state } catch { }
    }
    [pscustomobject]@{
        Enabled         = ($m.Success -or $xmlState -eq 1)
        LocationKnown   = $m.Success
        DiskNumber      = if ($m.Success) { [int]$m.Groups[1].Value } else { -1 }
        PartitionNumber = if ($m.Success) { [int]$m.Groups[2].Value } else { -1 }
        Location        = if ($m.Success) { $m.Value.Trim() } else { '' }
        RawInfo         = $r.Output
    }
}

function Get-SystemLayout {
    try { Update-HostStorageCache -ErrorAction Stop } catch { Write-Log "Update-HostStorageCache: $($_.Exception.Message)" -Level DETAIL }
    $os    = Get-Partition -DriveLetter $SystemLetter
    $disk  = Get-Disk -Number $os.DiskNumber
    $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object Offset)
    $osEnd = [int64]$os.Offset + [int64]$os.Size
    $after = @($parts | Where-Object { [int64]$_.Offset -ge $osEnd })
    $style = [string]$disk.PartitionStyle
    # GPT: backup partition table occupies the last 33 sectors
    $usableEnd = if ($style -eq 'GPT') { [int64]$disk.Size - 33 * [int64]$disk.LogicalSectorSize } else { [int64]$disk.Size }

    $candidate = $null; $incomplete = $false
    if ($after.Count -eq 1 -and -not (Test-ProtectedPartition $after[0])) {
        $p = $after[0]
        $state = Read-State
        if (Test-RecoveryType $p $style) { $candidate = $p }
        elseif ($state -and [int]$state.DiskNumber -eq [int]$disk.Number -and [int64]$state.Offset -eq [int64]$p.Offset) {
            # Partition created by an interrupted earlier run of this script (not yet typed as recovery)
            $candidate = $p; $incomplete = $true
        }
    }
    [pscustomobject]@{
        Disk = $disk; Style = $style; Os = $os; OsEnd = $osEnd; Partitions = $parts; After = $after
        Candidate = $candidate; CandidateIsIncomplete = $incomplete; UsableEnd = $usableEnd
    }
}

function Show-Layout {
    param($L, $W)
    Write-Log ('Disk {0}: {1}, {2}, {3}' -f $L.Disk.Number, $L.Disk.FriendlyName, (Format-MB $L.Disk.Size), $L.Style)
    foreach ($p in $L.Partitions) {
        $roles = @()
        if ($p.PartitionNumber -eq $L.Os.PartitionNumber) { $roles += "OS ($($env:SystemDrive))" }
        if ([string]$p.GptType -eq $GPT_EFI) { $roles += 'EFI' }
        if ([string]$p.GptType -eq $GPT_MSR) { $roles += 'MSR' }
        if (Test-RecoveryType $p $L.Style) { $roles += 'Recovery' }
        if ($p.IsSystem) { $roles += 'System' }
        if ($p.IsActive) { $roles += 'Active' }
        if ($L.Candidate -and $p.PartitionNumber -eq $L.Candidate.PartitionNumber) {
            $roles += $(if ($L.CandidateIsIncomplete) { 'Incomplete (earlier run)' } else { 'Target' })
        }
        if ($W.LocationKnown -and $W.DiskNumber -eq $L.Disk.Number -and $W.PartitionNumber -eq $p.PartitionNumber) { $roles += 'WinRE' }
        Write-Log ('  #{0,-2} Offset {1,12}  Size {2,12}  {3}' -f $p.PartitionNumber, (Format-MB $p.Offset), (Format-MB $p.Size), ($roles -join ', '))
    }
    $last = $L.Partitions | Select-Object -Last 1
    $trailing = $L.UsableEnd - ([int64]$last.Offset + [int64]$last.Size)
    if ($trailing -gt $TOLERANCE) { Write-Log "  Unallocated at end of disk: $(Format-MB $trailing)" }
    if ($W.Enabled) { Write-Log "  WinRE: Enabled - $($W.Location)" } else { Write-Log '  WinRE: Disabled' }
}

function Get-LayoutIssues {
    param($L, $W)
    $issues = New-Object System.Collections.Generic.List[string]
    if ($L.Style -notin @('GPT', 'MBR')) { $issues.Add("Unsupported partition style '$($L.Style)'.") }
    if ($L.Disk.IsReadOnly -or $L.Disk.IsOffline) { $issues.Add('System disk is read-only or offline.') }
    if (-not $L.Os.IsBoot) { $issues.Add("Partition $($env:SystemDrive) is not flagged as boot partition.") }
    $blocked = @($L.Partitions | Where-Object {
            ([string]$_.GptType -in $GPT_LDM) -or ($_.MbrType -and ([int]$_.MbrType -in @(0x05, 0x0F, 0x42))) })
    if ($blocked.Count) { $issues.Add('Dynamic disk (LDM) or extended/logical partitions found - not supported.') }

    if ($L.After.Count -gt 1) {
        $issues.Add("$($L.After.Count) partitions behind the OS partition (#$((@($L.After | ForEach-Object PartitionNumber)) -join ', #')) - expected at most one recovery partition.")
    }
    elseif ($L.After.Count -eq 1 -and -not $L.Candidate) {
        $p = $L.After[0]
        if (Test-ProtectedPartition $p) { $issues.Add("Partition #$($p.PartitionNumber) behind the OS partition is a system/EFI/MSR/boot/active partition.") }
        else { $issues.Add("Partition #$($p.PartitionNumber) behind the OS partition is not a recovery partition (Type: $($p.Type), GPT: $($p.GptType), MBR: $($p.MbrType)).") }
    }

    if ($W.Enabled) {
        if (-not $W.LocationKnown) { $issues.Add('WinRE is enabled, but its location could not be determined from reagentc /info.') }
        elseif ($W.DiskNumber -ne [int]$L.Disk.Number) { $issues.Add("WinRE is located on another disk ($($W.Location)).") }
        else {
            $allowed = @([int]$L.Os.PartitionNumber)
            if ($L.Candidate) { $allowed += [int]$L.Candidate.PartitionNumber }
            if ($W.PartitionNumber -notin $allowed) {
                $issues.Add("WinRE is located on partition #$($W.PartitionNumber), which is neither $($env:SystemDrive) nor the recovery partition behind it. If no partition follows $($env:SystemDrive), it can be extended directly.")
            }
        }
    }
    return $issues
}

function Get-Plan {
    param($L, $W)
    $rec = $L.Candidate
    $reasons = New-Object System.Collections.Generic.List[string]
    $layoutOk = $false
    if (-not $rec) { $reasons.Add('No recovery partition behind the OS partition.') }
    else {
        $recEnd   = [int64]$rec.Offset + [int64]$rec.Size
        $gapFront = [int64]$rec.Offset - $L.OsEnd
        $gapBack  = $L.UsableEnd - $recEnd
        $typeOk   = -not $L.CandidateIsIncomplete
        $sizeOk   = [math]::Abs([int64]$rec.Size - $RecoveryBytes) -le $TOLERANCE
        $posOk    = ($gapFront -le $TOLERANCE) -and ($gapBack -le $TOLERANCE)
        if (-not $typeOk) { $reasons.Add("Partition #$($rec.PartitionNumber) is an incomplete partition from an earlier run.") }
        if (-not $sizeOk) { $reasons.Add("Recovery partition size $(Format-MB $rec.Size) differs from target $(Format-MB $RecoveryBytes).") }
        if ($gapFront -gt $TOLERANCE) { $reasons.Add("$(Format-MB $gapFront) unallocated between OS and recovery partition.") }
        if ($gapBack -gt $TOLERANCE)  { $reasons.Add("$(Format-MB $gapBack) unallocated behind the recovery partition.") }
        $layoutOk = $typeOk -and $sizeOk -and $posOk
    }
    $winreOk = [bool]($rec -and $W.Enabled -and $W.LocationKnown -and $W.DiskNumber -eq [int]$L.Disk.Number -and $W.PartitionNumber -eq [int]$rec.PartitionNumber)
    if (-not $W.Enabled) { $reasons.Add('WinRE is disabled.') }
    elseif (-not $winreOk) { $reasons.Add('WinRE is not located on the recovery partition behind the OS partition.') }

    $targetOsSize = (Get-AlignedDown ($L.UsableEnd - $RecoveryBytes)) - [int64]$L.Os.Offset
    $steps = New-Object System.Collections.Generic.List[string]
    if (-not ($layoutOk -and $winreOk)) {
        if ($W.Enabled) { $steps.Add('DisableWinRE') }
        $steps.Add('BackupWinRE')
        if (-not $layoutOk) {
            if ($rec) { $steps.Add('RemoveRecovery') }
            $steps.Add('ResizeOS')
            $steps.Add('CreateRecovery')
        }
        $steps.Add('EnableWinRE')
    }
    [pscustomobject]@{
        Compliant = ($layoutOk -and $winreOk); LayoutOk = $layoutOk; WinReOk = $winreOk
        TargetOsSize = $targetOsSize; OsDelta = $targetOsSize - [int64]$L.Os.Size
        Reasons = @($reasons); Steps = @($steps)
    }
}

function Show-Plan {
    param($L, $Plan)
    Write-Log 'Deviations from target state' -Level STEP
    foreach ($r in $Plan.Reasons) { Write-Log "  - $r" }
    Write-Log 'Planned steps' -Level STEP
    $i = 0
    foreach ($s in $Plan.Steps) {
        $i++
        $text = switch ($s) {
            'DisableWinRE'   { "Disable WinRE (reagentc /disable) - Winre.wim is staged to $SysWim" }
            'BackupWinRE'    { "Back up Winre.wim (SHA256 verified) and ReAgent.xml to $BackupPath" }
            'RemoveRecovery' { 'Delete partition #{0} ({1} at offset {2})' -f $L.Candidate.PartitionNumber, (Format-MB $L.Candidate.Size), (Format-MB $L.Candidate.Offset) }
            'ResizeOS' {
                if ($Plan.OsDelta -ge 0) { 'Extend {0} by ~{1} to ~{2}' -f $env:SystemDrive, (Format-MB $Plan.OsDelta), (Format-MB $Plan.TargetOsSize) }
                else { 'Shrink {0} by ~{1} to ~{2}' -f $env:SystemDrive, (Format-MB (-$Plan.OsDelta)), (Format-MB $Plan.TargetOsSize) }
            }
            'CreateRecovery' { 'Create recovery partition ({0}, NTFS, "{1}") at the end of disk {2}' -f (Format-MB $RecoveryBytes), $RECOVERY_LABEL, $L.Disk.Number }
            'EnableWinRE'    { 'Enable WinRE (reagentc /enable)' }
        }
        Write-Log ('  {0}. {1}' -f $i, $text)
    }
}

function Assert-Preflight {
    param($L, $W, $Plan)
    if (-not $W.Enabled -and -not (Test-Path -LiteralPath $SysWim) -and -not (Test-BackupValid)) {
        Exit-Script $EXIT_WIM "WinRE is disabled and neither $SysWim nor a verified backup in $BackupPath exists. Nothing changed."
    }
    $wimSize = $null
    if (Test-Path -LiteralPath $SysWim) { $wimSize = (Get-Item -LiteralPath $SysWim -Force).Length }
    elseif (Test-Path -LiteralPath $BackupWim) { $wimSize = (Get-Item -LiteralPath $BackupWim -Force).Length }
    if ($wimSize -and ($RecoveryBytes - $wimSize) -lt $WINRE_HEADROOM) {
        Exit-Script $EXIT_PRECONDITION "Winre.wim is $(Format-MB $wimSize) - -RecoverySizeMB must be at least $([math]::Ceiling(($wimSize + $WINRE_HEADROOM) / 1MB)). Nothing changed."
    }
    $free = [int64](Get-Volume -DriveLetter $SystemLetter).SizeRemaining
    $need = if ($W.Enabled) { 2GB } else { 1GB }
    if ($free -lt $need) { Exit-Script $EXIT_PRECONDITION "Only $(Format-MB $free) free on $($env:SystemDrive), $(Format-MB $need) required for staging and backup. Nothing changed." }

    if ($Plan.Steps -contains 'ResizeOS' -and $Plan.OsDelta -lt 0) {
        $sup = Get-PartitionSupportedSize -DiskNumber $L.Os.DiskNumber -PartitionNumber $L.Os.PartitionNumber
        if ([int64]$sup.SizeMin -gt $Plan.TargetOsSize) {
            Exit-Script $EXIT_PRECONDITION "$($env:SystemDrive) must shrink to $(Format-MB $Plan.TargetOsSize), but the minimum supported size is $(Format-MB $sup.SizeMin). Nothing changed."
        }
        Write-Log "$($env:SystemDrive) will be shrunk (minimum supported size $(Format-MB $sup.SizeMin))." -Level WARN
    }
}
#endregion

#region Steps
function Save-Snapshot {
    param($L, $W)
    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $L.Partitions | Select-Object DiskNumber, PartitionNumber, Offset, Size, Type, GptType, MbrType, IsSystem, IsBoot, IsActive, IsHidden,
        @{ n = 'DriveLetter'; e = { if ([string]$_.DriveLetter -match '^[A-Z]$') { [string]$_.DriveLetter } else { '' } } } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $BackupPath "PartitionLayout_$ts.json") -Encoding UTF8
    $W.RawInfo | Set-Content -LiteralPath (Join-Path $BackupPath "reagentc_info_$ts.txt") -Encoding UTF8
    if (Test-Path -LiteralPath $ReAgentXml) { Copy-Item -LiteralPath $ReAgentXml -Destination (Join-Path $BackupPath "ReAgent_$ts.xml") -Force }
    Write-Log "Snapshot of partition layout and WinRE configuration saved to $BackupPath" -Level DETAIL
}

function Invoke-DisableWinRE {
    Write-Log 'Disabling WinRE' -Level STEP
    $r = Invoke-Tool $ReagentExe @('/disable')
    if ($r.ExitCode -ne 0) { throw "reagentc /disable failed (exit $($r.ExitCode)): $($r.Output -join ' ')" }
    if ((Get-WinReState).Enabled) { throw 'WinRE is still enabled after reagentc /disable.' }
    $script:DisabledByScript = $true
    if (-not (Test-Path -LiteralPath $SysWim)) {
        Exit-Script $EXIT_WIM "WinRE was disabled, but $SysWim does not exist. No partition was deleted."
    }
    Write-Log "WinRE disabled, image staged at $SysWim" -Level OK
}

function Invoke-BackupWinRE {
    Write-Log "Backing up Winre.wim to $BackupPath" -Level STEP
    Confirm-StagedImage
    $hash = (Get-FileHash -LiteralPath $SysWim -Algorithm SHA256).Hash
    if ((Test-BackupValid) -and (Get-Content -LiteralPath $BackupHash -Raw).Trim() -eq $hash) {
        Write-Log 'Verified backup already present.' -Level OK
    }
    else {
        Copy-Item -LiteralPath $SysWim -Destination $BackupWim -Force
        if ((Get-FileHash -LiteralPath $BackupWim -Algorithm SHA256).Hash -ne $hash) {
            Exit-Script $EXIT_WIM 'Backup verification failed (SHA256 mismatch). No partition was deleted.'
        }
        Set-Content -LiteralPath $BackupHash -Value $hash -Encoding ASCII
        Write-Log "Backup verified (SHA256 $hash)" -Level OK
    }
    $wimSize = (Get-Item -LiteralPath $SysWim -Force).Length
    if (($RecoveryBytes - $wimSize) -lt $WINRE_HEADROOM) {
        $min = [math]::Ceiling(($wimSize + $WINRE_HEADROOM) / 1MB)
        if ($script:DisabledByScript) {
            Write-Log 'Re-enabling WinRE on the existing partition.' -Level WARN
            [void](Invoke-Tool $ReagentExe @('/enable'))
        }
        Exit-Script $EXIT_PRECONDITION "Winre.wim is $(Format-MB $wimSize) - -RecoverySizeMB must be at least $min. No partition was deleted."
    }
}

function Invoke-RemoveRecovery {
    param($L)
    $c = $L.Candidate
    Write-Log "Deleting partition #$($c.PartitionNumber) ($(Format-MB $c.Size) at offset $(Format-MB $c.Offset))" -Level STEP
    # Re-verify immediately before deleting - identified by offset, not by number
    $fresh = @(Get-Partition -DiskNumber $L.Disk.Number | Where-Object { [int64]$_.Offset -eq [int64]$c.Offset })
    if ($fresh.Count -ne 1) { throw "Partition at offset $($c.Offset) not found unambiguously." }
    $p = $fresh[0]
    if (Test-ProtectedPartition $p) { throw "Partition #$($p.PartitionNumber) is protected - refusing to delete." }
    if ([int64]$p.Offset -lt $L.OsEnd) { throw "Partition #$($p.PartitionNumber) is not behind the OS partition - refusing to delete." }
    if (-not ((Test-RecoveryType $p $L.Style) -or $L.CandidateIsIncomplete)) { throw "Partition #$($p.PartitionNumber) is not a recovery partition - refusing to delete." }
    Remove-Partition -DiskNumber $p.DiskNumber -PartitionNumber $p.PartitionNumber -Confirm:$false
    if ((Get-SystemLayout).After.Count -ne 0) { throw 'Partition still present after Remove-Partition.' }
    Write-Log 'Old recovery partition deleted.' -Level OK
}

function Invoke-ResizeOs {
    Write-Log "Resizing $($env:SystemDrive)" -Level STEP
    $L = Get-SystemLayout
    if ($L.After.Count -ne 0) { throw 'Unexpected partition behind the OS partition.' }
    $sup    = Get-PartitionSupportedSize -DiskNumber $L.Os.DiskNumber -PartitionNumber $L.Os.PartitionNumber
    $maxEnd = [int64]$L.Os.Offset + [int64]$sup.SizeMax
    $target = (Get-AlignedDown ($maxEnd - $RecoveryBytes)) - [int64]$L.Os.Offset
    if ($target -lt [int64]$sup.SizeMin) { throw "Target size $(Format-MB $target) is below the minimum supported size $(Format-MB $sup.SizeMin)." }
    if ([math]::Abs($target - [int64]$L.Os.Size) -lt 1MB) {
        Write-Log "$($env:SystemDrive) already has the target size ($(Format-MB $L.Os.Size))." -Level OK
        return
    }
    Write-Log "$(Format-MB $L.Os.Size) -> $(Format-MB $target)"
    Resize-Partition -DiskNumber $L.Os.DiskNumber -PartitionNumber $L.Os.PartitionNumber -Size ([uint64]$target) -Confirm:$false
    $now = [int64](Get-Partition -DriveLetter $SystemLetter).Size
    if ([math]::Abs($now - $target) -ge 1MB) { throw "Resize verification failed: size is $(Format-MB $now), expected $(Format-MB $target)." }
    Write-Log "$($env:SystemDrive) resized to $(Format-MB $now)." -Level OK
}

function Invoke-CreateRecovery {
    Write-Log 'Creating new recovery partition' -Level STEP
    $L = Get-SystemLayout
    if ($L.After.Count -ne 0) { throw 'Unexpected partition behind the OS partition.' }
    $sup    = Get-PartitionSupportedSize -DiskNumber $L.Os.DiskNumber -PartitionNumber $L.Os.PartitionNumber
    $maxEnd = [int64]$L.Os.Offset + [int64]$sup.SizeMax
    $offset = Get-AlignedUp $L.OsEnd
    $free   = $maxEnd - $offset
    if ($free -lt ($RecoveryBytes - $TOLERANCE)) { throw "Only $(Format-MB $free) free behind $($env:SystemDrive), $(Format-MB $RecoveryBytes) required." }

    # Remember the offset so an interrupted run can recognise its own partition on resume
    [pscustomobject]@{ DiskNumber = [int]$L.Disk.Number; Offset = $offset; Created = (Get-Date).ToString('s') } |
        ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8

    $cmd = @(
        "select disk $($L.Disk.Number)"
        "create partition primary offset=$([int64]($offset / 1KB))"
        "format quick fs=ntfs label=`"$RECOVERY_LABEL`""
    )
    if ($L.Style -eq 'GPT') { $cmd += 'set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac override', 'gpt attributes=0x8000000000000001' }
    else { $cmd += 'set id=27 override' }
    Invoke-DiskPart $cmd

    $L2  = Get-SystemLayout
    $new = @($L2.After | Where-Object { [int64]$_.Offset -eq $offset })
    if ($new.Count -ne 1) { throw "New partition at offset $(Format-MB $offset) not found." }
    $p = $new[0]
    if (-not (Test-RecoveryType $p $L2.Style)) { throw "Partition #$($p.PartitionNumber) was created but does not have the recovery type." }
    if ([string]$p.DriveLetter -match '^[A-Z]$') {
        Remove-PartitionAccessPath -DiskNumber $p.DiskNumber -PartitionNumber $p.PartitionNumber -AccessPath "$($p.DriveLetter):\"
        Write-Log "Removed drive letter $($p.DriveLetter): from the recovery partition." -Level DETAIL
    }
    Write-Log "Recovery partition #$($p.PartitionNumber) created ($(Format-MB $p.Size))." -Level OK
}

function Invoke-EnableWinRE {
    Write-Log 'Enabling WinRE' -Level STEP
    Confirm-StagedImage
    $r = Invoke-Tool $ReagentExe @('/enable')
    if ($r.ExitCode -ne 0) { throw "reagentc /enable failed (exit $($r.ExitCode)): $($r.Output -join ' ')" }
    $w = Get-WinReState
    if (-not $w.Enabled) { throw 'WinRE is still disabled after reagentc /enable.' }
    Write-Log "WinRE enabled: $($w.Location)" -Level OK
}
#endregion

#region Main
[void][System.IO.Directory]::CreateDirectory((Split-Path $script:LogFile -Parent))
$mode = if ($Analyze) { 'Analyze' } elseif ($WhatIfPreference) { 'WhatIf' } else { 'Execute' }
Write-Log 'Rebuild WinRE recovery partition' -Level STEP
Write-Log "Computer: $env:COMPUTERNAME | Mode: $mode | RecoverySizeMB: $RecoverySizeMB | Log: $($script:LogFile)"

try {
    #--- Prerequisites
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Exit-Script $EXIT_PRECONDITION 'Administrative privileges required.'
    }
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Exit-Script $EXIT_PRECONDITION 'Run in 64-bit PowerShell (reagentc is not available to 32-bit processes).'
    }
    $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem
    Write-Log "OS: $($osInfo.Caption) (Build $($osInfo.BuildNumber))"
    if ([int]$osInfo.BuildNumber -lt 14393) { Exit-Script $EXIT_PRECONDITION 'Windows Server 2016 (Build 14393) or later required.' }
    if ([int]$osInfo.ProductType -eq 1) { Write-Log 'Client OS detected - script is designed for Windows Server 2016-2025.' -Level WARN }
    foreach ($tool in @($ReagentExe, $DiskpartExe)) {
        if (-not (Test-Path -LiteralPath $tool)) { Exit-Script $EXIT_PRECONDITION "$tool not found." }
    }

    #--- Analysis
    $L = Get-SystemLayout
    $W = Get-WinReState
    Write-Log 'Current layout' -Level STEP
    Show-Layout $L $W

    $issues = @(Get-LayoutIssues $L $W)
    if ($issues.Count) {
        foreach ($i in $issues) { Write-Log $i -Level ERROR }
        Exit-Script $EXIT_AMBIGUOUS 'Partition layout is ambiguous or unsupported - nothing changed.'
    }

    $plan = Get-Plan $L $W
    if ($plan.Compliant) { Exit-Script $EXIT_OK 'Target state already reached - nothing to do.' }
    Show-Plan $L $plan
    Assert-Preflight $L $W $plan

    if ($Analyze) { Exit-Script $EXIT_PENDING 'Analyze mode: changes are required, nothing changed.' }
    if (-not $PSCmdlet.ShouldProcess("Disk $($L.Disk.Number) ($($env:SystemDrive))", "Rebuild recovery partition: $($plan.Steps -join ' -> ')")) {
        if ($WhatIfPreference) { Exit-Script $EXIT_PENDING 'WhatIf: changes are required, nothing changed.' }
        Exit-Script $EXIT_CANCELLED 'Cancelled by user - nothing changed.'
    }
    # Confirmed once for the whole operation - no further prompts from inner cmdlets
    $ConfirmPreference = 'None'
    $WhatIfPreference  = $false

    #--- Execution
    [void](New-Item -ItemType Directory -Path $BackupPath -Force)
    Save-Snapshot $L $W
    $script:ChangesStarted = $true
    foreach ($step in $plan.Steps) {
        switch ($step) {
            'DisableWinRE'   { Invoke-DisableWinRE }
            'BackupWinRE'    { Invoke-BackupWinRE }
            'RemoveRecovery' { Invoke-RemoveRecovery $L }
            'ResizeOS'       { Invoke-ResizeOs }
            'CreateRecovery' { Invoke-CreateRecovery }
            'EnableWinRE'    { Invoke-EnableWinRE }
        }
    }

    #--- Validation
    Write-Log 'Validating final state' -Level STEP
    $L = Get-SystemLayout
    $W = Get-WinReState
    Show-Layout $L $W
    $final  = Get-Plan $L $W
    $issues = @(Get-LayoutIssues $L $W)
    if ($final.Compliant -and -not $issues.Count) {
        Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
        Write-Log "Winre.wim backup kept in $BackupPath - delete it once the system is verified." -Level INFO
        Exit-Script $EXIT_OK "Recovery partition rebuilt, $($env:SystemDrive) is $(Format-MB $L.Os.Size). No reboot required."
    }
    foreach ($r in @($final.Reasons) + $issues) { Write-Log $r -Level ERROR }
    Exit-Script $EXIT_VALIDATION 'Final validation failed - re-run the script to resume.'
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    Write-Log "$($_.ScriptStackTrace)" -Level DETAIL
    if ($script:ChangesStarted) {
        Write-Log "The system may be in an intermediate state. The verified Winre.wim backup is in $BackupPath." -Level WARN
        Write-Log 'Fix the cause and re-run the script - it detects the current state and resumes.' -Level WARN
        Exit-Script $EXIT_CHANGE_FAILED
    }
    Exit-Script $EXIT_ERROR
}
#endregion
