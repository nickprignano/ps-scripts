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
    It 'sends the secret to az on stdin only' {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-Az {
            $script:calls.Add([pscustomobject]@{ Args = $ArgumentList -join ' '; Input = $InputText })
            $out = if ($ArgumentList -contains 'list') { '' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $uri = Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -SecretValue 'SECRET-PAT'
        $uri | Should -Be 'https://kv.vault.azure.net/secrets/pat'
        @($script:calls | Where-Object { $_.Args -match 'SECRET-PAT' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_.Input -eq 'SECRET-PAT' -and $_.Args -match '--file /dev/stdin' }).Count | Should -Be 1
    }
    It 'does not overwrite a secret already in Key Vault unless -Force is set' {
        Mock Invoke-Az {
            $out = if ($ArgumentList -contains 'list') { 'https://kv.vault.azure.net/secrets/pat/1' } else { 'id' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $out; StdErr = '' }
        }
        $uri = Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -SecretValue 'SECRET-PAT'
        $uri | Should -Be 'https://kv.vault.azure.net/secrets/pat'
        Should -Invoke Invoke-Az -ParameterFilter { $ArgumentList -contains 'set' } -Times 0 -Exactly

        $uri2 = Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -SecretValue 'NEW-SECRET' -Force
        $uri2 | Should -Be 'https://kv.vault.azure.net/secrets/pat'
        Should -Invoke Invoke-Az -ParameterFilter { $ArgumentList -contains 'set' } -Times 1 -Exactly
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
        $script:params.parameters.githubPatKeyVaultSecretUri.value | Should -Be 'https://kv/s'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'authMode'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'githubPat'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'runnerImage'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'maxExecutions'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'replicaTimeoutSeconds'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'noDefaultLabels'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'tags'
    }
    It 'deploys GitHubApp parameters without PAT parameters when -AuthMode GitHubApp' {
        $script:params = $null
        Mock Invoke-Az {
            $file = ($ArgumentList | Where-Object { $_ -like '@*' }).Substring(1)
            $script:params = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Publish-AzureRunnerJob -ResourceGroup 'rg' -Template 'main.bicep' -Owner 'o' -Repos @('repo-a') `
            -SecretUri 'https://kv.vault.azure.net/secrets/app-key' -Vault 'kv' -Prefix 'gh-runner' `
            -AuthMode GitHubApp -AppId '12345' -InstallationId '67890'
        $script:params.parameters.authMode.value | Should -Be 'githubApp'
        $script:params.parameters.githubAppId.value | Should -Be '12345'
        $script:params.parameters.githubAppInstallationId.value | Should -Be '67890'
        $script:params.parameters.githubAppKeyKeyVaultSecretUri.value | Should -Be 'https://kv.vault.azure.net/secrets/app-key'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'githubPatKeyVaultSecretUri'
        $script:params.parameters.PSObject.Properties.Name | Should -Not -Contain 'githubPat'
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
        $null = Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -SecretValue 'SECRET-PAT' -Tag @{ standing = 'true'; env = 'ops' }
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
        $null = Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName 'pat' -SecretValue 'SECRET-PAT'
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
    It 'rejects invalid secret names containing JMESPath injection characters or >127 chars' {
        { Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName "pat' || '1" -SecretValue 's' } | Should -Throw '*does not match the*pattern*'
        { Publish-AzureRunnerSecret -ResourceGroup 'rg' -Location 'centralus' -Vault 'kv' -SecretName ('a' * 128) -SecretValue 's' } | Should -Throw '*does not match the*pattern*'
    }
}

Describe 'GitHub App helpers' {
    BeforeAll {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        try {
            $script:pkcs8Pem = $rsa.ExportPkcs8PrivateKeyPem()
            $script:pkcs1Pem = $rsa.ExportRSAPrivateKeyPem()
            $script:pubPem = $rsa.ExportSubjectPublicKeyInfoPem()
        } finally {
            $rsa.Dispose()
        }
    }
    It 'encodes bytes as unpadded base64url' {
        ConvertTo-Base64Url -Bytes ([byte[]]@(0xFB, 0xFF, 0xFE)) | Should -Be '-__-'
    }
    It 'normalizes PKCS#1 and PKCS#8 PEM keys and strips UTF-8 BOM and CRLF' {
        $withBom = ([char]0xFEFF) + $script:pkcs1Pem.Replace("`n", "`r`n")
        $out1 = Format-PemPrivateKey -PemText $withBom
        $out1 | Should -Not -Match "`r"
        $out1.StartsWith([char]0xFEFF) | Should -BeFalse
        $out1 | Should -Match '^-----BEGIN RSA PRIVATE KEY-----\n'
        $out8 = Format-PemPrivateKey -PemText $script:pkcs8Pem
        $out8 | Should -Match '^-----BEGIN PRIVATE KEY-----\n'
    }
    It 'rejects invalid PEM formats (<case>)' -ForEach @(
        @{ case = 'empty'; pem = '' }
        @{ case = 'single-line escaped'; pem = '-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----' }
        @{ case = 'encrypted'; pem = "-----BEGIN ENCRYPTED PRIVATE KEY-----`nabc`n-----END ENCRYPTED PRIVATE KEY-----" }
        @{ case = 'EC key'; pem = "-----BEGIN EC PRIVATE KEY-----`nabc`n-----END EC PRIVATE KEY-----" }
        @{ case = 'public key'; pem = "-----BEGIN PUBLIC KEY-----`nabc`n-----END PUBLIC KEY-----" }
        @{ case = 'mismatched markers'; pem = "-----BEGIN RSA PRIVATE KEY-----`nabc`n-----END PRIVATE KEY-----" }
    ) {
        { Format-PemPrivateKey -PemText $pem } | Should -Throw
    }
    It 'mints a valid RS256 JWT verifiable with the public key' {
        $jwt = New-GitHubAppJwt -AppId '123456' -PrivateKeyPem $script:pkcs8Pem -NowUnixSeconds 1700000000
        $parts = $jwt -split '\.'
        $parts.Count | Should -Be 3
        $decode = {
            param([string] $b64url)
            $s = $b64url.Replace('-', '+').Replace('_', '/')
            while (($s.Length % 4) -ne 0) { $s += '=' }
            [Convert]::FromBase64String($s)
        }
        $hdr = ([Text.Encoding]::UTF8.GetString((& $decode $parts[0])) | ConvertFrom-Json)
        $pay = ([Text.Encoding]::UTF8.GetString((& $decode $parts[1])) | ConvertFrom-Json)
        $hdr.alg | Should -Be 'RS256'
        $hdr.typ | Should -Be 'JWT'
        $pay.iss | Should -Be '123456'
        $pay.iat | Should -Be 1699999970
        $pay.exp | Should -Be 1700000120

        $rsa = [System.Security.Cryptography.RSA]::Create()
        try {
            $rsa.ImportFromPem($script:pubPem)
            $sigBytes = & $decode $parts[2]
            $msgBytes = [Text.Encoding]::ASCII.GetBytes("$($parts[0]).$($parts[1])")
            $rsa.VerifyData($msgBytes, $sigBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -BeTrue
        } finally {
            $rsa.Dispose()
        }
    }
    It 'rejects invalid numeric AppId and InstallationId values' {
        { New-GitHubAppJwt -AppId '0' -PrivateKeyPem $script:pkcs8Pem } | Should -Throw
        { New-GitHubAppJwt -AppId 'abc' -PrivateKeyPem $script:pkcs8Pem } | Should -Throw
        { Get-GitHubAppInstallationToken -AppId '123' -InstallationId '0' -PrivateKeyPem $script:pkcs8Pem } | Should -Throw
    }
    It 'exchanges a JWT for an attenuated installation token and omits repositories when absent' {
        $script:seenBody = $null
        $script:seenMethod = $null
        $script:seenPath = $null
        Mock Invoke-GitHubApi {
            $script:seenMethod = $Method
            $script:seenPath = $Path
            $script:seenBody = $Body
            [pscustomobject]@{ token = 'ghs_test_token' }
        }
        $t1 = Get-GitHubAppInstallationToken -AppId '123' -InstallationId '456' -PrivateKeyPem $script:pkcs8Pem -Permissions @{ metadata = 'read'; contents = 'read' }
        $t1 | Should -Be 'ghs_test_token'
        $script:seenMethod | Should -Be 'POST'
        $script:seenPath | Should -Be 'app/installations/456/access_tokens'
        $b1 = $script:seenBody | ConvertFrom-Json
        $b1.permissions.metadata | Should -Be 'read'
        $b1.permissions.contents | Should -Be 'read'
        $b1.PSObject.Properties.Name | Should -Not -Contain 'repositories'

        $null = Get-GitHubAppInstallationToken -AppId '123' -InstallationId '456' -PrivateKeyPem $script:pkcs8Pem `
            -Permissions @{ administration = 'write' } -Repositories @('demo-repo')
        $script:seenBody | Should -Match '"repositories":\["demo-repo"\]'
        $b2 = $script:seenBody | ConvertFrom-Json
        @($b2.repositories) | Should -Be @('demo-repo')
        $b2.permissions.administration | Should -Be 'write'
    }
    It 'refuses to mint an unscoped administration token without Repositories' {
        { Get-GitHubAppInstallationToken -AppId '123' -InstallationId '456' -PrivateKeyPem $script:pkcs8Pem -Permissions @{ administration = 'write' } } | Should -Throw '*unscoped*administration*'
    }
    It 'throws when installation token exchange returns no token' {
        Mock Invoke-GitHubApi { [pscustomobject]@{} }
        { Get-GitHubAppInstallationToken -AppId '123' -InstallationId '456' -PrivateKeyPem $script:pkcs8Pem } | Should -Throw '*returned no token*'
    }
    It 'unwraps installation/repositories envelope, paginates, and filters by owner case-insensitively' {
        Mock Invoke-GitHubApi {
            if ($Path -match 'page=1$') {
                $repos = @(1..99 | ForEach-Object { [pscustomobject]@{ name = "r$_"; owner = [pscustomobject]@{ login = 'Contoso' } } })
                $repos += [pscustomobject]@{ name = 'other'; owner = [pscustomobject]@{ login = 'someone-else' } }
                [pscustomobject]@{ total_count = 101; repositories = $repos }
            } else {
                [pscustomobject]@{ total_count = 101; repositories = @([pscustomobject]@{ name = 'r100'; owner = [pscustomobject]@{ login = 'contoso' } }) }
            }
        }
        $res = @(Get-OwnerRepository -Owner 'CONTOSO' -Token 'ghs_tok' -AuthMode GitHubApp)
        $res.Count | Should -Be 100
        $res.name | Should -Not -Contain 'other'
        $res.name | Should -Contain 'r100'
        Should -Invoke Invoke-GitHubApi -Times 2 -Exactly
        Should -Invoke Invoke-GitHubApi -ParameterFilter { $Path -eq 'installation/repositories?per_page=100&page=2' -and $Token -eq 'ghs_tok' } -Times 1 -Exactly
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
