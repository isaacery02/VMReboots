# Login to Azure (not needed if using Managed Identity with Automation Account)
 
# Parameters for the script
param(
    [Parameter(Mandatory=$false)]
    [string]$ResourceGroupName = "rg-fsltops-neu",
    [Parameter(Mandatory=$false)]
    [string[]]$VMNames = @(), # Leave empty to include all VMs in the resource group
    [Parameter(Mandatory=$false)]
    [int]$DelayMinutes = 2  # Delay between VM restarts in minutes
)

function Test-OddEndingNumber {
    param (
        [string]$Name
    )
    
    # Extract the last character if it is a number
    if ($Name -match '\d$') {
        $lastNumber = $Matches[0]
        return [int]$lastNumber % 2 -eq 1
    }
    return $false
}

try {
    # Ensures you do not inherit an AzContext in your runbook
    Disable-AzContextAutosave -Scope Process

    # Set confirmation preference to suppress prompts
    $ConfirmPreference = 'None'

    # Connect using Managed Identity
    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Get list of VMs
    $vms = if ($VMNames.Count -eq 0) {
        Get-AzVM -ResourceGroupName $ResourceGroupName
    } else {
        $VMNames | ForEach-Object {
            Get-AzVM -ResourceGroupName $ResourceGroupName -Name $_
        }
    }

    # Filter VMs to only those ending in odd numbers
    $oddNumberedVMs = $vms | Where-Object { Test-OddEndingNumber -Name $_.Name }
    
    if ($oddNumberedVMs.Count -eq 0) {
        Write-Output "No VMs found with names ending in odd numbers."
        return
    }

    Write-Output "Found $($oddNumberedVMs.Count) VMs with odd-numbered names:"
    $oddNumberedVMs | ForEach-Object { Write-Output "- $($_.Name)" }

    # Restart each VM with delay
    foreach ($vm in $oddNumberedVMs) {
        # Get current VM status
        $vmStatus = (Get-AzVM -ResourceGroupName $ResourceGroupName -Name $vm.Name -Status).Statuses | 
            Where-Object Code -match "PowerState/" | 
            Select-Object -ExpandProperty DisplayStatus

        Write-Output "VM $($vm.Name) current status: $vmStatus"

        try {
            if ($vmStatus -eq "VM running") {
                Write-Output "Restarting VM: $($vm.Name)"
                Restart-AzVM -ResourceGroupName $ResourceGroupName -Name $vm.Name -Confirm:$false
                Write-Output "Successfully initiated restart for VM: $($vm.Name)"
                
                # Skip delay after the last VM
                if ($vm -ne $oddNumberedVMs[-1]) {
                    Write-Output "Waiting $DelayMinutes minutes before next restart..."
                    Start-Sleep -Seconds ($DelayMinutes * 60)
                }
            }
            else {
                Write-Output "Skipping VM $($vm.Name) as it is not in running state (Current state: $vmStatus)"
            }
        }
        catch {
            Write-Error "Failed to process VM $($vm.Name): $_"
        }
    }
}
catch {
    Write-Error -Message $_.Exception
    throw $_.Exception
}