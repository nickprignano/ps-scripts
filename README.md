# Vibecoded PowerShell Tools Collection

A curated collection of PowerShell utilities for Windows power users and system administrators, co-authored in collaboration with AI assistants.

Research project, use at your own risk, no warranty.

## Script kit

New scripts start from the [script kit](kit/README.md): a shared module, two templates, and custom
analyzer rules that turn past mistakes into build failures. Read [CONVENTIONS.md](CONVENTIONS.md)
and [LESSONS.md](LESSONS.md) first, and run `./build.ps1` (PowerShell 7) before committing.

## GitHub runners

[`github/Register-RepoRunner.ps1`](github/Register-RepoRunner.ps1) gives each private repository
that asks for a self-hosted runner its own runner: a systemd service on this machine (WSL or Linux),
or an Azure Container Apps job from avd-ops'
[github-private-runner template](https://github.com/avd-ops/avd-ops/tree/main/templates/github-private-runner).
Public repositories never get one. A plain run only shows the plan; `-Apply` makes the changes one at
a time. Run `Get-Help ./github/Register-RepoRunner.ps1 -Full` for details.

---

## ⚡ Prerequisites & Setup

### System Requirements
* **PowerShell Version**: PowerShell 5.1 or PowerShell 7+
* **Active Directory Module**: Required for `Export-ADUsers.ps1` (part of RSAT).
* **Administrator Rights**: Required for `AutoUpdate-NvidiaStudioDriver.ps1` to inspect hardware drivers and execute silent driver installations.

### Execution Policy
To allow local script execution, open PowerShell as an Administrator and run:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
