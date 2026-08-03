<#
.SYNOPSIS
    Restarts a specific list of Azure VMs by name, with a configurable delay between each.

.DESCRIPTION
    Targets only the VMs you explicitly name — either hardcoded in the script, via the
    RESTART_VM_LIST environment variable, or via the -VMList runtime parameter.
    Skips VMs that are not in a running state. Designed for Azure Automation runbooks
    using a Managed Identity.

.PARAMETER DelayMinutes
    Minutes to wait between initiating each VM restart (default: 2).

.PARAMETER VMList
    Runtime override: array of strings in the format "vmName:resourceGroupName".
    Example: @("vm-prod-01:rg-prod-neu", "vm-prod-02:rg-prod-neu")

.ENVIRONMENT
    RESTART_VM_LIST — semicolon-separated list of "vmName:resourceGroupName" pairs.
    Example: "vm-prod-01:rg-prod-neu;vm-prod-02:rg-prod-neu"

.NOTES
    Priority order for VM list: -VMList parameter > RESTART_VM_LIST env var > hardcoded list.
#>

param(
    [Parameter(Mandatory = $false)]
    [int]$DelayMinutes = 2,

    [Parameter(Mandatory = $false)]
    [string[]]$VMList
)

# ──────────────────────────────────────────────────────────────────
# HARDCODED TARGET VM LIST
# Format: "vmName:resourceGroupName"
# Edit this list to add/remove VMs you want to restart.
# ──────────────────────────────────────────────────────────────────
$HardcodedVMList = @(
    "vm-example-01:rg-example-neu",
    "vm-example-02:rg-example-neu"
)

# ──────────────────────────────────────────────────────────────────
# Resolve the final VM list (parameter > env var > hardcoded)
# ──────────────────────────────────────────────────────────────────
function Resolve-VMList {
    # 1) Runtime parameter takes top priority
    if ($VMList -and $VMList.Count -gt 0) {
        Write-Host "Using VM list from -VMList parameter."
        return $VMList
    }

    # 2) Environment variable
    $envList = [Environment]::GetEnvironmentVariable("RESTART_VM_LIST")
    if ($envList) {
        Write-Host "Using VM list from RESTART_VM_LIST environment variable."
        return $envList -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    }

    # 3) Fall back to hardcoded list
    Write-Host "Using hardcoded VM list."
    return $HardcodedVMList
}

function Parse-VMEntry {
    param([string]$Entry)
    $parts = $Entry -split ':', 2
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
        Write-Error "Invalid VM entry format: '$Entry'. Expected 'vmName:resourceGroupName'. Skipping."
        return $null
    }
    return @{ Name = $parts[0].Trim(); ResourceGroupName = $parts[1].Trim() }
}

try {
    # Ensures you do not inherit an AzContext in your runbook
    Disable-AzContextAutosave -Scope Process

    # Set confirmation preference to suppress prompts
    $ConfirmPreference = 'None'

    # Connect using Managed Identity
    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Show which subscription/tenant we landed in
    $ctx = Get-AzContext
    Write-Output "Connected to subscription: $($ctx.Subscription.Name) ($($ctx.Subscription.Id))"
    Write-Output "Tenant: $($ctx.Tenant.Id)"

    # Resolve the target VM list
    $rawList = Resolve-VMList
    Write-Output "Resolved $($rawList.Count) raw VM entry(s)."

    # Parse entries and resolve to actual VM objects
    $targetVMs = @()
    $notFound = @()
    foreach ($entry in $rawList) {
        $parsed = Parse-VMEntry -Entry $entry
        if (-not $parsed) { continue }

        Write-Output "Looking up VM: $($parsed.Name) in $($parsed.ResourceGroupName)..."
        try {
            $vm = Get-AzVM -ResourceGroupName $parsed.ResourceGroupName -Name $parsed.Name -Status -ErrorAction Stop
            $powerState = ($vm.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
            Write-Output "  Found. PowerState: $powerState"
            $targetVMs += $vm
        }
        catch {
            Write-Error "  NOT FOUND. Check the VM name and resource group. Error: $_"
            $notFound += "$($parsed.Name):$($parsed.ResourceGroupName)"
        }
    }

    if ($targetVMs.Count -eq 0) {
        Write-Output "No target VMs could be resolved. Exiting."
        if ($notFound.Count -gt 0) {
            Write-Output "VMs that could not be found:"
            $notFound | ForEach-Object { Write-Output "  - $_" }
            Write-Output "Verify: (a) VM names and resource groups are correct, (b) they exist in subscription '$($ctx.Subscription.Id)'."
        }
        return
    }

    # Show all target VMs and their states
    Write-Output ""
    Write-Output "Target VM summary:"
    $targetVMs | ForEach-Object {
        $ps = ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
        Write-Output "  - $($_.Name) ($($_.ResourceGroupName)) => $ps"
    }

    # Filter to only running VMs
    $runningTargets = $targetVMs | Where-Object {
        ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus -eq 'VM running'
    }

    if ($runningTargets.Count -eq 0) {
        $states = ($targetVMs | ForEach-Object {
            ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus
        }) -join ', '
        Write-Output "None of the target VMs are running (states: $states). Nothing to restart."
        return
    }

    Write-Output "Proceeding to restart $($runningTargets.Count) running VM(s)..."

    # Restart each running VM with a delay
    $index = 0
    foreach ($vm in $runningTargets) {
        Write-Output ("-" * 50)
        Write-Output "Processing VM: $($vm.Name) in Resource Group: $($vm.ResourceGroupName)"

        try {
            Write-Output "Initiating restart for VM: $($vm.Name)..."
            Restart-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -NoWait -Confirm:$false
            Write-Output "Successfully initiated restart for VM: $($vm.Name)"

            # Delay between VMs, but not after the last one
            if ($index -lt ($runningTargets.Count - 1)) {
                Write-Output "Waiting $DelayMinutes minute(s) before next restart..."
                Start-Sleep -Seconds ($DelayMinutes * 60)
            }
            $index++
        }
        catch {
            Write-Error "Failed to restart VM $($vm.Name): $_"
        }
    }

    Write-Output ("-" * 50)
    Write-Output "All targeted VMs have been processed."
}
catch {
    Write-Error -Message $_.Exception.Message
    throw
}
