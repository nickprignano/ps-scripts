# Lessons

Mistakes that came back more than once, and the guard that now stops each one. A lesson belongs here
when it is about PowerShell or scripting in general, not one product or cloud. Product lessons stay
in the repo where they happened.

**The rule:** a lesson is only done when it has a guard. A guard is a custom analyzer rule
(`kit/analyzer/KitRules.psm1`), a Pester test, or a kit function that makes the mistake impossible.
"Remember to" is not a guard. If no guard is possible yet, say so in the Guard field and keep the
entry short.

**Adding one:** copy the template at the bottom, give it the next number, and add the guard in the
same PR. If a mistake comes back, don't add a new entry: add a line under **Found again** and make
the guard stronger. Once a year, review entries whose guard never fired and retire those that no
longer apply (record the model and date in **Seen**, so you can tell).

Sources for the first entries: the 2026-12-18 audit of `nickprignano` and `avd-ops`.

| ID | Mistake | Times | Guard |
| --- | --- | --- | --- |
| [L-001](#l-001-powershell-unrolls-arrays) | PowerShell unrolls arrays | 9 | `KitReturnCommaArray`; `Get-KitCheckResult` emits items |
| [L-002](#l-002-line-endings-change-hashes-and-builds) | CRLF vs LF breaks hashes and builds | 5 | `.gitattributes` |
| [L-003](#l-003-gh-pr---body-mangles-markdown-in-powershell) | `gh pr --body` mangles Markdown | 4 | `KitGhInlineBody`; `New-KitPullRequest` |
| [L-004](#l-004-the-wrong-powershell-runs-the-tests) | The wrong PowerShell runs the tests | 4 | `build.ps1`; `KitRequiresVersion`; 5.1 compatibility profile |
| [L-005](#l-005-utf-8-bom-from-set-content-in-51) | UTF-8 BOM from `Set-Content` in 5.1 | 4 | `KitUtf8BomWrite`; `Write-KitUtf8File` |
| [L-006](#l-006-bitwarden-items-built-from-the-cli-template) | Bitwarden items built from the CLI template | 2 | `KitBwTemplateItem`; `New-KitBwSecret` |
| [L-007](#l-007-mocks-looser-than-the-real-tool) | Mocks looser than the real tool | 3 | Pester 6 (unmatched mocks fail); rule in CONVENTIONS.md |
| [L-008](#l-008-path-is-stale-after-winget-install) | PATH is stale after `winget install` | 1 | `Assert-KitTool` |
| [L-009](#l-009-native-stderr-throws-under-stop-in-51) | Native stderr throws under `Stop` in 5.1 | 2 | `Invoke-KitNative` |
| [L-010](#l-010-convertfrom-json-turns-dates-into-datetime) | `ConvertFrom-Json` turns dates into DateTime | 2 | Test reads raw JSON text |
| [L-011](#l-011--whatif-doesnt-reach-module-functions) | `-WhatIf` doesn't reach module functions | 1 | Template passes `-WhatIf` explicitly; template test |
| [L-012](#l-012-psscriptroot-is-empty-in-param-defaults-in-51) | `$PSScriptRoot` is empty in param defaults in 5.1 | 1 | Template tests run under 5.1 in CI |
| [L-013](#l-013-get-winevent-says-no-events-when-it-means-access-denied) | `Get-WinEvent` says "no events" when it means "access denied" | 1 | WinPulse reads `-ListLog` first; none yet in WinHealth |
| [L-014](#l-014-a-diagnostic-that-queries-wmi-adds-load-to-a-pc-that-is-already-slow) | A diagnostic that queries WMI adds load to a slow PC | 1 | Comment in `Invoke-Investigation`; no test yet |
| [L-015](#l-015-import-powershelldatafile-doesnt-throw-on-a-bad-file) | `Import-PowerShellDataFile` doesn't throw on a bad file | 1 | WinPulse test loads a broken signature |

---

## L-001. PowerShell unrolls arrays

- **What happened:** One-item results lost their array type, `return , $x` produced nested arrays
  that `Where-Object` filtered as one object, and `@($list)` over a generic list of dictionaries
  mangled it.
- **Why:** The pipeline enumerates collections. A one-element array becomes a scalar; a comma
  wraps an array so it survives, which then surprises callers that pipe it.
- **Fix:** Emit items from functions. Collect with `@(...)` at the call site. Assign before piping
  when a function must return one array object.
- **Guard:** `KitReturnCommaArray` analyzer rule; `Get-KitCheckResult` emits items and has a test
  for the one-result case.
- **Found in:** `avd-ops/avd-landing-zone` build/lessons 0009, 0041, 0048, 0054; `me2` lessons
  2026-11-08 (flexapp), 2026-11-13 (tailscale), 2026-12-17 (pre-h14a).
- **Found again:** 2026-12-18, kit CI under Windows PowerShell 5.1: `$json | ConvertFrom-Json |
  Where-Object` saw the whole array as one object, because 5.1 emits a JSON array unenumerated.
  Fixed in `New-KitBwSecret` by assigning first; its Pester test runs under 5.1 in CI.
  Again 2026-12-28 in `build.ps1`: `$targets = if ($Path) { @($Path) }` unrolled one path to a
  string, so `.Count` failed under StrictMode. Fixed by wrapping the whole `if` in `@()`.
  Again 2026-12-30 in the WinPulse engine: `$apps = if ($p) { ... } else { @($null) }` became
  `$null`, so `foreach` ran zero times and no signature without a wildcard ever alerted. Caught by
  the WinPulse Pester simulations (`windows/tests/WinPulse.Tests.ps1`), which assert an alert fires.
- **Rule:** Emit items; never `return , $array` without a suppression and a reason.

## L-002. Line endings change hashes and builds

- **What happened:** SHA-256 pins, golden files and generated docs differed between Windows and
  Linux CI.
- **Why:** `core.autocrlf=true` on Windows checks files out with CRLF.
- **Fix:** Normalize to LF in the repo.
- **Guard:** `.gitattributes` with `* text=auto eol=lf` (`.cmd` and `.bat` stay CRLF).
- **Found in:** `me2` lessons 2026-11-08 (liquidware-ninja), 2026-11-11 (avd-cicd),
  2026-11-11 (avd-remediate), 2026-11-22 (azure-local), 2026-12-17 (decision-0042).
- **Rule:** Every repo gets the kit's `.gitattributes`. Hash text only after normalizing to LF.

## L-003. `gh pr --body` mangles Markdown in PowerShell

- **What happened:** PR bodies lost backticks and `$` text.
- **Why:** PowerShell treats the backtick as its escape character and expands `$` in double
  quotes before `gh` sees the string.
- **Fix:** Pass the body as a file.
- **Guard:** `KitGhInlineBody` analyzer rule; `New-KitPullRequest` always uses `--body-file`.
- **Found in:** `me2` lessons 2026-11-11 (c25), 2026-11-15 (avd-networking), 2026-12-17
  (decision-0042), 2026-12-17 (lasr).
- **Rule:** Never `--body` from PowerShell.

## L-004. The wrong PowerShell runs the tests

- **What happened:** Pester runs passed or failed depending on the shell: bare `Invoke-Pester`
  started Windows PowerShell 5.1, picked a Pester prerelease, or `&&` failed in 5.1.
- **Why:** Windows has two PowerShells and several Pester versions side by side; nothing pinned them.
- **Fix:** One entry point that runs in `pwsh` with pinned module versions.
- **Guard:** `build.ps1` (requires 7.4, Pester 6.2.0, PSScriptAnalyzer 1.24.0); `KitRequiresVersion`
  makes every script state its target; the 5.1 compatibility profile rejects 7-only syntax in
  5.1 scripts; CI runs the tests on both.
- **Found in:** `me2` lessons 2026-11-11 (avd-cicd), 2026-11-15 (porchlamp), 2026-11-22 (goodtogo),
  2026-12-16 (insights).
- **Rule:** Run tests with `./build.ps1`. Every script starts with `#Requires -Version`.

## L-005. UTF-8 BOM from `Set-Content` in 5.1

- **What happened:** JSON written by Windows PowerShell 5.1 broke `JSON.parse` and changed hashes;
  reading without an encoding mangled non-ASCII text.
- **Why:** In 5.1, `-Encoding UTF8` writes a BOM and the default read encoding is the ANSI code page.
- **Fix:** `[IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))`.
- **Guard:** `KitUtf8BomWrite` analyzer rule; `Write-KitUtf8File`.
- **Found in:** `me2` lessons 2026-11-08 (liquidware-ninja), 2026-11-15 (gpu), 2026-11-18 (portal);
  `ai-brain` known-errors `python-text-open-ansi-on-windows`. Still present in 14 repos at audit time.
- **Rule:** Write text with `Write-KitUtf8File`. Read with `-Encoding UTF8`.

## L-006. Bitwarden items built from the CLI template

- **What happened:** Setting `$item.login` on the object from `bw get template item` threw, and a
  broken item with no password was saved anyway. A second item with the same name then made
  `bw get password` fail as ambiguous.
- **Why:** After `ConvertFrom-Json`, the template has no `login` property.
- **Fix:** Build the item from a hashtable; refuse duplicate names; read it back after creating.
- **Guard:** `KitBwTemplateItem` analyzer rule; `New-KitBwSecret`.
- **Found in:** `me2` lesson 2026-12-14 (zotero, lesson 4); `windows-stuff` project memory
  (Bitwarden convention, 2026-12-18). Four days apart.
- **Rule:** Store secrets with `New-KitBwSecret`.

## L-007. Mocks looser than the real tool

- **What happened:** Tests passed and the real run failed: an Az cmdlet parameter set that doesn't
  exist, a stub `az` that only one machine had on PATH, and a mocked `bw` that missed the template bug.
- **Why:** The mock accepted anything; the real command did not.
- **Fix:** Mocks reject what the real command rejects. Tests supply every tool they touch.
- **Guard:** Pester 6 fails unmatched calls to mocked commands instead of running the real one.
  No automated check for parameter sets yet.
- **Found in:** `avd-ops/avd-landing-zone` build/lessons 0014, 0020; `windows-stuff` project memory.
- **Rule:** Before calling a CLI wrapper done, run it once against the real tool.

## L-008. PATH is stale after `winget install`

- **What happened:** A tool installed a moment earlier was "not found".
- **Why:** winget updates the user PATH in the registry; running PowerShell sessions keep the old one.
- **Fix:** Reload PATH from the machine and user settings.
- **Guard:** `Assert-KitTool` reloads PATH once before failing, and prints the install command.
- **Found in:** `me2` lesson 2026-11-11 (multicloud, lesson 7).

## L-009. Native stderr throws under `Stop` in 5.1

- **What happened:** `& azcmagent show --json 2>$null` threw `NativeCommandError` in 5.1.
- **Why:** With `$ErrorActionPreference = 'Stop'`, 5.1 turns stderr output into terminating errors.
- **Fix:** Relax the preference locally and check `$LASTEXITCODE`.
- **Guard:** `Invoke-KitNative` returns exit code, stdout and stderr separately.
- **Found in:** `me2` lesson 2026-11-15 (avd-aws, lesson 4).
- **Found again:** 2026-12-18, kit CI: a template test called `powershell.exe ... 2>$null` under
  `Stop` in 5.1 and threw on the child's stderr. The test now sets `Continue` locally.

## L-010. `ConvertFrom-Json` turns dates into DateTime

- **What happened:** Dates read back from JSON no longer matched their format, and re-serialized
  JSON failed schema checks.
- **Why:** PowerShell 7's `ConvertFrom-Json` converts ISO 8601 strings to `[DateTime]`.
- **Fix:** Check formats on the raw text, or format dates back to strings before writing.
- **Guard:** `kit/tests/ScriptKit.Tests.ps1` checks the report's date on the raw JSON.
- **Found in:** `me2` lesson 2026-11-11 (avd-migration-factory, lesson 1); found again while
  building the kit (2026-12-18).

## L-011. `-WhatIf` doesn't reach module functions

- **What happened:** The check template run with `-WhatIf` still wrote its report.
- **Why:** Preference variables like `$WhatIfPreference` don't flow from a script into functions of
  a script module.
- **Fix:** Pass `-WhatIf:$whatIf` explicitly to every state-changing kit call.
- **Guard:** The check template does this; `kit/tests/Templates.Tests.ps1` runs it with `-WhatIf`
  and checks nothing was written.
- **Found in:** building the kit (2026-12-18, Claude Opus 5.5).

## L-012. `$PSScriptRoot` is empty in param defaults in 5.1

- **What happened:** The scheduled job template failed under `powershell.exe -File` with
  "Cannot bind argument to parameter 'Path' because it is an empty string".
- **Why:** In Windows PowerShell 5.1, `$PSScriptRoot` is not yet set when default values in the
  script's `param()` block are evaluated in that case. PowerShell 7 sets it.
- **Fix:** Leave the parameter empty by default and resolve the path in the script body, falling
  back to `$MyInvocation.MyCommand.Path`.
- **Guard:** CI runs the template tests under Windows PowerShell 5.1 (`.github/workflows/kit.yml`).
- **Found in:** kit CI, 2026-12-18 (Claude Opus 5.5).
- **Rule:** Never use `$PSScriptRoot` in a `param()` default.

---

## L-013. `Get-WinEvent` says "no events" when it means "access denied"

- **What happened:** WinHealth reported "No boot records in the last 30 days" for a normal user.
  The `Diagnostics-Performance/Operational` log had records; the user just couldn't read it.
- **Why:** `Get-WinEvent -FilterHashtable` on a log the caller can't read throws
  `NoMatchingEventsFound`, the same error as an empty result. `Get-WinEvent -ListLog` on the same
  log does fail with "Access denied".
- **Fix:** Call `Get-WinEvent -ListLog <log>` first and treat its failure as "needs admin".
- **Guard:** none yet: WinHealth has no Pester tests until it moves onto the kit (spec v0.5.0).
  The check sits next to the only protected-log read in `windows/WinHealth.ps1`.
- **Found in:** WinHealth v0.3.1 first real run, 2026-12-28.
- **Seen:** 2026-12-28 (Claude Opus 5.5).
- **Rule:** Before trusting "no events", prove the log is readable.

---

## L-014. A diagnostic that queries WMI adds load to a PC that is already slow

- **What happened:** On a laptop that was already slow, a quick snapshot using `Get-CimInstance`
  and `Get-Counter` hung for minutes, and WmiPrvSE was at about half the CPU. The tool meant to find
  the load became part of it, and its results never came back.
- **Why:** WMI queries run inside WmiPrvSE, a shared host that other WMI clients (vendor control
  apps, monitoring tools) may already be keeping busy. Under memory and CPU pressure each query
  queues behind them. PDH counters (`Get-Counter`) and `Get-Process` don't go through WMI.
- **Fix:** WinHealth `-Investigate` reads thermal zones through PDH counters, and makes its few
  WMI queries once at the start and once at the end, never per sample.
- **Guard:** A comment at the top of `Invoke-Investigation` and on the thermal counters records
  the rule. No automated test yet (WinHealth has no Pester tests until spec v0.5.0).
- **Found in:** a live slowdown on a Windows 11 laptop, 2027-01-01.
- **Seen:** 2027-01-01 (Claude Opus 5.5).
- **Rule:** When the PC is struggling, look with Task Manager, `Get-Process` and PDH counters
  first. No WMI in a sampling loop.

---

## L-015. `Import-PowerShellDataFile` doesn't throw on a bad file

- **What happened:** A broken signature file in WinPulse crashed the loader with "Cannot bind
  argument to parameter 'Signature' because it is null" instead of being skipped with a reason.
- **Why:** On a file that doesn't parse, `Import-PowerShellDataFile` writes a non-terminating error
  and returns `$null`, so `try`/`catch` alone never sees it.
- **Fix:** Call it with `-ErrorAction Stop` and also treat a `$null` result as a failure.
- **Guard:** `windows/tests/WinPulse.Tests.ps1` loads a deliberately broken `.psd1` and expects one
  reported problem.
- **Found in:** WinPulse v0.1.0 tests, 2026-12-30.
- **Seen:** 2026-12-30 (Claude Opus 5.5).
- **Rule:** Any loader for data files checks for `$null`, not only exceptions.

---

## Template

```markdown
## L-0NN. Short title

- **What happened:**
- **Why:**
- **Fix:**
- **Guard:** (analyzer rule, test or kit function; or "none yet" and why)
- **Found in:** (repo, file, date)
- **Found again:**
- **Seen:** (date and model, when an agent made the mistake)
- **Rule:** (one line)
```
