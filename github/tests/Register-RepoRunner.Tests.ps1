#Requires -Version 7.4
# Research project, use at your own risk, no warranty.
# Offline tests for Register-RepoRunner.ps1: decisions, the public-repo guard, and that secrets never
# reach a command line.

BeforeAll {
    $root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
    Import-Module (Join-Path (Join-Path (Join-Path $root 'kit') 'ScriptKit') 'ScriptKit.psd1') -Force
    . (Join-Path (Join-Path $root 'github') 'Register-RepoRunner.ps1')
}

Describe 'Test-WorkflowWantsSelfHosted' {
    It 'finds <case>' -ForEach @(
        @{ case = 'a runs-on list'; text = "jobs:`n  a:`n    runs-on: [self-hosted, linux]" }
        @{ case = 'a block list'; text = "    runs-on:`n      - self-hosted`n      - linux" }
        @{ case = 'an expression default'; text = "    runs-on: `${{ fromJSON(vars.RUNS_ON || '[""self-hosted"",""linux""]') }}" }
    ) {
        Test-WorkflowWantsSelfHosted -Text $text | Should -BeTrue
    }
    It 'ignores hosted runners and comments' {
        Test-WorkflowWantsSelfHosted -Text "    runs-on: ubuntu-latest # not self-hosted`n# self-hosted later" | Should -BeFalse
    }
}

Describe 'Get-RunnerJobName' {
    It 'matches the avd-ops template naming for <repo>' -ForEach @(
        @{ repo = 'repo-audit'; expected = 'gh-runner-repo-audit' }
        @{ repo = 'My_Repo.Name'; expected = 'gh-runner-my-repo-name' }
        @{ repo = 'a-very-long-repository-name-indeed'; expected = 'gh-runner-a-very-long-repository' }
    ) {
        Get-RunnerJobName -Prefix 'gh-runner' -Repo $repo | Should -Be $expected
    }
}

Describe 'Get-RunnerPackageHash' {
    BeforeAll { $script:hash = 'a' * 64; $script:asset = 'actions-runner-linux-x64-2.338.0.tar.gz' }
    It 'uses the asset digest when GitHub gives one' {
        $release = [pscustomobject]@{ body = ''; assets = @([pscustomobject]@{ name = $asset; digest = "sha256:$hash" }) }
        Get-RunnerPackageHash -Release $release -AssetName $asset | Should -Be $hash
    }
    It 'falls back to the hash in the release notes, with or without the marker comment' {
        foreach ($body in "- $asset <!-- BEGIN SHA linux-x64 -->$hash<!-- END SHA linux-x64 -->", "- $asset $hash") {
            $release = [pscustomobject]@{ body = $body; assets = @([pscustomobject]@{ name = $asset }) }
            Get-RunnerPackageHash -Release $release -AssetName $asset | Should -Be $hash
        }
    }
    It 'returns nothing when no hash is published, so nothing unchecked is installed' {
        $release = [pscustomobject]@{ body = 'no hashes'; assets = @() }
        Get-RunnerPackageHash -Release $release -AssetName $asset | Should -BeNullOrEmpty
    }
}

Describe 'Get-RepoDecision' {
    It '<case>' -ForEach @(
        @{ case = 'removes a runner from a public repository'; private = $false; archived = $false; wants = $true; has = $true; all = $false; action = 'Remove' }
        @{ case = 'never registers a public repository, even with -IncludeAllPrivate'; private = $false; archived = $false; wants = $true; has = $false; all = $true; action = 'Skip' }
        @{ case = 'registers a private repository that asks for self-hosted'; private = $true; archived = $false; wants = $true; has = $false; all = $false; action = 'Register' }
        @{ case = 'keeps an existing runner'; private = $true; archived = $false; wants = $true; has = $true; all = $false; action = 'Keep' }
        @{ case = 'removes a runner from an archived repository'; private = $true; archived = $true; wants = $true; has = $true; all = $false; action = 'Remove' }
        @{ case = 'skips a private repository with no self-hosted workflow'; private = $true; archived = $false; wants = $false; has = $false; all = $false; action = 'Skip' }
        @{ case = 'registers every private repository with -IncludeAllPrivate'; private = $true; archived = $false; wants = $false; has = $false; all = $true; action = 'Register' }
    ) {
        $repo = [pscustomobject]@{ name = 'r'; private = $private; archived = $archived }
        (Get-RepoDecision -Repo $repo -WantsSelfHosted $wants -HasRunner $has -IncludeAllPrivate:$all).Action | Should -Be $action
    }
}

Describe 'Get-RunnerExtraLabel' {
    It 'drops the labels the runner adds itself' {
        @(Get-RunnerExtraLabel -Label 'self-hosted,Linux', 'X64', 'gpu, gpu') | Should -Be @('gpu')
    }
}

Describe 'Get-GitHubPaged' {
    It 'reads every page and stops at a short one' {
        Mock Invoke-GitHubApi {
            if ($Path -match 'page=1$') { 1..100 } else { 101..103 }
        }
        @(Get-GitHubPaged -Path 'user/repos?affiliation=owner' -Token 't').Count | Should -Be 103
        Should -Invoke Invoke-GitHubApi -Times 2 -Exactly
        Should -Invoke Invoke-GitHubApi -ParameterFilter { $Path -eq 'user/repos?affiliation=owner&per_page=100&page=2' } -Times 1 -Exactly
    }
}

Describe 'Test-RepoWantsSelfHosted' {
    It 'reads each workflow file' {
        Mock Invoke-GitHubApi { @([pscustomobject]@{ type = 'file'; name = 'ci.yml'; path = '.github/workflows/ci.yml' }) } -ParameterFilter { $Path -like '*/contents/.github/workflows' }
        Mock Invoke-GitHubApi { 'runs-on: [self-hosted, linux]' } -ParameterFilter { $Path -like '*/ci.yml' -and $Accept -eq 'application/vnd.github.raw' }
        Test-RepoWantsSelfHosted -Owner 'o' -Repo 'r' -Token 't' | Should -BeTrue
    }
    It 'treats a repository without workflows as not needing a runner' {
        Mock Invoke-GitHubApi {
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Not Found', [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound))
        }
        Test-RepoWantsSelfHosted -Owner 'o' -Repo 'r' -Token 't' | Should -BeFalse
    }
    It 'fails on other errors instead of guessing' {
        Mock Invoke-GitHubApi {
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden))
        }
        { Test-RepoWantsSelfHosted -Owner 'o' -Repo 'r' -Token 't' } | Should -Throw
    }
}

Describe 'Invoke-RunnerTool' {
    It 'passes the registration token in the environment, not on the command line, and clears it after' {
        $fake = Join-Path $TestDrive 'fake.ps1'
        Set-Content -LiteralPath $fake -Value 'Write-Output ("args=" + ($args -join " ")); Write-Output ("token=" + $env:ACTIONS_RUNNER_INPUT_TOKEN)'
        $shell = (Get-Process -Id $PID).Path
        $r = Invoke-RunnerTool -Directory $TestDrive -FilePath $shell -ArgumentList '-NoProfile', '-File', $fake, '--url', 'u' -RunnerToken 'REGTOKEN'
        $r.StdOut | Should -Match 'token=REGTOKEN'
        $r.StdOut | Should -Match 'args=--url u'
        ($r.StdOut -split "`n" | Where-Object { $_ -like 'args=*' }) | Should -Not -Match 'REGTOKEN'
        $env:ACTIONS_RUNNER_INPUT_TOKEN | Should -BeNullOrEmpty
    }
}

Describe 'Get-LocalRunnerState' {
    It 'lists only configured runners' {
        $null = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'o/configured'), (Join-Path $TestDrive 'o/extracted-only') -Force
        Set-Content -LiteralPath (Join-Path $TestDrive 'o/configured/.runner') -Value '{}'
        @(Get-LocalRunnerState -Root $TestDrive -Owner 'o') | Should -Be @('configured')
    }
}

Describe 'Azure target' {
    It 'sends the PAT to az on stdin only' {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-Az {
            $script:calls.Add([pscustomobject]@{ Args = $ArgumentList -join ' '; Input = $InputText })
            $out = if ($ArgumentList -contains 'list') { '' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $uri = Publish-AzurePatSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -Token 'SECRET-PAT'
        $uri | Should -Be 'https://kv.vault.azure.net/secrets/pat'
        @($script:calls | Where-Object { $_.Args -match 'SECRET-PAT' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_.Input -eq 'SECRET-PAT' -and $_.Args -match '--file /dev/stdin' }).Count | Should -Be 1
    }
    It 'does not overwrite a PAT already in Key Vault' {
        Mock Invoke-Az {
            $out = if ($ArgumentList -contains 'list') { 'https://kv.vault.azure.net/secrets/pat/1' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $null = Publish-AzurePatSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -Token 'SECRET-PAT'
        Should -Invoke Invoke-Az -ParameterFilter { $ArgumentList -contains 'set' } -Times 0 -Exactly
    }
    It 'deploys the template with the repository list as an array, even for one repository' {
        $script:params = $null
        Mock Invoke-Az {
            $file = ($ArgumentList | Where-Object { $_ -like '@*' }).Substring(1)
            $script:params = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Publish-AzureRunnerJob -ResourceGroup 'rg' -Template 'main.bicep' -Owner 'o' -Repos @('repo-audit') -SecretUri 'https://kv/s' -Vault 'kv' -Prefix 'gh-runner' -Label 'gpu'
        $script:params.parameters.githubRepos.value.GetType().IsArray | Should -BeTrue
        @($script:params.parameters.githubRepos.value) | Should -Be @('repo-audit')
        $script:params.parameters.runnerLabels.value | Should -Be 'self-hosted,linux,x64,gpu'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'githubPat'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'runnerImage'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'maxExecutions'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'replicaTimeoutSeconds'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'noDefaultLabels'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'tags'
    }
    It 'forwards tags to resource group and Key Vault creation when specified' {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-Az {
            $script:calls.Add([pscustomobject]@{ Args = $ArgumentList -join ' '; Input = $InputText })
            if ($ArgumentList -contains 'show' -and $ArgumentList -contains 'keyvault') {
                return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'not found' }
            }
            $out = if ($ArgumentList -contains 'list') { '' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $null = Publish-AzurePatSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -Token 'SECRET-PAT' -Tag @{ standing = 'true'; env = 'ops' }
        @($script:calls | Where-Object { $_.Args -like 'group create *--tags env=ops standing=true*' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_.Args -like 'keyvault create *--tags env=ops standing=true*' }).Count | Should -Be 1
    }
    It 'omits --tags on resource group and Key Vault creation when not specified' {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-Az {
            $script:calls.Add([pscustomobject]@{ Args = $ArgumentList -join ' '; Input = $InputText })
            if ($ArgumentList -contains 'show' -and $ArgumentList -contains 'keyvault') {
                return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'not found' }
            }
            $out = if ($ArgumentList -contains 'list') { '' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $null = Publish-AzurePatSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -Token 'SECRET-PAT'
        @($script:calls | Where-Object { $_.Args -match '--tags' }).Count | Should -Be 0
    }
    It 'passes optional image, scaling, timeout, noDefaultLabels, and merged tags to the template' {
        $script:params = $null
        Mock Invoke-Az {
            $file = ($ArgumentList | Where-Object { $_ -like '@*' }).Substring(1)
            $script:params = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Publish-AzureRunnerJob -ResourceGroup 'rg' -Template 'main.bicep' -Owner 'o' -Repos @('repo-audit') `
            -SecretUri 'https://kv/s' -Vault 'kv' -Prefix 'gh-runner' -Label 'aca' `
            -RunnerImage 'ghcr.io/nickprignano/github-private-runner:latest' -MaxExecutions 4 -ReplicaTimeoutSeconds 7200 `
            -NoDefaultLabels -Tag @{ standing = 'true' }
        $script:params.parameters.runnerImage.value | Should -Be 'ghcr.io/nickprignano/github-private-runner:latest'
        $script:params.parameters.maxExecutions.value | Should -Be 4
        $script:params.parameters.replicaTimeoutSeconds.value | Should -Be 7200
        $script:params.parameters.noDefaultLabels.value | Should -BeTrue
        $script:params.parameters.tags.value.purpose | Should -Be 'avd-ops-private-runner'
        $script:params.parameters.tags.value.'managed-by' | Should -Be 'bicep'
        $script:params.parameters.tags.value.standing | Should -Be 'true'
    }
}

Describe 'Get-GitHubToken' {
    It 'reads the gh login token into memory and warns that it is broad' {
        Mock Get-Command { [pscustomobject]@{ Name = 'gh' } } -ParameterFilter { $Name -eq 'gh' }
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 0; StdOut = "gho_example`n"; StdErr = '' } }
        $token = Get-GitHubToken -Source GhCli -Item 'unused' -WarningVariable warn -WarningAction SilentlyContinue
        $token | Should -Be 'gho_example'
        ($warn -join ' ') | Should -Match 'does not expire'
        Should -Invoke Invoke-Gh -ParameterFilter { ($ArgumentList -join ' ') -eq 'auth token' } -Times 1 -Exactly
    }
    It 'falls through to the next source when gh is not logged in' {
        Mock Get-Command { [pscustomobject]@{ Name = 'gh' } } -ParameterFilter { $Name -eq 'gh' }
        Mock Invoke-Gh { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'not logged in' } }
        Mock Get-KitSecret { 'from-prompt' }
        Get-GitHubToken -Source GhCli, Prompt -Item 'x' -WarningAction SilentlyContinue | Should -Be 'from-prompt'
    }
    It 'fails when no source has a token' {
        Mock Get-KitSecret { $null }
        { Get-GitHubToken -Source Bitwarden -Item 'x' } | Should -Throw '*No GitHub token*'
    }
}
