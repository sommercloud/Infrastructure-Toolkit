#Requires -Version 5.1
#Requires -RunAsAdministrator
# Lokal auf jedem Node in Windows PowerShell ausführen.
# Ab dem zweiten Node optional -NodeOnly verwenden.
param(
    [switch]$NodeOnly,
    [string]$OutputPath = $env:TEMP
)

$ErrorActionPreference = 'Stop'
$FormatEnumerationLimit = -1
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$file = Join-Path $OutputPath "AzureLocal-$env:COMPUTERNAME-$stamp.txt"

# Jede Abfrage einzeln protokollieren. Fehler überspringen nur diese Abfrage.
function Show-Section {
    param([string]$Title, [scriptblock]$Query)

    Write-Host "`n===== $Title ====="
    Write-Host ($Query.ToString().Trim())
    try {
        $result = & $Query | Out-String -Width 320
        if (-not [string]::IsNullOrWhiteSpace($result)) { Write-Host $result.TrimEnd() }
        else { Write-Host '(Keine Einträge)' }
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
            Write-Host '(Keine passenden Ereignisse)'
        }
        else { Write-Host "[FEHLER] $($_.Exception.Message)" }
    }
}

Start-Transcript -Path $file -NoClobber | Out-Null
try {
    Write-Host "Node $env:COMPUTERNAME | NodeOnly=$NodeOnly | $(Get-Date -Format o)"

    # Hardware, Betriebssystem und Dienste
    Show-Section 'System' {
        Get-CimInstance Win32_ComputerSystem | Format-List Manufacturer,Model,Domain,TotalPhysicalMemory
    }
    Show-Section 'BIOS und Seriennummer' {
        Get-CimInstance Win32_BIOS | Format-List SMBIOSBIOSVersion,ReleaseDate,SerialNumber
    }
    Show-Section 'CPU je Sockel' {
        Get-CimInstance Win32_Processor | Format-Table Name,NumberOfCores,NumberOfLogicalProcessors
    }
    Show-Section 'Betriebssystem und letzter Start' {
        Get-CimInstance Win32_OperatingSystem | Format-List Caption,Version,LastBootUpTime,FreePhysicalMemory
    }
    Show-Section 'Build und Revision' {
        Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' |
            Format-List DisplayVersion,CurrentBuild,UBR,BuildLabEx
    }
    Show-Section 'Letzte Hotfixes' {
        Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 10 |
            Format-Table HotFixID,Description,InstalledOn
    }
    Show-Section 'Cluster, Hyper-V und Arc-Dienste' {
        Get-Service | Where-Object Name -Match '^(ClusSvc|vmms|vmcompute|HealthService|himds|GCArcService|ExtensionService|NetworkATC|W32Time|AzureStackHCI.*)$' |
            Format-Table Name,Status,StartType
    }
    # Neustartindikatoren und Zeitquelle
    Show-Section 'Ausstehender Neustart (Indikatoren)' {
        [pscustomobject]@{
            CBS = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
            WindowsUpdate = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
            FileRename = [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager').PendingFileRenameOperations
        } | Format-List
    }
    Show-Section 'Energieprofil' {
        Get-CimInstance -Namespace root\cimv2\power -ClassName Win32_PowerPlan -Filter 'IsActive=True' | Format-List ElementName,InstanceID
    }
    Show-Section 'Zeitdienst und aktuelle Quelle' {
        w32tm.exe /query /status
        if ($LASTEXITCODE) { throw "w32tm Exitcode $LASTEXITCODE" }
    }

    # Sicherheitsstatus ohne Schlüssel oder Wiederherstellungsdaten
    Show-Section 'WDAC / App Control' { Get-AsWdacPolicyMode | Format-List * }
    foreach ($feature in 'DriftControl','VBS','CredentialGuard','HVCI','SMBSigning','SMBClusterEncryption') {
        Show-Section "Azure Local Security | $feature" {
            Get-AzsSecurity -FeatureName $feature | Format-List *
        }
    }
    Show-Section 'BitLocker' {
        Get-BitLockerVolume | Format-Table MountPoint,VolumeStatus,ProtectionStatus,EncryptionMethod,EncryptionPercentage
    }
    Show-Section 'Secure Boot' {
        Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' | Format-List UEFISecureBootEnabled
    }
    Show-Section 'TPM' { Get-Tpm | Format-List TpmPresent,TpmReady,TpmEnabled,TpmActivated,ManufacturerVersion }
    Show-Section 'VBS (2 = aktiv) und Credential Guard (1 in ServicesRunning)' {
        Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard |
            Format-List VirtualizationBasedSecurityStatus,SecurityServicesConfigured,SecurityServicesRunning,CodeIntegrityPolicyEnforcementStatus
    }
    Show-Section 'ECE und URP in lokalen Maschinenstores sowie weitere Zertifikate mit Ablauf in 60 Tagen' {
        Get-ChildItem Cert:\LocalMachine -Recurse |
            Where-Object { $_.Thumbprint -and ($_.NotAfter -lt (Get-Date).AddDays(60) -or
                $_.Subject -match 'ECE|URP' -or $_.FriendlyName -match 'ECE|URP' -or $_.PSParentPath -match 'ECE|URP') } |
            Sort-Object NotAfter | Format-Table PSParentPath,NotAfter,Subject,Thumbprint -Wrap
    }
    Show-Section 'Arc Agent' {
        Get-Item "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe" | Select-Object -ExpandProperty VersionInfo |
            Format-List ProductVersion,FileVersion
    }
    Show-Section 'Azure Arc | azcmagent show' {
        $agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
        if (-not (Test-Path -LiteralPath $agent)) { $agent = 'azcmagent.exe' }
        & $agent show
        if ($LASTEXITCODE -ne 0) { throw "azcmagent show Exitcode $LASTEXITCODE" }
    }
    Show-Section 'Arc Extensions | jüngste lokale Statusdatei je Erweiterung' {
        Get-ChildItem 'C:\Packages\Plugins' -Directory | ForEach-Object {
            $latest = Get-ChildItem $_.FullName -Filter '*.status' -Recurse -File |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
            $state = 'Kein Status'
            if ($latest) {
                try { $state = (Get-Content $latest.FullName -Raw | ConvertFrom-Json).status.status }
                catch { $state = 'Status nicht lesbar' }
            }
            [pscustomobject]@{Extension=$_.Name; Stand=$latest.LastWriteTime; Status=$state}
        } | Format-Table -Wrap
    }

    # Physisches und virtuelles Netzwerk
    Show-Section 'Netzwerkkarten und Treiber' {
        Get-NetAdapter | Format-Table Name,InterfaceDescription,Status,LinkSpeed,MacAddress,DriverVersion -Wrap
    }
    Show-Section 'IPv4 und Gateway' {
        Get-NetIPConfiguration | Format-List InterfaceAlias,IPv4Address,IPv4DefaultGateway
    }
    Show-Section 'DNS' { Get-DnsClientServerAddress -AddressFamily IPv4 | Format-Table -Wrap }
    Show-Section 'MTU und Metrik' {
        Get-NetIPInterface -AddressFamily IPv4 | Format-Table InterfaceAlias,NlMtu,InterfaceMetric,ConnectionState
    }
    Show-Section 'RDMA' { Get-NetAdapterRdma | Format-List * }
    Show-Section 'DCB und QoS' { Get-NetAdapterQos | Format-List }
    Show-Section 'PFC' { Get-NetQosFlowControl | Format-Table }
    Show-Section 'Traffic Classes' { Get-NetQosTrafficClass | Format-Table }
    Show-Section 'SMB Interfaces' { Get-SmbClientNetworkInterface | Format-Table -Wrap }
    Show-Section 'Aktive SMB-Pfade' { Get-SmbMultichannelConnection -IncludeNotSelected | Format-List * }
    Show-Section 'vSwitch' { Get-VMSwitch | Format-List Name,SwitchType,EmbeddedTeamingEnabled,NetAdapterInterfaceDescriptions }
    Show-Section 'SET' { Get-VMSwitchTeam | Format-List }
    Show-Section 'Host-vNICs' { Get-VMNetworkAdapter -ManagementOS | Format-Table Name,SwitchName,Status,MacAddress,IPAddresses -Wrap }
    Show-Section 'Host-VLANs' { Get-VMNetworkAdapterVlan -ManagementOS | Format-List * }

    # Adapter und Zuordnung der Host-vNICs
    Show-Section 'RDMA-Technologie und Treiberparameter' {
        Get-NetAdapterAdvancedProperty -AllProperties |
            Where-Object { "$($_.DisplayName) $($_.RegistryKeyword)" -match 'RDMA|RoCE|iWARP|NetworkDirect|Jumbo|VLAN|VMMQ' } |
            Format-Table Name,DisplayName,DisplayValue,RegistryKeyword,RegistryValue -Wrap
    }
    Show-Section 'RSS' { Get-NetAdapterRss | Format-List * }
    Show-Section 'VMQ' { Get-NetAdapterVmq | Format-List * }
    Show-Section 'SR-IOV' { Get-NetAdapterSriov | Format-List * }
    Show-Section 'VMMQ und SR-IOV für Host und Gäste' {
        Get-VMNetworkAdapter -All | Format-Table VMName,Name,SwitchName,VmqWeight,VmmqEnabled,VmmqQueuePairs,IovWeight,IovQueuePairsAssigned -Wrap
    }
    Show-Section 'Fehler und verworfene Pakete' { Get-NetAdapterStatistics | Format-List Name,*Error*,*Discard*,*Bytes }
    Show-Section 'SET Team Mapping' { Get-VMNetworkAdapter -ManagementOS | Get-VMNetworkAdapterTeamMapping | Format-List * }
    Show-Section 'VM-VLANs' { Get-VM | Get-VMNetworkAdapterVlan | Format-List * }
    Show-Section 'Migrationslimits pro Host' {
        Get-VMHost | Format-List MaximumVirtualMachineMigrations,MaximumStorageMigrations,VirtualMachineMigration*
    }

    # SMB-Konfiguration und ausgehandelte Verbindungen
    Show-Section 'SMB Client' { Get-SmbClientConfiguration | Format-List * }
    Show-Section 'SMB Server' { Get-SmbServerConfiguration | Format-List * }
    Show-Section 'SMB Signing und Encryption je Verbindung' {
        Get-SmbConnection | Format-Table ServerName,ShareName,Dialect,Signed,Encrypted,NumOpens -Wrap
    }
    Show-Section 'SMB Freigaben' { Get-SmbShare | Format-Table Name,ScopeName,EncryptData,ContinuouslyAvailable -Wrap }
    Show-Section 'SMB Bandbreitenlimits' { Get-SmbBandwidthLimit | Format-List * }

    # Drei Messpunkte ohne künstliche Last. Lokalisierte Namen automatisch suchen.
    foreach ($setName in 'RDMA','SMB Direct') {
        Show-Section "Leistungsindikatoren $setName | 3 Messungen im Abstand von 2 s" {
            $filter = if ($setName -eq 'RDMA') { 'RDMA' } else { 'SMB.*(Direct|Direkt)' }
            $sets = Get-Counter -ListSet '*' -ErrorAction SilentlyContinue |
                Where-Object { $_.CounterSetName -match $filter }
            $paths = $sets.PathsWithInstances | Where-Object { $_ } | Sort-Object -Unique
            if ($paths) {
                Get-Counter -Counter $paths -SampleInterval 2 -MaxSamples 3 |
                    Select-Object -ExpandProperty CounterSamples |
                    Format-Table Timestamp,Path,CookedValue,Status -Wrap
            }
            else { Write-Output 'Kein passendes Counter-Set mit aktiven Instanzen gefunden.' }
        }
    }

    # Lokaler Speicher und aktuell auf diesem Host registrierte VMs
    Show-Section 'Volumes (Bytes)' { Get-Volume | Format-Table DriveLetter,FileSystemLabel,FileSystem,HealthStatus,Size,SizeRemaining }
    Show-Section 'Hyper-V und Live Migration' { Get-VMHost | Format-List }
    Show-Section 'Migration Networks' { Get-VMMigrationNetwork | Format-Table }
    Show-Section 'VMs (RAM in Bytes)' {
        Get-VM | Format-Table Name,State,Status,Version,Generation,ProcessorCount,MemoryAssigned,DynamicMemoryEnabled,IsClustered,CheckpointType -Wrap
    }
    Show-Section 'Checkpoints' { Get-VM | Get-VMSnapshot | Format-Table VMName,Name,SnapshotType,CreationTime -Wrap }
    Show-Section 'Virtuelle Festplatten' { Get-VM | Get-VMHardDiskDrive | Format-Table VMName,ControllerType,ControllerNumber,ControllerLocation,Path -Wrap }

    # Je Protokoll maximal 30 kritische Ereignisse, Fehler oder Warnungen
    foreach ($log in 'System','Microsoft-Windows-FailoverClustering/Operational','Microsoft-Windows-Hyper-V-VMMS/Admin','Microsoft-Windows-StorageSpaces-Driver/Operational') {
        Show-Section "$log | letzte 72 Stunden" {
            Get-WinEvent -FilterHashtable @{LogName=$log; Level=1,2,3; StartTime=(Get-Date).AddHours(-72)} -MaxEvents 30 |
                Format-List TimeCreated,ProviderName,Id,LevelDisplayName,Message
        }
    }

    if (-not $NodeOnly) {
        # Clusterweite Daten einmal erfassen
        Show-Section 'Cluster und Timeout-Werte' {
            Get-Cluster | Format-List *
        }
        Show-Section 'Nodes und Stimmen' { Get-ClusterNode | Format-Table Name,State,NodeWeight,DynamicWeight,DrainStatus }
        Show-Section 'Quorum und Witness' { Get-ClusterQuorum | Format-List }
        Show-Section 'Cluster-Netze' { Get-ClusterNetwork | Format-Table Name,State,Role,Address,AddressMask,Metric,AutoMetric }
        Show-Section 'Rollen und Besitzer' { Get-ClusterGroup | Format-Table Name,State,OwnerNode,GroupType -Wrap }
        Show-Section 'Ressourcen außerhalb Online' {
            Get-ClusterResource | Where-Object State -NE 'Online' | Format-Table Name,ResourceType,State,OwnerGroup,OwnerNode -Wrap
        }
        Show-Section 'Network ATC' { Get-NetIntent | Format-List }
        Show-Section 'Network ATC Status' { Get-NetIntentStatus | Format-List }

        Show-Section 'Clusterweite Live-Migrationen und CSV Cache (MiB)' {
            Get-Cluster | Format-List MaximumParallelMigrations,BlockCacheSize
        }
        Show-Section 'Cluster Fault Domains' { Get-ClusterFaultDomain | Format-List * }
        Show-Section 'Preferred Owners' { Get-ClusterGroup | Get-ClusterOwnerNode | Format-Table -Wrap }
        Show-Section 'Cluster-Aware Updating' { Get-CauClusterRole -ClusterName (Get-Cluster).Name | Format-List * }
        Show-Section 'Network ATC Overrides' {
            Get-NetIntent | ForEach-Object {
                Write-Output $_.Name
                $_ | Select-Object -Property *Override*,*Vlan* | ConvertTo-Json -Depth 6
            }
        }
        Show-Section 'Storage Fault Domains' { Get-StorageFaultDomain | Format-Table FriendlyName,Type,HealthStatus,OperationalStatus -Wrap }
        Show-Section 'Storage Tiers' { Get-StorageTier | Format-List FriendlyName,MediaType,Size,FootprintOnPool,ResiliencySettingName,PhysicalDiskRedundancy }
        Show-Section 'Laufwerkszustand nach Seriennummer' {
            Get-PhysicalDisk | ForEach-Object {
                $disk = $_
                try {
                    $disk | Get-StorageReliabilityCounter |
                        Select-Object @{n='Serial';e={$disk.SerialNumber}},Temperature,Wear,PowerOnHours,ReadErrorsUncorrected,WriteErrorsUncorrected
                }
                catch { Write-Host "[FEHLER] $($disk.SerialNumber) $($_.Exception.Message)" }
            } | Format-Table -Wrap
        }
        Show-Section 'Freie Rohkapazität für Reparaturen (GiB), keine garantierte Reserve' {
            Get-StoragePool -IsPrimordial $false |
                Format-Table FriendlyName,@{n='FreeGiB';e={[math]::Round(($_.Size - $_.AllocatedSize) / 1GB,1)}}
            Get-PhysicalDisk | Format-Table SerialNumber,PhysicalLocation,Usage,@{n='FreeGiB';e={[math]::Round(($_.Size - $_.AllocatedSize) / 1GB,1)}} -Wrap
        }

        # Storage Spaces Direct
        Show-Section 'S2D und Cache' { Get-ClusterStorageSpacesDirect | Format-List }
        Show-Section 'Health Service' { Get-HealthFault | Format-List }
        Show-Section 'Storage Jobs' { Get-StorageJob | Format-Table -Wrap }
        Show-Section 'Cluster-Performance' { Get-Cluster | Get-ClusterPerf | Format-Table -Wrap }
        Show-Section 'Pools (Bytes)' {
            Get-StoragePool -IsPrimordial $false | Format-Table FriendlyName,HealthStatus,OperationalStatus,IsReadOnly,Size,AllocatedSize -Wrap
        }
        Show-Section 'Virtual Disks (Bytes)' {
            Get-VirtualDisk | Format-Table FriendlyName,HealthStatus,OperationalStatus,ResiliencySettingName,PhysicalDiskRedundancy,NumberOfColumns,ProvisioningType,Size,FootprintOnPool -Wrap
        }
        Show-Section 'Laufwerke und Firmware (Bytes)' {
            Get-PhysicalDisk | Sort-Object PhysicalLocation |
                Format-Table PhysicalLocation,FriendlyName,SerialNumber,FirmwareVersion,MediaType,BusType,Usage,HealthStatus,OperationalStatus,Size -Wrap
        }
        Show-Section 'CSV und freier Platz (GiB)' {
            Get-ClusterSharedVolume | Select-Object Name,State,OwnerNode -ExpandProperty SharedVolumeInfo |
                Format-Table Name,State,OwnerNode,FriendlyVolumeName,RedirectedAccess,FaultState,
                    @{n='SizeGiB';e={[math]::Round($_.Partition.Size / 1GB,1)}},
                    @{n='FreeGiB';e={[math]::Round($_.Partition.FreeSpace / 1GB,1)}} -Wrap
        }

        # Azure Local und Lifecycle Management zuletzt, falls der Update-Dienst hängt
        Show-Section 'Azure-Registrierung' { Get-AzureStackHCI | Format-List }
        Show-Section 'Solution und SBE' {
            Get-SolutionUpdateEnvironment | Format-List State,CurrentVersion,CurrentSbeVersion,SbeFamily,HardwareModel,HealthState,HealthCheckDate
        }
        Show-Section 'Gespeicherter Health-Status (ab 2610)' { Get-SolutionHealthSummary | Format-List }
        Show-Section 'Solution- und OEM-Updates' {
            Get-SolutionUpdate | Format-Table DisplayName,Version,PackageType,State,HealthState -Wrap
        }
        Show-Section 'Update-Historie einschließlich fehlgeschlagener Läufe' {
            Get-SolutionUpdate |
                ForEach-Object {
                    $update = $_
                    try {
                        $update | Get-SolutionUpdateRun |
                            Select-Object @{n='Update';e={$update.DisplayName}},ResourceId,State,TimeStarted,LastUpdatedTime,Duration
                    }
                    catch { Write-Host "[FEHLER] $($update.DisplayName) $($_.Exception.Message)" }
                } | Format-List
        }
    }
    Write-Host "`n===== Abfragen beendet ====="
}
finally {
    Stop-Transcript | Out-Null
    Write-Host "Transkript gespeichert unter $file"
}
