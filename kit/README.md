# Script kit

Research project, use at your own risk, no warranty.

Shared building blocks so every new script starts from what already works, and the same mistake
isn't made twice. Rules are in [CONVENTIONS.md](../CONVENTIONS.md); the mistakes the kit guards
against are in [LESSONS.md](../LESSONS.md).

| Folder | What it holds |
| --- | --- |
| `ScriptKit/` | The module. Windows PowerShell 5.1 and PowerShell 7. No dependencies |
| `analyzer/` | `KitRules.psm1` (custom PSScriptAnalyzer rules, one per lintable lesson), `PSScriptAnalyzerSettings.psd1`, `WindowsPowerShell51.psd1` (5.1 compatibility) |
| `templates/` | `Invoke-CheckTemplate.ps1` (read-only check, opt-in `-Fix`, HTML and JSON report) and `Invoke-ScheduledJobTemplate.ps1` (unattended job, run record, exit codes, `-Register`) |
| `tests/` | Pester 6 tests for all of the above |

## Start a new script

```powershell
Copy-Item kit/templates/Invoke-CheckTemplate.ps1 windows/Test-PrinterHealth.ps1
# Edit only the $Checks list, then:
./build.ps1 -Task Lint -Path windows/Test-PrinterHealth.ps1
```

A script outside this repo can import the module by path, or copy `kit/ScriptKit` into a folder on
`$env:PSModulePath` and use `Import-Module ScriptKit`.

## Functions

| Area | Functions | Came from |
| --- | --- | --- |
| Secrets | `Get-KitSecret` (Bitwarden, AzKeyVault, Prompt, Environment), `New-KitBwSecret` | WinHealth v0.3.1, Bitwarden convention |
| Check results | `Add-KitCheckResult`, `Get-KitCheckResult`, `Clear-KitCheckResult`, `Write-KitCheckSummary` | avd-landing-zone `Add-AvdCheckResult`, WinHealth rows |
| Reports | `Export-KitReport` (JSON `scriptkit.report/1` and self-contained HTML) | WinHealth |
| Run record and fixes | `Open-KitRunRecord`, `Add-KitRunStep`, `Complete-KitRunRecord`, `Invoke-KitFix` | avd-landing-zone run journal, ps-scripts `Write-HealthLog`, HardeningKitty backup-first |
| Commands and retry | `Invoke-KitNative`, `Invoke-KitWithRetry`, `Test-KitTransientError` | nme-automation `Invoke-WithRetry`, lessons L-009 |
| Environment | `Test-KitIsAdmin`, `Test-KitInteractive`, `Assert-KitTool`, `Update-KitSessionPath` | ps-scripts, avd-landing-zone |
| Files | `Write-KitUtf8File` | lesson L-005 |
| GitHub | `New-KitPullRequest` | lesson L-003 |

## Lint another repo with the kit's rules

```powershell
Invoke-ScriptAnalyzer -Path <file> -CustomRulePath <ps-scripts>/kit/analyzer/KitRules.psm1 -IncludeDefaultRules
```

## Build

```powershell
./build.ps1            # lint + tests, PowerShell 7, pinned Pester 6.2.0 and PSScriptAnalyzer 1.24.0
./build.ps1 -Task Test
```
