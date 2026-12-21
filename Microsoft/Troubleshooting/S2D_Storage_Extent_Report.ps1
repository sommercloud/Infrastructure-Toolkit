<#
.SYNOPSIS
Analyzes the physical extent distribution of a Storage Spaces Direct / Azure Local volume and optionally rates whether a node restart is safe.

.DESCRIPTION
Reads all physical extents of a virtual disk, maps them to the cluster nodes and shows:
  1. Volume and tier configuration
  2. Disk-to-node mapping
  3. Extent status per node
  4. Redundancy per slab (full / degraded / critical / lost)
  5. Where the last valid copies of critical slabs are located
  6. Optional (with -SuspectNode): Is restarting this node acceptable for the volume?

The script is read-only. Run it as Administrator on a healthy cluster node.
No additional modules required. Compatible with Windows PowerShell 5.1.

.PARAMETER VolumeName
FriendlyName of the virtual disk to analyze.

.PARAMETER SuspectNode
Optional. Name of the node whose restart should be assessed (short name or FQDN).
If omitted, only the extent distribution is shown and no restart assessment is made.

.PARAMETER HealthyStatus
OperationalStatus value(s) that count as healthy extents.
Default: Active
The script lists all status values found; adjust this parameter if they differ.

.PARAMETER ExportPath
Optional folder for CSV export (raw extents, slab evaluation, status per node).

.EXAMPLE
.\S2D_Storage_Extent_Report.ps1 -VolumeName UserStorage_1
Shows the extent distribution and redundancy of volume UserStorage_1.

.EXAMPLE
.\S2D_Storage_Extent_Report.ps1 -VolumeName UserStorage_1 -SuspectNode NODE03
Analyzes volume UserStorage_1 and assesses a restart of NODE03.

.EXAMPLE
.\S2D_Storage_Extent_Report.ps1 -VolumeName UserStorage_1 -SuspectNode NODE03 -ExportPath C:\Temp\ExtentReport
Analyzes volume UserStorage_1, assesses a restart of NODE03 and exports the results as CSV files to C:\Temp\ExtentReport.

.NOTES
    Author       : Peter Sommer (Sommercloud)
    Prerequisites: Administrative privileges, run on a healthy S2D / Azure Local cluster node.
                   Reading the extents can take several minutes on large volumes.
#>

[CmdletBinding()]
Param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$VolumeName,

    [Parameter()]
    [string]$SuspectNode,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]]$HealthyStatus = @('Active'),

    [Parameter()]
    [string]$ExportPath
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------
function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=' * 80) -ForegroundColor DarkGray
    Write-Host " $Text" -ForegroundColor Cyan
    Write-Host ('=' * 80) -ForegroundColor DarkGray
}

function Get-ShortName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return 'UNKNOWN' }
    return ($Name -split '\.')[0].ToUpper()
}

function Format-GB {
    param([double]$Bytes)
    return [math]::Round($Bytes / 1GB, 1)
}

$sw          = [Diagnostics.Stopwatch]::StartNew()
$assessRestart = -not [string]::IsNullOrWhiteSpace($SuspectNode)
if ($assessRestart) { $SuspectNode = Get-ShortName $SuspectNode }

if ($ExportPath) { New-Item -ItemType Directory -Path $ExportPath -Force | Out-Null }

# ---------------------------------------------------------------------------
# 1  Volume and tiers
# ---------------------------------------------------------------------------
Write-Section "1  Volume $VolumeName"

$vd = Get-VirtualDisk -FriendlyName $VolumeName
$vd | Format-List FriendlyName, ResiliencySettingName, NumberOfDataCopies, PhysicalDiskRedundancy,
    FaultDomainAwareness,
    @{ n = 'SizeTB'; e = { [math]::Round($_.Size / 1TB, 2) } },
    HealthStatus, OperationalStatus, DetachedReason | Out-Host

$tierInfo = @{}
$tiers    = @(Get-StorageTier -VirtualDisk $vd -ErrorAction SilentlyContinue)
foreach ($t in $tiers) {
    $tierInfo[[string]$t.UniqueId] = [PSCustomObject]@{
        Name       = $t.FriendlyName
        Resiliency = [string]$t.ResiliencySettingName
        Copies     = [int]$t.NumberOfDataCopies
        Redundancy = [int]$t.PhysicalDiskRedundancy
    }
}
$defaultTier = [PSCustomObject]@{
    Name       = '(no tier)'
    Resiliency = [string]$vd.ResiliencySettingName
    Copies     = [int]$vd.NumberOfDataCopies
    Redundancy = [int]$vd.PhysicalDiskRedundancy
}

if ($tiers.Count -gt 0) {
    Write-Host 'Tiers:' -ForegroundColor Gray
    $tiers | Format-Table FriendlyName, ResiliencySettingName, NumberOfDataCopies, PhysicalDiskRedundancy,
        @{ n = 'SizeTB'; e = { [math]::Round($_.Size / 1TB, 2) } } -AutoSize | Out-Host
}

# ---------------------------------------------------------------------------
# 2  Disk -> node mapping
# ---------------------------------------------------------------------------
Write-Section '2  Disk -> node mapping'

$map = @{}

# Source 1: storage nodes
foreach ($sn in @(Get-StorageNode -ErrorAction SilentlyContinue)) {
    $disks = @(Get-PhysicalDisk -StorageNode $sn -PhysicallyConnected -ErrorAction SilentlyContinue)
    foreach ($d in $disks) { $map[[string]$d.UniqueId] = Get-ShortName $sn.Name }
}

# Source 2: fault domains (fills in missing mappings)
foreach ($fd in @(Get-StorageFaultDomain -Type StorageScaleUnit -ErrorAction SilentlyContinue)) {
    $disks = @($fd | Get-StorageFaultDomain -Type PhysicalDisk -ErrorAction SilentlyContinue)
    foreach ($d in $disks) {
        $id = [string]$d.UniqueId
        if (-not $map.ContainsKey($id)) { $map[$id] = Get-ShortName $fd.FriendlyName }
    }
}

$map.Values | Group-Object | Sort-Object Name |
    Format-Table @{ n = 'Node'; e = { $_.Name } }, @{ n = 'Disks'; e = { $_.Count } } -AutoSize | Out-Host

if ($map.Count -eq 0) {
    Write-Host 'WARNING: No disk-to-node mapping found. Node names will be reported as UNKNOWN.' -ForegroundColor Red
}
elseif ($assessRestart -and $map.Values -notcontains $SuspectNode) {
    Write-Host "WARNING: Suspect node '$SuspectNode' owns no disks in the mapping. Check the node name." -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# 3  Read and evaluate extents
# ---------------------------------------------------------------------------
Write-Section '3  Reading extents'
Write-Host 'Reading physical extents, this can take several minutes depending on volume size ...' -ForegroundColor Yellow

$ext = @(Get-PhysicalExtent -VirtualDisk $vd)
Write-Host ('{0:N0} extents read after {1:N0} s' -f $ext.Count, $sw.Elapsed.TotalSeconds)

if ($ext.Count -eq 0) { throw "No extents found for volume '$VolumeName'." }

$pivot     = @{}   # node -> status -> count
$statusAll = @{}   # status -> count
$slabs     = @{}   # slab key -> evaluation object
$total     = $ext.Count
$i         = 0

foreach ($e in $ext) {
    $i++
    if ($i % 20000 -eq 0) {
        Write-Progress -Activity 'Evaluating extents' -Status ('{0:N0} / {1:N0}' -f $i, $total) -PercentComplete ($i * 100 / $total)
    }

    $node = $map[[string]$e.PhysicalDiskUniqueId]
    if (-not $node) { $node = 'UNKNOWN' }
    $st = [string]$e.OperationalStatus

    if (-not $pivot.ContainsKey($node)) { $pivot[$node] = @{} }
    $pivot[$node][$st] = 1 + [int]$pivot[$node][$st]
    $statusAll[$st]    = 1 + [int]$statusAll[$st]

    $tid = [string]$e.StorageTierUniqueId
    $ti  = $tierInfo[$tid]
    if (-not $ti) { $ti = $defaultTier }

    # Mirror: copies of a slab per column; Parity: all columns of a stripe
    if ($ti.Resiliency -eq 'Parity') { $key = '{0}|{1}' -f $tid, $e.VirtualDiskOffset }
    else                              { $key = '{0}|{1}|{2}' -f $tid, $e.VirtualDiskOffset, $e.ColumnNumber }

    $s = $slabs[$key]
    if (-not $s) {
        $s = [PSCustomObject]@{
            Tier           = $ti.Name
            Resiliency     = $ti.Resiliency
            Copies         = $ti.Copies
            Redundancy     = $ti.Redundancy
            Offset         = $e.VirtualDiskOffset
            Size           = [int64]$e.Size
            Healthy        = 0
            Unhealthy      = 0
            HealthyNodes   = New-Object 'System.Collections.Generic.HashSet[string]'
            UnhealthyNodes = New-Object 'System.Collections.Generic.HashSet[string]'
        }
        $slabs[$key] = $s
    }

    if ($HealthyStatus -contains $st) { $s.Healthy++;   [void]$s.HealthyNodes.Add($node) }
    else                              { $s.Unhealthy++; [void]$s.UnhealthyNodes.Add($node) }
}
Write-Progress -Activity 'Evaluating extents' -Completed

Write-Host ''
Write-Host 'Extent status values found (counted as healthy: ' -NoNewline
Write-Host ($HealthyStatus -join ', ') -ForegroundColor Green -NoNewline
Write-Host '):'
$statusAll.GetEnumerator() | Sort-Object Value -Descending |
    Format-Table @{ n = 'Status'; e = { $_.Key } }, @{ n = 'Extents'; e = { '{0:N0}' -f $_.Value } } -AutoSize | Out-Host

$healthyCount = 0
foreach ($h in $HealthyStatus) { $healthyCount += [int]$statusAll[$h] }
if ($healthyCount -eq 0) {
    Write-Host "ABORTED: No extent with status '$($HealthyStatus -join ', ')' found." -ForegroundColor Red
    Write-Host 'Check the status values above and run the script again with -HealthyStatus <value>.' -ForegroundColor Red
    return
}

# ---------------------------------------------------------------------------
# 4  Extent status per node
# ---------------------------------------------------------------------------
Write-Section '4  Extent status per node'

$statusNames = @($statusAll.Keys | Sort-Object)
$pivotRows = foreach ($n in ($pivot.Keys | Sort-Object)) {
    $row = [ordered]@{ Node = $n }
    foreach ($sn in $statusNames) { $row[$sn] = [int]$pivot[$n][$sn] }
    [PSCustomObject]$row
}
$pivotRows | Format-Table -AutoSize | Out-Host

# ---------------------------------------------------------------------------
# 5  Redundancy per slab
# ---------------------------------------------------------------------------
Write-Section '5  Redundancy per slab'

$results = foreach ($s in $slabs.Values) {
    if ($s.Resiliency -eq 'Parity') {
        if ($s.Healthy -eq 0) { $reserve = -1 } else { $reserve = $s.Redundancy - $s.Unhealthy }
        $full = ($s.Unhealthy -eq 0)
    }
    else {
        $reserve = $s.Healthy - 1
        $full    = ($s.Healthy -ge $s.Copies)
    }

    if     ($reserve -lt 0) { $state = '4 LOST' }
    elseif ($reserve -eq 0) { $state = '3 CRITICAL' }
    elseif (-not $full)     { $state = '2 DEGRADED' }
    else                    { $state = '1 FULL' }

    [PSCustomObject]@{
        State          = $state
        Tier           = $s.Tier
        Resiliency     = $s.Resiliency
        Offset         = $s.Offset
        SizeBytes      = $s.Size
        Healthy        = $s.Healthy
        Unhealthy      = $s.Unhealthy
        Reserve        = $reserve
        HealthyOn      = (@($s.HealthyNodes)   | Sort-Object) -join ','
        UnhealthyOn    = (@($s.UnhealthyNodes) | Sort-Object) -join ','
        SuspectAtRisk  = ($assessRestart -and $reserve -eq 0 -and $s.HealthyNodes.Contains($SuspectNode))
    }
}
if (-not $assessRestart) { $results = @($results | Select-Object -Property * -ExcludeProperty SuspectAtRisk) }

$results | Group-Object State | Sort-Object Name | ForEach-Object {
    $gb = ($_.Group | Measure-Object SizeBytes -Sum).Sum
    [PSCustomObject]@{ State = $_.Name.Substring(2); Slabs = '{0:N0}' -f $_.Count; GB = Format-GB $gb }
} | Format-Table -AutoSize | Out-Host

Write-Host 'FULL = all copies healthy | DEGRADED = copy missing, reserve left | CRITICAL = no reserve left | LOST = no valid copy' -ForegroundColor DarkGray

# ---------------------------------------------------------------------------
# 6  Where are the last copies of critical slabs?
# ---------------------------------------------------------------------------
Write-Section '6  Critical slabs: where are the last valid copies?'

$critical = @($results | Where-Object { $_.Reserve -eq 0 })
if ($critical.Count -eq 0) {
    Write-Host 'No critical slabs.' -ForegroundColor Green
}
else {
    $critical | Group-Object HealthyOn | Sort-Object Count -Descending | ForEach-Object {
        [PSCustomObject]@{
            'Valid copy on' = $_.Name
            Slabs           = '{0:N0}' -f $_.Count
            GB              = Format-GB (($_.Group | Measure-Object SizeBytes -Sum).Sum)
            'Stale on'      = ((@($_.Group | ForEach-Object { $_.UnhealthyOn -split ',' }) | Where-Object { $_ } | Sort-Object -Unique) -join ',')
        }
    } | Format-Table -AutoSize -Wrap | Out-Host
}

if ($assessRestart) {
    Write-Host "Unhealthy extents on $SuspectNode : " -NoNewline
    $suspectBad = 0
    if ($pivot.ContainsKey($SuspectNode)) {
        foreach ($k in $pivot[$SuspectNode].Keys) { if ($HealthyStatus -notcontains $k) { $suspectBad += $pivot[$SuspectNode][$k] } }
    }
    Write-Host ('{0:N0}' -f $suspectBad)

    # ---------------------------------------------------------------------------
    # 7  Assessment (only with -SuspectNode)
    # ---------------------------------------------------------------------------
    Write-Section "7  Assessment: restart of $SuspectNode"

    $lost     = @($results | Where-Object { $_.Reserve -lt 0 })
    $riskSusp = @($results | Where-Object { $_.SuspectAtRisk })
    $lostGB   = Format-GB (($lost     | Measure-Object SizeBytes -Sum).Sum)
    $riskGB   = Format-GB (($riskSusp | Measure-Object SizeBytes -Sum).Sum)

    if ($lost.Count -gt 0) {
        Write-Host ("RED: {0:N0} slabs ({1} GB) without a valid copy. Data loss possible or already occurred." -f $lost.Count, $lostGB) -ForegroundColor Red
        Write-Host '     Do not restart. Open a Microsoft support case and plan a restore.' -ForegroundColor Red
    }
    elseif ($riskSusp.Count -gt 0) {
        Write-Host ("RED: {0:N0} critical slabs ({1} GB) have their last valid copy on {2}." -f $riskSusp.Count, $riskGB, $SuspectNode) -ForegroundColor Red
        Write-Host "     Restarting $SuspectNode removes this data, $VolumeName will go offline." -ForegroundColor Red
        Write-Host '     Move or shut down the VMs and take a backup first.' -ForegroundColor Red
    }
    elseif ($critical.Count -gt 0) {
        Write-Host ("YELLOW: {0:N0} critical slabs, last copies are NOT on {1}." -f $critical.Count, $SuspectNode) -ForegroundColor Yellow
        Write-Host "        Restarting $SuspectNode is acceptable for $VolumeName." -ForegroundColor Yellow
        Write-Host '        No other node or disk holding valid copies may fail during the restart.' -ForegroundColor Yellow
    }
    else {
        Write-Host "GREEN: No critical slabs. $VolumeName still has reserve everywhere." -ForegroundColor Green
    }
}
else {
    Write-Host ''
    Write-Host 'No -SuspectNode specified, restart assessment skipped.' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------
if ($ExportPath) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmm'
    $ext | Select-Object VirtualDiskOffset, ColumnNumber, CopyNumber, Size, OperationalStatus, StorageTierUniqueId, PhysicalDiskUniqueId,
        @{ n = 'Node'; e = { $map[[string]$_.PhysicalDiskUniqueId] } } |
        Export-Csv -Path (Join-Path $ExportPath "Extents_${VolumeName}_$stamp.csv") -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    $results | Where-Object { $_.State -ne '1 FULL' } |
        Export-Csv -Path (Join-Path $ExportPath "Slabs_${VolumeName}_$stamp.csv") -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    $pivotRows |
        Export-Csv -Path (Join-Path $ExportPath "StatusPerNode_${VolumeName}_$stamp.csv") -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    Write-Host ''
    Write-Host "Results exported to $ExportPath" -ForegroundColor Green
}

Write-Host ''
Write-Host ('Runtime: {0:N0} s' -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray
