# Parameters for the script
param(
    [Parameter(Mandatory=$false)]
    [int]$DelayMinutes = 2  # Delay between initiating VM restarts in minutes
)

try {
    # Ensures you do not inherit an AzContext in your runbook
    Disable-AzContextAutosave -Scope Process

    # Set confirmation preference to suppress prompts
    $ConfirmPreference = 'None'

    # Connect using Managed Identity
    Write-Output "Logging in to Azure using Managed Identity..."
    Connect-AzAccount -Identity

    # Get list of all VMs in the subscription with their current status
    Write-Output "Getting all VMs in the subscription and their status..."
    $allVMs = Get-AzVM -Status
    
    # Filter for VMs that are currently running
    $runningVMs = $allVMs | Where-Object { 
        ($_.InstanceView.Statuses | Where-Object Code -like 'PowerState/*').DisplayStatus -eq 'VM running' 
    }

    if ($runningVMs.Count -eq 0) {
        Write-Output "No running VMs found to restart."
        return
    }

    $vmCount = $runningVMs.Count
    Write-Output "Found $vmCount running VMs to restart:"
    $runningVMs | ForEach-Object { Write-Output "- $($_.Name) (Resource Group: $($_.ResourceGroupName))" }

    # Restart each running VM with a delay
    for ($i = 0; $i -lt $vmCount; $i++) {
        $vm = $runningVMs[$i]
        
        Write-Output "--------------------------------------------------"
        Write-Output "Processing VM: $($vm.Name) in Resource Group: $($vm.ResourceGroupName)"

        try {
            Write-Output "Initiating restart for VM: $($vm.Name)..."
            # -NoWait ensures the script doesn't wait for the VM to fully restart before proceeding
            Restart-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vm.Name -NoWait -Confirm:$false
            Write-Output "Successfully initiated restart for VM: $($vm.Name)"
            
            # Add a delay before processing the next VM, but not after the last one
            if ($i -lt ($vmCount - 1)) {
                Write-Output "Waiting $DelayMinutes minutes before processing the next VM..."
                Start-Sleep -Seconds ($DelayMinutes * 60)
            }
        }
        catch {
            Write-Error "Failed to process VM $($vm.Name): $_"
        }
    }
    Write-Output "--------------------------------------------------"
    Write-Output "All running VMs have been processed."
}
catch {
    Write-Error -Message $_.Exception.Message
    throw
}