# AGENTS.md

Before writing or changing any script in this repo:

1. Read [CONVENTIONS.md](CONVENTIONS.md) and [LESSONS.md](LESSONS.md).
2. Start new scripts from `kit/templates/` and use the `kit/ScriptKit` module rather than copying code.
3. Run `./build.ps1` (PowerShell 7) before committing. It lints with the kit's custom rules and runs Pester.
4. When something surprises you in a real run: fix it, add a guard (analyzer rule, test or kit function),
   then add or update the entry in LESSONS.md. A lesson without a guard isn't done.

Record build work in `docs/tracking/BUILD_LOG.md`, as the existing entries do.
