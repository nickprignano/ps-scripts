#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
# Each custom rule must catch its mistake and stay quiet on the fix. A rule that never fires here
# would let its lesson come back.

BeforeAll {
    $script:RepoRoot = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
    $script:Rules = Join-Path (Join-Path (Join-Path $script:RepoRoot 'kit') 'analyzer') 'KitRules.psm1'
    $script:Header = "#Requires -Version 5.1`n# Research project, use at your own risk, no warranty.`n"

    function Get-KitFinding {
        param([string] $Code, [string] $Rule, [string] $Name = 'probe.ps1')
        $path = Join-Path $TestDrive $Name
        [IO.File]::WriteAllText($path, $Code)
        @(Invoke-ScriptAnalyzer -Path $path -CustomRulePath $script:Rules | Where-Object RuleName -eq $Rule)
    }
}

Describe 'KitUtf8BomWrite (L-005)' {
    It 'flags <Code>' -ForEach @(
        @{ Code = 'Set-Content -Path a.json -Value $x -Encoding UTF8' }
        @{ Code = '$x | Out-File a.txt -Encoding utf8' }
        @{ Code = "Add-Content a.txt 'x' -Encoding 'UTF8'" }
    ) {
        @(Get-KitFinding -Code ($script:Header + $Code) -Rule 'KitUtf8BomWrite').Count | Should -Be 1
    }
    It 'allows other encodings and the kit writer' {
        @(Get-KitFinding -Code ($script:Header + "Set-Content a.txt 'x' -Encoding ASCII`nWrite-KitUtf8File -Path a -Value b") -Rule 'KitUtf8BomWrite').Count | Should -Be 0
    }
}

Describe 'KitGhInlineBody (L-003)' {
    It 'flags gh pr create --body' {
        @(Get-KitFinding -Code ($script:Header + 'gh pr create --title t --body "uses `code`"') -Rule 'KitGhInlineBody').Count | Should -Be 1
    }
    It 'allows --body-file' {
        @(Get-KitFinding -Code ($script:Header + 'gh pr create --title t --body-file body.md') -Rule 'KitGhInlineBody').Count | Should -Be 0
    }
}

Describe 'KitBwTemplateItem (L-006)' {
    It 'flags bw get template item' {
        @(Get-KitFinding -Code ($script:Header + '$item = bw get template item | ConvertFrom-Json') -Rule 'KitBwTemplateItem').Count | Should -Be 1
    }
    It 'allows other bw calls' {
        @(Get-KitFinding -Code ($script:Header + 'bw get password "NVD API Key"') -Rule 'KitBwTemplateItem').Count | Should -Be 0
    }
}

Describe 'KitReturnCommaArray (L-001)' {
    It 'flags return , $array' {
        @(Get-KitFinding -Code ($script:Header + 'function f { $a = 1,2; return , $a }') -Rule 'KitReturnCommaArray').Count | Should -Be 1
    }
    It 'allows a normal return' {
        @(Get-KitFinding -Code ($script:Header + 'function f { $a = 1,2; return $a }') -Rule 'KitReturnCommaArray').Count | Should -Be 0
    }
}

Describe 'KitRequiresVersion' {
    It 'flags a script without #Requires -Version' {
        @(Get-KitFinding -Code "# Research project, use at your own risk, no warranty.`n'hi'" -Rule 'KitRequiresVersion').Count | Should -Be 1
    }
    It 'accepts 5.1 and 7.4' {
        @(Get-KitFinding -Code "#Requires -Version 7.4`n'hi'" -Rule 'KitRequiresVersion').Count | Should -Be 0
        @(Get-KitFinding -Code "#Requires -Version 5.1`n'hi'" -Rule 'KitRequiresVersion').Count | Should -Be 0
    }
    It 'ignores modules' {
        @(Get-KitFinding -Code "function f { }" -Rule 'KitRequiresVersion' -Name 'probe.psm1').Count | Should -Be 0
    }
}

Describe 'KitHeader' {
    It 'flags a missing header' {
        @(Get-KitFinding -Code "#Requires -Version 5.1`n'hi'" -Rule 'KitHeader').Count | Should -Be 1
    }
    It 'names the old personal-project line when it finds it' {
        $f = Get-KitFinding -Code "#Requires -Version 5.1`n# Personal project, not for production use.`n'hi'" -Rule 'KitHeader'
        $f[0].Message | Should -Match 'old personal-project line'
    }
    It 'accepts the research-project header' {
        @(Get-KitFinding -Code ($script:Header + "'hi'") -Rule 'KitHeader').Count | Should -Be 0
    }
}

Describe 'The kit passes its own rules' {
    It '<File> has no findings' -ForEach @(
        @{ File = 'kit/ScriptKit/ScriptKit.psm1' }
        @{ File = 'kit/analyzer/KitRules.psm1' }
        @{ File = 'kit/templates/Invoke-CheckTemplate.ps1' }
        @{ File = 'kit/templates/Invoke-ScheduledJobTemplate.ps1' }
        @{ File = 'build.ps1' }
    ) {
        Push-Location $script:RepoRoot
        try {
            $settings = Join-Path (Join-Path 'kit' 'analyzer') 'PSScriptAnalyzerSettings.psd1'
            $findings = @(Invoke-ScriptAnalyzer -Path (Join-Path $script:RepoRoot $File) -Settings $settings)
            ($findings | ForEach-Object { "$($_.RuleName) line $($_.Line): $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
        } finally { Pop-Location }
    }
    It '<File> is Windows PowerShell 5.1 compatible' -ForEach @(
        @{ File = 'kit/ScriptKit/ScriptKit.psm1' }
        @{ File = 'kit/analyzer/KitRules.psm1' }
        @{ File = 'kit/templates/Invoke-CheckTemplate.ps1' }
        @{ File = 'kit/templates/Invoke-ScheduledJobTemplate.ps1' }
    ) {
        $settings = Join-Path (Join-Path (Join-Path $script:RepoRoot 'kit') 'analyzer') 'WindowsPowerShell51.psd1'
        $findings = @(Invoke-ScriptAnalyzer -Path (Join-Path $script:RepoRoot $File) -Settings $settings)
        ($findings | ForEach-Object { "$($_.RuleName) line $($_.Line): $($_.Message)" }) -join "`n" | Should -BeNullOrEmpty
    }
}
