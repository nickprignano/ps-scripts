# Conventions

How every script in this repo, and every script built from the kit, is written. These are habits
already used across `nickprignano` and `avd-ops` (audit of 2026-12-18), written down once. The
baseline is the community [PowerShell Practice and Style guide](https://poshcode.gitbook.io/PowerShell-practice-and-style);
this file lists where we go further. Mistakes that came back are in [LESSONS.md](LESSONS.md).

Where a rule says **enforced**, `./build.ps1 -Task Lint` fails when it's broken.

## Start every script with

```powershell
#Requires -Version 5.1        # or 7.4: say which PowerShell the script targets
# Research project, use at your own risk, no warranty.
[CmdletBinding(SupportsShouldProcess)]
param( ... )

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
```

- **Versions (enforced: `KitRequiresVersion`).** `#Requires -Version 5.1` for anything that runs on
  a Windows machine as is: laptop scripts, session hosts, Run Commands, scheduled tasks. These must
  pass the 5.1 compatibility profile (enforced: `kit/analyzer/WindowsPowerShell51.psd1`).
  `#Requires -Version 7.4` for tooling and cloud scripts (Cloud Shell, CI).
- **Header (enforced: `KitHeader`).** "Research project, use at your own risk, no warranty." in the
  first 10 lines. It replaces "Personal project, not for production use".
- Start from a template in `kit/templates/` rather than a blank file.

## Behaviour

- **Check by default.** A plain run only reads and reports. Anything that changes the machine sits
  behind `-Fix` (or an explicit action switch), asks before each change, and supports `-WhatIf`.
  Use `Invoke-KitFix`.
- **One fix at a time, reversible where possible.** Take a backup before a change and record where
  it is. When a fix can't be undone (deleting temp files), say so in its prompt (`-Irreversible`).
- **Label admin needs, don't demand them.** Checks run unelevated. A fix that needs admin says so
  and is skipped in a normal window. Never `#Requires -RunAsAdministrator`.
- **Only supported, built-in changes.** No registry cleaners or debloat scripts.
- **Reports:** JSON plus a self-contained HTML file via `Export-KitReport` (schema
  `scriptkit.report/1`). Every run also writes a run record (`Open-KitRunRecord`, schema
  `scriptkit.run/1`).
- **Exit codes** for anything unattended: 0 success, 1 failed, 2 ran but needs attention.

## Secrets

One reader, several sources, chosen per use case: one size doesn't fit all. Use `Get-KitSecret`
and list the sources the script accepts, in order.

| Where the script runs | Source | Notes |
| --- | --- | --- |
| Interactively on your laptop | `Bitwarden` | Login item, secret in the password field, read with `bw get password`. Offers to unlock only when a person is there, and locks again afterwards |
| Unattended on your laptop (scheduled task) | `Bitwarden` with `BW_SESSION` set for the task, else `Environment` | Never prompts |
| Cloud, CI, Automation | `AzKeyVault` after signing in with a managed identity or OIDC | Prefer keyless sign-in and no secret at all (`ai-brain` decision 0016) |
| One-off setup | `Prompt` | Hidden input; skipped when non-interactive |
| Anything | `Environment` | Fallback only: prints a warning when used |

- A secret never goes in a parameter value, a report, a log, a transcript or the screen. Messages
  name the item, never the value. Run records redact parameters that look like secrets.
- Store new Bitwarden secrets with `New-KitBwSecret` ([L-006](LESSONS.md#l-006-bitwarden-items-built-from-the-cli-template)).
- Don't recommend `setx` for secrets.

## Code

- **Emit items, don't return arrays** ([L-001](LESSONS.md#l-001-powershell-unrolls-arrays)); enforced: `KitReturnCommaArray`.
- **Write files with `Write-KitUtf8File`** (UTF-8, no BOM, LF) ([L-005](LESSONS.md#l-005-utf-8-bom-from-set-content-in-51)); enforced: `KitUtf8BomWrite`.
- **Call command-line tools with `Invoke-KitNative`** and check its exit code ([L-009](LESSONS.md#l-009-native-stderr-throws-under-stop-in-51)).
- **Retry only transient errors** (408, 429, 5xx, timeouts) with `Invoke-KitWithRetry`; it honors Retry-After.
- **Every loop over remote calls must end on error:** check for `$null` and error records, not only
  exceptions (`avd-landing-zone` lesson 0008).
- **Pass `-WhatIf` explicitly** to module functions from a script ([L-011](LESSONS.md#l-011--whatif-doesnt-reach-module-functions)).
- **Approved verbs, singular nouns.** Lint with the same analyzer version as CI (`build.ps1` pins it).
- **ASCII in scripts** that Windows PowerShell 5.1 reads without a BOM.
- **Open PRs with `New-KitPullRequest`** or `gh pr create --body-file` ([L-003](LESSONS.md#l-003-gh-pr---body-mangles-markdown-in-powershell)); enforced: `KitGhInlineBody`.

## Tests

- Pester 6, run through `./build.ps1`, never bare `Invoke-Pester` ([L-004](LESSONS.md#l-004-the-wrong-powershell-runs-the-tests)).
- Tests run offline, unelevated, on Linux and Windows. They supply every external tool they touch.
- Mocks must reject what the real command rejects ([L-007](LESSONS.md#l-007-mocks-looser-than-the-real-tool)).
  Run a CLI wrapper once against the real tool before calling it done.
- Scripts for 5.1 are tested on 5.1 too (CI does both).

## Repo

- `.gitattributes` keeps text as LF ([L-002](LESSONS.md#l-002-line-endings-change-hashes-and-builds)).
- `AGENTS.md` points agents at this file and LESSONS.md (`ai-brain` decision 0020).
- When a real run surprises you: fix it, add a guard, then add or update the lesson in
  LESSONS.md (from `avd-landing-zone` CONTRIBUTING.md).
