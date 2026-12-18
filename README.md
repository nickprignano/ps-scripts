# Vibecoded PowerShell Tools Collection

A curated collection of PowerShell utilities for Windows power users and system administrators, co-authored in collaboration with AI assistants.

Research project, use at your own risk, no warranty.

## Script kit

New scripts start from the [script kit](kit/README.md): a shared module, two templates, and custom
analyzer rules that turn past mistakes into build failures. Read [CONVENTIONS.md](CONVENTIONS.md)
and [LESSONS.md](LESSONS.md) first, and run `./build.ps1` (PowerShell 7) before committing.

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
