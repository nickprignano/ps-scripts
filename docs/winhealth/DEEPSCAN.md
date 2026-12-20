# WinHealth deep scan: spec

> **Source of truth.** Change this file through pull requests. It extends [SPEC.md](SPEC.md),
> whose trust rules apply here unchanged.
>
> Research project, use at your own risk, no warranty.

Spec version: 2026-12-20 (draft for review). Nothing is built yet.

## Summary

`Invoke-WinHealthDeepScan.ps1` is the optional "has something already happened?" companion to WinHealth's posture audit. It runs three free tools, normalises their findings into WinHealth's report format, and merges them into one report:

| Stage | Tool | Question it answers | Typical run time (to measure) |
| --- | --- | --- | --- |
| 1. Persistence | Sysinternals **Autoruns** (`autorunsc`) | What starts automatically, and is any of it unsigned, new, or in a user-writable path? | 1 to 3 minutes |
| 2. Event history | **Hayabusa** (`dfir-timeline -l`) | Do the event logs show Sigma-rule hits such as suspicious logons, new services, log clearing or Defender tampering? | 2 to 10 minutes |
| 3. Files and processes | **Loki-RS** | Do files or running processes match the YARA-Forge rules or known-bad hashes, names and C2 indicators? | 20 to 120 minutes |

It replaces the "Persistence deep scan (optional, name to be chosen)" row in SPEC.md's script layout, which only covered Autoruns and Sigcheck. Sigcheck's root-certificate check stays in that script as part of stage 1.

It is chainable both ways: WinHealth can hand off to it with one opt-in switch, the deep scan can take a WinHealth report and aim its scans at what the audit flagged, and both write the same report schema so the results merge.

What it does **not** claim: a clean result means "these tools, with rules dated X, found no known-bad indicators". It does not prove the machine is clean. A rootkit running as admin can hide from every live scan; the report says so and points to a Defender Offline scan as the next step after any Problem.

## Why these three tools

The maintainer chose Loki-RS, Hayabusa and Autoruns (2026-12-20) over THOR Lite and Velociraptor, preferring fully open-source tools.

| Tool | Version at spec time | Licence and source | Signed? | Maturity |
| --- | --- | --- | --- | --- |
| Autoruns | 14.31 (2026-12-09) | Freeware, Microsoft Sysinternals | Yes, Microsoft Authenticode | Mature, the industry reference for persistence |
| Hayabusa | 4.1.0 (2026-09-13) | Open source, Yamato Security | To confirm at build time. The release page publishes SHA-256 hashes; Authenticode signing is not documented. | Stable, widely used in DFIR |
| Loki-RS | 2.13.1 (2026-09-27) | Open source, Nextron's Florian Roth | No Authenticode signature documented. Each zip has a `.sha256` file and release commits are GPG-signed. | **Beta**: the README calls it a side project under active development with best-effort support |

Two consequences:

- **SPEC.md's wrap rule needs a change.** It says WinHealth only wraps signed tools. Hayabusa and Loki-RS may not be Authenticode-signed, so the rule becomes: signed, **or** pinned by version and SHA-256 in a reviewed manifest in this repo and installed to an admin-only folder (see Supply chain). Open decision 1.
- **Loki-RS is beta.** Its parser runs as admin over every file on the disk, including the malware it is looking for. v2.13.1 fixed HTML and JavaScript injection from crafted filenames, which shows the risk is real. The spec contains it (below) and keeps Loki-RS as the last, separately selectable stage.

## Script layout and trust

| Script | Change |
| --- | --- |
| `WinHealth.ps1` | Stays read-only and non-elevated, and never runs third-party tools. Gains an opt-in `-DeepScan` handoff and deep-scan hints in its advice. |
| `Install-WinHealthDeps.ps1` | Installs Autoruns and Sigcheck (winget, as before), plus Hayabusa and Loki-RS from pinned GitHub releases. Gains `-UpdateRules`. |
| `Invoke-WinHealthDeepScan.ps1` | New. Needs admin. Runs the three stages, normalises, merges. Changes nothing on the system except its own report folder. |

Trust rules, carried over from SPEC.md and applied to the new tools:

1. **Never run a user-writable binary or script elevated.** All tools, their rules, and the deep-scan script itself live under `%ProgramFiles%\WinHealth\`, which only admins can write. `-DeepScan` from WinHealth only launches the installed copy, never one in Downloads or a git clone.
2. **Verify before every run.** Before each stage the script re-hashes the tool binaries against the manifest and checks the Authenticode signer where one exists. A mismatch stops that stage with an Error row; it never runs an unverified binary.
3. **Reports never go to synced folders.** The deep scan writes to `%ProgramData%\WinHealth\deepscan\<runId>\`, with an ACL of Administrators and SYSTEM full control and read access for the user who started it. Event-log hits can contain command lines, user names and paths, so this folder is more sensitive than the audit report.
4. **No elevated browser.** The script never opens the HTML report while elevated. It prints the path; the non-elevated WinHealth parent opens it when chained.
5. **No secrets needed.** Autoruns' VirusTotal lookup uses no API key. If a later version adds one, it goes through the kit's `Get-KitSecret` like the NVD key.
6. **Offline by default.** The scan itself makes no network calls. The only online steps are the opt-in VirusTotal hash lookup and rule updates, which happen in the install script.

## Supply chain: installing Hayabusa and Loki-RS

`Install-WinHealthDeps.ps1` gets a tools manifest, `winhealth/deps/tools.psd1`, reviewed through pull requests:

```powershell
@{
    Hayabusa = @{
        Version = '4.1.0'
        Url     = 'https://github.com/Yamato-Security/hayabusa/releases/download/v4.1.0/hayabusa-4.1.0-win-x64-live-response.zip'
        Sha256  = '<pinned in the PR that bumps the version>'
        Exe     = 'hayabusa-4.1.0-win-x64.exe'   # confirm the name inside the zip
        Signer  = $null                          # set if releases are Authenticode-signed
    }
    LokiRS = @{
        Version = '2.13.1'
        Url     = 'https://github.com/Neo23x0/Loki-RS/releases/download/v2.13.1/loki-windows-x86_64-v2.13.1.zip'
        Sha256  = '<pinned>'
        Exe     = 'loki.exe'
        Signer  = $null
    }
}
```

- **Two independent hash sources.** The installer checks the download against the hash pinned in this repo **and** against the upstream `.sha256` or release-page hash. Both must match. The repo pin is what makes this safe; the upstream file comes from the same place as the zip.
- **Live-response package for Hayabusa.** Yamato Security ships a `live-response` zip whose Sigma rules are encoded so antivirus doesn't flag them. Use it, and pick the arm64 build on Arm laptops.
- **Extract to `%ProgramFiles%\WinHealth\tools\<tool>\<version>\`,** keep the previous version until the new one verifies, and refuse downgrades.
- **Bumping a version is a PR**, never automatic. The monthly repo-audit run can open an issue when a new upstream release appears, as SPEC.md already plans for the catalogue.
- **Uninstall is a folder delete,** logged with the exact command, like the winget installs.

### Rules freshness

Loki-RS's README warns that signatures "get stale quickly", and Hayabusa rules are updated often.

- `Install-WinHealthDeps.ps1 -UpdateRules` runs `loki-util update` (YARA-Forge Core rules, which Loki-RS validates and rolls back on failure) and Hayabusa's rule update. It needs admin because the rules live in Program Files.
- The scan never updates rules itself, so a scan run stays offline and predictable.
- Each report records the rule set's version or date per tool. When rules are older than 14 days the stage still runs, but the summary says "rules are N days old" and gives the update command. Open decision 7.

## How it runs

```powershell
# Standalone, from an elevated PowerShell:
& "$env:ProgramFiles\WinHealth\Invoke-WinHealthDeepScan.ps1"

# Pick stages and depth:
& ...\Invoke-WinHealthDeepScan.ps1 -Stage Autoruns,Hayabusa -Profile Quick

# Aim it at what an audit found:
& ...\Invoke-WinHealthDeepScan.ps1 -FromReport C:\Users\me\AppData\Local\WinHealth\report-20261220.json
```

### Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-Stage` | `Autoruns,Hayabusa,Loki` | Which stages to run, always in that order. |
| `-Profile` | `Standard` | `Quick`, `Standard` or `Full` (table below). |
| `-FromReport <path>` | none | A WinHealth JSON report to take targets and a time window from. `latest` picks the newest report under 24 hours old. |
| `-Since <timespan or date>` | `30d` | Event-log window for Hayabusa. A `-FromReport` hint can move it earlier, never later. |
| `-VirusTotal` | off | Autoruns hash lookups on VirusTotal (`-v -vt`). Sends file hashes only, never uploads files. Open decision 3. |
| `-CpuLimit` | `50` | Passed to Loki-RS `--cpu-limit` so the laptop stays usable. |
| `-OutDir` | `%ProgramData%\WinHealth\deepscan` | Report root. Refuses OneDrive and other synced folders. |
| `-KeepRuns` | `5` | Older run folders are deleted after a successful run. |
| `-PassThru` | off | Also return the result rows as objects, for scripts that chain it. |

### Profiles

| Profile | Autoruns | Hayabusa | Loki-RS |
| --- | --- | --- | --- |
| Quick | All entry types, all users | 7 days, `--min-level high` | Processes, plus only the folders of non-Microsoft autostart entries from stage 1 and any `-FromReport` paths |
| Standard | Same | 30 days, `--min-level medium` | Quick, then `C:\Users`, `C:\ProgramData`, `C:\Windows\Temp` and `C:\Windows\Tasks` |
| Full | Same | 90 days, `--min-level low` | Quick, then the whole system drive with `--scan-all-files` |

Quick is the right default for a chained run from WinHealth; Standard for an on-demand run.

### Stage 1: Autoruns and Sigcheck

```text
autorunsc64.exe -accepteula -nobanner -a * -c -h -s -t -m *
```

- `-a *` every entry type, `*` (last argument) all user profiles. All profiles matters because an elevated run under a separate admin account would otherwise show the admin's entries, not the real user's (SPEC.md finding F1).
- `-c -h -s -t`: CSV, hashes, signature check, UTC timestamps. `-m` hides Microsoft-signed entries to keep the output small; drop it in Full. Confirm `-accepteula` and `-nobanner` on the current build, because the Sysinternals page doesn't list them.
- With `-VirusTotal`: add `-v -vt`. Never `-vs`, which uploads unknown files.
- Sigcheck `-tv` lists root certificates not in Microsoft's trusted list, as SPEC.md already plans.

Mapping to rows (`category = "Deep scan: persistence"`):

| Finding | Status |
| --- | --- |
| VirusTotal detections at or above 2 engines | Problem |
| Unsigned or unverified, image in a user-writable path (AppData, Temp, ProgramData, Downloads, Public) | Problem |
| Script host (powershell, wscript, cscript, mshta, rundll32, regsvr32) with an encoded or remote argument | Problem |
| Unsigned or unverified elsewhere, or signed but in a user-writable path | Warn |
| New since the last deep scan (baseline diff) | Warn, even if signed |
| File not found (stale entry) | Info |
| Entry on the allowlist | OK, with "allowlisted" as evidence |

The baseline diff is the strongest signal on a personal laptop. Each run saves its Autoruns CSV, and the next run reports entries that are new or whose hash changed. The allowlist is the same file SPEC.md plans for root certificates and ports (open decision 8 there).

### Stage 2: Hayabusa

```text
hayabusa.exe dfir-timeline -l -w -q -U -C -Q -t jsonl -o <run>\hayabusa.jsonl -m medium --time-offset 30d -p verbose
```

- `-l` live analysis of the local event logs (needs admin), `-w` no wizard, `-q` no banner, `-U` UTC, `-C` overwrite, `-Q` no error-log files, `-t jsonl` machine-readable output.
- `-p verbose` should carry the rule file and MITRE tags; confirm the profile's fields on the first real run.
- Hayabusa 4.0 merged `csv-timeline` and `json-timeline` into `dfir-timeline`. The wrapper checks `hayabusa.exe help` output and refuses a version whose command set it doesn't know, rather than guessing.

Mapping (`category = "Deep scan: event history"`), grouped by rule title with a count, first and last time, and up to 5 sample records:

| Hayabusa level | Status |
| --- | --- |
| critical, high | Problem |
| medium | Warn |
| low | Info (Full profile only) |

Known noise on a single laptop: logon rules for the user's own interactive sessions, and Defender or Windows Update service churn. These get explicit suppressions in the allowlist, with a reason, rather than raising `--min-level`.

### Stage 3: Loki-RS

```text
loki.exe --no-tui --no-html -f <path> -j <run>\loki-<n>.jsonl -l <run>\loki-<n>.log -c 50 --threads -2
```

- Run once with the default process scan and the first path, then with `--no-procs` for each further path, because `-f` takes one folder.
- Keep Loki-RS's own HTML off and build the report from the JSONL. Our renderer escapes every field (`ConvertTo-KitHtmlText`), which defends against the filename-injection class fixed in 2.13.1 even if it comes back.
- Loki-RS skips cloud-sync folders by default. Keep that: scanning OneDrive would download cloud-only files.
- Map Loki's levels: ALERT to Problem, WARNING to Warn, NOTICE to Info. Exact JSONL field names are to be confirmed on the first real run, not guessed from the README.

`category = "Deep scan: files and processes"`. Each row carries the path or PID, score, the top reasons and rule names, and the SHA-256.

### Self-tests (positive controls)

A scanner that silently scans nothing looks exactly like a clean machine. Each stage proves it worked:

- **Autoruns:** at least one entry per expected type (Logon, Services, Scheduled Tasks). Zero entries is an Error, not OK.
- **Hayabusa:** the summary must show rules loaded and events scanned from the Security and System logs. Zero Security events usually means it wasn't elevated: Error.
- **Loki-RS:** a per-run canary. Write a small random file into the run folder, add its SHA-256 to a local IOC file in Loki-RS's `signatures/iocs/` for this run only, and include the run folder in the first scan. If Loki doesn't report it, the stage is an Error. This proves the file pass works without an EICAR file, which Defender would quarantine.

## Chaining with WinHealth

### One contract

Both scripts write `winhealth.report/2` (the schema SPEC.md plans for v0.4.0). The deep scan adds:

```json
{
  "schema": "winhealth.report/2",
  "kind": "deepscan",
  "runId": "20261220-181600-ab12",
  "parentRunId": "20261220-180900-cd34",
  "verdict": "NoKnownBadFound | ReviewNeeded | Compromised-Likely | Incomplete",
  "tools": [
    { "name": "Autoruns", "version": "14.31", "sha256": "...", "signer": "Microsoft Corporation" },
    { "name": "Hayabusa", "version": "4.1.0", "sha256": "...", "rulesDate": "2026-12-18" },
    { "name": "Loki-RS",  "version": "2.13.1", "sha256": "...", "rulesDate": "2026-12-18" }
  ],
  "results": [ "... same row shape as the audit, with evidence pointing to the raw file and line ..." ]
}
```

The verdict is never "Clean". `Incomplete` means a stage errored or was skipped, and it beats every other verdict.

### WinHealth to deep scan

- **Hints.** Audit rows that a deep scan would sharpen carry a `deepScan` hint: which stage, and any paths or times. Examples: an unsigned Run key (Autoruns plus a Loki pass on its folder), Defender config-change events 5001 or 5007 (Hayabusa from that time), a new root certificate (Sigcheck).
- **`WinHealth.ps1 -DeepScan`** (opt-in). After the audit finishes and the report is written, WinHealth checks that the installed deep-scan script and tools verify, then launches `Invoke-WinHealthDeepScan.ps1 -FromReport <this report> -Profile Quick` through one UAC prompt. WinHealth itself stays non-elevated and runs no third-party tool. If the deep scan isn't installed, it adds an Info row with the install command instead. Open decision 2.
- **Without `-DeepScan`**, any Problem in the persistence, Defender health or event categories ends with an advice line giving the exact deep-scan command.

### Deep scan to WinHealth

- **`-FromReport`** reads the audit's hints: paths join the Loki-RS targeted pass, the earliest hinted time moves the Hayabusa window back, and rows it corroborates are linked by id in the evidence.
- **Merged report.** When chained, the deep scan writes `combined.html` and `combined.json`: the audit report with a "Deep scan" section and the overall verdict at the top. A new kit function, `Merge-KitReport`, does the merge, so other check tools in the kit can reuse it. The non-elevated WinHealth parent opens it.
- **Cross-checks feed tests.** When Autoruns finds a persistence entry that WinHealth's built-in persistence checks missed, the merged report lists it under "audit missed". Those become Pester fixtures for the audit's false negatives.

### For scripts and scheduled tasks

Exit codes: `0` no known-bad found, `1` review needed (Warn), `2` likely compromise (any Problem), `3` incomplete (a stage errored or a tool failed verification). With `-PassThru` the rows are also returned as objects.

## Defender and other security tools

- **Expect Defender reactions.** Hayabusa's own docs say its detections can look like attacks, and YARA rule sets can trip antivirus. The live-response package covers Hayabusa; Loki-RS's rules may still be flagged.
- **Never add Defender exclusions automatically.** WinHealth's Defender health group flags exclusions as a risk, so the deep scan doesn't create them. If Defender quarantines a tool or rule file, the stage reports an Error naming the Defender event, and the README explains how to add a narrow folder exclusion by hand if the maintainer chooses to. Open decision 4.
- **Defender events during the run** (1116 and 1117) are read at the end. Those pointing into `%ProgramFiles%\WinHealth\tools` are labelled tool artifacts; anything else is a real finding.
- **Defender Offline scan** stays advice, not a stage, because it reboots the machine. Any Problem verdict ends with: "Run `Start-MpWDOScan` (reboots) to scan outside Windows."

## Red-team of the deep scan

| # | Risk | Mitigation | Residual |
| --- | --- | --- | --- |
| D1 | Poisoned tool release (supply chain) | Repo-pinned SHA-256 plus upstream hash, admin-only install path, re-hash before every run | A malicious upstream release that we pin in a PR. Read release notes before bumping. |
| D2 | Malware exploits a parser bug in Loki-RS or Hayabusa while they run as admin | Latest pinned versions, Loki-RS last and optional, CPU-limited, no Loki HTML, our renderer escapes all fields | Real for any admin-run scanner. Documented in the README. |
| D3 | Rule files poisoned in transit during `-UpdateRules` | HTTPS from upstream, Loki-RS validates and rolls back, rules land in an admin-only folder | No signature on rule sets. Accepted: rules are data, and stage self-tests catch empty or broken sets. |
| D4 | Report leaks sensitive data (command lines, user names) | ProgramData folder with a tight ACL, never synced, `-KeepRuns` retention | A user who copies the report elsewhere. |
| D5 | False reassurance from a quiet scan | Positive controls per stage, `Incomplete` verdict, rule age in the summary, never "Clean" | A rootkit that hides from live scans. Offline scan advice. |
| D6 | Alert fatigue drowns a real hit | Grouping by rule, baseline diff, allowlist with reasons, `--min-level medium` by default | Needs tuning after the first real runs. |
| D7 | Looks like an attack kit to EDR or a reviewer | Tools are well-known DFIR scanners, run from a fixed folder, no exclusions added, output stays local | Some EDRs will still alert on Hayabusa or Loki. |
| D8 | Elevated chain from WinHealth runs the wrong script | `-DeepScan` launches only the Program Files copy after hash verification | None known. |
| D9 | VirusTotal lookup discloses which software is installed | Off by default, hashes only, no uploads, stated in the parameter help | Hash lookups still reveal what you run. |

## Tests

- Parser tests per tool, against real output captured on a Windows 11 laptop and sanitised, never hand-written samples (LESSONS: mocks looser than the real tool).
- Format-drift guards: each parser asserts the columns or fields it needs and emits an Error row "tool output format changed" instead of silently passing.
- Mapping tests: every Problem, Warn and Info rule above has a fixture.
- Chaining tests: `-FromReport` with a fixture audit report produces the expected targets and window; `Merge-KitReport` round-trips.
- Verification tests: a tampered binary hash stops the stage with an Error.

## Build order

The deep scan depends on two things in SPEC.md: report schema v2 and the admin-only install pattern. So it starts after v0.4.0.

1. **DS 0.1, Autoruns and Sigcheck** (all signed, lowest risk) with the report contract, verdicts, baseline diff, allowlist and exit codes.
2. **Install-WinHealthDeps.ps1, first cut,** pulled forward from v0.7.0 for these tools only: winget for Sysinternals, the tools manifest for Hayabusa and Loki-RS, `-UpdateRules`.
3. **DS 0.2, Hayabusa,** with grouping and the noise allowlist, tuned on a real 30-day run.
4. **DS 0.3, Loki-RS,** with the canary self-test, Quick and Standard profiles first, Full later.
5. **DS 0.4, chaining:** audit hints, `WinHealth.ps1 -DeepScan`, `-FromReport`, `Merge-KitReport`, combined report.

## Open decisions

Each has a recommendation; the build can start on the recommended answers.

1. **Wrap rule for unsigned tools.** Recommend: allow tools that are hash-pinned in a reviewed manifest and installed to an admin-only folder, alongside signed ones.
2. **`WinHealth.ps1 -DeepScan`: launch through UAC, or only print the command?** Recommend launch, opt-in, installed copy only.
3. **VirusTotal hash lookups.** Recommend off by default, `-VirusTotal` to enable, never uploads.
4. **Defender exclusions for the tools folder.** Recommend never automatic; document a narrow manual exclusion only if Defender actually blocks a tool.
5. **Default profile for a standalone run.** Recommend Standard; Quick when chained from WinHealth.
6. **Script name.** Recommend `Invoke-WinHealthDeepScan.ps1` (approved verb, matches the kit's naming).
7. **Rule age threshold.** Recommend warn at 14 days, never block the scan.
8. **Where Hayabusa and Loki-RS sit in SPEC.md.** This spec changes Hayabusa from Defer to Wrap and adds Loki-RS. Recommend updating SPEC.md's tools table and install section in the same PR (done in this PR).

## Sources

- [Autoruns for Windows v14.31](https://learn.microsoft.com/en-us/sysinternals/downloads/autoruns) (Microsoft Learn): autorunsc switches, VirusTotal options
- [Hayabusa releases](https://github.com/Yamato-Security/hayabusa/releases): v4.1.0, live-response packages, `dfir-timeline` merge in v4.0.0
- [Hayabusa dfir-timeline command reference](https://yamato-security.github.io/hayabusa/commands/dfir-timeline/): options, live analysis needs Administrator
- [Hayabusa: running](https://yamato-security.github.io/hayabusa/getting-started/running/): antivirus false positives
- [Loki-RS README](https://github.com/Neo23x0/Loki-RS): CLI options, beta status, `loki-util update`, default exclusions
- [Loki-RS releases](https://github.com/Neo23x0/Loki-RS/releases): v2.13.1 fixes, `.sha256` files, GPG-signed commits
