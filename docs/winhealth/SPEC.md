# WinHealth security checks: spec and red-team

> **Source of truth.** This file is the WinHealth spec from 2026-12-18 on. Change it through pull requests.
> The Claude Doc it was drafted in is a frozen snapshot and is not updated.
>
> Research project, use at your own risk, no warranty.

Spec version: 2026-12-20 (draft for review). Deep scan: see [DEEPSCAN.md](DEEPSCAN.md).

## Summary

WinHealth’s existing security checks are mostly sound, but three things would stop a security pro from running it today: it runs user-writable binaries (bw, winget) while elevated, it writes a map of the laptop’s weaknesses into a folder OneDrive usually syncs, and it reports “OK” when it only assumed a default. Fix those before adding any new check.

Recommendations, most important first:

1. **Fix the tool’s own trust problems first** (section 5): split elevated and non-elevated work, never call user-writable binaries as admin, move reports out of synced folders, don’t open the browser elevated, publish hashes and sign releases.
2. **Move checks into a data catalogue** (HardeningKitty style): every check carries its baseline IDs (CIS, Microsoft baseline, ATT&CK), evidence source, edition applicability and a severity separate from status. Reviewers audit data, not code.
3. **Add evidence and confidence to every result**, so “OK (verified)” and “OK (default assumed)” look different.
4. **Add the persistence and network groups**, but trimmed: 14 of the 36 candidate checks go in the next round, 13 come later, and 9 are cut or merged (section 4).
5. **Add checks nobody listed** that pros will look for first: Defender exclusions and recent detections, Secure Boot 2023 certificate status (the 2011 certificates expired between June and October 2026), Administrator protection, and classic privilege-escalation settings (AlwaysInstallElevated, unquoted service paths).
6. **Say plainly what it is not**: a posture check, not a compromise assessment. Malware with admin rights can make every registry-based check lie.

An independent second review on Claude Fable found 14 more issues, four of them High. The worst: run elevated with a separate admin account, WinHealth checks the admin instead of the real user, and the Windows CVE check can falsely report “end of support” early in a month. The spec now puts a real Windows run and these correctness fixes ahead of any refactor.

## The bar and design principles

The bar: a security professional reads the source in 20 minutes, finds nothing that worries them, and would run it on their own laptop. That means the tool must be trustworthy before it is thorough.

**Scope.** Windows 11 only: a personal, standalone (not domain or Intune joined) laptop, Home or Pro, x64 or ARM64. Fully supported on 25H2 and 26H2. 24H2 still runs, but on Home and Pro it is reported as out of support (see Windows 11 scope). Checks that only matter on domain-joined or managed machines are skipped with a reason, not reported as findings.

**Principles.**

- **Read-only by default.** No check changes state. Anything that does (including accepting winget source agreements) is named in the report.
- **Least privilege per phase.** Admin-only reads run in an elevated phase that runs no third-party or user-writable binaries. Network lookups and Bitwarden run in a non-elevated phase.
- **Checks as data.** Each check is a row in a catalogue file (`checks.psd1`), not a block of code. Fields: `id`, `title`, `category`, `method` (registry, cmdlet, CIM, event, custom), `target`, `expected`, `severity`, `baselines` (CIS, MSFT baseline, ATT&CK, STIG, Essential Eight), `editions`, `needsAdmin`, `rationale`, `advice`, `fpNotes`. Custom logic lives in small named functions the catalogue points to. This is HardeningKitty’s approach, adapted.
- **Every result shows its evidence.** The value read, where from (`HKLM:\...\RunAsPPL = 2`), and a confidence: `verified`, `default-assumed`, `inferred` or `not-readable`.
- **Status and severity are separate.** Status says what was found (OK, Warn, Problem, Info, Skipped, Error). Severity says how much it matters (High, Medium, Low), from the catalogue, so a missing ASR rule is not shouted as loudly as BitLocker being off.
- **Justify or cut.** Every check maps to at least one of: CIS Windows 11 Stand-alone Benchmark v5.0.0, Microsoft Security Baseline (26H2), MITRE ATT&CK technique, or ACSC Essential Eight. No mapping, no check.
- **Honest about limits.** The report says what was not checked and why, and the header says it is a posture check, not a compromise assessment.
- **Project conventions.** `#Requires -Version 5.1`, the “Research project, use at your own risk, no warranty” header, secrets from Bitwarden first with warned fallbacks, Pester tests with fixtures that match real tool output, PSScriptAnalyzer clean. v0.3.1 has neither the `#Requires` line nor the header yet.

## Current v0.3.1 checks: keep, fix or cut

All of the roughly 30 existing security checks survive review, and none are cut. Fourteen need a fix (three added after the Fable review), mostly false “OK” results when a registry value is absent. Baseline codes: CIS = CIS Windows 11 Stand-alone v5.0.0 area, MSB = Microsoft Security Baseline, E8 = ACSC Essential Eight, T = MITRE ATT&CK technique. CIS section numbers are approximate from memory and must be confirmed against the v5.0.0 PDF when the catalogue is built.

| Check | Maps to | Verdict | What to change |
| --- | --- | --- | --- |
| hardening.dailyadmin | E8 restrict admin; T1548.002 | Fix | Also detect Administrator protection (GA in 2026, enabled by the 26H2 baseline from Oct 2026). An admin account with it on is much safer than plain UAC. |
| hardening.admins | CIS 2.x; T1078.003 | Keep | Add built-in Administrator and Guest enabled state. |
| hardening.uac | CIS 2.3.17; MSB; T1548.002 | Fix | Also read PromptOnSecureDesktop and FilterAdministratorToken. Flag the Windows sudo inline mode, which weakens the UAC boundary. |
| hardening.accounttype | E8 MFA | Keep | Info only is right; MFA can’t be read locally. |
| hardening.hello | MSB | Keep | Add Enhanced Sign-in Security as a readable Info where supported. |
| hardening.sac | MSB; E8 app control | Keep | Good: correctly framed as information once off. |
| hardening.tamper | MSB; T1562.001 | Keep |  |
| hardening.cloud / pua / netprot | MSB; CIS 18.10.43 | Keep |  |
| hardening.asr | MSB; CIS 18.10.43.6; T1566, T1003.001 | Fix | Drop the server-only webshell rule from the count. Replace “5 or more” with the named core set. Note ASR rules apply on Pro and Enterprise; say so on Home. |
| hardening.smartscreen | CIS 18.10.76; MSB | Fix | Absent value is reported OK today. Read the effective state, and add Edge SmartScreen and Enhanced Phishing Protection. |
| hardening.hvci | MSB; T1068 | Keep | Reads running services, which is the right source. |
| hardening.lsa | CIS 18.4; MSB; T1003.001 | Fix | Absent RunAsPPL gives Warn, but 22H2+ can run LSA protected by default. Confirm from System event 12 (Wininit, “started as a protected process”). |
| hardening.driverblock | MSB; T1068 | Fix | Absent value is reported OK. Mark as default-assumed, and treat as on when HVCI or SAC is on. |
| hardening.secureboot | MSB; T1542.003 | Fix | Add the 2023 certificate update status (see section 4, new checks). |
| hardening.tpm | MSB | Keep |  |
| hardening.credguard | MSB; T1003.001 | Keep | Skip on Home with a reason instead of Info. |
| hardening.bitlocker | CIS 18.10.9; MSB; ATT&CK mitigation M1041 | Fix | Add protector type (TPM-only vs TPM+PIN), cipher, other fixed drives, and whether a recovery password protector exists. TPM-only is open to bus-sniffing and the BitPixie attack, so say so for high-risk travel. |
| hardening.rdp | CIS 18.10.57; T1021.001 | Keep |  |
| hardening.remoteassist | CIS 18.9.36; T1219 | Keep |  |
| hardening.smb1 | CIS 18.4; MSB | Keep |  |
| hardening.firewall | CIS 9.x; MSB | Fix | Also check default inbound action is Block on every profile and that local rule merge is not wide open. |
| hardening.remotetools | T1219 | Fix | Name match misses portable installs. Add a running-process and service check for the same list. |
| hardening.storeupdates | E8 patch apps | Keep |  |
| security.realtime / signatures / av | MSB; T1562.001 | Fix |  |
| updates.\* | E8 patch OS | Fix | Add “updates paused” and feature-update deferral reads. |
| vulns.windows | E8 patch OS | Fix | Findings F3 and F8. Add test fixtures for 25H2/26H2 product names, hotpatch builds and an early-month MSRC document. |
| vulns.app.\* | E8 patch apps | Fix | Only outdated winget apps are checked, so a vulnerable latest version is missed. NVD analysis backlog means missing CPE data reads as “no CVEs”. Say both in the report, and add CISA KEV as a priority signal. |

## Candidate checks: next round, later or cut

Of the 36 candidate checks in the coordinator’s list, 14 go in the next round (persistence and network), 13 come later, and 9 are cut or merged. Ten more checks nobody listed are proposed below; four of them belong in the next round.

### Persistence and tampering (next round)

| Check | Maps to | Verdict | How, and false-positive control |
| --- | --- | --- | --- |
| Run keys and Startup folders: unsigned or odd-path entries | T1547.001 | Next round | Extend the existing Get-StartupEntries. Resolve the image path, check Authenticode (catalog-aware), flag unsigned or signed binaries in user-writable paths. |
| Scheduled tasks: non-Microsoft actions | T1053.005 | Next round | Skip tasks under \\Microsoft\\ that point to signed Microsoft binaries. Flag script hosts (powershell, wscript, mshta, rundll32) with arguments. |
| Services: non-Microsoft, unsigned or user-writable binary | T1543.003 | Next round | Needs admin for some paths. Also feeds the unquoted-path check below. |
| WMI event subscriptions | T1546.003 | Next round | Any CommandLine or ActiveScript consumer in root\\subscription is rare on a personal laptop, so High severity. Needs admin. |
| Root certificates not from Microsoft’s root program | T1553.004 | Next round | Compare LocalMachine and CurrentUser Root stores with the local authroot list. Expect dev tools (Fiddler, mkcert, corporate proxy), so Warn with the issuer named, not Problem. |
| Hosts file entries | T1565.001 | Next round | Flag any non-comment line. Info when it only blocks (0.0.0.0), Warn when it redirects a real domain. |
| Proxy, PAC and WPAD | T1557 | Next round | User proxy, AutoConfigURL, WinHTTP proxy, WPAD auto-detect. |

Why not just run Autoruns? It is the gold standard, and pros will ask. Autoruns and Sigcheck go in the separate deep-scan script (see Script layout and [DEEPSCAN.md](DEEPSCAN.md)); WinHealth.ps1 keeps its built-in checks so it works with nothing extra installed.

### Network exposure (next round)

| Check | Maps to | Verdict | How, and false-positive control |
| --- | --- | --- | --- |
| Listening ports reachable from the network | T1133, T1021 | Next round | Only flag non-loopback listeners that an enabled inbound allow rule exposes on the Public profile. Name the process and publisher. Plain port lists are noise. |
| Inbound allow-any firewall rules | CIS 9.x; T1562.004 | Next round | Enabled rules with any remote address, any port, on Public. |
| LLMNR on | CIS 18.6; MSB; T1557.001 | Next round | EnableMulticast policy. Real risk on hotel and café Wi-Fi (Responder-style poisoning). |
| NetBIOS over TCP/IP on | CIS 18.6; T1557.001 | Next round | Per-adapter NetbiosOptions. Warn on Wi-Fi adapters. |
| SMB signing required | CIS 2.3.8; MSB | Next round | 24H2 requires it by default; this catches downgrades. |
| Open Wi-Fi networks that auto-connect | T1557.004 | Next round | netsh wlan profiles with open authentication and auto connect. Evil-twin risk. |
| Network profile set to Private on public Wi-Fi | CIS 9.x | Next round | Info: lists networks marked Private, since Private opens discovery and sharing. |

### Later rounds

| Check | Maps to | Verdict | Why later |
| --- | --- | --- | --- |
| Browser extensions with broad permissions | T1176 | Later | Valuable but parsing Chrome, Edge and Firefox profiles is a project of its own. |
| Account lockout policy | CIS 1.2; T1110 | Later | Cheap (net accounts); 22H2+ default is already 10 attempts. |
| WDigest plaintext credentials | CIS 18.4; T1003.001 | Later | Off by default since 8.1; only flags UseLogonCredential = 1, which is itself a strong signal. Could move up as it is one line. |
| Kernel DMA protection | MSB; T1200 | Later | Not exposed through WMI or registry; needs P/Invoke. Matters for TPM-only BitLocker. |
| PowerShell script block and transcription logging | CIS 18.10.88; T1059.001 | Later | Visibility, not prevention. Only useful if someone reads the logs. |
| Audit policy | CIS 17.x; MSB | Later | auditpol needs admin; low value without log collection. |
| Event log sizes | CIS 18.10.26 | Later | Same reasoning. |
| App Control for Business (WDAC) policy present | E8 app control; T1204 | Later | Detect only (CiTool). Smart App Control covers most home laptops. |
| Office macros from the internet blocked | E8 macros; CIS (Office benchmark) | Later | Only when Office is installed; blocked by default since 2022. |
| Exploit Protection system settings | MSB; T1203 | Later | Get-ProcessMitigation -System: DEP, ASLR, CFG, SEHOP. Cheap. |
| Recall enabled | Privacy | Later | Copilot+ PCs only. Info. |
| Find my device | Theft | Later | Info. |
| Backups and restore points | E8 backups; T1486 | Later | File History, OneDrive folder backup, restore points. Ransomware recovery. |

### Cut or merged

| Check | Verdict | Reason |
| --- | --- | --- |
| Windows LAPS | Cut | Works only in Active Directory or Entra mode; a standalone laptop can’t use it. |
| Cached domain credentials | Cut | Domain-joined machines only. |
| mDNS off | Cut | Breaks casting and printers; small gain. |
| Encrypted DNS (DoH) | Cut | A privacy preference, not a hardening control. Can be an Info line in a privacy section. |
| Telemetry level | Cut | Privacy preference; Home can’t go below Required. |
| Location access per app | Cut | Privacy, not security. |
| Camera and microphone access per app | Merged | Replaced by “apps that used camera or mic recently” in a later privacy pass, which is more useful. |
| Enhanced Sign-in Security | Merged | Into hardening.hello. |
| Sysmon | Merged | Installing is a change, out of scope. Detect it as Info under visibility. |

### New checks nobody listed

| Check | Maps to | Round | Why pros will look for it |
| --- | --- | --- | --- |
| Defender exclusions | T1562.001 | Next | Malware adds exclusions to hide. Needs admin to read on current Defender. |
| Defender detections in the last 30 days | T1204 | Next | An active problem, not a weak setting. Get-MpThreatDetection. |
| Secure Boot 2023 certificate update | T1542.003 | Next | The Microsoft 2011 KEK and UEFI CAs expired in June 2026 and the Windows Production PCA 2011 in October 2026. Also read the boot manager revocation state for CVE-2023-24932 (BlackLotus) ([Microsoft](https://support.microsoft.com/help/5062710)). Read the DB via Get-SecureBootUEFI and look for the 2023 CAs. |
| Administrator protection | MSB 26H2; T1548.002 | Next | Generally available in 2026 and enabled by the 24H2 to 26H2 baselines from October 2026 ([Microsoft Learn](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/administrator-protection)). Folds into hardening.dailyadmin. |
| AlwaysInstallElevated | CIS 18.10.81; T1548 | Later | Classic privilege escalation, one registry read. |
| Unquoted or user-writable service paths | T1574.009, T1574.010 | Later | PrivescCheck-style; reuses the services scan. |
| PowerShell 2.0 engine present | CIS 18.10; T1059.001 | Cut | Removed from 24H2 from August 2025 ([Microsoft](https://support.microsoft.com/help/5065506)); every build WinHealth supports already lacks it, so there is nothing to find. |
| AutoRun and AutoPlay | CIS 18.10.8; T1091 | Later | Cheap. |
| Screen lock on idle | CIS 2.3.7 | Later | Physical access on a laptop. |
| NTLM level (LmCompatibilityLevel) | CIS 2.3.11; MSB | Later | Cheap; matters on shared networks. |

## Windows 11 scope

WinHealth targets Windows 11 only, and the minimum build it runs on is 26100 (24H2). On Home and Pro, 24H2 support ended on October 13, 2026, so the supported versions today are 25H2 (to October 2027) and 26H2 (to October 2028) ([Microsoft lifecycle](https://learn.microsoft.com/en-us/lifecycle/products/windows-11-home-and-pro)).

- **Start-up gate.** Below build 26100, or on Windows 10, WinHealth stops with a clear message instead of producing a half-wrong report.
- **Support status as a check.** A new row compares edition and version with a lifecycle table in the catalogue: Problem when out of support (24H2 Home or Pro today), Warn within 90 days of the end date. The table is data, updated each release.
- **Windows 10 paths removed.** The `Windows 10` branch in vulns.windows, the PowerShell 2.0 check (gone from every supported build) and any registry fallbacks only Windows 10 needed.
- **Test matrix.** 25H2 and 26H2, Home and Pro, x64 and ARM64. 24H2 only to confirm the out-of-support row.

## Advanced and hardware security

This group suggests Windows 11 features that are off but could be turned on, and says plainly when the hardware or edition can’t support them. Every row reports one of five states, so “your hardware can’t” never looks like “you forgot to turn it on”:

| State | Meaning | Status |
| --- | --- | --- |
| Running | On and confirmed active | OK |
| On, not running | Configured but not active (often needs a restart, or a driver blocks it) | Warn |
| Available, off | Hardware and edition support it; you can turn it on | Warn or Info, from the catalogue |
| Not available | This hardware, firmware or edition can’t run it; nothing to do (or a firmware setting, named) | Info |
| Unknown | Couldn’t be read (often needs admin) | Unknown |

Win32\_DeviceGuard separates these cleanly for the VBS features: `AvailableSecurityProperties` says what the hardware supports, `SecurityServicesConfigured` what is turned on, and `SecurityServicesRunning` what is active. Value meanings to confirm on a real run.

| Feature | Needs | How to read | Verdict |
| --- | --- | --- | --- |
| Administrator protection (just-in-time admin) | Windows 11 with KB5120998 or later; Home, Pro, Enterprise, Education. Off by default; the 24H2 to 26H2 baselines turn it on from October 2026 ([Microsoft Learn](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/administrator-protection)). | UAC policy “Type of admin approval mode” (TypeOfAdminApprovalMode = 2, verify). Restart required. | Next round. Strongest single suggestion for an admin-as-daily-user laptop. |
| Sudo for Windows | 24H2 and later. | Sudo setting: off, new window, input disabled, or inline. | Next round. Off is OK, new window is Info, inline is Warn, because inline weakens the UAC boundary. |
| Virtualization-based security | Virtualization in firmware, Secure Boot, TPM 2.0. | Win32\_DeviceGuard VirtualizationBasedSecurityStatus. | Next round. The base that memory integrity, Credential Guard and stack protection need. |
| Kernel-mode hardware-enforced stack protection | CPU shadow stacks (Intel CET or AMD equivalent), memory integrity on, and compatible drivers. Windows 11 only ([Microsoft Learn](https://learn.microsoft.com/windows/security/book/hardware-security-silicon-assisted-security)). | Device security page setting plus Win32\_DeviceGuard running services. | Next round. If off, name the incompatible drivers when Windows lists them. |
| System Guard Secure Launch and SMM protection | Secured-core class hardware: DRTM-capable Intel or AMD CPU and firmware support. | Win32\_DeviceGuard configured and running services. | Next round, mostly Info. On most consumer laptops the answer is “not available”. |
| Kernel DMA protection | IOMMU (VT-d or AMD-Vi) enabled in firmware, and compatible drivers. | Kernel DMA status (msinfo32 shows it; script method to confirm). | Next round. If the CPU supports it but it’s off, the fix is a firmware setting, and the advice says so. Matters most with TPM-only BitLocker. |
| Pluton and TPM | Pluton-capable CPU; often a firmware choice between Pluton, fTPM and a discrete TPM. | Get-Tpm and Win32\_Tpm manufacturer (Pluton reports as Microsoft). | Next round, Info. Reports which TPM is active; never tells anyone to switch, as that can trigger BitLocker recovery. |
| Windows Hello Enhanced Sign-in Security | Supported camera or fingerprint sensor and VBS. Common on Copilot+ PCs. | Biometrics configuration (method to confirm). | Next round, Info. Folds into hardening.hello. |
| Enhanced Phishing Protection | Windows 11 22H2 and later; only works when you sign in with a password. | Windows Security reputation settings (WTDS components). | Later, Info. Little value when you sign in with Hello, which WinHealth recommends anyway. |
| Smart App Control | Clean install of Windows 11. | Already checked (hardening.sac). | Keep as is. Confirm on 25H2 and 26H2 whether it can now be turned back on without reinstalling. |
| Windows Protected Print | 24H2 and later; printers that work with the built-in Mopria driver. | Printer policy setting. | Later, Info. In CIS v5.0.0 as Level 2 (18.7.9). Removes the old print driver attack surface but can break older printers, so it’s a suggestion only. |
| Personal Data Encryption | Enterprise or Education, Entra joined, Hello sign-in. Microsoft now marks it deprecated ([Microsoft Learn](https://learn.microsoft.com/windows/security/operating-system-security/data-protection/personal-data-encryption)). | n/a | Cut: not possible on a personal Home or Pro laptop. |
| VBS key protection | An API that apps opt into; no user setting. | n/a | Cut: nothing to turn on. |
| Hotpatch | Enterprise licensing with Windows Autopatch management. | n/a | Cut for personal laptops. |
| Config lock | Secured-core PC managed by MDM. | n/a | Cut for standalone laptops. |

Of the 15 features in the main table, eight go in the next round (three of them as Info), two come later, Smart App Control stays as it is, and four are cut. Cut features still appear in the report with their reason, so a pro can see they were considered. The passkeys rows below add two next-round Info checks and one suggestion.

### Passkeys

Passkeys replace passwords with a key that can’t be phished. WinHealth can show what is set up, but it must never read anything that identifies the person or the account.

| Check | Needs | What it reads, and what it never reads | Verdict |
| --- | --- | --- | --- |
| Passkeys stored in Windows Hello | Windows 11 with Hello set up. | Count and website (relying party) names only, through the Windows WebAuthn platform credential list (per user, no admin; API version to confirm on a real run). Never user names, display names, credential IDs or key material. | Next round, Info. “3 passkeys in Windows Hello: github.com, microsoft.com, google.com.” With zero, suggest adding one for the main accounts. |
| Third-party passkey manager | Windows 11 with the November 2025 security update or later, which added passkey manager plugins such as Bitwarden and 1Password ([Microsoft](https://techcommunity.microsoft.com/blog/windows-itpro-blog/windows-11-expands-passkey-manager-support/4467572)). | Whether a plugin provider is registered and turned on, by provider name only. Never queries the provider’s vault. | Next round, Info. If Bitwarden is the password manager in use, suggest turning on its plugin so passkeys sync across devices instead of living only on this laptop. |
| Microsoft account sign-in: password or passwordless | Microsoft account. | Nothing: this isn’t readable from the PC. | Suggestion only, never a finding. Advice: account.microsoft.com > Security > Advanced security options > Passwordless account. Skipped for local and work accounts. |

**What’s safe to read.** Relying-party names (the website domains) say which services someone uses, which is mildly sensitive. They appear in the local report only, are removed by `-Redact`, and are never sent anywhere. User names and display names attached to passkeys often contain email addresses, so WinHealth doesn’t request those fields at all, rather than requesting and hiding them. Nothing in this group needs admin, so it runs in the non-elevated phase as the real user (F1).

**Red-team of this group**

- **Suggestions that cost something.** Administrator protection changes how elevation works and can break apps that expect a shared admin profile (see F1). Stack protection and Secure Launch can fail with old drivers. Every suggestion names the side effect and the undo.
- **Firmware advice is risky.** Turning on VT-d, Secure Launch or switching TPM type can trigger BitLocker recovery. Advice always says “save your recovery key first”, as the Secure Boot row already does.
- **Edition gating must be data.** Features differ by edition (Home has no Credential Guard or PDE). The catalogue’s `editions` field skips them with a reason instead of flagging Home users for things they can’t have.
- **Vendor firmware hides things.** Some OEMs ship Pluton or DMA protection off. The report says “may be available in your firmware settings” only when the CPU supports it, never as a guess.
- **Registry names change between releases.** Administrator protection and sudo are new, so their settings may move. Confirm each on 25H2 and 26H2 before shipping, and mark them default-assumed until then.

## Defender health

Today WinHealth checks that Defender’s real-time protection is on, how old the signatures are, and a few hardening settings (tamper protection, cloud protection, PUA, network protection, ASR). It does not check whether Defender has found anything, whether someone carved holes in it, or whether it is actually up to date. This group replaces security.realtime, security.signatures and security.av, and folds in Fable finding F4 (a dead or expired antivirus showing as Info). Eight checks go in the next round, two come later, and one is cut.

| Check | What it looks for | Maps to | Verdict |
| --- | --- | --- | --- |
| Exclusions | Path, process, extension and IP exclusions from Get-MpPreference. Problem for broad or user-writable paths (a drive root, %TEMP%, Downloads, AppData, `*.exe`); Warn for others. Non-admin runs see “must be an administrator”, which is reported as Unknown, never OK. | T1562.001; MSB | Next round |
| Defender config changes in the last 30 days | Defender Operational log: 5007 (setting changed, which shows when an exclusion was added), 5001, 5010 and 5012 (protection turned off). Shows the date and what changed. | T1562.001 | Next round |
| Recent detections | Get-MpThreatDetection for the last 30 days: threat name, file, when, and whether removal succeeded. Problem if any remediation failed or a threat is still active; Info if all were cleaned. Event 1118 and 1119 back this up. | T1204 | Next round |
| Quick scan age | QuickScanAge from Get-MpComputerStatus. Defender runs a daily quick scan during maintenance, so Warn over 7 days and Problem if it has never run. | MSB | Next round |
| Engine and platform freshness | AMEngineVersion, AMProductVersion and signature version. Platform versions encode year and month (4.18.YYMM.x), so staleness can be judged offline; verify this on a real run. Warn when the platform is more than 2 months old or DefenderSignaturesOutOfDate is true. | E8 patch apps | Next round |
| Signature update failures | Defender Operational events 2001, 2003 and 2004 in the last 14 days. Explains why signatures are old, rather than just saying they are. | MSB | Next round |
| Running mode and other antivirus | AMRunningMode (Normal, Passive, EDR block, SxS passive), plus SecurityCenter2 productState decoded into enabled and up to date. This fixes F4: a registered but disabled or expired product is a Problem. Passive mode next to an active third-party product is OK; passive with nothing active is a Problem. | MSB; T1562.001 | Next round |
| Protection components | Real-time, on-access, behaviour monitoring, IOAV (download scanning) and script scanning (AMSI) all on. Any one off is a Warn. | CIS 18.10.43; MSB; T1562.001 | Next round |
| Controlled folder access | Off, audit or block. Info only: it protects against ransomware but often blocks legitimate apps, and needs per-app allows. | MSB; T1486 | Later |
| Functional self-test | Prove scanning works, not only that it is configured, using the harmless AMSI or EICAR test string. It creates a detection record, so it is not read-only: an opt-in test in the deep-scan script, never in WinHealth.ps1. | None | Later |
| Full scan age | Cut. Microsoft doesn’t require scheduled full scans when real-time and quick scans run, so flagging “no full scan” is noise. | None | Cut |

**Red-team of this group**

- **Configured is not working.** All of these read Defender’s own status, which malware with admin can fake or which can lag after tampering. The events (5001, 5007, 5010) are a second source; the self-test is the only proof, which is why it is offered later as an opt-in.
- **Exclusions are sensitive.** The list tells an attacker exactly where to drop files. It goes in the local report only, is removed by `-Redact`, and depends on R3 (an owner-only report folder outside OneDrive).
- **Developers have legitimate exclusions** (Dev Drive, Docker, WSL, build folders). Use the allowlist with a reason, and keep broad user-writable paths a Problem even when allowlisted, with the reason shown.
- **Admin needed for the most important check.** A non-admin run can’t read exclusions. The report says so plainly, rather than looking clean.
- **Third-party antivirus.** With Defender passive, most of this group doesn’t apply. Report Skipped with “another antivirus is active”, and don’t flag Defender’s own settings.
- **Event logs roll over.** A missing 5007 event doesn’t prove nothing changed. Say “no changes found in the retained log”, not “no changes”.

## Crypto hygiene

WinHealth checks no cryptography today, apart from SMBv1. On a current 24H2 or later laptop most crypto defaults are already safe, so this group mostly looks for settings someone weakened, not for missing upgrades. Six checks go in the next round, three come later, and two are cut. Guidance verified 2026-12-18.

| Check | What it looks for | Maps to | Verdict |
| --- | --- | --- | --- |
| Schannel protocols and cipher suites | SSL 3.0, TLS 1.0 or 1.1 re-enabled under SCHANNEL\\Protocols; RC4, 3DES, NULL or export suites in Get-TlsCipherSuite. Absent values mean the OS default, reported as default-assumed. TLS 1.2 without 1.3 is not flagged. | NIST SP 800-52r2; DISA STIG; T1557 | Next round |
| NTLMv1 and LM | LmCompatibilityLevel below 5, NoLMHash not 1, and BlockNtlmv1SSO set to 0 (an audit-mode override). Microsoft removed NTLMv1 from 24H2, and the October 13, 2026 update made enforce mode the default when the value is absent ([Microsoft](https://support.microsoft.com/help/5066470)). | CIS 2.3.11; MSB; T1557.001, T1550.002 | Next round |
| RDP security layer | Only when RDP is on: SecurityLayer 2 (TLS), MinEncryptionLevel 3, NLA required. Folds into hardening.rdp. | CIS 18.10.57; MSB; T1021.001 | Next round |
| BitLocker cipher | Warn on AES-CBC or self-encrypting-drive (hardware) encryption, given past SSD firmware flaws. XTS-AES 128 vs 256 is shown as Info only, because 128-bit is Microsoft’s default and not a real weakness. Folds into hardening.bitlocker. | MSB; M1041 | Next round |
| Wi-Fi profile encryption | Saved profiles using WEP, WPA-TKIP or open authentication. Folds into the open Wi-Fi check. | T1557.004 | Next round |
| SSH keys in %USERPROFILE%.ssh | DSA keys, RSA under 2048 bits (Warn) or 2048 to 3071 (Info), and private keys stored without a passphrase. Reads only key type, size and the encrypted flag; never key material. | NIST SP 800-57; T1552.004 | Next round |
| Weak certificates in the personal and intermediate stores | MD5 signatures or RSA keys under 2048 bits, mainly on certificates that have a private key. Self-signed root signatures are ignored, because a root’s own signature algorithm doesn’t matter. | NIST SP 800-131A; T1553.004 | Later |
| SMB encryption | Whether the client requires encryption. Off is normal for home use, so Info only. Signing is already in the next round. | MSB | Later |
| .NET Framework strong crypto | SchUseStrongCrypto and SystemDefaultTlsVersions, so old .NET apps don’t fall back to TLS 1.0. | DISA STIG | Later |
| Kerberos RC4 and DES | Cut for a standalone laptop: Kerberos only matters with a domain, and Microsoft’s 2026 RC4 phase-out is enforced on the domain controller. If WinHealth later supports domain-joined devices, read SupportedEncryptionTypes. | CIS 2.3.11.4 | Cut |
| Post-quantum (ML-KEM, ML-DSA in CNG) | Cut as a separate check. They shipped in the November 2025 update for 24H2 and 25H2 ([Microsoft](https://techcommunity.microsoft.com/t5/microsoft-security-community/post-quantum-cryptography-apis-now-generally-available-on/ba-p/4469093)), so being patched already means having them, and the user can’t act on it. One line under vulns.windows can say “post-quantum algorithms available: yes”. | None | Cut |

**Red-team of this group**

- **Browsers don’t use Schannel.** Chrome and Firefox bring their own TLS code, and Edge is Chromium. The Schannel check covers Windows components, PowerShell, .NET, RDP and Office, and the report must say so, so nobody reads it as “your browsing is safe”.
- **Default-assumed, not verified.** Most Schannel and NTLM values are absent on a clean laptop. Report them as OS defaults for this build, not as OK.
- **Don’t recommend breaking things.** No advice to disable TLS 1.2 or to strip cipher suites by hand. Repairs belong in Repair-WinHealth.ps1, with backup and undo.
- **Crypto theatre.** No “crypto score” and no Warn for XTS-AES 128, TLS 1.2 or RSA 3072. Pros mock tools that flag safe defaults.
- **SSH key privacy.** Reading private key files to check for a passphrase touches secrets. Read the header only, never copy the content, and report only filename, type, size and encrypted yes or no.
- **Developer machines** keep old keys and test certificates on purpose. Use the allowlist, as for root certificates.

What Microsoft is still changing: TLS 1.0 and 1.1 are on their way to off by default ([Microsoft Learn](https://learn.microsoft.com/windows/win32/secauthn/tls-10-11-deprecation-in-windows)); NTLM as a whole is on a disable-by-default roadmap; and post-quantum TLS key exchange is rolling into Windows during 2026 ([Microsoft](https://techcommunity.microsoft.com/blog/microsoft-security-blog/preparing-for-a-post-quantum-future-with-tls-in-windows/4572619)). Recheck these at each catalogue release.

## Red-team: the tool’s own attack surface

The worst finding is privilege escalation through the tool itself: run elevated, WinHealth executes binaries that any process running as the user can replace. Findings are rated by what an attacker gains.

| # | Finding | Severity | Fix |
| --- | --- | --- | --- |
| R1 | **Elevated run executes user-writable binaries.** `winget` resolves to an alias in %LOCALAPPDATA%\\Microsoft\\WindowsApps, and `bw` is often an npm shim in %APPDATA%\\npm. User-level malware that replaces either gets admin the next time WinHealth runs elevated, and a fake `bw` also captures the Bitwarden master password. | High | Split phases. Elevated phase runs only in-box cmdlets and System32 binaries by full path. `-VulnScan` and Bitwarden refuse to run elevated, or re-launch non-elevated. Resolve `bw` to an absolute path and require a valid Bitwarden Authenticode signature (the standalone signed bw.exe, not the npm shim). |
| R2 | **The script itself runs elevated from a user-writable folder.** The documented launch is `-ExecutionPolicy Bypass` from wherever it was downloaded. Malware can edit the .ps1 and wait for the next admin run. | High | Install to a folder only admins can write (for example C:\\Program Files\\WinHealth). Ship signed releases and a published SHA-256. A self-check inside the script is not a control, because a tampered script can remove it; the admin-only folder is. |
| R3 | **Reports are a target list, saved to a synced folder.** Documents\\WinHealth is usually synced by OneDrive Known Folder Move. The report lists admin accounts, remote-access tools, open services, unpatched CVEs and missing protections. | Medium | Default to %LOCALAPPDATA%\\WinHealth with an owner-only ACL. Add `-Redact` (drops computer name, user names, paths) for sharing. Warn if OutDir is under a OneDrive root. |
| R4 | **Browser opened elevated.** `Start-Process $htmlPath` from an admin window can start the browser as admin. | Medium | When elevated, open through explorer.exe (de-elevates) or print the path only. |
| R5 | **Network data trusted for results.** MSRC and NVD answers are parsed as JSON and HTML-encoded in the report, which is right. A tampered answer could hide CVEs but can’t run code. | Low | Keep HTTPS with normal certificate validation, never disable it. Cap response size. Record source URL and fetch time in the report. |
| R6 | **App inventory sent to NIST.** App names and versions go to NVD in the query string. | Low | Already disclosed in help. Also say it in the run banner, and offer `-Offline` mode with a downloaded feed later. |
| R7 | **Bitwarden handling.** Good today: key in memory only, vault re-locked, BW\_SESSION cleared, stderr kept out of the key. Gaps: BW\_SESSION is inherited by any child process started while unlocked, and the key lives on as a .NET string. | Low | Unlock, read and lock in one tight block with no other process launched in between (true today, add a test so it stays true). Accept the string-lifetime risk and say so. |
| R8 | **Elevated write into a user-controlled folder.** A junction at OutDir could redirect the report write. File names are fixed, but attackers can influence content (Run-key values, app names), so treat it as Medium. | Low | Resolve OutDir, refuse reparse points when elevated. |
| R9 | **“Nothing on this PC was changed” is not quite true.** winget accepts source agreements and updates its source cache; DISM and SFC write logs. | Low | Reword to “No settings were changed” and list the side effects. |
| R10 | **No integrity on past reports.** A later run can’t tell if an old report was edited. | Low | Optional: store a SHA-256 of each report in the next run’s header, and add `-Compare` to diff against the last report (pros value drift detection). |

What is already right and worth saying in the README: no `Invoke-Expression`, no download-and-run, all report text HTML-encoded, secrets never written out, read-only by design.

## Independent red-team (Fable, 2026-12-18)

A second reviewer, running on Claude Fable, read the script cold and then the spec. It confirmed R1 to R4 and found 14 problems the first pass missed, mostly correctness bugs in the vulnerability scan and checks that “fail open”. It was a static review; nothing ran on Windows. Items marked “verify” need a real-Windows test.

| # | Finding | Severity | Fix |
| --- | --- | --- | --- |
| F1 | **Elevated run with a separate admin account checks the wrong user.** This is the setup WinHealth itself recommends. `whoami /groups`, HKCU startup entries, account type and Documents then describe the admin, not the person who uses the laptop. | High | A small elevated collector writes JSON only. Per-user checks, network lookups, `bw`, report rendering and the browser all run non-elevated as the real user. |
| F2 | **Module and profile hijack while elevated.** `Get-WinGetPackage` auto-loads from the user’s Documents modules folder, and the documented launch has no `-NoProfile`. This extends R1. | High | Launch with `-NoProfile`, use `Get-Command -CommandType Application`, use full System32 paths, and never auto-load user modules when elevated. |
| F3 | **False “end of support” early in the month.** The newest MSRC monthly document can exist before Patch Tuesday with only Edge CVEs (verify). The script then says Windows isn’t listed and drops CVEs it already found in earlier months. | High | Decide “not listed” across all fetched months, and never discard found CVEs. |
| F4 | **A dead antivirus shows as Info.** The Security Center fallback lists any registered product without decoding `productState`, so an expired or disabled antivirus looks fine. | High | Decode `productState`, and handle every Defender running mode, including passive. |
| F5 | **NVD results are silently cut off.** No paging loop over `totalResults`, and the product search page fills with one product’s versions. | Medium | Page with `startIndex`; search products with distinct vendor and product names. |
| F6 | **Linux, macOS and Android CVEs reported for Windows apps.** NVD configurations that combine an app with an operating system are not evaluated. | Medium | Evaluate AND nodes and `target_sw`; check every entry in the known-CPE list against the NVD dictionary. |
| F7 | **Version parsing drops suffixes** (1.1.1w becomes 1.1.1), compares some versions as text, and can map Firefox ESR to Firefox. | Medium | Proper version tokenising with test cases; exact id lookup. |
| F8 | **Windows “up to date” with no evidence** when no fixed build matched this build at all. | Medium | Require a matched fixed build before reporting OK. |
| F9 | **Failures produce no row, and missing values read as OK** (firewall, admins, Credential Guard, UAC, RDP). | Medium | Add an `Unknown` status; every check always emits a row. |
| F10 | **BitLocker device encryption waiting for activation** is mislabelled “Suspended for a BIOS update”. | Medium | Detect the clear-key state and say the key isn’t backed up yet. |
| F11 | **“Last update” counts any update,** so a driver update hides months without a cumulative update. Paused updates, WSUS redirection and disabled update services go unseen. | Medium | Track the last cumulative update separately; add those reads. |
| F12 | **Firewall reads the local store,** not the effective policy, and gives a false Problem when a third-party firewall is registered. | Medium | Read `-PolicyStore ActiveStore`; check Security Center for the firewall product. |
| F13 | **Remote access misses** Quick Assist, OpenSSH server, WinRM and portable AnyDesk or TeamViewer. | Medium | Add services, listening processes and optional features. |
| F14 | **“Only goes online with -VulnScan” is false.** `-Deep` searches Windows Update online, and winget contacts its sources. | Low | Correct the help text and the run banner. |

**Spec corrections taken from the review:** the ATT&CK mappings for BitLocker, proxy and Wi-Fi are fixed. The Secure Boot wording is updated, because the 2011 certificates have now expired. R2’s “script checks its own signature” is dropped, since a tampered script can delete the check. R8 is re-rated, because attackers can influence report content. `vulns.windows`, `security.*` and `updates.*` move from Keep to Fix. The build order now runs on real Windows before the catalogue refactor. Five one-line checks move up to the next round: auto-logon password, WDigest, AlwaysInstallElevated, Defender exclusions, and paused or redirected updates.

**Where the reviewer and this spec differed:** it would cut the dependency install, the Autoruns and Sigcheck wrappers, and the Maester section. The maintainer chose to split by trust level instead: installs, repairs and the deep scan each get their own script, and Maester is a README pointer (see Script layout). It also doubted that CIS Stand-alone v5.0.0, the 26H2 baseline and Administrator protection’s general availability exist. All three are confirmed in Sources.

## False positives and false negatives

False “OK” results are the bigger risk, because they teach the reader to trust a gap. Most come from treating a missing registry value as the safe default.

**False negatives (says fine, isn’t)**

- **Absent value read as OK.** SmartScreen, driver blocklist and Store updates all report OK when the value is missing. Fix: confidence `default-assumed`, shown in the report.
- **A compromised host can lie.** Malware with admin can set any registry value or hook any cmdlet. Fix: say it in the header; cross-check where cheap (HVCI from running services, LSA from the boot event, Defender from both Get-MpComputerStatus and Security Center).
- **Policy hides the real state.** Group Policy or MDM settings override local ones. Fix: read policy paths first and report the source (`policy`, `local`, `default`).
- **Vulnerability scan blind spots.** Only winget-known, outdated apps; NVD entries still awaiting analysis have no CPE data; apps outside winget (portable tools, browser extensions, drivers, firmware) are invisible. Fix: report coverage, for example “checked 18 of 140 installed apps”.
- **Name-based remote tool detection** misses portable installs and renamed binaries.
- **Edition and version drift.** Registry locations change between 23H2, 24H2, 25H2 and 26H2. Fix: catalogue `editions` and `minBuild` fields, and test fixtures per version.

**False positives (says broken, isn’t)**

- **Developer laptops** have extra root certificates, listening ports, unsigned startup items and scheduled tasks. Fix: an allowlist file (`winhealth.allow.psd1`) keyed by check id and item, with a required reason, shown in the report as “accepted”.
- **LSA protection Warn** on devices where it runs by default without RunAsPPL set.
- **ASR count** includes a server-only rule.
- **TPM “not ready”** on some firmware TPMs that report the initial values oddly. Fix: also use Get-Tpm when admin.
- **Remote tools** the user installed on purpose. The allowlist handles it.

## What a skeptical pro would criticize

A reviewer’s first question will be “why not use HardeningKitty, CIS-CAT Lite or Microsoft’s own tools?” The answer has to be in the README: WinHealth targets a personal standalone laptop, explains each finding in plain language, combines posture with patch and CVE status, and needs nothing installed. Other criticisms to expect:

- **“It’s a 1,700-line script with logic and data mixed.”** Answered by the catalogue split.
- **“Where’s the evidence?”** Answered by evidence and confidence on every row.
- **“Severity is arbitrary.”** Severity comes from the catalogue with a one-line rationale and baseline link, not from code.
- **“It’s never been run on real Windows.”** True today: v0.3.x has only parsed cleanly on Linux and passed mocked lookups. Needs real runs on Home and Pro, x64 and ARM64, 24H2 to 26H2, Windows PowerShell 5.1 and PowerShell 7, with the outputs kept as test fixtures.
- **“Unsigned, run with Bypass.”** Answered by signed releases and the admin-only install folder.
- **“It phones home.”** Only with `-VulnScan`, only to Microsoft and NIST, and the banner says so.
- **“Fix mode will brick someone’s laptop.”** Fix mode stays out of scope until the check side is solid; when it comes, backup-before-change like HardeningKitty, one change at a time, with undo.
- **“It overclaims.”** Never say “secure”. Say “N checks passed, M need attention, K couldn’t be checked”.

## Pairs with Maester

WinHealth checks the laptop; [Maester](https://maester.dev) checks the Microsoft 365 and Entra tenant behind it (conditional access, MFA policies, admin roles, Exchange and Intune settings), mapped to CIS and CISA baselines. Their settings barely overlap, so they complement each other.

| Where they meet | What it means for WinHealth |
| --- | --- |
| MFA | WinHealth can’t see MFA on the sign-in account. For a work or school Entra account, the report points to Maester for it. For a personal Microsoft account, Maester doesn’t apply. |
| Intune | If the laptop is managed, Maester checks the policy and WinHealth checks whether the device actually follows it. WinHealth already plans to report each setting’s source (policy, local, default), which makes the two line up. |
| Test layout | Maester is Pester tests plus an HTML report: the same shape the catalogue plan aims for. Borrow its one-test-per-control layout, its test-ID convention, and its report’s pass, fail and skipped summary with a link per control. |

Recommendation: Maester stays a separate tool, with a “Pairs with Maester” pointer in the README and no code dependency.

## Industry tools to review alongside

None of these replaces WinHealth for a personal laptop. Three are worth borrowing from, four are wrapped as opt-in (Autoruns and Sigcheck since 2026-12-18, Hayabusa and Loki-RS in the deep scan since 2026-12-20), two are better left as “run this too” pointers, and two are best ignored. The rule: WinHealth only wraps a tool that is free, adds something WinHealth can’t do cheaply itself, and is either Authenticode-signed or pinned by version and SHA-256 in a reviewed manifest and installed to an admin-only folder (amended 2026-12-20 for the deep scan, see [DEEPSCAN.md](DEEPSCAN.md)).

| Tool | What it is | Verdict | Why |
| --- | --- | --- | --- |
| [HardeningKitty](https://github.com/scipag/HardeningKitty) | PowerShell audit and hardening driven by CSV finding lists | Borrow | The checks-as-data model, severity per finding, and backup-before-fix are the template for the catalogue and a future Fix mode. Its lists are also a good cross-check of baseline values. |
| [Microsoft Security Compliance Toolkit](https://www.microsoft.com/en-us/download/details.aspx?id=55319) (baselines, Policy Analyzer, LGPO) | Microsoft’s official baselines as GPOs, plus tools to compare and apply them | Borrow | The baseline spreadsheets are the source of truth for the “MSB” column, so read values from them, not from memory. Policy Analyzer and LGPO change or compare whole policy sets, which is out of scope for a read-only tool. |
| [CIS-CAT Lite](https://www.cisecurity.org/cybersecurity-tools/cis-cat-lite) | CIS’s free assessor for a subset of benchmarks | Defer | The authoritative CIS score, but it scores hundreds of enterprise settings most home users can’t act on. README says: “For a full CIS score, run CIS-CAT Lite.” WinHealth cites CIS IDs only for checks it actually makes. |
| [PrivescCheck](https://github.com/itm4n/PrivescCheck) | PowerShell audit of local privilege-escalation paths | Borrow | Directly relevant to finding R1: it looks for writable PATH folders, writable service binaries, unquoted paths and AlwaysInstallElevated. Borrow its check logic for the “new checks” rows and for a self-test that WinHealth doesn’t create the same problems. Run it once against the laptop as part of the red-team. |
| [Seatbelt](https://github.com/GhostPack/Seatbelt) | C# host-survey tool used in red-team engagements | Ignore | Useful to pros, but it must be compiled from source and Defender flags it as a hacktool. Wrapping it would make WinHealth look like an attack tool. Use its check list as an idea source only. |
| [Autoruns](https://learn.microsoft.com/en-us/sysinternals/downloads/autoruns) (autorunsc) | Sysinternals’ complete autostart inventory with signature and VirusTotal checks | Wrap | The gold standard for persistence. Used by the separate deep-scan script, only when a Microsoft-signed autorunsc.exe is present. WinHealth.ps1’s built-in persistence checks stay the default. |
| [Sigcheck](https://learn.microsoft.com/en-us/sysinternals/downloads/sigcheck) | Sysinternals signature and certificate-store checker | Wrap | `sigcheck -tv` lists root certificates not in Microsoft’s trusted list, which is the root-certificate check done properly. Use it when present and signed; fall back to the built-in authroot comparison. |
| [osquery](https://osquery.io) | SQL interface to OS state, run as an agent across a fleet | Defer | Excellent for fleets and continuous monitoring, but a resident service is overkill for one laptop. WinHealth’s catalogue could later carry an osquery SQL equivalent per check for people who already run it. |
| [Hayabusa](https://github.com/Yamato-Security/hayabusa) | Fast Sigma-rule hunting over Windows event logs | Wrap (deep scan) | Changed from Defer on 2026-12-20. WinHealth.ps1 still doesn’t claim to answer “has something already happened?”; the separate deep scan does, as its event-history stage, with grouping and an allowlist to control noise. |
| [Chainsaw](https://github.com/WithSecureLabs/chainsaw) | Sigma and custom-rule hunting over event logs | Ignore | Overlaps Hayabusa; one event-log hunter is enough. |
| [Loki-RS](https://github.com/Neo23x0/Loki-RS) | Open-source YARA and IOC scanner for files and processes (beta) | Wrap (deep scan) | Added 2026-12-20 as the deep scan’s files-and-processes stage, chosen over THOR Lite because it is fully open source. Beta, so it runs last and is separately selectable. |

Two things follow for the spec: the baseline columns get filled from the Security Compliance Toolkit and CIS documents rather than memory, and PrivescCheck is run against the laptop before v0.4.0 ships as a check that the R1 fix holds.

## Script layout: one script per trust level

WinHealth is split into separate scripts by what each is allowed to do (decided 2026-12-18). The audit script never installs or changes anything, so anyone can read it and trust it. This settles the Fable objection that an audit tool which installs software changes its category.

| Script | What it may do | Runs as | When |
| --- | --- | --- | --- |
| WinHealth.ps1 | Read-only audit and report. Never installs or changes anything. | Non-elevated by default; a small elevated collector for admin-only reads (F1) | Every check |
| Install-WinHealthDeps.ps1 | One-time setup of optional helpers, with pinned versions and signature checks | Admin | Once, and when updating helpers |
| Repair-WinHealth.ps1 (later) | Opt-in fixes, each confirmed and reversible, working from a WinHealth report | Admin | After reading a report |
| Invoke-WinHealthDeepScan.ps1 (optional) | Compromise scan: Autoruns and Sigcheck (persistence, root certificates), Hayabusa (event logs), Loki-RS (files and processes). See [DEEPSCAN.md](DEEPSCAN.md). | Admin | When the main audit flags something, chained with `-DeepScan`, or on demand |

All four share the script-kit module for checks, report format and secrets, so splitting doesn’t duplicate code. WinHealth.ps1 has no dependencies and stays fast; it can mention the deep scan in its advice when it finds something. Maester stays a separate tool, with a README pointer only.

## Install-WinHealthDeps.ps1: dependency setup

`Install-WinHealthDeps.ps1` installs the optional helpers, verifies them and exits. It is its own script, so WinHealth.ps1 stays read-only, and it turns the R1 finding into a fix, because machine-scope installs land in Program Files, where only admins can write.

**What it can install**, each from a pinned source and verified after install:

| Dependency | Used for | Source | Verified by |
| --- | --- | --- | --- |
| Autoruns (autorunsc) | Persistence deep scan | winget `Microsoft.Sysinternals.Autoruns`, machine scope | Authenticode signer is Microsoft |
| Sigcheck | Root certificate check | winget `Microsoft.Sysinternals.Sigcheck` (id to confirm), machine scope | Authenticode signer is Microsoft |
| Bitwarden CLI | NVD key from Bitwarden | winget `Bitwarden.CLI` (standalone signed exe, not the npm package), machine scope | Authenticode signer is Bitwarden |
| Hayabusa (live-response zip) | Deep scan, event history | Pinned GitHub release, repo-pinned SHA-256, extracted to Program Files\\WinHealth\\tools | SHA-256 matches the manifest and upstream |
| Loki-RS | Deep scan, files and processes | Pinned GitHub release, repo-pinned SHA-256, extracted to Program Files\\WinHealth\\tools | SHA-256 matches the manifest and upstream |
| WinGet.Client module | Reliable outdated-app list for `-VulnScan` | PowerShell Gallery, pinned minimum version, AllUsers scope | Module signed by Microsoft |

Pester and PSScriptAnalyzer are developer dependencies for the repo, not runtime ones, so the install script leaves them out.

**Safeguards**

- **Opt-in and explicit.** Nothing is installed unless you run this script. It lists each package, version, source and scope, and asks per item. `Install-WinHealthDeps.ps1 -Only Autoruns,Sigcheck` limits the list. No `-Force` that skips the prompts in the first version.
- **Needs admin, by design.** Machine-scope installs go to Program Files. If not elevated, it says so and stops, rather than falling back to a user-writable install.
- **Pinned identity, not just name.** Exact winget ids with `--exact --source winget`, gallery modules by name plus publisher check. winget already checks the installer hash from its manifest; WinHealth then checks the Authenticode signer of the installed file and removes nothing, but refuses to use a binary whose signer doesn’t match.
- **Already present is fine.** If a dependency is installed and correctly signed, it is skipped. If found in a user-writable path (for example the npm `bw`), the report warns and suggests the signed install.
- **Logged and reversible.** Every install is written to the report’s side-effects list, with the exact uninstall command (`winget uninstall --id ...`).
- **No tools that look like attack kits.** Seatbelt, Chainsaw and osquery are never installed by WinHealth (see the tools section). Hayabusa and Loki-RS are installed only for the deep scan, from the pinned manifest (see [DEEPSCAN.md](DEEPSCAN.md)).

**Red-team of the install mode.** The main risk is supply chain: a poisoned winget manifest or gallery module. winget’s hash check plus the signer check after install narrows that, but winget’s hash only proves the download matches the community manifest; the signer check is what ties the files to the publisher. The second risk is surprise: a “read-only” tool that installs software. The separate mode, per-item prompt and side-effects list handle that.

**Tightened after the Fable review.** Resolve winget from the App Installer package folder under Program Files\\WindowsApps (admin-only), never from PATH, and launch with `-NoProfile`. Pin exact versions with `--version`, and refuse downgrades. Check the signer of every executable and DLL in the install folder, not only the main exe. Drop WinGet.Client from the install list; the script prints its install command instead, because it is only used in the non-elevated audit and should land in the real user’s profile.

## Check catalog and lifecycle

Every check is one entry in a data file, `catalog/checks.psd1`. Each entry carries its sources, its Windows build range and a review-by date. A monthly job flags entries whose sources changed or whose review date has passed, and a person decides what to change. Nothing in the catalog is edited automatically.

### Where it lives

Recommend: the **catalog lives with WinHealth** (in ps-scripts, under WinHealth/catalog), and the **engine lives in the kit**. The engine covers the loader, schema, lint rules, status evaluation and report. Checks version with the script that runs them, so a report always names the catalog it used. The engine is reused by other tools, such as the Teams readiness checker, which bring their own catalogs.

### Schema

| Field | Meaning |
| --- | --- |
| id | Stable dotted id (`defender.exclusions`). Never reused, even after deprecation. |
| title, category, severity | What the report shows. Severity is High, Medium or Low, set here and not in code. |
| rationale | One or two sentences: the attack it stops and why it matters on a personal laptop. |
| references | List of `{ source; id; version }`, for example CIS Windows 11 Stand-alone 5.0.0 18.7.9, Microsoft Security Baseline 26H2, ATT&CK T1562.001 (v17). At least one is required. |
| minBuild, maxBuild | Windows build range where the check applies (for example 26100 to none). |
| editions | Home, Pro, Enterprise, Education; others are Skipped with a reason. |
| evidence | What it reads: `registry`, `cmdlet`, `cim`, `event` or `function`, plus the exact path, name or query. |
| needsAdmin | True, false, or partial (runs, but reports Unknown for parts without admin). |
| logic | Expected values and states for each status: OK, Warn, Problem, Info, Unknown. Simple comparisons are data; anything harder names a function in the engine. |
| advice, undo | What to do, and how to reverse it. |
| sideEffects | What the read itself touches (for example “contacts the network” or “creates a Defender detection record”). Empty for nearly all checks. |
| lastReviewed, reviewBy | Dates. reviewBy defaults to six months after lastReviewed. |
| deprecated | Empty, or `{ since; reason; replacedBy }`. Deprecated checks still load, show as Skipped with the reason, and are removed two catalog versions later. |

Example entry:

```powershell
@{
    id = 'hardening.sudo'; title = 'Sudo for Windows'; category = 'Advanced security'; severity = 'Medium'
    rationale = 'Inline sudo runs elevated commands in the same console, weakening the UAC boundary.'
    references = @(@{ source = 'MITRE ATT&CK'; id = 'T1548.002'; version = '17' })
    minBuild = 26100; maxBuild = $null; editions = 'Home', 'Pro', 'Enterprise', 'Education'
    evidence = @{ type = 'registry'; path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo'; name = 'Enabled' }
    needsAdmin = $false
    logic = @{ OK = @(0, $null); Info = @(1, 2); Warn = @(3) }
    advice = 'Settings > System > For developers > Enable sudo: Off, or "In a new window".'; undo = 'Same setting.'
    sideEffects = @(); lastReviewed = '2026-12-18'; reviewBy = '2027-06-18'; deprecated = $null
}
```

The values in the example are illustrative and must be confirmed on a real 25H2 machine.

### Keeping it current

- **Sources watched**, each recorded with the version or date last seen:
  - Microsoft Security Baselines blog and the Security Compliance Toolkit.
  - CIS Windows 11 Stand-alone benchmark releases.
  - Windows release health, the Windows message center and the Windows 11 lifecycle page.
  - MSRC monthly security updates (CVRF).
  - Defender security intelligence and platform update notes.
  - MITRE ATT&CK releases.
- **Monthly job**, a scheduled GitHub Action that can share the repo-audit runner, does three things:
  - Fetches those sources and compares them with the versions recorded in the catalog.
  - Lists checks past their reviewBy date.
  - Lists Windows versions that went out of support, and checks whose maxBuild is below the newest release.

  It opens one GitHub issue with the list. It never edits the catalog. Fetched pages are untrusted input, so the job only compares and reports.
- **Quarterly human review** works through that issue. For each flagged check, the reviewer reads the source document, updates the entry, bumps lastReviewed, and records the change.
- **Changelog.** `catalog/CHANGELOG.md` lists each catalog version with added, changed and deprecated checks and baseline version bumps. The catalog version is printed in every report.

### Tests

- **A Pester fixture for every check.** Each status branch (OK, Warn, Problem, Unknown, Skipped) has a fixture. Fixtures come from real-Windows runs wherever possible, because past mocks were looser than the real tools (a kit lesson).
- **Catalog lint in CI**, as PSScriptAnalyzer-style rules in the kit. It checks that:
  - The schema is valid and every id is unique.
  - No deprecated id has been reused.
  - Every check has a reference with a version and a fixture.
  - minBuild is at or below maxBuild.
  - Named functions exist.
  - No reviewBy date is in the past (a warning, not a failure, so CI doesn’t block urgent fixes).
- **Report check.** Each release runs the whole catalog against the stored fixtures and compares the JSON report with the previous release, so an unintended status change shows up in review.

**Red-team.** The risky shortcut is letting the monthly job “fix” checks from scraped pages: that would turn a blog edit into a change on every laptop. Only people change the catalog, through reviewed pull requests. The second risk is false confidence from dates. A recent lastReviewed means someone looked, not that the check is right, so fixtures from real machines matter more than the review date.

## Proposed build order

Trust fixes ship first, as v0.4.0, before any new check, so new checks land on a tool a pro would already run.

1. **v0.4.0, trust.** Run on real Windows first (Home or Pro, standard user and a separate admin, including the first week of a month), then fix R1 to R4, R9, F1 to F4 and an Unknown status; `#Requires -Version 5.1` and the project header; report schema `winhealth.report/2` with evidence, confidence, severity and baselines fields.
2. **v0.5.0, catalogue.** Move the existing \~30 checks into `checks.psd1` with baseline mappings confirmed against CIS v5.0.0 and the 26H2 Microsoft baseline. Fix the eleven “Fix” rows from section 3. Allowlist file.
3. **Second real-Windows run.** The maintainer runs it on a real laptop (normal and admin); outputs become Pester fixtures.
4. **v0.6.0, next-round checks.** Persistence, network, Defender exclusions and detections, Secure Boot 2023 certificates, Administrator protection.
5. **v0.7.0, distribution.** Install-WinHealthDeps.ps1. Move into ps-scripts with Pester and PSScriptAnalyzer in CI, signed release, SHA-256, README with scope, limits and comparisons.
6. **Later rounds,** then `-Compare`, then Fix mode.

## Open decisions

Each has a recommendation; the build can start on the recommended answers.

1. **Trust fixes before new checks?** Recommend yes: v0.4.0 is trust only.
2. **Elevated phase: refuse `-VulnScan` when elevated, or re-launch a non-elevated child for it?** Recommend refuse with a clear message in v0.4.0; the re-launch is fiddlier and can come later.
3. **Code signing: pay for signing (for example Microsoft’s cloud Trusted Signing service, a monthly fee; check current name and price) or publish SHA-256 hashes and signed git tags only?** Recommend hashes and signed tags first; signing when others start using it.
4. **Default report folder: move to %LOCALAPPDATA%\\WinHealth?** Recommend yes, with `-OutDir` still available.
5. **Catalogue format: PowerShell data file (.psd1) or CSV like HardeningKitty?** Recommend .psd1, because it holds nested baseline lists and is safe to load with Import-PowerShellDataFile.
6. **Optional Autoruns import?** Decided 2026-12-18: yes, in a separate persistence deep-scan script, not in WinHealth.ps1. Extended 2026-12-20: the deep scan also runs Hayabusa and Loki-RS and chains with WinHealth; its own spec and open decisions are in [DEEPSCAN.md](DEEPSCAN.md).
7. **Where WinHealth lives long term: ps-scripts (folding in Test-WindowsSecurityHealth and Test-WindowsUpdateHealth) or its own repo?** Recommend ps-scripts, as the script-kit audit already suggested.
8. **Severity for root certificate and listening-port findings: Warn or Info by default?** Recommend Warn with the allowlist, so dev tools can be accepted once.
9. **Dependency install: separate, or in the same run as the checks?** Decided 2026-12-18: a separate script, Install-WinHealthDeps.ps1, so a check run never installs anything. Still to confirm the list: Autoruns, Sigcheck and Bitwarden CLI.
10. **Keep the dependency install, the Autoruns and Sigcheck wrappers and Maester, or cut them as the Fable reviewer suggested?** Decided 2026-12-18: keep them, each as its own script by trust level (see Script layout), with Maester as a README pointer only.

## Sources

- [Windows Secure Boot certificate expiration and CA updates](https://support.microsoft.com/help/5062710) (Microsoft)
- [Administrator protection](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/administrator-protection) (Microsoft Learn)
- [Windows 11 version 26H2 security baseline](https://techcommunity.microsoft.com/blog/microsoft-security-baselines/windows-11-version-26h2-security-baseline/4560382) (Microsoft)
- [CIS Microsoft Windows 11 Stand-alone v5.0.0 audit](https://www.tenable.com/audits/CIS_Microsoft_Windows_11_Stand-alone_v5.0.0_BL) (Tenable listing)
- [Windows LAPS FAQ](https://learn.microsoft.com/en-us/windows-server/identity/laps/laps-faq) (Microsoft Learn)
- [PowerShell 2.0 removal from Windows](https://support.microsoft.com/help/5065506) (Microsoft)
