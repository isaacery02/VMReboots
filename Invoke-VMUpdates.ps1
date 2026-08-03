<#
.SYNOPSIS
    Triggers Azure Update Manager assessment and installs updates on specific VMs,
    with optional staggered reboots.

.DESCRIPTION
    For each target VM:
      1. Triggers a patch assessment (Invoke-AzVMPatchAssessment).
      2. Waits for the assessment to complete (polls every 30 s, configurable).
      3. Installs available updates classified as Critical or Security
         via Invoke-AzVMInstallPatch.
      4. Optionally reboots the VM after installation with a staggered delay.

    Target VMs can be specified via hardcoded list, RESTART_VM_LIST env var,
    or the -VMList runtime parameter.

.PARAMETER DelayMinutes
    Minutes to wait between processing each VM (default: 5).

.PARAMETER VMList
    Runtime override: array of strings in the format "vmName:resourceGroupName".

.PARAMETER RebootAfterUpdate
    If set, reboots each VM after updates install. Defaults to $true.

.PARAMETER PollIntervalSeconds
    How often to poll for assessment/install completion (default: 30).

.PARAMETER MaxWaitMinutes
    Maximum minutes to wait for assessment+install per VM (default: 60).

.PARAMETER IncludeClassifications
    Update classifications to install (default: Critical, Security).
    Other options: Updates, Critical, Security, Definition, UpdateRollup,
    FeaturePack, ServicePack, Tools, Drivers.

.ENVIRONMENT
    RESTART_VM_LIST — semicolon-separated list of "vmName:resourceGroupName" pairs.

.NOTES
    Requires the Az.Compute module (v5.0+) for Invoke-AzVMPatchAssessment
    and Invoke-AzVMInstallPatch.
#>

param(
    [Parameter(Mandatory = $false)]
    [int]$DelayMinutes = 5,

    [Parameter(Mandatory = $false)]
    [string[]]$VMList,

    [Parameter(Mandatory = $false)]
    [bool]$RebootAfterUpdate = $true,

    [Parameter(Mandatory = $false)]
    [int]$PollIntervalSeconds = 30,

    [Parameter(Mandatory = $false)]
    [int]$MaxWaitMinutes = 60,

    [Parameter(Mandatory = $false)]
    [string[]]$IncludeClassifications = @("Critical", "Security")
)

# ──────────────────────────────────────────────────────────────────
# HARDCODED TARGET VM LIST
# Format: "vmName:resourceGroupName"
# ──────────────────────────────────────────────────────────────────
$HardcodedVMList = @(
    "vm-example-01:rg-example-neu",
    "vm-example-02:rg-example-neu"
)

# ──────────────────────────────────────────────────────────────────
# Resolve the final VM list
# ──────────────────────────────────────────────────────────────────
function Resolve-VMList {
    if ($VMList -and $VMList.Count -gt 0) {
        Write-Host "Using VM list from -VMList parameter."
        return $VMList
    }
    $envList = [Environment]::GetEnvironmentVariable("RESTART_VM_LIST")
    if ($envList) {
        Write-Host "Using VM list from RESTART_VM_LIST environment variable."
        return $envList -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    }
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

# Direct .PowerState property (newer Az.Compute) takes priority over InstanceView parsing
function Get-VMPowerState {
    param($VM)
    if ($VM.PSObject.Properties.Name -contains 'PowerState' -and $VM.PowerState) {
        return $VM.PowerState
    }
    $ps = ($VM.InstanceView.Statuses | Where-Object {
        $_.Code -like 'PowerState/*' -or $_.Code -match '^PowerState'
    }).DisplayStatus
    if (-not $ps) {
        $ps = ($VM.InstanceView.Statuses | Where-Object {
            $_.DisplayStatus -match 'running|stopped|deallocat'
        }).DisplayStatus
    }
    if (-not $ps) { $ps = "Unknown" }
    return $ps
}

# Bypasses the Az SDK object model, which frequently loses nested InstanceView
# properties (e.g. Statuses) when serialized across the Automation sandbox boundary.
function Get-VMPowerStateViaRest {
    param(
        [string]$SubscriptionId,
        [string]$ResourceGroupName,
        [string]$VMName
    )
    $path = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Compute/virtualMachines/$VMName/instanceView?api-version=2023-09-01"
    $response = Invoke-AzRestMethod -Path $path -Method GET
    if ($response.StatusCode -ne 200) {
        Write-Output "  REST call failed (HTTP $($response.StatusCode)): $($response.Content)"
        return $null
    }
    $content = $response.Content | ConvertFrom-Json
    $powerStatus = $content.statuses | Where-Object { $_.code -like 'PowerState/*' }
    if ($powerStatus) { return $powerStatus.displayStatus }
    return $null
}

function Wait-ForOperation {
    param(
        [string]$ResourceGroupName,
        [string]$VMName,
        [string]$OperationId,
        [string]$Description,
        [int]$PollIntervalSeconds,
        [int]$MaxWaitMinutes
    )
    $elapsed = 0
    while ($elapsed -lt ($MaxWaitMinutes * 60)) {
        $status = Get-AzVM -ResourceGroupName $ResourceGroupName -Name $VMName -Status
        $patchStatus = $status.InstanceView.PatchStatus
        # Look for the operation in the available patch summary or statuses
        # The assessment/install status shows in InstanceView.Statuses
        $operationStatuses = $status.InstanceView.Statuses | Where-Object {
            $_.Code -like "ProvisioningState/*" -or
            $_.Code -like "PowerState/*"
        }

        # Check patch status directly
        if ($patchStatus) {
            $availableCount = $patchStatus.AvailablePatchSummary.CriticalAndSecurityPatchCount
            Write-Output "  [$Description] Polling... elapsed ${elapsed}s | pending critical/security patches: $availableCount"
        }

        # Check if the VM is currently undergoing an update operation
        $displayStatuses = $status.InstanceView.Statuses | Where-Object { $_.DisplayStatus }
        $updating = $displayStatuses | Where-Object { $_.Code -like "Patch*" -or $_.DisplayStatus -match "Updating|Installing|Assessing" }

        if (-not $updating -and $elapsed -gt 30) {
            Write-Output "  [$Description] No active patch operation detected. Assuming complete."
            return $true
        }

        Start-Sleep -Seconds $PollIntervalSeconds
        $elapsed += $PollIntervalSeconds
    }
    Write-Warning "  [$Description] Timed out after $MaxWaitMinutes minute(s). Proceeding anyway."
    return $false
}

try {
    Disable-AzContextAutosave -Scope Process
    $ConfirmPreference = 'None'

    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Show which subscription/tenant we landed in
    $ctx = Get-AzContext
    Write-Output "Connected to subscription: $($ctx.Subscription.Name) ($($ctx.Subscription.Id))"
    Write-Output "Tenant: $($ctx.Tenant.Id)"

    # Resolve target VMs
    $rawList = Resolve-VMList
    Write-Output "Resolved $($rawList.Count) raw VM entry(s)."

    $targetVMs = @()
    $notFound = @()
    foreach ($entry in $rawList) {
        $parsed = Parse-VMEntry -Entry $entry
        if (-not $parsed) { continue }
        Write-Output "Looking up VM: $($parsed.Name) in $($parsed.ResourceGroupName)..."
        try {
            Get-AzVM -ResourceGroupName $parsed.ResourceGroupName -Name $parsed.Name -ErrorAction Stop | Out-Null

            $powerState = Get-VMPowerStateViaRest -SubscriptionId $ctx.Subscription.Id -ResourceGroupName $parsed.ResourceGroupName -VMName $parsed.Name
            if (-not $powerState) {
                $vmWithStatus = Get-AzVM -ResourceGroupName $parsed.ResourceGroupName -Name $parsed.Name -Status -ErrorAction SilentlyContinue
                if ($vmWithStatus) { $powerState = Get-VMPowerState -VM $vmWithStatus }
            }
            if (-not $powerState) { $powerState = "Unknown" }

            Write-Output "  Resolved PowerState: $powerState"
            $targetVMs += [PSCustomObject]@{
                Name              = $parsed.Name
                ResourceGroupName = $parsed.ResourceGroupName
                PowerState        = $powerState
            }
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

    # Filter to running VMs (updates can only be applied to running VMs)
    $runningTargets = $targetVMs | Where-Object { $_.PowerState -match 'running' }

    if ($runningTargets.Count -eq 0) {
        $states = ($targetVMs | ForEach-Object { $_.PowerState }) -join ', '
        Write-Output "None of the target VMs are running (states: $states). Nothing to update."
        return
    }

    Write-Output "Proceeding to update $($runningTargets.Count) running VM(s)..."
    $runningTargets | ForEach-Object { Write-Output "  - $($_.Name) ($($_.ResourceGroupName))" }
    Write-Output "IncludeClassifications: $($IncludeClassifications -join ', ')"
    Write-Output "RebootAfterUpdate: $RebootAfterUpdate"

    $index = 0
    foreach ($vm in $runningTargets) {
        Write-Output ("=" * 60)
        Write-Output "[$($index + 1)/$($runningTargets.Count)] Processing VM: $($vm.Name) ($($vm.ResourceGroupName))"

        try {
            # ── Step 1: Trigger patch assessment ──
            Write-Output "  Triggering patch assessment..."
            $assessmentResult = Invoke-AzVMPatchAssessment `
                -ResourceGroupName $vm.ResourceGroupName `
                -VMName $vm.Name `
                -AsJob

            # Wait for assessment to finish
            $assessmentJob = $assessmentResult | Wait-Job -Timeout ($MaxWaitMinutes * 60)
            if ($assessmentJob.State -eq 'Completed') {
                Write-Output "  Patch assessment completed."
                $assessmentOutput = $assessmentJob | Receive-Job
                if ($assessmentOutput) {
                    Write-Output "  Available patches: $($assessmentOutput.AvailablePatchCount)"
                }
            }
            else {
                Write-Warning "  Patch assessment timed out or failed. Proceeding to install."
            }
            $assessmentResult | Remove-Job -Force -ErrorAction SilentlyContinue

            # ── Step 2: Install classified updates ──
            Write-Output "  Installing $($IncludeClassifications -join '/') updates..."
            $installResult = Invoke-AzVMInstallPatch `
                -ResourceGroupName $vm.ResourceGroupName `
                -VMName $vm.Name `
                -ClassificationToIncludeForLinux $IncludeClassifications `
                -ClassificationToIncludeForWindows $IncludeClassifications `
                -RebootSetting $(if ($RebootAfterUpdate) { "IfRequired" } else { "Never" }) `
                -MaximumDuration "PT$($MaxWaitMinutes)M" `
                -AsJob

            # Wait for install
            $installJob = $installResult | Wait-Job -Timeout ($MaxWaitMinutes * 60)
            if ($installJob.State -eq 'Completed') {
                Write-Output "  Update installation completed."
                $installOutput = $installJob | Receive-Job
                if ($installOutput) {
                    Write-Output "  Installed: $($installOutput.InstalledPatchCount) | Pending: $($installOutput.NotSelectedPatchCount)"
                    Write-Output "  Reboot required: $($installOutput.RebootRequired)"
                }
            }
            else {
                Write-Warning "  Update installation did not complete within timeout."
            }
            $installResult | Remove-Job -Force -ErrorAction SilentlyContinue

            Write-Output "  Done processing VM: $($vm.Name)"
        }
        catch {
            Write-Error "  Failed to process VM $($vm.Name): $_"
        }

        # Staggered delay between VMs
        $index++
        if ($index -lt $runningTargets.Count) {
            Write-Output "Waiting $DelayMinutes minute(s) before next VM..."
            Start-Sleep -Seconds ($DelayMinutes * 60)
        }
    }

    Write-Output ("=" * 60)
    Write-Output "All targeted VMs have been processed."
}
catch {
    Write-Error -Message $_.Exception.Message
    throw
}
