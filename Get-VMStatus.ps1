<#
.SYNOPSIS
    Generates a read-only report of Azure VM power states across a subscription
    or resource group. No changes are made.

.DESCRIPTION
    Lists every VM (or scoped to a resource group) with name, resource group,
    location, power state, and VM size. Exports the report to the output stream
    and optionally to a JSON file.

.PARAMETER ResourceGroupName
    Scope the report to a single resource group. Omit to scan the entire subscription.

.PARAMETER OutputPath
    If provided, writes the report as JSON to this file path.

.PARAMETER StatusFilter
    Filter by power state: Running, Stopped, Deallocated, or All (default: All).

.EXAMPLE
    .\Get-VMStatus.ps1
    .\Get-VMStatus.ps1 -ResourceGroupName "rg-prod-neu" -StatusFilter Running
    .\Get-VMStatus.ps1 -OutputPath ".\vm-report.json"
#>

param(
    [Parameter(Mandatory = $false)]
    [string]$ResourceGroupName,

    [Parameter(Mandatory = $false)]
    [string]$OutputPath,

    [Parameter(Mandatory = $false)]
    [ValidateSet("All", "Running", "Stopped", "Deallocated")]
    [string]$StatusFilter = "All"
)

try {
    Disable-AzContextAutosave -Scope Process
    $ConfirmPreference = 'None'

    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Get VMs
    $vms = if ($ResourceGroupName) {
        Write-Output "Getting VMs in resource group: $ResourceGroupName"
        Get-AzVM -ResourceGroupName $ResourceGroupName -Status
    }
    else {
        Write-Output "Getting all VMs in the subscription..."
        Get-AzVM -Status
    }

    if ($vms.Count -eq 0) {
        Write-Output "No VMs found."
        return
    }

    # Build report objects
    $report = $vms | ForEach-Object {
        $powerState = ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
        if (-not $powerState) { $powerState = "Unknown" }
        [PSCustomObject]@{
            Name              = $_.Name
            ResourceGroupName = $_.ResourceGroupName
            Location          = $_.Location
            VMSize            = $_.HardwareProfile.VmSize
            PowerState        = $powerState
            ProvisioningState = $_.ProvisioningState
            OS                = $_.StorageProfile.OsDisk.OsType
        }
    }

    # Apply status filter
    $filtered = if ($StatusFilter -eq "All") {
        $report
    }
    else {
        $report | Where-Object { $_.PowerState -match $StatusFilter }
    }

    # Summary counts
    $running  = ($report | Where-Object { $_.PowerState -eq 'VM running' }).Count
    $stopped  = ($report | Where-Object { $_.PowerState -eq 'VM stopped' }).Count
    $dealloc  = ($report | Where-Object { $_.PowerState -eq 'VM deallocated' }).Count
    $unknown  = ($report | Where-Object { $_.PowerState -eq 'Unknown' }).Count

    Write-Output ""
    Write-Output ("=" * 70)
    Write-Output "  VM STATUS REPORT  |  Filter: $StatusFilter"
    Write-Output ("=" * 70)
    Write-Output "  Total VMs found : $($report.Count)"
    Write-Output "    Running       : $running"
    Write-Output "    Stopped       : $stopped"
    Write-Output "    Deallocated   : $dealloc"
    if ($unknown -gt 0) { Write-Output "    Unknown       : $unknown" }
    Write-Output ("=" * 70)
    Write-Output ""

    # Display filtered table
    if ($filtered.Count -gt 0) {
        $filtered | Format-Table Name, ResourceGroupName, PowerState, VMSize, Location -AutoSize | Out-String | Write-Output
    }
    else {
        Write-Output "No VMs match the filter '$StatusFilter'."
    }

    # Export to file if requested
    if ($OutputPath) {
        $filtered | ConvertTo-Json -Depth 2 | Out-File -FilePath $OutputPath -Encoding UTF8
        Write-Output "Report exported to: $OutputPath"
    }
}
catch {
    Write-Error -Message $_.Exception.Message
    throw
}
