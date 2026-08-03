<#
.SYNOPSIS
    Starts or stops Azure VMs based on a tag (e.g., AutoShutdown: true).
    Designed for dev/test cost control, but works with any tag key/value.

.DESCRIPTION
    Finds all VMs (optionally scoped to a resource group) matching a given
    tag key and value, then either starts or stops them with a staggered delay.

    Use cases:
      - Shut down all dev/test VMs on a nightly schedule to save cost.
      - Start them back up in the morning.
      - Stop any VM tagged with a maintenance flag.

.PARAMETER Action
    "Start" or "Stop" (case-insensitive).

.PARAMETER TagKey
    The tag key to filter on (default: "AutoShutdown").

.PARAMETER TagValue
    The tag value to match (default: "true"). Use "*" to match any value.

.PARAMETER ResourceGroupName
    Optionally scope to a single resource group.

.PARAMETER DelayMinutes
    Minutes to wait between processing each VM (default: 1).

.EXAMPLE
    # Stop all VMs tagged AutoShutdown=true
    .\Start-StopVMsByTag.ps1 -Action Stop

    # Start all VMs tagged Environment=dev
    .\Start-StopVMsByTag.ps1 -Action Start -TagKey "Environment" -TagValue "dev"

    # Stop any VM with the AutoShutdown tag, regardless of value
    .\Start-StopVMsByTag.ps1 -Action Stop -TagValue "*"
#>

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Start", "Stop")]
    [string]$Action,

    [Parameter(Mandatory = $false)]
    [string]$TagKey = "AutoShutdown",

    [Parameter(Mandatory = $false)]
    [string]$TagValue = "true",

    [Parameter(Mandatory = $false)]
    [string]$ResourceGroupName,

    [Parameter(Mandatory = $false)]
    [int]$DelayMinutes = 1
)

$actionVerb = if ($Action -eq "Start") { "Starting" } else { "Stopping" }

try {
    Disable-AzContextAutosave -Scope Process
    $ConfirmPreference = 'None'

    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Get VMs with status
    $allVMs = if ($ResourceGroupName) {
        Write-Output "Getting VMs in resource group: $ResourceGroupName"
        Get-AzVM -ResourceGroupName $ResourceGroupName -Status
    }
    else {
        Write-Output "Getting all VMs in the subscription..."
        Get-AzVM -Status
    }

    if ($allVMs.Count -eq 0) {
        Write-Output "No VMs found."
        return
    }

    # Filter by tag
    $matchingVMs = if ($TagValue -eq "*") {
        $allVMs | Where-Object { $_.Tags -and $_.Tags.ContainsKey($TagKey) }
    }
    else {
        $allVMs | Where-Object { $_.Tags -and $_.Tags.ContainsKey($TagKey) -and $_.Tags[$TagKey] -eq $TagValue }
    }

    if ($matchingVMs.Count -eq 0) {
        Write-Output "No VMs found with tag '$TagKey=$TagValue'."
        return
    }

    Write-Output "Found $($matchingVMs.Count) VM(s) matching tag '$TagKey=$TagValue':"
    $matchingVMs | ForEach-Object {
        $powerState = ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
        Write-Output "  - $($_.Name) ($($_.ResourceGroupName)) | State: $powerState"
    }
    Write-Output "Action: $Action"

    $index = 0
    foreach ($vm in $matchingVMs) {
        $powerState = ($vm.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
        Write-Output ("-" * 50)
        Write-Output "[$($index + 1)/$($matchingVMs.Count)] $actionVerb VM: $($vm.Name) ($($vm.ResourceGroupName))"

        try {
            # Skip if already in desired state
            if ($Action -eq "Start" -and $powerState -eq "VM running") {
                Write-Output "  VM is already running. Skipping."
                $index++
                continue
            }
            if ($Action -eq "Stop" -and $powerState -eq "VM deallocated") {
                Write-Output "  VM is already deallocated. Skipping."
                $index++
                continue
            }
            if ($Action -eq "Stop" -and $powerState -eq "VM stopped") {
                Write-Output "  VM is already stopped. Deallocating to stop billing..."
                Stop-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -Force -NoWait -Confirm:$false
                Write-Output "  Deallocation initiated."
                $index++
                if ($index -lt $matchingVMs.Count) {
                    Write-Output "  Waiting $DelayMinutes minute(s)..."
                    Start-Sleep -Seconds ($DelayMinutes * 60)
                }
                continue
            }

            # Perform action
            if ($Action -eq "Start") {
                Start-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -NoWait -Confirm:$false
            }
            else {
                Stop-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -Force -NoWait -Confirm:$false
            }
            Write-Output "  $Action initiated successfully."
        }
        catch {
            Write-Error "  Failed to $($Action.ToLower()) VM $($vm.Name): $_"
        }

        $index++
        if ($index -lt $matchingVMs.Count) {
            Write-Output "  Waiting $DelayMinutes minute(s) before next VM..."
            Start-Sleep -Seconds ($DelayMinutes * 60)
        }
    }

    Write-Output ("-" * 50)
    Write-Output "All tagged VMs have been processed."
}
catch {
    Write-Error -Message $_.Exception.Message
    throw
}
