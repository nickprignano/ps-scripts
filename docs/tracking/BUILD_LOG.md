# Build Log

This is the append-only roll-up for Brainstorm -> Blueprint -> Dispatch loops in
this repository. Detailed, contemporaneous notes belong in each participating
session's own log under `sessions/<loop-id>/`; the orchestrating session links
those logs here after the loop closes. Do not silently rewrite past entries;
append corrections as new notes. Keep all entries safe for this public repo.

## Roll-up entry format

For each loop, append an entry with:

- date, loop ID, status, and a one-line outcome;
- links to the locked spec, blueprint, issue/tickets, and session logs;
- package order and completion status;
- Red Team findings and dispositions;
- test, lint, documentation, and integration checks with observed results;
- commit/release references and unresolved feedback or follow-up.

## Per-session log format

Use one file per participating session at
`sessions/<loop-id>/<session-slug>.md`. Start with the loop ID, package/issue,
role, assigned agent/model when relevant, and status. Append a dated entry for
each phase or meaningful step with its action, result, source/evidence links,
decisions, checks, review findings/dispositions, and open work. Keep it concise;
do not paste full transcripts or secrets.

## Entries

### 2026-10-24 -- `2026-10-24-matrix-terminal-setup` -- released (retrospective)

This bootstrap record documents work that shipped before the global Brainstorm
-> Blueprint -> Dispatch logging convention existed. It is recorded
retrospectively. The work did not have a locked spec, formal blueprint,
prototype, or linked issue/ticket; this entry does not imply those steps
occurred.

- **Outcome:** Added a user-scoped Matrix Windows Terminal setup script and
  changed CI to lint changed PowerShell scripts automatically.
- **Session logs:** [Orchestration](sessions/2026-10-24-matrix-terminal-setup/01-matrix-terminal-setup.md), [script draft](sessions/2026-10-24-matrix-terminal-setup/02-script-draft.md), and [Red Team review](sessions/2026-10-24-matrix-terminal-setup/03-red-team-review.md)
- **Commits:** [`ee020c1`](https://github.com/nickprignano/ps-scripts/commit/ee020c127a34ef04621013f4f4bcd02ebe57a1df), [`ba49b50`](https://github.com/nickprignano/ps-scripts/commit/ba49b507c7292cfaaa06380c912a5bd5de9e71c7)
- **CI:** Initial run [failed](https://github.com/nickprignano/ps-scripts/actions/runs/40122967037) because `Invoke-ScriptAnalyzer -Path` received an array. The workflow was corrected to invoke the analyzer once per changed script. The follow-up [passed](https://github.com/nickprignano/ps-scripts/actions/runs/40123163706).
- **Open verification:** The installer itself was not run against a Windows Terminal profile; doing so would modify user settings and the PowerShell profile.
- **Feedback:** No issue/ticket was created for this retrospective work. Future actionable reports should enter the Feedback loop below.

### 2026-10-25 -- `2026-10-25-windows-update-health-repair` -- complete locally (not published)

- **Outcome:** Added a standalone Windows 11 / PowerShell 5.1 Windows Update health and opt-in repair script, usage README, and mocked Pester tests.
- **Spec:** [Windows Update Health and Repair](specs/2026-10-25-windows-update-health-repair.md)
- **Blueprint/package:** [WUR-001](blueprints/2026-10-25-windows-update-health-repair.md), complete locally.
- **Session logs:** [Orchestration](sessions/2026-10-25-windows-update-health-repair/orchestrator.md) and [implementation](sessions/2026-10-25-windows-update-health-repair/02-implementation.md)
- **Issue/ticket:** No tracker ticket was created; WUR-001 remains issue-ready package text.
- **Review:** Final spec Red Team review passed after dispositions; final code Red Team review passed with no remaining findings.
- **Checks:** Pester 6.0.0 / PowerShell 7.6.8 passed 29/29; Pester 5.7.1 / Windows PowerShell 5.1 passed 29/29; PSScriptAnalyzer 1.25.0 reported no findings for both `.ps1` files; Windows PowerShell 5.1 parsed both files.
- **Fact-check:** PASS for the current Microsoft/repository claims; source evidence and qualifications are recorded in the spec and session log.
- **Release status:** No live Windows Update search or real repair was run; no commit, push, publication, or release was made. User approval remains required before publishing these local changes.

### 2026-10-25 -- `2026-10-25-windows-security-health-check` -- local changes prepared (not published)

- **Outcome:** Added `windows/Test-WindowsSecurityHealth.ps1`, Pester tests, Windows CI, and appended a Security section to `windows/README.md`. Default mode is offline/report-only; opt-in MAPS and configured-source WUA checks; sole repair is elevated `Update-MpSignature` with fail-closed predicates and `-WhatIf`. No real security changes or network checks were run.
- **Spec:** [Locked spec](specs/2026-10-25-windows-security-health-check.md)
- **Blueprint:** [Issue-ready packages](blueprints/2026-10-25-windows-security-health-check.md)
- **Session logs:** [Orchestration](sessions/2026-10-25-windows-security-health-check/orchestrator.md), [Red Team initial](sessions/2026-10-25-windows-security-health-check/red-team-review-initial.md), [Red Team final](sessions/2026-10-25-windows-security-health-check/red-team-review-final.md)
- **Checks:** Pester 15/15 passed; PSScriptAnalyzer 0 findings. No commits or pushes.
- **Open:** User approval required before push/publish/release.

### 2026-12-18 -- `2026-12-18-script-kit` -- PR open (not merged)

- **Outcome:** Added the script kit: `kit/ScriptKit` module (secrets from several sources, check
  results, JSON and HTML reports, run records, confirmed fixes with backups, retry on transient
  errors, native command calls, BOM-free writes, gh PRs), `kit/analyzer` custom PSScriptAnalyzer
  rules, two templates, `CONVENTIONS.md`, `LESSONS.md`, `AGENTS.md`, `.gitattributes`, `build.ps1`
  and a CI workflow.
- **Inputs:** Audit of all `nickprignano` and `avd-ops` repos and an open source prior art search,
  both 2026-12-18, in the `windows-stuff` project. Nick approved the plan and chose this repo.
- **Checks:** `./build.ps1` on PowerShell 7.4.6 (Linux): lint clean on 5 files, Pester 6.2.0 passed
  62/62. Windows PowerShell 5.1 runs in CI only; not run locally.
- **Found while building:** L-010 (ConvertFrom-Json dates) recurred in a test; L-011 (`-WhatIf`
  doesn't reach module functions) is new. Both are in LESSONS.md with guards.
- **Open:** Existing scripts still carry the old header and some lack `#Requires`; the kit's lint
  runs only on `kit/` and `build.ps1` until those are swept.

### 2026-12-18: per-repo runner registration script

- **Status:** PR open. `github/Register-RepoRunner.ps1` registers one self-hosted runner per private
  repository, either locally (WSL systemd service) or as an Azure Container Apps job deployed from
  avd-ops' github-private-runner template (fixed in avd-ops PR 282).
- **Inputs:** Nick chose per-repo registration over an org runner or a JIT service, and asked for
  local and Azure targets. Rules: public repositories never get a runner; the PAT comes from
  Bitwarden or a hidden prompt; registration tokens go through `ACTIONS_RUNNER_INPUT_TOKEN`, never
  a command line.
- **Checks:** `./build.ps1` on PowerShell 7.5.4 (Linux): lint clean on 6 files, Pester 6.2.0 passed
  89/89 (27 new). Smoke run with a fake `bw`: GitHub 403 gives exit 1, a Failed run record, and no
  token in any output file. Not run against GitHub or Azure yet.
- **Found while building:** `build.ps1 -Path <one file>` failed on `.Count` under strict mode;
  fixed with `@($Path)`.
- **Open:** First real run of each target.
- **Follow-up (same day):** `-TokenSource GhCli` reads the GitHub CLI login token (`gh auth token`) into memory and warns that it is broader than a fine-grained PAT. Pester 92/92.

## Feedback loop

After release, link each actionable issue/ticket to its affected release and
spec/package. Accepted improvements return to Brainstorm; record their
disposition in the next session log and roll-up.

### 2026-12-28: WinHealth v0.3.2, investigation mode

- **Status:** PR open. Outcome: WinHealth moves into the repo as `windows/WinHealth.ps1` with a new
  read-only `-Investigate` mode for "my PC is slow".
- **What changed:** `-Investigate`, `-Minutes`, `-IntervalSeconds`: samples CPU load and speed,
  ACPI temperature, memory pressure and hard faults, disk load and latency, DPC/ISR time and per-app
  CPU, memory and I/O, reads firmware speed-limit (Kernel-Processor-Power 37) and app-hang events,
  and ranks likely causes. Fixes from the first real run: access-denied Test-Path noise in the
  storage check, duplicate Store startup tasks, and boot timing misreported as "no records" (L-013).
  Repo header and `#Requires -Version 5.1` added; kit lint findings fixed (singular nouns, empty
  catches, BOM-free report writes). `build.ps1` fixed for a single `-Path` (L-001 again).
- **Checks:** `./build.ps1 -Task Lint -Path windows/WinHealth.ps1` clean; `./build.ps1` lint clean
  and 92 tests passed; audit and a 1, 3, 5 and 6 minute `-Investigate` run on a real Windows 11
  laptop under Windows PowerShell 5.1, normal user, no Error rows, reports without BOM.
- **Not covered:** admin runs, non-English Windows (counter names are English), GPU and network
  load. Spec v0.4.0 trust fixes are still to do.

### 2027-01-01: WinHealth v0.3.3, no WMI in the investigation loop

- **Status:** PR open. Outcome: `-Investigate` no longer queries WMI on every sample (L-014).
- **What changed:** The thermal zones are read from the `Thermal Zone Information` PDH counters
  in the same `Get-Counter` call as the other counters, instead of
  `Win32_PerfFormattedData_Counters_ThermalZoneInformation` through CIM. The remaining WMI queries
  (total RAM, battery, per-process I/O totals) run once at the start or the end.
  Memory pressure no longer fires on hard page faults alone: right after sign-in it reported
  "memory is full" with 20 GB free. Hard faults now count only when free memory is also low.
- **Checks:** `./build.ps1` (lint and tests), plus a 1-minute `-Investigate` run on a real laptop
  under Windows PowerShell 5.1, with the temperature, passive limit and throttle values still filled in.

### 2027-01-01: WinHealth v0.3.4, driver, firmware and ransomware checks

- **Status:** PR open (work from 2026-12-29 and 12-30; renumbered from 0.3.3, which the
  investigation fix took first). Outcome: WinHealth flags known vulnerable or malicious kernel drivers and
  shows whether the BIOS and CPU microcode look out of date.
- **What changed:** `drivers.knownbad` (offline, every run): registered kernel drivers plus unregistered
  `.sys` files in System32\drivers, matched by file name against a built-in list of 23 abused drivers
  (ThrottleStop, RTCore64, WinRing0, DBUtil and others). Name-only, so always Warn with steps to
  confirm. `firmware.bios` and `firmware.microcode` (Info): BIOS version, date and age; running
  microcode revision and whether Windows replaced the BIOS one. With `-VulnScan`: `vulns.drivers`
  hashes every driver (SHA-256) against the LOLDrivers CSV (loldrivers.io, GitHub fallback); Problem
  if a match is running, starts with Windows or is listed as malicious, else Warn. Same name with a
  different hash is a separate Info row. A hash run turns the name-only Warn into Info.
  `vulns.microcode` compares the revision with Intel's release notes; Warn only when Intel's newer
  revision is over 180 days old, since OEM BIOS and Windows Update ship it later. AMD is Skipped.
- **Checks:** `./build.ps1 -Task Lint -Path windows/WinHealth.ps1` clean on PowerShell 7.5.4 (Linux).
  The new functions were run on Linux with mocked CIM and registry data, the real LOLDrivers CSV
  (720 entries, 2,237 hashes) and Intel's real release notes: a ThrottleStop hash match came out
  Problem, an RTCore64 with another hash came out Info, and an i7-11800H at 0x52 came out Warn
  against Intel's 0x58.
- **Not covered:** not run on Windows yet. Authenticode-hash matches (some LOLDrivers entries list
  only those) are not computed. Unreadable driver files are counted, not hashed; run as admin to
  hash all of them.
- **Same PR, 2026-12-30: ransomware readiness.** New `Ransomware readiness` category: `ransom.cfa`
  (controlled folder access mode, custom folders, top-level system-drive folders it doesn't cover),
  `ransom.asr` (the c1db55ab ransomware rule; Problem if it blocks while cloud protection is off),
  `ransom.backup` (Kopia repository.config and log activity, File History config, Backup and Restore
  event 4, backup apps in the uninstall list; Problem if none, Warn if only OneDrive sync or nothing
  ran in 14 days, otherwise Info since a copy out of ransomware's reach can't be proven), and
  `ransom.summary` (Info, reuses existing rows, nothing checked twice). Per-user reads use the console
  user's profile and HKU hive when an elevated window runs as another account (F1). Lint clean;
  mock-tested on Linux with blocking, audit and off modes and with and without Kopia. Not run on
  Windows yet.

