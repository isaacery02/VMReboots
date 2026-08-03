# Azure VM Management Scripts

Collection of Azure Automation runbooks for controlled VM maintenance — restarts, updates, status reporting, and tag-based start/stop.

## Scripts

### Reboot Scripts

| Script | Purpose |
|---|---|
| `Restart-AllRunningVMs.ps1` | Restarts **every** running VM in the subscription |
| `EvenVMRestarts.ps1` | Restarts VMs whose name ends in an even digit |
| `UnevenVMRestarts.ps1` | Restarts VMs whose name ends in an odd digit |
| `Restart-SpecificVMs.ps1` | Restarts only the VMs you name explicitly |

### Update Scripts

| Script | Purpose |
|---|---|
| `Invoke-VMUpdates.ps1` | Triggers Azure Update Manager assessment + installs Critical/Security updates on specific VMs, with optional staggered reboots |

### Reporting & Operations

| Script | Purpose |
|---|---|
| `Get-VMStatus.ps1` | Read-only report of all VM power states, with optional JSON export |
| `Start-StopVMsByTag.ps1` | Starts or stops VMs filtered by a tag (e.g., `AutoShutdown=true`) — great for dev/test cost control |

---

## System Requirements (Azure Automation)

1. **Automation Account** — Create an [Azure Automation account](https://learn.microsoft.com/en-us/azure/automation/quickstarts/create-azure-automation-account-portal).

2. **Managed Identity** — Enable a system-assigned Managed Identity on the Automation Account.

3. **RBAC Permissions** — Grant the Managed Identity at least these roles at the subscription or resource-group scope:
   - `Virtual Machine Contributor` (to restart/start/stop VMs)
   - *(Optional)* `Reader` if you scope to subscription level.

4. **Az Modules** — Import these modules into the Automation Account shared modules:
   - `Az.Accounts`
   - `Az.Compute` (v5.0+ required for `Invoke-VMUpdates.ps1`)

5. **Create the Runbook** — Import each `.ps1` file as a PowerShell runbook (runtime version **7.2** recommended).

6. **Schedule** — Attach a schedule to each runbook (e.g., weekly at 03:00 UTC for reboots; daily at 02:00 for updates; nightly at 22:00 for shutdowns).

## Using `Restart-SpecificVMs.ps1`

This script lets you restart a hand-picked set of VMs. You specify target VMs in one of three ways (checked in order):

### Option 1 — Hardcode in the script (recommended)

Edit the `$HardcodedVMList` array near the top of the script:

```powershell
$HardcodedVMList = @(
    "vm-prod-01:rg-prod-neu",
    "vm-prod-02:rg-prod-neu"
)
```

Format: `"vmName:resourceGroupName"`.

### Option 2 — Environment variable

Set an Automation variable (or Automation Account variable asset) called `RESTART_VM_LIST` with a semicolon-separated list:

```
vm-prod-01:rg-prod-neu;vm-prod-02:rg-prod-neu
```

### Option 3 — Runtime parameter

Pass `-VMList` when testing locally:

```powershell
.\Restart-SpecificVMs.ps1 -VMList @("vm-prod-01:rg-prod-neu", "vm-prod-02:rg-prod-neu") -DelayMinutes 3
```

## Delay Between Restarts

All scripts accept `-DelayMinutes` (default varies). This staggers operations to avoid impacting multiple VMs at once.

---

## Using `Invoke-VMUpdates.ps1`

Triggers Azure Update Manager on specific VMs: assesses pending updates, installs Critical/Security patches, and optionally reboots.

```powershell
# Full update cycle with reboots, 10 min between VMs
.\Invoke-VMUpdates.ps1 -DelayMinutes 10 -RebootAfterUpdate $true

# Install all classifications, no reboot
.\Invoke-VMUpdates.ps1 -IncludeClassifications @("Critical","Security","Updates","Definition") -RebootAfterUpdate $false

# Target a specific set of VMs at runtime
.\Invoke-VMUpdates.ps1 -VMList @("vm-web-01:rg-prod-neu","vm-web-02:rg-prod-neu")
```

Target VMs use the same three-tier resolution as `Restart-SpecificVMs.ps1` (parameter > env var > hardcoded list).

**Important**: Requires `Az.Compute` v5.0+ in your Automation Account for `Invoke-AzVMPatchAssessment` and `Invoke-AzVMInstallPatch`.

---

## Using `Get-VMStatus.ps1`

Read-only — safe to run any time. No changes made.

```powershell
# All VMs in the subscription
.\Get-VMStatus.ps1

# Single resource group, running only, export to JSON
.\Get-VMStatus.ps1 -ResourceGroupName "rg-prod-neu" -StatusFilter Running -OutputPath ".\report.json"
```

---

## Using `Start-StopVMsByTag.ps1`

Tag your dev/test VMs with `AutoShutdown: true` (or any custom key/value), then schedule this script to stop them nightly and start them in the morning.

```powershell
# Stop all VMs tagged AutoShutdown=true
.\Start-StopVMsByTag.ps1 -Action Stop

# Start VMs tagged Environment=dev (any value)
.\Start-StopVMsByTag.ps1 -Action Start -TagKey "Environment" -TagValue "*"

# Stop VMs with a custom tag, scoped to one resource group
.\Start-StopVMsByTag.ps1 -Action Stop -TagKey "MaintenanceWindow" -TagValue "weekend" -ResourceGroupName "rg-staging-neu"
```

Skips VMs already in the desired state (won't try to start a running VM or deallocate an already-deallocated one).
