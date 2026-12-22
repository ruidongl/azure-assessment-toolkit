# Azure Assessment Toolkit

Read-only PowerShell scripts that generate three Markdown reports from any Azure subscription:

| Report | Covers |
|---|---|
| `SecurityAssessmentReport_YYYYMMDD.md` | Defender for Cloud secure score, active alerts, security recommendations, plan coverage |
| `ResiliencyAssessmentReport_YYYYMMDD.md` | Advisor high-availability findings, regional distribution, storage redundancy, VM zone placement |
| `CostOptimizationReport_YYYYMMDD.md` | 30-day spend, savings opportunities, idle and orphaned resources |

Everything runs locally under your own credentials. Nothing is transmitted anywhere.

---

## Quick start

```powershell
git clone https://github.com/<your-org>/azure-assessment-toolkit.git
cd azure-assessment-toolkit

az login --use-device-code
az account set --subscription "<SUBSCRIPTION-ID>"

Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\src\Invoke-Assessment.ps1
```

Reports land in `./reports/`. Raw query output lands in `./temp/`.

---

## Prerequisites

| Requirement | Check |
|---|---|
| Azure CLI 2.50+ | `az version` |
| PowerShell 5.1+ | `$PSVersionTable.PSVersion` |
| Subscription access | see table below |

### Permissions

| Role | Enables |
|---|---|
| `Reader` | Security, resiliency, idle-resource detection |
| `Cost Management Reader` *or* `Billing Reader` | Spend analysis in the cost report |

No Owner or Contributor rights needed. Without a cost role the toolkit still runs — spend sections show `_not available_` and everything else populates normally.

Verify what you have:

```powershell
az consumption usage list --top 3 -o table
```

`AuthorizationFailed` means no cost role.

---

## Usage

### Full assessment (subscription-wide)

```powershell
.\src\Invoke-Assessment.ps1
.\src\Invoke-Assessment.ps1 -SubscriptionId "00000000-0000-0000-0000-000000000000"
```

### Resource-group assessment (for teams that only own specific resource groups)

You can pass `-ResourceGroup` to the main script or use the dedicated script set under `./src/rg/`:

```powershell
# Using the dedicated resource-group scripts (prompts for RGs if omitted)
.\src\rg\Invoke-RGAssessment.ps1
.\src\rg\Invoke-RGAssessment.ps1 -ResourceGroup "rg-bot-prod","rg-bot-shared"
.\src\rg\Invoke-RGAssessment.ps1 -SubscriptionId "00000000-0000-0000-0000-000000000000" -ResourceGroup "rg-bot-prod"

# Or via the main entry point
.\src\Invoke-Assessment.ps1 -ResourceGroup "rg-bot-prod","rg-bot-shared"

# List accessible resource groups in the subscription
.\src\rg\Invoke-RGAssessment.ps1 -ListResourceGroups
```

Reports are written to `./reports/` as `SecurityAssessment_<scope>_YYYYMMDD.md`, `ResiliencyAssessment_<scope>_YYYYMMDD.md`, and `CostOptimization_<scope>_YYYYMMDD.md`.

### Skip pillars

```powershell
.\src\Invoke-Assessment.ps1 -Skip Cost
.\src\Invoke-Assessment.ps1 -Skip Security,Resiliency
```

### Individual steps

```powershell
.\src\Invoke-DataCollection.ps1      # collect only
.\src\New-SecurityReport.ps1         # regenerate from existing JSON
.\src\New-ResiliencyReport.ps1
.\src\New-CostReport.ps1
```

Report scripts read from `./temp/` and never call Azure, so they are fast to re-run while tuning output.

### Regional cost breakdown

```powershell
.\src\Get-RegionCost.ps1 -Region "West US"
.\src\Get-RegionCost.ps1 -Region "East US 2" -Days 60 -ShowAll
```

Prints every billing location first, then filters — billing labels are inconsistent (`West US`, `westus`, `US West`), so seeing the raw list removes the guesswork.

---

## What gets queried

Read-only ARM calls. No write operations. No secrets, keys, or data-plane content.

| API | Used for |
|---|---|
| `Microsoft.Advisor/recommendations` | Security, HighAvailability, Cost, Performance |
| `Microsoft.Security/secureScores` | Secure score |
| `Microsoft.Security/alerts` | Active alerts |
| `Microsoft.Security/pricings` | Defender plan coverage |
| `Microsoft.Consumption/usageDetails` | 30-day spend |
| `Microsoft.CostManagement/query` | Regional cost aggregation |
| `Microsoft.Compute/disks` | Unattached disks |
| `Microsoft.Network/publicIPAddresses` | Unassociated IPs |
| `Microsoft.Web/serverfarms` | Empty App Service plans |
| `Microsoft.Resources/resources` | Inventory |
| `Microsoft.RecoveryServices/vaults` | Backup configuration |

Runtime is 2–8 minutes. The consumption query is the slowest step.

---

## Output handling

> **Generated output contains your subscription ID, resource names, and resource group names.**

`.gitignore` excludes `reports/*` and `temp/*` so this never reaches a commit. If you fork and contribute, confirm those rules are intact before pushing.

```powershell
git status --porcelain
```

Should list nothing from `reports/` or `temp/`.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `'security' is misspelled or not recognized` | Outdated CLI | `az upgrade` |
| `AuthorizationFailed` | Missing role | Request `Reader` on the subscription |
| `Please run 'az login'` | Token expired | Re-authenticate |
| `running scripts is disabled` | Execution policy | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force` |
| `NativeCommandError` about stderr | `$ErrorActionPreference` is `Stop` | Open a fresh terminal; the scripts set `Continue` themselves |
| `The process cannot access the file ... because it is being used by another process` at `cmd /c` | A redirected file is locked; older collectors reuse error-file names | Update the scripts (the collector now uses unique temporary files). Avoid simultaneous assessments using the same output folders |
| `consumption-usage FAILED` | Cost API rejected the query, or the response was invalid | Read the error printed below `FAILED`; check billing access, subscription support, and any throttling message |
| `consumption-usage  SKIPPED` | No billing role | Expected on `Reader` only |
| `reservations  SKIPPED` | Reservations live at billing-account scope | Harmless |
| Report shows `_No ... returned._` | Plan disabled or genuinely no data | `az security pricing list -o table` |

The Azure CLI writes benign warnings to stderr on several `az security` commands. The collector diverts stderr to a temp file so JSON stays clean, and reports these as `OK (warning ignored)`.

An extension preview-install warning alone does not establish why a command failed.
The current subscription collector uses `az rest` for disks and cost queries, so
these queries do not need the Resource Graph extension. Do not enable preview
extensions just to suppress that warning.

Reports are still generated when individual queries fail, so `Complete` does not
mean all data was collected. Review every `FAILED` entry before sharing reports;
empty sections can reflect a collection failure rather than a clean assessment.

---

## Interpreting results

### Security

**Compare points, not percentage.** The maximum achievable secure score changes as Microsoft revises the scored control set. A rising percentage can accompany a falling score.

**Counts are per-resource.** One misconfiguration across 30 storage accounts appears as 30 findings.

**A disappearing finding is not proof of a fix.** It may also mean the resource was deleted, a Defender plan was disabled, or an exemption was applied.

### Resiliency

Findings are advisory. Validate against your own RTO/RPO targets — not every single-instance VM needs an availability set.

### Cost

**Savings are Advisor estimates**, derived from observed utilization, not guarantees.

**Reserved instance recommendations assume sustained usage.** Do not commit to a 1- or 3-year term based on a 30-day sample if workloads are seasonal or scheduled for migration.

**Validate idle resources before deleting.** An unattached disk may hold recoverable data. An unassociated public IP may be reserved for a planned cutover.

**`Stopped` still bills for compute.** Only `Stopped (deallocated)` halts charges — a common and easily corrected source of waste.

**Right-sizing has a resiliency trade-off.** Downsizing to match average utilization removes headroom for spikes. Cross-check against the resiliency report before acting.

**Region filters undercount.** Global services (Entra ID, Traffic Manager, DNS) bill to `Global` or an empty location. Egress often lands under `Unassigned`.

---

## Re-running

Safe to run repeatedly. To keep history for trending:

```powershell
$stamp = Get-Date -Format 'yyyyMMdd'
New-Item -ItemType Directory -Path ".\archive\$stamp" -Force | Out-Null
Copy-Item .\temp\*.json ".\archive\$stamp" -Force
```

`archive/` is gitignored. A bi-weekly or monthly cadence works well.

---

## Compromise-indicator scan

`src\Invoke-ThreatHunt.ps1` is a standalone, read-only scan for signs of current
or past attack. From the repository root, sign in with Azure CLI to the target
tenant and run it using that subscription's ID:

```powershell
az login --tenant <tenant-id>
.\src\Invoke-ThreatHunt.ps1 -SubscriptionId <id> -LookbackDays 30
```

It reviews open Defender alerts in the lookback window (`Active`, `New`, or `InProgress`), risky Activity Log operations (role changes, run-commands, deleted diagnostic settings, key listing), daily cost spikes, internet exposure (storage, NSG, SQL firewall), Entra risk signals (`-SkipIdentity` to omit) and Log Analytics hunting queries (`-SkipLogAnalytics` to omit). Output is `reports\ThreatHunt_<timestamp>.md`, `_Indicators.csv` and JSON exports. Dismissed, resolved, and other non-open Defender alerts are excluded from all threat-hunt exports.

Results are indicators, not proof. Treat `Failed`, `Partial`, `Unavailable`, and `Skipped` as coverage gaps. A successful workspace query with zero matches does not prove that the workspace received all relevant logs. Entra queries are tenant-wide; Log Analytics queries cover the data ingested by workspaces found in the selected subscription. The scan requires read permissions for each source, including Graph permissions for Entra and workspace query access for logs. Output may contain IPs and user names, so keep it access-controlled and out of source control.

The Activity Log search uses seven-day windows filtered to the resource providers
corresponding to the operation rules. This reduces unrelated results but can miss
an operation classified under another provider; it is not a full Activity Log
review. Each completed provider/window is saved to a sensitive local checkpoint.
If interrupted or partially complete, rerun with the same subscription and
lookback to reuse its original time window and completed work:

```powershell
.\src\Invoke-ThreatHunt.ps1 -SubscriptionId <id> -LookbackDays 30 `
    -ResumeActivityFrom 'C:\secure\ThreatHunt_<timestamp>_ActivityCheckpoint.json'
```

Only Activity Log windows resume; the other checks run again. Failed windows are
retried, not reported as complete. If an individual window exceeds the 500-page
cap, start a new run with a smaller `-ActivityWindowDays` (1–7); changing the
window size requires a new checkpoint. The checkpoint may contain account names and
IP addresses and must be protected like the report. Log Analytics queries run
three at a time by default (`-LogQueryConcurrency` accepts 1–8); throttled
requests are retried with bounded backoff. The report lists per-stage timings,
request counts and retries. Query concurrency may need to be lowered if a tenant
is throttled. The scan checks the AzureDiagnostics schema before the WAF and
SQL audit queries: queries missing required columns are marked unavailable,
not clean. If schema discovery fails, the original query is still attempted.
Missing tables or permissions remain explicit coverage gaps. Each hunting query
returns at most 50 rows per workspace; tied results can differ between runs.

---

## Repository layout

```
src/        assessment scripts
docs/       extended documentation
samples/    example output with fabricated data
tests/      Pester tests and synthetic fixtures
reports/    generated output (gitignored)
temp/       raw query results (gitignored)
```

---

## Contributing

See `CONTRIBUTING.md`. Before opening a PR, confirm no generated output is staged:

```powershell
git diff --cached --name-only
```

Sample reports and test fixtures must use fabricated data — invented resource names, placeholder GUIDs. Do not redact a real capture; redaction reliably misses resource group names and SKU patterns.

---

## License

MIT. See `LICENSE`.