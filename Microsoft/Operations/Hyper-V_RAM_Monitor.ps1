<#
.SYNOPSIS
Exports RAM usage, running VMs and calculated system overhead per Hyper-V cluster node.

.DESCRIPTION
The script is run from a management host. It reads all nodes of the given
failover cluster and queries each node remotely via Invoke-Command (WinRM):
- current RAM usage of the node
- running VMs (state Running or Paused) and their currently assigned RAM
- calculated system overhead (used RAM minus assigned VM RAM)

Two CSV files are created (delimiter and decimal separator follow -CsvCulture,
default de-DE, so they open directly in a German Excel):
- <Cluster>_RAM_Nodes_<Timestamp>.csv : one row per node
- <Cluster>_RAM_VMs_<Timestamp>.csv   : one row per VM

All values are in GB.

.PARAMETER ClusterName
Name of the Hyper-V failover cluster.

.PARAMETER OutputPath
Folder for the CSV files. Default is the current folder.

.PARAMETER Credential
Optional credential for the remote connection to the cluster nodes.

.PARAMETER CsvCulture
Culture of the Excel that opens the CSV files (delimiter and decimal separator).
Default is de-DE (";" and ","). Use en-US for "," and ".".

.EXAMPLE
.\Hyper-V_RAM_Monitor.ps1 -ClusterName "Cluster01"
Queries all nodes of Cluster01 and writes both CSV files to the current folder.

.EXAMPLE
.\Hyper-V_RAM_Monitor.ps1 -ClusterName "Cluster01" -OutputPath "C:\Reports" -Credential (Get-Credential)
Uses alternative credentials and writes the CSV files to C:\Reports.

.NOTES
    Author       : Peter Sommer (Sommercloud)
    Prerequisites: FailoverClusters PowerShell module (RSAT) on the management host,
                   WinRM access and Hyper-V module on the cluster nodes
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$ClusterName,

    [ValidateScript({ Test-Path -Path $_ -PathType Container })]
    [string]$OutputPath = (Get-Location).Path,

    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential = [System.Management.Automation.PSCredential]::Empty,

    [ValidateNotNullOrEmpty()]
    [string]$CsvCulture = 'de-DE'
)

$ErrorActionPreference = 'Stop'

# Numbers are written as strings in the target Excel culture, independent of the culture of the executing host
$Culture   = [System.Globalization.CultureInfo]::GetCultureInfo($CsvCulture)
$Delimiter = $Culture.TextInfo.ListSeparator
function Format-Number([double]$Value) { $Value.ToString('0.00', $Culture) }

$Nodes = Get-ClusterNode -Cluster $ClusterName | Where-Object State -eq 'Up'
if (-not $Nodes) {
    throw "No online nodes found in cluster '$ClusterName'."
}
Write-Host "Cluster $ClusterName - querying nodes: $($Nodes.Name -join ', ')" -ForegroundColor Green

$RemoteScript = {
    $Os  = Get-CimInstance -ClassName Win32_OperatingSystem
    $Vms = Get-VM | Where-Object State -in 'Running', 'Paused'

    [PSCustomObject]@{
        TotalKB = $Os.TotalVisibleMemorySize
        FreeKB  = $Os.FreePhysicalMemory
        VMs     = @($Vms | ForEach-Object {
            [PSCustomObject]@{
                Name           = $_.Name
                State          = [string]$_.State
                DynamicMemory  = $_.DynamicMemoryEnabled
                MemoryAssigned = $_.MemoryAssigned
                MemoryStartup  = $_.MemoryStartup
                MemoryMinimum  = $_.MemoryMinimum
                MemoryMaximum  = $_.MemoryMaximum
            }
        })
    }
}

$InvokeParams = @{
    ComputerName = $Nodes.Name
    ScriptBlock  = $RemoteScript
    ErrorAction  = 'Continue'
}
if ($Credential -ne [System.Management.Automation.PSCredential]::Empty) {
    $InvokeParams.Credential = $Credential
}

$Results = Invoke-Command @InvokeParams

$NodeReport = [System.Collections.Generic.List[object]]::new()
$VmReport   = [System.Collections.Generic.List[object]]::new()

foreach ($Result in ($Results | Sort-Object PSComputerName)) {
    $TotalGB    = $Result.TotalKB * 1KB / 1GB
    $UsedGB     = ($Result.TotalKB - $Result.FreeKB) * 1KB / 1GB
    $VmSumGB    = ($Result.VMs | Measure-Object -Property MemoryAssigned -Sum).Sum / 1GB
    $OverheadGB = $UsedGB - $VmSumGB

    $NodeReport.Add([PSCustomObject]@{
        Cluster            = $ClusterName
        Node               = $Result.PSComputerName
        'RAM Total (GB)'   = Format-Number $TotalGB
        'RAM Used (GB)'    = Format-Number $UsedGB
        'RAM Used (%)'     = Format-Number ($UsedGB / $TotalGB * 100)
        'Running VMs'      = $Result.VMs.Count
        'VM RAM Sum (GB)'  = Format-Number $VmSumGB
        'Overhead (GB)'    = Format-Number $OverheadGB
    })

    foreach ($Vm in ($Result.VMs | Sort-Object Name)) {
        $VmReport.Add([PSCustomObject]@{
            Cluster               = $ClusterName
            Node                  = $Result.PSComputerName
            VM                    = $Vm.Name
            State                 = $Vm.State
            'Dynamic Memory'      = $Vm.DynamicMemory
            'RAM Assigned (GB)'   = Format-Number ($Vm.MemoryAssigned / 1GB)
            'RAM Startup (GB)'    = Format-Number ($Vm.MemoryStartup / 1GB)
            'RAM Minimum (GB)'    = Format-Number ($Vm.MemoryMinimum / 1GB)
            'RAM Maximum (GB)'    = Format-Number ($Vm.MemoryMaximum / 1GB)
        })
    }
}

$MissingNodes = $Nodes.Name | Where-Object { $_ -notin $Results.PSComputerName }
if ($MissingNodes) {
    Write-Warning "No data received from: $($MissingNodes -join ', ')"
}

$Timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$NodeFile  = Join-Path $OutputPath "$($ClusterName)_RAM_Nodes_$Timestamp.csv"
$VmFile    = Join-Path $OutputPath "$($ClusterName)_RAM_VMs_$Timestamp.csv"

$NodeReport | Export-Csv -Path $NodeFile -Delimiter $Delimiter -NoTypeInformation -Encoding UTF8
$VmReport   | Export-Csv -Path $VmFile   -Delimiter $Delimiter -NoTypeInformation -Encoding UTF8

$NodeReport | Format-Table -AutoSize
Write-Host "Node report: $NodeFile" -ForegroundColor Green
Write-Host "VM report  : $VmFile" -ForegroundColor Green
