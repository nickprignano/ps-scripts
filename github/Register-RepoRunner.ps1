#Requires -Version 7.4
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    Gives each private repository that asks for a self-hosted runner its own runner, either on this
    machine (WSL or Linux) or as an Azure Container Apps job. Public repositories never get one.

.DESCRIPTION
    A personal GitHub account can only register self-hosted runners per repository. This script
    finds the repositories that need one and registers them, so you don't do it by hand.

    Default run: read-only. It lists the owner's repositories, decides for each one, prints the plan
    and writes a JSON and an HTML report. Nothing changes.

    -Apply: carries out the plan, asking before each change (-WhatIf shows it, -Confirm:$false skips
    the questions).

    A repository gets a runner when it is private, not archived, and one of its workflows mentions
    `self-hosted` (or -IncludeAllPrivate is set). Public repositories are always skipped: a pull
    request from anyone could run code on the runner. If a public repository still has a runner
    from this script, the plan removes it.

    Targets:
      Local  One persistent runner per repository under -RunnerRoot, each installed as a systemd
             service (svc.sh, needs sudo once per runner). The runner keeps its own credential after
             registration, so nothing needs a token at boot.
      Azure  One Azure Container Apps job per repository, deployed from avd-ops'
             templates/github-private-runner/main.bicep (-TemplatePath, a checkout of avd-ops).
             Ephemeral, $0 while idle. The PAT or GitHub App PEM private key lives in Key Vault
             and the jobs read it with their managed identity. Needs the Azure CLI, signed in
             (az login).

    Authentication (-AuthMode):
      Pat        (Default) Fine-grained GitHub PAT from Bitwarden (login item -TokenItem, password
                 field), GhCli (`gh auth token`, broader, read into memory only), or a hidden
                 prompt. Never from a parameter or an environment file.
                 Required repository permissions: Actions (read, required by the Azure KEDA
                 scaler), Administration (read and write), Contents (read, for workflow scanning),
                 and Metadata (read).
      GitHubApp  Private GitHub App ID (-AppId), Installation ID (-InstallationId), and raw
                 multiline UTF-8 RSA PEM private key from Bitwarden (Secure Note -AppKeyItem,
                 notes field), a local file (-AppKeyPath), or a prompt. Never pass PEM content on
                 the command line. Mints short-lived RS256 JWTs and attenuated installation tokens.
                 With -Target Azure, requires an avd-ops templates/github-private-runner/main.bicep
                 version that supports authMode=githubApp.

    Runner registration tokens are passed to config.sh through its ACTIONS_RUNNER_INPUT_TOKEN
    variable, never on a command line.

.PARAMETER Owner
    GitHub user or organization that owns the repositories.
.PARAMETER Target
    Local or Azure.
.PARAMETER Repository
    Only consider these repository names (repo names only, not owner/repo). Default: every
    repository of -Owner (or every repository in the GitHub App installation).
.PARAMETER IncludeAllPrivate
    Give every private, active repository a runner, even with no workflow that asks for one.
.PARAMETER Apply
    Carry out the plan, one confirmed change at a time.
.PARAMETER AuthMode
    Authentication mode: Pat (default) or GitHubApp.
.PARAMETER TokenSource
    Where the GitHub credential comes from, tried in order: Bitwarden, GhCli (gh auth token;
    Pat mode only), Prompt. Default: Bitwarden, then Prompt.
.PARAMETER TokenItem
    Bitwarden login item holding the GitHub PAT. Default 'GitHub Runner Admin PAT'.
.PARAMETER AppId
    GitHubApp mode: numeric GitHub App ID.
.PARAMETER InstallationId
    GitHubApp mode: numeric GitHub App Installation ID.
.PARAMETER AppKeyItem
    GitHubApp mode: Bitwarden Secure Note holding the raw multiline UTF-8 PEM private key.
    Default 'GitHub Runner App Private Key'.
.PARAMETER AppKeyPath
    GitHubApp mode: optional path to a local PEM private key file (warned if group/world-readable
    on Linux/macOS; delete temporary copies after uploading).
.PARAMETER RunnerRoot
    Local: where runners are installed. Default ~/actions-runners.
.PARAMETER RunnerVersion
    Local: runner version, e.g. 2.338.0. Default: the latest release.
.PARAMETER Label
    Extra labels. self-hosted, Linux and X64 are always there.
.PARAMETER ResourceGroup
    Azure: resource group for the jobs and the Key Vault. Default rg-github-runners.
.PARAMETER Location
    Azure: region. Default centralus.
.PARAMETER KeyVaultName
    Azure: Key Vault (RBAC model) in -ResourceGroup that holds the PAT or App PEM key. Created if missing.
.PARAMETER PatSecretName
    Azure: Key Vault secret name for the PAT. Default github-runner-pat.
.PARAMETER AppKeySecretName
    Azure: Key Vault secret name for the GitHub App PEM private key. Default github-runner-app-key.
.PARAMETER UpdateExisting
    Azure: redeploy existing jobs even when no new repository is being registered (for example,
    to switch auth mode or update template parameters).
.PARAMETER RotateSecret
    Azure: overwrite the existing Key Vault secret value instead of keeping the current version.
.PARAMETER TemplatePath
    Azure: path to avd-ops templates/github-private-runner/main.bicep.
.PARAMETER NamePrefix
    Azure: name prefix for the template's resources. Default gh-runner.
.PARAMETER RunnerImage
    Azure: container image for the runner job. Uses the template default when omitted.
.PARAMETER MaxExecutions
    Azure: maximum concurrent executions per job (1-10). Uses the template default when omitted.
.PARAMETER ReplicaTimeoutSeconds
    Azure: per-execution timeout in seconds (300-7200). Uses the template default when omitted.
.PARAMETER NoDefaultLabels
    Azure: tell the template to match only explicit -Label values (noDefaultLabels=true).
.PARAMETER Tag
    Azure: resource tags (e.g. @{ standing = 'true' }) applied to the resource group, Key Vault,
    and template resources.
.PARAMETER OutDir
    Where the report and run record go. Default ~/Documents/Register-RepoRunner (or ~/Register-RepoRunner).
.PARAMETER NoOpen
    Don't open the HTML report.
.PARAMETER KitPath
    Path to ScriptKit.psd1. Default: the copy in this repo, else an installed ScriptKit module.

.EXAMPLE
    ./Register-RepoRunner.ps1 -Owner nickprignano -Target Local
    Shows which private repositories need a local runner. Changes nothing.

.EXAMPLE
    ./Register-RepoRunner.ps1 -Owner nickprignano -Target Local -Repository repo-audit -Apply
    Registers a local runner for repo-audit and installs it as a service.

.EXAMPLE
    ./Register-RepoRunner.ps1 -Owner nickprignano -Target Azure -KeyVaultName kv-gh-runners -TemplatePath ~/src/avd-ops/templates/github-private-runner/main.bicep -Apply

.EXAMPLE
    ./Register-RepoRunner.ps1 -Owner contoso -Target Azure -AuthMode GitHubApp -AppId 123456 -InstallationId 78901234 -KeyVaultName kv-gh-runners -TemplatePath ~/src/avd-ops/templates/github-private-runner/main.bicep -Apply
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Owner,
    [ValidateSet('Local', 'Azure')][string] $Target,
    [string[]] $Repository,
    [switch] $IncludeAllPrivate,
    [switch] $Apply,
    [ValidateSet('Pat', 'GitHubApp')][string] $AuthMode = 'Pat',
    [ValidateSet('Bitwarden', 'GhCli', 'Prompt')][string[]] $TokenSource = @('Bitwarden', 'Prompt'),
    [string] $TokenItem = 'GitHub Runner Admin PAT',
    [ValidatePattern('^$|^[1-9]\d*$')][string] $AppId,
    [ValidatePattern('^$|^[1-9]\d*$')][string] $InstallationId,
    [string] $AppKeyItem = 'GitHub Runner App Private Key',
    [string] $AppKeyPath,
    [string] $RunnerRoot,
    [string] $RunnerVersion,
    [string[]] $Label = @(),
    [string] $ResourceGroup = 'rg-github-runners',
    [string] $Location = 'centralus',
    [string] $KeyVaultName,
    [ValidatePattern('^[a-zA-Z0-9-]{1,127}$')][string] $PatSecretName = 'github-runner-pat',
    [ValidatePattern('^[a-zA-Z0-9-]{1,127}$')][string] $AppKeySecretName = 'github-runner-app-key',
    [switch] $UpdateExisting,
    [switch] $RotateSecret,
    [string] $TemplatePath,
    [string] $NamePrefix = 'gh-runner',
    [string] $RunnerImage,
    [ValidateRange(1, 10)][int] $MaxExecutions,
    [ValidateRange(300, 7200)][int] $ReplicaTimeoutSeconds,
    [switch] $NoDefaultLabels,
    [hashtable] $Tag,
    [string] $OutDir,
    [switch] $NoOpen,
    [string] $KitPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptVersion = '0.1.0'

#region Pure helpers (tested in github/tests) ------------------------------------------------------

function Test-WorkflowWantsSelfHosted {
    # True when a workflow file mentions a self-hosted runner anywhere (runs-on lists, expressions,
    # variable defaults). Comment lines don't count.
    param([AllowEmptyString()][string] $Text)
    foreach ($line in ($Text -split "`n")) {
        $code = ($line -replace '(^|\s)#.*$', '')
        if ($code -match '(?i)self-hosted') { return $true }
    }
    return $false
}

function Get-RunnerJobName {
    # Must match avd-ops main.bicep: take('${namePrefix}-${replace(replace(toLower(repo),'_','-'),'.','-')}', 32)
    param([string] $Prefix, [string] $Repo)
    $name = '{0}-{1}' -f $Prefix, $Repo.ToLowerInvariant().Replace('_', '-').Replace('.', '-')
    if ($name.Length -gt 32) { $name = $name.Substring(0, 32) }
    return $name
}

function Get-RunnerPackageHash {
    # SHA-256 of the linux package from a GitHub release: the asset digest when GitHub gives one,
    # else the hash listed in the release notes.
    param([Parameter(Mandatory)] $Release, [Parameter(Mandatory)][string] $AssetName)
    $asset = @($Release.assets | Where-Object name -EQ $AssetName) | Select-Object -First 1
    if ($asset -and $asset.PSObject.Properties['digest'] -and [string]$asset.digest -match '^sha256:([0-9a-f]{64})$') {
        return $Matches[1]
    }
    $pattern = [regex]::Escape($AssetName) + '\s*(?:<!--\s*BEGIN SHA[^>]*-->)?\s*([0-9a-fA-F]{64})'
    $m = [regex]::Match([string]$Release.body, $pattern)
    if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
    return $null
}

function Get-RepoDecision {
    <#
        Decides what one repository needs. Returns Action:
          Keep      has a runner and should
          Register  needs a runner
          Remove    has a runner and must not (public, archived, or no longer asks for one)
          Skip      needs nothing
    #>
    param(
        [Parameter(Mandatory)] $Repo,            # GitHub repo object: name, private, archived
        [bool] $WantsSelfHosted,
        [bool] $HasRunner,
        [switch] $IncludeAllPrivate
    )
    $reason = $null
    if (-not $Repo.private) { $reason = 'public: never on a self-hosted runner' }
    elseif ($Repo.archived) { $reason = 'archived' }
    elseif (-not ($WantsSelfHosted -or $IncludeAllPrivate)) { $reason = 'no workflow asks for self-hosted' }

    if ($reason) {
        $action = if ($HasRunner) { 'Remove' } else { 'Skip' }
        return [pscustomobject]@{ Name = $Repo.name; Action = $action; Reason = $reason; Public = (-not $Repo.private) }
    }
    $action = if ($HasRunner) { 'Keep' } else { 'Register' }
    $why = if ($WantsSelfHosted) { 'private, a workflow asks for self-hosted' } else { 'private (-IncludeAllPrivate)' }
    return [pscustomobject]@{ Name = $Repo.name; Action = $action; Reason = $why; Public = $false }
}

function Get-RunnerExtraLabel {
    # The runner adds self-hosted, Linux and X64 itself; return only the others.
    param([string[]] $Label)
    @($Label | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and $_ -notin @('self-hosted', 'linux', 'x64') } | Select-Object -Unique)
}

function ConvertTo-Base64Url {
    param([Parameter(Mandatory)][byte[]] $Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Format-PemPrivateKey {
    # Validates and normalizes a raw multiline UTF-8 RSA PEM private key (PKCS#1 or PKCS#8).
    # Rejects BOM-corrupted, single-line escaped, encrypted, EC, or public keys.
    param([Parameter(Mandatory)][AllowEmptyString()][string] $PemText)
    $normalized = $PemText
    if ($normalized.StartsWith([char]0xFEFF)) {
        $normalized = $normalized.Substring(1)
    }
    $normalized = $normalized.Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if (-not $normalized) {
        throw 'GitHub App private key is empty.'
    }
    if (-not $normalized.Contains("`n")) {
        throw 'GitHub App private key must be raw multiline UTF-8 PEM (no single-line literal \n escapes).'
    }
    if ($normalized -match 'ENCRYPTED PRIVATE KEY') {
        throw 'GitHub App private key must not be encrypted with a passphrase.'
    }
    if ($normalized -match 'BEGIN EC PRIVATE KEY' -or $normalized -match 'BEGIN PUBLIC KEY') {
        throw 'GitHub App private key must be an unencrypted RSA private key (PKCS#1 or PKCS#8).'
    }
    $m = [regex]::Match($normalized, '^-----BEGIN (RSA )?PRIVATE KEY-----\n[\s\S]+\n-----END (RSA )?PRIVATE KEY-----$')
    if (-not $m.Success) {
        throw 'GitHub App private key does not have valid matching RSA PRIVATE KEY or PRIVATE KEY PEM markers.'
    }
    $beginKind = [regex]::Match($normalized, '^-----BEGIN (RSA )?PRIVATE KEY-----').Groups[1].Value
    $endKind = [regex]::Match($normalized, '-----END (RSA )?PRIVATE KEY-----$').Groups[1].Value
    if ($beginKind -ne $endKind) {
        throw 'GitHub App private key PEM BEGIN/END markers do not match.'
    }
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportFromPem($normalized)
    } catch {
        throw ("GitHub App private key could not be loaded as an RSA PEM key: {0}" -f $_.Exception.Message)
    } finally {
        $rsa.Dispose()
    }
    return ($normalized + "`n")
}

function New-GitHubAppJwt {
    # Signs an RS256 GitHub App JWT (iat = now - 30, exp = now + 120) using .NET RSA directly.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Creates an in-memory JWT string without changing system state.')]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[1-9]\d*$')][string] $AppId,
        [Parameter(Mandatory)][string] $PrivateKeyPem,
        [Nullable[long]] $NowUnixSeconds
    )
    $pem = Format-PemPrivateKey -PemText $PrivateKeyPem
    $now = if ($null -ne $NowUnixSeconds) { [long]$NowUnixSeconds } else { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    $iat = $now - 30
    $exp = $now + 120
    $headerJson = '{"alg":"RS256","typ":"JWT"}'
    $payloadJson = ([ordered]@{ iat = $iat; exp = $exp; iss = $AppId } | ConvertTo-Json -Compress)
    $headerB64 = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($headerJson))
    $payloadB64 = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
    $signingInput = "$headerB64.$payloadB64"
    $signingBytes = [System.Text.Encoding]::ASCII.GetBytes($signingInput)
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportFromPem($pem)
        $sigBytes = $rsa.SignData(
            $signingBytes,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
        )
    } finally {
        $rsa.Dispose()
        $pem = $null
    }
    $sigB64 = ConvertTo-Base64Url -Bytes $sigBytes
    return "$signingInput.$sigB64"
}

function Get-GitHubAppPrivateKey {
    # Loads the GitHub App RSA private key from -AppKeyPath, Bitwarden Secure Note, or a path prompt.
    param(
        [string[]] $Source = @('Bitwarden', 'Prompt'),
        [string] $Item = 'GitHub Runner App Private Key',
        [string] $KeyPath
    )
    if ($KeyPath) {
        if (-not (Test-Path -LiteralPath $KeyPath -PathType Leaf)) {
            throw "GitHub App private key file not found: $KeyPath"
        }
        if (-not $IsWindows) {
            $statArgs = if ($IsMacOS) { @('-f', '%Lp', $KeyPath) } else { @('-c', '%a', $KeyPath) }
            $perm = Invoke-KitNative -FilePath 'stat' -ArgumentList $statArgs -AllowFailure
            if ($perm.ExitCode -eq 0 -and $perm.StdOut.Trim() -match '^[0-7]{3,4}$') {
                $mode = $perm.StdOut.Trim()
                $tail = $mode.Substring($mode.Length - 2)
                if ($tail -ne '00') {
                    Write-Warning ("Key file '{0}' has permissions {1}. Restrict it with: chmod 600 '{0}'" -f $KeyPath, $mode)
                }
            }
        }
        Write-Warning "Reading GitHub App private key from file. Delete temporary .pem copies (especially in ~/clouddrive) after uploading."
        return (Format-PemPrivateKey -PemText ([IO.File]::ReadAllText($KeyPath, [System.Text.Encoding]::UTF8)))
    }
    foreach ($s in $Source) {
        switch ($s) {
            'GhCli' {
                Write-Warning 'GhCli token source is not supported in GitHubApp mode; skipping.'
            }
            'Bitwarden' {
                $raw = Get-KitSecret -Name $Item -Source Bitwarden -BitwardenField Notes
                if ($raw) { return (Format-PemPrivateKey -PemText $raw) }
            }
            'Prompt' {
                if (-not (Test-KitInteractive)) {
                    Write-Verbose 'Skipping the prompt source: non-interactive run.'
                } else {
                    $enteredPath = Read-Host -Prompt "Enter path to GitHub App PEM private key file (will not be echoed on CLI)"
                    if ($enteredPath) {
                        return (Get-GitHubAppPrivateKey -KeyPath $enteredPath.Trim())
                    }
                }
            }
        }
    }
    throw ("No GitHub App private key found in: {0}. Use -AppKeyPath or store the PEM key in Bitwarden Secure Note '{1}'." -f ($Source -join ', '), $Item)
}

function Get-GitHubAppInstallationToken {
    # Exchanges a short-lived GitHub App JWT for an attenuated installation access token.
    param(
        [Parameter(Mandatory)][ValidatePattern('^[1-9]\d*$')][string] $AppId,
        [Parameter(Mandatory)][ValidatePattern('^[1-9]\d*$')][string] $InstallationId,
        [Parameter(Mandatory)][string] $PrivateKeyPem,
        [hashtable] $Permissions,
        [string[]] $Repositories
    )
    $jwt = $null
    try {
        if ($Permissions -and $Permissions.ContainsKey('administration') -and (-not $Repositories -or @($Repositories).Count -eq 0)) {
            throw 'Refusing to mint an unscoped GitHub App token with administration permissions; pass -Repositories.'
        }
        $jwt = New-GitHubAppJwt -AppId $AppId -PrivateKeyPem $PrivateKeyPem
        $body = [ordered]@{}
        if ($Permissions -and $Permissions.Count -gt 0) {
            $body.permissions = $Permissions
        }
        if ($Repositories -and @($Repositories).Count -gt 0) {
            $body.repositories = @($Repositories)
        }
        $bodyJson = if ($body.Count -gt 0) { $body | ConvertTo-Json -Compress -Depth 4 } else { '{}' }
        $resp = Invoke-GitHubApi -Method POST -Path "app/installations/$InstallationId/access_tokens" -Token $jwt -Body $bodyJson
        $tok = if ($resp -and $resp.PSObject.Properties['token']) { [string]$resp.token } else { '' }
        if (-not $tok) {
            throw "GitHub App installation token exchange for installation '$InstallationId' returned no token."
        }
        return $tok
    } finally {
        $jwt = $null
    }
}

#endregion

#region GitHub ---------------------------------------------------------------------------------------

function Invoke-Gh {
    # The only place the script calls the GitHub CLI, so tests can replace it.
    param([string[]] $ArgumentList)
    Invoke-KitNative -FilePath 'gh' -ArgumentList $ArgumentList -AllowFailure
}

function Get-GhCliToken {
    # The GitHub CLI's own login token, kept in memory. Returns $null (and says why) when gh is
    # missing or not logged in. Broader than a fine-grained PAT, so it says so when used.
    if (-not (Get-Command -Name 'gh' -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Warning 'GitHub CLI (gh) not found; skipping the GhCli token source.'
        return $null
    }
    $r = Invoke-Gh -ArgumentList 'auth', 'token'
    $value = if ($r.ExitCode -eq 0) { $r.StdOut.Trim() } else { '' }
    if (-not $value) {
        Write-Warning 'gh is not logged in; run "gh auth login" first. Skipping the GhCli token source.'
        return $null
    }
    Write-Warning 'Using your gh login token. It reaches every repository you can, and does not expire; a fine-grained PAT in Bitwarden is narrower.'
    return $value
}

function Get-GitHubToken {
    # Tries each source in order; stops at the first that gives a token.
    param([Parameter(Mandatory)][string[]] $Source, [Parameter(Mandatory)][string] $Item)
    foreach ($s in $Source) {
        $value = switch ($s) {
            'GhCli' { Get-GhCliToken }
            default { Get-KitSecret -Name $Item -Source $s }
        }
        if ($value) { return $value }
    }
    throw ("No GitHub token found in: {0}." -f ($Source -join ', '))
}

function Invoke-GitHubApi {
    # The only place the script calls the GitHub API, so tests can replace it.
    param(
        [Parameter(Mandatory)][string] $Path,
        [string] $Method = 'GET',
        [string] $Token,
        [string] $Accept = 'application/vnd.github+json',
        [string] $Body
    )
    $headers = @{ Accept = $Accept; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'ps-scripts-register-runner' }
    if ($Token) { $headers.Authorization = "Bearer $Token" }
    $uri = if ($Path -match '^https://') { $Path } else { 'https://api.github.com/' + $Path.TrimStart('/') }
    $params = @{ Uri = $uri; Method = $Method; Headers = $headers }
    if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
        $params.Body = $Body
        $params.ContentType = 'application/json'
    }
    Invoke-KitWithRetry -Name "GitHub $Method $Path" {
        Invoke-RestMethod @params
    }
}

function Get-GitHubPaged {
    # Pages with per_page=100&page=N until a short page; emits items.
    param([Parameter(Mandatory)][string] $Path, [string] $Token)
    $sep = if ($Path.Contains('?')) { '&' } else { '?' }
    for ($page = 1; $page -le 50; $page++) {
        $items = @(Invoke-GitHubApi -Path ('{0}{1}per_page=100&page={2}' -f $Path, $sep, $page) -Token $Token | Where-Object { $null -ne $_ })
        foreach ($i in $items) { $i }
        if ($items.Count -lt 100) { break }
    }
}

function Get-OwnerRepository {
    param(
        [Parameter(Mandatory)][string] $Owner,
        [Parameter(Mandatory)][string] $Token,
        [ValidateSet('Pat', 'GitHubApp')][string] $AuthMode = 'Pat'
    )
    if ($AuthMode -eq 'GitHubApp') {
        for ($page = 1; $page -le 50; $page++) {
            $resp = Invoke-GitHubApi -Path ('installation/repositories?per_page=100&page={0}' -f $page) -Token $Token
            $items = @()
            if ($resp -and $resp.PSObject.Properties['repositories'] -and $null -ne $resp.repositories) {
                $items = @($resp.repositories | Where-Object { $null -ne $_ })
            }
            foreach ($i in $items) {
                if ($i.PSObject.Properties['owner'] -and $i.owner -and ($i.owner.login -ieq $Owner)) {
                    $i
                }
            }
            if ($items.Count -lt 100) { break }
            if ($page -eq 50) {
                Write-Warning "GitHub App installation repository listing reached the 5,000-repository cap (50 pages); results may be incomplete."
            }
        }
        return
    }
    $me = Invoke-GitHubApi -Path 'user' -Token $Token
    if ($me.login -eq $Owner) {
        Get-GitHubPaged -Path 'user/repos?affiliation=owner' -Token $Token
    } else {
        Get-GitHubPaged -Path "orgs/$Owner/repos?type=all" -Token $Token
    }
}

function Test-RepoWantsSelfHosted {
    param([Parameter(Mandatory)][string] $Owner, [Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Token)
    try {
        $files = @(Invoke-GitHubApi -Path "repos/$Owner/$Repo/contents/.github/workflows" -Token $Token)
    } catch {
        if ((Get-HttpStatus -ErrorRecord $_) -eq 404) { return $false }
        throw
    }
    foreach ($f in $files) {
        if ($null -eq $f -or $f.type -ne 'file' -or $f.name -notmatch '\.ya?ml$') { continue }
        $text = Invoke-GitHubApi -Path "repos/$Owner/$Repo/contents/$($f.path)" -Token $Token -Accept 'application/vnd.github.raw'
        if (Test-WorkflowWantsSelfHosted -Text ([string]$text)) { return $true }
    }
    return $false
}

function Get-HttpStatus {
    param($ErrorRecord)
    $r = $ErrorRecord.Exception.PSObject.Properties['Response']
    if ($r -and $r.Value -and $r.Value.PSObject.Properties['StatusCode']) { return [int]$r.Value.StatusCode }
    return $null
}

function Get-RunnerToken {
    # Registration or removal token for one repository: valid one hour.
    param([Parameter(Mandatory)][string] $Owner, [Parameter(Mandatory)][string] $Repo,
        [Parameter(Mandatory)][string] $Token, [ValidateSet('registration', 'remove')][string] $Kind = 'registration')
    (Invoke-GitHubApi -Method POST -Path "repos/$Owner/$Repo/actions/runners/$Kind-token" -Token $Token).token
}

#endregion

#region Local target -----------------------------------------------------------------------------------

function Get-LocalRunnerState {
    # Repositories with a runner configured under RunnerRoot/<owner>/<repo> (a .runner file exists).
    param([Parameter(Mandatory)][string] $Root, [Parameter(Mandatory)][string] $Owner)
    $dir = Join-Path $Root $Owner
    if (-not (Test-Path -LiteralPath $dir)) { return }
    Get-ChildItem -LiteralPath $dir -Directory | Where-Object {
        Test-Path -LiteralPath (Join-Path $_.FullName '.runner')
    } | ForEach-Object Name
}

function Invoke-RunnerTool {
    # Runs a runner script (config.sh, svc.sh) in its folder; a registration token, when given,
    # goes through ACTIONS_RUNNER_INPUT_TOKEN in this process only, never on the command line.
    param([Parameter(Mandatory)][string] $Directory, [Parameter(Mandatory)][string] $FilePath,
        [string[]] $ArgumentList = @(), [string] $RunnerToken)
    Push-Location -LiteralPath $Directory
    try {
        if ($RunnerToken) { $env:ACTIONS_RUNNER_INPUT_TOKEN = $RunnerToken }
        Invoke-KitNative -FilePath $FilePath -ArgumentList $ArgumentList
    } finally {
        Remove-Item Env:\ACTIONS_RUNNER_INPUT_TOKEN -ErrorAction SilentlyContinue
        Pop-Location
    }
}

function Get-RunnerPackage {
    # Downloads the runner once into RunnerRoot/_cache and checks its SHA-256. Returns the path.
    param([Parameter(Mandatory)][string] $Root, [string] $Version)
    $release = if ($Version) {
        Invoke-GitHubApi -Path "repos/actions/runner/releases/tags/v$($Version.TrimStart('v'))"
    } else {
        Invoke-GitHubApi -Path 'repos/actions/runner/releases/latest'
    }
    $ver = ([string]$release.tag_name).TrimStart('v')
    $asset = "actions-runner-linux-x64-$ver.tar.gz"
    $expected = Get-RunnerPackageHash -Release $release -AssetName $asset
    if (-not $expected) { throw "No SHA-256 found for $asset in the release; not downloading an unchecked runner." }
    $cache = Join-Path $Root '_cache'
    $null = New-Item -ItemType Directory -Path $cache -Force
    $file = Join-Path $cache $asset
    if (-not (Test-Path -LiteralPath $file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $expected.ToUpperInvariant()) {
        $url = "https://github.com/actions/runner/releases/download/v$ver/$asset"
        Invoke-KitWithRetry -Name "download $asset" { Invoke-WebRequest -Uri $url -OutFile $file }
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        if ($actual -ne $expected.ToUpperInvariant()) {
            Remove-Item -LiteralPath $file -Force
            throw "SHA-256 mismatch for $asset (expected $expected, got $actual). Download removed."
        }
    }
    return $file
}

function Register-LocalRunner {
    param([Parameter(Mandatory)][string] $Owner, [Parameter(Mandatory)][string] $Repo,
        [Parameter(Mandatory)][string] $Token, [Parameter(Mandatory)][string] $Root,
        [Parameter(Mandatory)][string] $Package, [string[]] $Label)
    $dir = Join-Path (Join-Path $Root $Owner) $Repo
    $null = New-Item -ItemType Directory -Path $dir -Force
    Invoke-KitNative -FilePath 'tar' -ArgumentList 'xzf', $Package, '-C', $dir | Out-Null
    $name = ('{0}-{1}' -f ([Environment]::MachineName).ToLowerInvariant(), $Repo)
    if ($name.Length -gt 64) { $name = $name.Substring(0, 64) }
    $configArgs = @('--unattended', '--url', "https://github.com/$Owner/$Repo", '--name', $name, '--replace')
    $extra = @(Get-RunnerExtraLabel -Label $Label)
    if ($extra.Count -gt 0) { $configArgs += @('--labels', ($extra -join ',')) }
    $regToken = Get-RunnerToken -Owner $Owner -Repo $Repo -Token $Token
    Invoke-RunnerTool -Directory $dir -FilePath './config.sh' -ArgumentList $configArgs -RunnerToken $regToken | Out-Null
    $user = [Environment]::UserName
    Invoke-RunnerTool -Directory $dir -FilePath 'sudo' -ArgumentList './svc.sh', 'install', $user | Out-Null
    Invoke-RunnerTool -Directory $dir -FilePath 'sudo' -ArgumentList './svc.sh', 'start' | Out-Null
    return $dir
}

function Unregister-LocalRunner {
    param([Parameter(Mandatory)][string] $Owner, [Parameter(Mandatory)][string] $Repo,
        [Parameter(Mandatory)][string] $Token, [Parameter(Mandatory)][string] $Root)
    $dir = Join-Path (Join-Path $Root $Owner) $Repo
    # Stop the service first, so nothing more runs on this machine even if the API call fails.
    if (Test-Path -LiteralPath (Join-Path $dir 'svc.sh')) {
        $null = Invoke-RunnerTool -Directory $dir -FilePath 'sudo' -ArgumentList './svc.sh', 'stop'
        $null = Invoke-RunnerTool -Directory $dir -FilePath 'sudo' -ArgumentList './svc.sh', 'uninstall'
    }
    $removeToken = Get-RunnerToken -Owner $Owner -Repo $Repo -Token $Token -Kind remove
    $null = Invoke-RunnerTool -Directory $dir -FilePath './config.sh' -ArgumentList 'remove' -RunnerToken $removeToken
    Remove-Item -LiteralPath $dir -Recurse -Force
}

#endregion

#region Azure target -----------------------------------------------------------------------------------

function Invoke-Az {
    # The only place the script calls the Azure CLI, so tests can replace it.
    param([string[]] $ArgumentList, [string] $InputText, [switch] $AllowFailure)
    $a = @{ FilePath = 'az'; ArgumentList = $ArgumentList; AllowFailure = $AllowFailure }
    if ($PSBoundParameters.ContainsKey('InputText')) { $a.InputText = $InputText }
    Invoke-KitNative @a
}

function Get-AzureRunnerJob {
    # Container Apps job names in the resource group (empty when the group doesn't exist yet).
    param([Parameter(Mandatory)][string] $ResourceGroup)
    $r = Invoke-Az -ArgumentList 'containerapp', 'job', 'list', '-g', $ResourceGroup, '--query', '[].name', '-o', 'json' -AllowFailure
    if ($r.ExitCode -ne 0 -or -not $r.StdOut) { return }
    foreach ($n in @($r.StdOut | ConvertFrom-Json)) { $n }
}

function Publish-AzureRunnerSecret {
    # Creates the resource group and Key Vault if needed, and stores the runner auth secret (PAT or
    # raw multiline UTF-8 PEM key). The secret goes to az on stdin (--file /dev/stdin), never on a
    # command line. Returns the versionless secret URI.
    param(
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $Location,
        [Parameter(Mandatory)][string] $Vault,
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9-]{1,127}$')][string] $SecretName,
        [Parameter(Mandatory)][Alias('Token')][string] $SecretValue,
        [hashtable] $Tag,
        [switch] $Force
    )
    $rgArgs = @('group', 'create', '-n', $ResourceGroup, '-l', $Location, '-o', 'none')
    $tagArgs = @()
    if ($Tag -and $Tag.Count -gt 0) {
        $tagPairs = @(foreach ($k in ($Tag.Keys | Sort-Object)) { "$k=$($Tag[$k])" })
        $tagArgs = @('--tags') + $tagPairs
        $rgArgs += $tagArgs
    }
    $null = Invoke-Az -ArgumentList $rgArgs
    $show = Invoke-Az -ArgumentList 'keyvault', 'show', '-n', $Vault, '-g', $ResourceGroup, '--query', 'id', '-o', 'tsv' -AllowFailure
    $vaultId = $show.StdOut.Trim()
    if ($show.ExitCode -ne 0 -or -not $vaultId) {
        $kvArgs = @('keyvault', 'create', '-n', $Vault, '-g', $ResourceGroup, '-l', $Location,
            '--enable-rbac-authorization', 'true', '--query', 'id', '-o', 'tsv')
        if ($tagArgs.Count -gt 0) { $kvArgs += $tagArgs }
        $vaultId = (Invoke-Az -ArgumentList $kvArgs).StdOut.Trim()
    }
    $secretUri = ('https://{0}.vault.azure.net/secrets/{1}' -f $Vault, $SecretName)
    if (-not $Force) {
        $existing = Invoke-Az -ArgumentList 'keyvault', 'secret', 'list', '--vault-name', $Vault, '--query', "[?name=='$SecretName'].id", '-o', 'tsv' -AllowFailure
        if ($existing.ExitCode -eq 0 -and $existing.StdOut.Trim()) {
            return $secretUri
        }
    }
    # An RBAC vault gives its creator no data access: grant Secrets Officer, then wait for it to apply.
    $me = (Invoke-Az -ArgumentList 'ad', 'signed-in-user', 'show', '--query', 'id', '-o', 'tsv').StdOut.Trim()
    $null = Invoke-Az -ArgumentList 'role', 'assignment', 'create', '--assignee-object-id', $me, '--assignee-principal-type', 'User',
        '--role', 'Key Vault Secrets Officer', '--scope', $vaultId, '-o', 'none' -AllowFailure
    for ($i = 1; $i -le 10; $i++) {
        $set = Invoke-Az -ArgumentList 'keyvault', 'secret', 'set', '--vault-name', $Vault, '--name', $SecretName,
            '--file', '/dev/stdin', '--encoding', 'utf-8', '-o', 'none' -InputText $SecretValue -AllowFailure
        if ($set.ExitCode -eq 0) { return $secretUri }
        Write-Verbose "Key Vault not writable yet (attempt $i): $($set.StdErr)"
        Start-Sleep -Seconds 20
    }
    throw "Could not store '$SecretName' in Key Vault '$Vault' after 10 attempts. Check you have Key Vault Secrets Officer on it."
}

function Publish-AzureRunnerJob {
    # One deployment of the avd-ops template with every repository that should have a job.
    param(
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $Template,
        [Parameter(Mandatory)][string] $Owner,
        [Parameter(Mandatory)][string[]] $Repos,
        [Parameter(Mandatory)][string] $SecretUri,
        [Parameter(Mandatory)][string] $Vault,
        [Parameter(Mandatory)][string] $Prefix,
        [string[]] $Label,
        [ValidateSet('Pat', 'GitHubApp')][string] $AuthMode = 'Pat',
        [string] $AppId,
        [string] $InstallationId,
        [string] $RunnerImage,
        [int] $MaxExecutions,
        [int] $ReplicaTimeoutSeconds,
        [switch] $NoDefaultLabels,
        [hashtable] $Tag
    )
    $labels = @('self-hosted', 'linux', 'x64') + @(Get-RunnerExtraLabel -Label $Label)
    $params = [ordered]@{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = [ordered]@{
            githubOwner  = @{ value = $Owner }
            githubRepos  = @{ value = @($Repos) }
            runnerScope  = @{ value = 'repo' }
            keyVaultName = @{ value = $Vault }
            namePrefix   = @{ value = $Prefix }
            runnerLabels = @{ value = ($labels -join ',') }
        }
    }
    if ($AuthMode -eq 'GitHubApp') {
        if (-not $AppId -or -not $InstallationId) {
            throw 'Publish-AzureRunnerJob: -AppId and -InstallationId are required when -AuthMode is GitHubApp.'
        }
        $params.parameters['authMode'] = @{ value = 'githubApp' }
        $params.parameters['githubAppId'] = @{ value = $AppId }
        $params.parameters['githubAppInstallationId'] = @{ value = $InstallationId }
        $params.parameters['githubAppKeyKeyVaultSecretUri'] = @{ value = $SecretUri }
    } else {
        $params.parameters['githubPatKeyVaultSecretUri'] = @{ value = $SecretUri }
    }
    if ($RunnerImage) {
        $params.parameters['runnerImage'] = @{ value = $RunnerImage }
    }
    if ($MaxExecutions -gt 0) {
        $params.parameters['maxExecutions'] = @{ value = $MaxExecutions }
    }
    if ($ReplicaTimeoutSeconds -gt 0) {
        $params.parameters['replicaTimeoutSeconds'] = @{ value = $ReplicaTimeoutSeconds }
    }
    if ($NoDefaultLabels) {
        $params.parameters['noDefaultLabels'] = @{ value = $true }
    }
    if ($Tag -and $Tag.Count -gt 0) {
        $mergedTags = [ordered]@{
            purpose      = 'avd-ops-private-runner'
            'managed-by' = 'bicep'
        }
        foreach ($k in ($Tag.Keys | Sort-Object)) {
            $mergedTags[$k] = [string]$Tag[$k]
        }
        $params.parameters['tags'] = @{ value = $mergedTags }
    }
    $file = Join-Path ([IO.Path]::GetTempPath()) ('runner-params-{0}.json' -f [guid]::NewGuid().ToString('N'))
    Write-KitUtf8File -Path $file -Value ($params | ConvertTo-Json -Depth 6) -WhatIf:$false
    try {
        $deployArgs = @('deployment', 'group', 'create', '-g', $ResourceGroup, '-n', 'github-runners',
            '--template-file', $Template, '--parameters', "@$file", '-o', 'none')
        $first = Invoke-Az -ArgumentList $deployArgs -AllowFailure
        if ($first.ExitCode -ne 0) {
            # A new Key Vault role assignment can take minutes to apply; one retry covers the usual case.
            Write-Warning "Deployment failed once ($($first.StdErr)). Retrying in 60s in case a new role assignment was still applying."
            Start-Sleep -Seconds 60
            $null = Invoke-Az -ArgumentList $deployArgs
        }
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

#endregion

# Dot-sourced by the tests: stop here, functions only.
if ($MyInvocation.InvocationName -eq '.') { return }

#region Main --------------------------------------------------------------------------------------------

if (-not $Owner) { throw '-Owner is required.' }
if (-not $Target) { throw '-Target is required (Local or Azure).' }
if ($Repository) {
    $badRepos = @($Repository | Where-Object { $_ -match '/' })
    if ($badRepos.Count -gt 0) {
        throw ("Pass repository names only (no 'owner/repo' slashes): {0}" -f ($badRepos -join ', '))
    }
}
if ($AuthMode -eq 'GitHubApp') {
    if (-not $AppId) { throw '-AppId is required when -AuthMode is GitHubApp.' }
    if (-not $InstallationId) { throw '-InstallationId is required when -AuthMode is GitHubApp.' }
}

$ScriptName = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
# $PSScriptRoot is empty in param defaults under 5.1 -File (L-012); resolve here like the templates.
if (-not $KitPath) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Path $MyInvocation.MyCommand.Path -Parent }
    $KitPath = Join-Path (Join-Path (Join-Path (Split-Path -Path $scriptDir -Parent) 'kit') 'ScriptKit') 'ScriptKit.psd1'
}
if (Test-Path -LiteralPath $KitPath) { Import-Module $KitPath -Force } else { Import-Module ScriptKit }

if ($Target -eq 'Local') {
    if (-not $IsLinux) { throw 'The Local target installs Linux runners: run it inside WSL or on Linux.' }
    if (-not $RunnerRoot) { $RunnerRoot = Join-Path $HOME 'actions-runners' }
    Assert-KitTool -Name tar
} else {
    if (-not $KeyVaultName) { throw '-KeyVaultName is required for the Azure target.' }
    if (-not $TemplatePath -or -not (Test-Path -LiteralPath $TemplatePath)) {
        throw '-TemplatePath must point to avd-ops templates/github-private-runner/main.bicep (clone avd-ops first).'
    }
    if ($IsWindows) { throw 'The Azure target passes the secret to az on /dev/stdin: run it from WSL, Linux, macOS or Cloud Shell.' }
    Assert-KitTool -Name az -InstallHint 'https://learn.microsoft.com/cli/azure/install-azure-cli'
}

if (-not $OutDir) {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs) { $docs = $HOME }
    $OutDir = Join-Path $docs $ScriptName
}
$whatIf = [bool]$WhatIfPreference
$record = Open-KitRunRecord -Name $ScriptName -Directory $OutDir -Parameters $PSBoundParameters
Clear-KitCheckResult -WhatIf:$false

$exitCode = 0
$apiToken = $null
$vaultSecretValue = $null
$appPrivateKey = $null
$package = $null
$secretName = if ($AuthMode -eq 'GitHubApp') { $AppKeySecretName } else { $PatSecretName }
try {
    if ($AuthMode -eq 'GitHubApp') {
        $appPrivateKey = Get-GitHubAppPrivateKey -Source $TokenSource -Item $AppKeyItem -KeyPath $AppKeyPath
        $vaultSecretValue = $appPrivateKey
        $discPerms = if ($IncludeAllPrivate) { @{ metadata = 'read' } } else { @{ metadata = 'read'; contents = 'read' } }
        $apiToken = Get-GitHubAppInstallationToken -AppId $AppId -InstallationId $InstallationId -PrivateKeyPem $appPrivateKey -Permissions $discPerms
    } else {
        $apiToken = Get-GitHubToken -Source $TokenSource -Item $TokenItem
        $vaultSecretValue = $apiToken
    }

    $discoveredRepos = @(Get-OwnerRepository -Owner $Owner -Token $apiToken -AuthMode $AuthMode)
    $repos = $discoveredRepos
    if ($Repository) {
        if ($AuthMode -eq 'GitHubApp') {
            $discoveredNames = @($discoveredRepos | ForEach-Object name)
            $missingRepos = @($Repository | Where-Object { $_ -notin $discoveredNames })
            if ($missingRepos.Count -gt 0) {
                throw ("Requested repository not found in GitHub App installation '{0}' for owner '{1}': {2}" -f $InstallationId, $Owner, ($missingRepos -join ', '))
            }
        }
        $repos = @($discoveredRepos | Where-Object name -In $Repository)
    }
    Add-KitRunStep -Record $record -Name 'list repositories' -Status Succeeded -Detail "$($repos.Count) repositories"

    $allJobs = @()
    $allLocal = @()
    $have = if ($Target -eq 'Local') {
        $allLocal = @(Get-LocalRunnerState -Root $RunnerRoot -Owner $Owner)
        $allLocal
    } else {
        $allJobs = @(Get-AzureRunnerJob -ResourceGroup $ResourceGroup)
        @($repos | Where-Object { (Get-RunnerJobName -Prefix $NamePrefix -Repo $_.name) -in $allJobs } | ForEach-Object name)
    }

    if (-not $Repository) {
        if ($Target -eq 'Azure') {
            $expectedJobNames = @($discoveredRepos | ForEach-Object { Get-RunnerJobName -Prefix $NamePrefix -Repo $_.name })
            $escapedPrefix = [System.Management.Automation.WildcardPattern]::Escape($NamePrefix)
            $orphanJobs = @($allJobs | Where-Object { $_ -like "$escapedPrefix-*" -and $_ -notin $expectedJobNames })
            foreach ($oj in $orphanJobs) {
                Add-KitCheckResult -Id "orphan.$oj" -Category $Target -Check $oj -Status Warn -Value 'Orphan' `
                    -Detail 'Existing Azure Container Apps job does not match any repository returned by discovery (for example, removed or uninstalled from the App).' `
                    -Advice ("If no longer needed, delete manually: az containerapp job delete -n {0} -g {1} --yes" -f $oj, $ResourceGroup)
            }
        } else {
            $discoveredNames = @($discoveredRepos | ForEach-Object name)
            $orphanLocal = @($allLocal | Where-Object { $_ -notin $discoveredNames })
            foreach ($ol in $orphanLocal) {
                Add-KitCheckResult -Id "orphan.$ol" -Category $Target -Check $ol -Status Warn -Value 'Orphan' `
                    -Detail 'Existing local runner does not match any repository returned by discovery.' `
                    -Advice ("Remove the local runner service for {0}/{1} manually if it is no longer needed." -f $Owner, $ol)
            }
        }
    }

    $decisions = foreach ($r in $repos) {
        # Only private, active repositories are worth the workflow lookups.
        $wants = $false
        if ($r.private -and -not $r.archived -and -not $IncludeAllPrivate) {
            $wants = Test-RepoWantsSelfHosted -Owner $Owner -Repo $r.name -Token $apiToken
        }
        Get-RepoDecision -Repo $r -WantsSelfHosted $wants -HasRunner ($r.name -in $have) -IncludeAllPrivate:$IncludeAllPrivate
    }
    $decisions = @($decisions)

    foreach ($d in $decisions) {
        $status = switch ($d.Action) { 'Keep' { 'Pass' } 'Register' { 'Fail' } 'Remove' { 'Fail' } default { 'Skip' } }
        $advice = switch ($d.Action) {
            'Register' { 'Run again with -Apply to register a runner.' }
            'Remove' { 'This repository must not have a runner. Run again with -Apply to remove it.' }
            default { '' }
        }
        Add-KitCheckResult -Id "runner.$($d.Name)" -Category $Target -Check $d.Name -Status $status -Value $d.Action -Detail $d.Reason -Advice $advice
    }

    $toRegister = @($decisions | Where-Object Action -EQ 'Register')
    $toRemove = @($decisions | Where-Object Action -EQ 'Remove')
    $wanted = @($decisions | Where-Object Action -In 'Keep', 'Register' | ForEach-Object Name)
    Write-Host ('{0}: {1} to register, {2} to remove, {3} already in place, {4} skipped.' -f $Target, $toRegister.Count, $toRemove.Count,
        @($decisions | Where-Object Action -EQ 'Keep').Count, @($decisions | Where-Object Action -EQ 'Skip').Count)

    if (-not $Apply) {
        if ($toRegister.Count + $toRemove.Count -gt 0 -or (($UpdateExisting -or $RotateSecret) -and $wanted.Count -gt 0)) {
            Write-Host 'Nothing changed. Run again with -Apply to make these changes one at a time.' -ForegroundColor Cyan
            if ($Target -eq 'Local') {
                Write-Host 'Each local runner takes roughly 0.5 to 0.7 GB of disk and about 100 MB of memory while idle (estimate).'
            } else {
                $willDeploy = ($toRegister.Count -gt 0) -or ($UpdateExisting -and $wanted.Count -gt 0)
                $willRotateOnly = (-not $willDeploy) -and $RotateSecret -and ($wanted.Count -gt 0)
                if ($willDeploy -or $willRotateOnly) {
                    $secretUriPreview = ('https://{0}.vault.azure.net/secrets/{1}' -f $KeyVaultName, $secretName)
                    Write-Host ('Key Vault secret URI (versionless): {0}' -f $secretUriPreview)
                }
                if ($willDeploy) {
                    $targetJobs = @($wanted | ForEach-Object { Get-RunnerJobName -Prefix $NamePrefix -Repo $_ })
                    Write-Host ('Target Azure jobs ({0}): {1}' -f $AuthMode, ($targetJobs -join ', '))
                    if ($AuthMode -eq 'GitHubApp') {
                        Write-Host ('Estimated idle KEDA poll rate at 30s interval: ~{0} req/hr across {1} job(s) (standard App limit: 5,000 req/hr baseline).' -f (240 * $targetJobs.Count), $targetJobs.Count)
                    }
                    Write-Host 'Container Apps jobs cost $0 while idle and bill per second while executing (Consumption free grant applies; Log Analytics and Key Vault meters apply).'
                } elseif ($willRotateOnly) {
                    Write-Host 'Secret-only rotation: updates the Key Vault secret value without redeploying jobs.'
                }
            }
        }
    } elseif ($Target -eq 'Local') {
        # Removals first: a public repository's runner is the risk this script exists to prevent.
        foreach ($d in $toRemove) {
            $repoName = $d.Name
            $null = Invoke-KitFix -Id "remove.$repoName" -Description "Stop and remove the local runner for $Owner/$repoName ($($d.Reason))" `
                -Irreversible -Record $record -WhatIf:$whatIf -Fix {
                $repoToken = $null
                try {
                    $repoToken = if ($AuthMode -eq 'GitHubApp') {
                        Get-GitHubAppInstallationToken -AppId $AppId -InstallationId $InstallationId -PrivateKeyPem $appPrivateKey `
                            -Repositories @($repoName) -Permissions @{ administration = 'write' }
                    } else {
                        $apiToken
                    }
                    Unregister-LocalRunner -Owner $Owner -Repo $repoName -Token $repoToken -Root $RunnerRoot
                } finally {
                    if ($AuthMode -eq 'GitHubApp') { $repoToken = $null }
                }
            }
        }
        foreach ($d in $toRegister) {
            $repoName = $d.Name
            $ok = Invoke-KitFix -Id "register.$repoName" -Description "Register a local runner for $Owner/$repoName and install it as a service (needs sudo)" `
                -Record $record -WhatIf:$whatIf -Fix {
                if (-not $script:package) { $script:package = Get-RunnerPackage -Root $RunnerRoot -Version $RunnerVersion }
                $repoToken = $null
                try {
                    $repoToken = if ($AuthMode -eq 'GitHubApp') {
                        Get-GitHubAppInstallationToken -AppId $AppId -InstallationId $InstallationId -PrivateKeyPem $appPrivateKey `
                            -Repositories @($repoName) -Permissions @{ administration = 'write' }
                    } else {
                        $apiToken
                    }
                    Register-LocalRunner -Owner $Owner -Repo $repoName -Token $repoToken -Root $RunnerRoot -Package $script:package -Label $Label
                } finally {
                    if ($AuthMode -eq 'GitHubApp') { $repoToken = $null }
                }
            }
            if ($ok) { Add-KitCheckResult -Id "runner.$repoName.after" -Category $Target -Check "$repoName (after)" -Status Fixed -Value 'Registered' }
        }
    } else {
        # Azure: the template deploys the whole list at once (incremental), so jobs for repositories that
        # must not have one are deleted separately.
        $needsDeploy = ($toRegister.Count -gt 0) -or ($UpdateExisting -and $wanted.Count -gt 0)
        $needsSecretOnly = (-not $needsDeploy) -and $RotateSecret -and ($wanted.Count -gt 0)
        if ($needsDeploy) {
            Write-Host 'Container Apps jobs cost nothing while idle and bill per second while a job runs (Consumption plan; monthly free grant applies). Log Analytics bills per GB ingested.'
            $null = Invoke-KitFix -Id 'azure.deploy' -Description ("Deploy Container Apps runner jobs ({0}) in {1} for: {2}" -f $AuthMode, $ResourceGroup, ($wanted -join ', ')) `
                -Record $record -WhatIf:$whatIf -Fix {
                $uri = Publish-AzureRunnerSecret -ResourceGroup $ResourceGroup -Location $Location -Vault $KeyVaultName `
                    -SecretName $secretName -SecretValue $vaultSecretValue -Tag $Tag -Force:$RotateSecret
                Publish-AzureRunnerJob -ResourceGroup $ResourceGroup -Template $TemplatePath -Owner $Owner -Repos $wanted `
                    -SecretUri $uri -Vault $KeyVaultName -Prefix $NamePrefix -Label $Label `
                    -AuthMode $AuthMode -AppId $AppId -InstallationId $InstallationId `
                    -RunnerImage $RunnerImage -MaxExecutions $MaxExecutions -ReplicaTimeoutSeconds $ReplicaTimeoutSeconds `
                    -NoDefaultLabels:$NoDefaultLabels -Tag $Tag
            }
        } elseif ($needsSecretOnly) {
            $null = Invoke-KitFix -Id 'azure.rotate-secret' -Description ("Rotate Key Vault secret '{0}' in '{1}'" -f $secretName, $KeyVaultName) `
                -Record $record -WhatIf:$whatIf -Fix {
                $null = Publish-AzureRunnerSecret -ResourceGroup $ResourceGroup -Location $Location -Vault $KeyVaultName `
                    -SecretName $secretName -SecretValue $vaultSecretValue -Tag $Tag -Force:$true
                Write-Host 'Key Vault secret updated. Container Apps jobs referencing the versionless secret URI refresh automatically within about 30 minutes.'
            }
        }
        foreach ($d in $toRemove) {
            $job = Get-RunnerJobName -Prefix $NamePrefix -Repo $d.Name
            $null = Invoke-KitFix -Id "remove.$($d.Name)" -Description "Delete Container Apps job $job ($($d.Reason))" `
                -Irreversible -Record $record -WhatIf:$whatIf -Fix {
                Invoke-Az -ArgumentList 'containerapp', 'job', 'delete', '-n', $job, '-g', $ResourceGroup, '--yes', '-o', 'none'
            }
        }
    }
} catch {
    Add-KitRunStep -Record $record -Name 'run' -Status Failed -Detail $_.Exception.Message
    Write-Warning $_.Exception.Message
    $exitCode = 1
} finally {
    $apiToken = $null
    $vaultSecretValue = $null
    $appPrivateKey = $null
}

Write-KitCheckSummary
$paths = Export-KitReport -Directory $OutDir -Name $ScriptName -Title "$ScriptName ($Target, $Owner)" -Version $ScriptVersion -WhatIf:$whatIf
$outcome = if ($exitCode -ne 0) { 'Failed' } elseif (@(Get-KitCheckResult -Status Fail).Count -gt 0) { 'Partial' } else { 'Succeeded' }
$null = Complete-KitRunRecord -Record $record -Outcome $outcome -WhatIf:$whatIf
if ($paths) { Write-Host "Report: $($paths.Html)" }
if (-not $NoOpen -and -not $whatIf -and $paths -and (Test-KitInteractive) -and (Test-Path -LiteralPath $paths.Html)) {
    Invoke-Item -LiteralPath $paths.Html
}
if ($exitCode -eq 0 -and $outcome -eq 'Partial') { $exitCode = 2 }
exit $exitCode

#endregion
