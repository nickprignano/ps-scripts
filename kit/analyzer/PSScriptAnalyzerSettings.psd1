# Research project, use at your own risk, no warranty.
# Analyzer settings for the kit and any script built from it. Run from the repo root (build.ps1 does).
@{
    # ParseError is its own severity: without it a script that doesn't parse passes the analyzer
    # (avd-landing-zone settings).
    Severity            = @('Error', 'Warning', 'ParseError')
    CustomRulePath      = @('kit/analyzer/KitRules.psm1')
    IncludeDefaultRules = $true
    ExcludeRules        = @(
        # Console tools: colored Write-Host output is intended.
        'PSAvoidUsingWriteHost'
    )
}
