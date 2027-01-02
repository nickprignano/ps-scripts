#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
    ScriptKit: shared building blocks for Nick's PowerShell scripts.

    Runs on Windows PowerShell 5.1 and PowerShell 7. Every function here was lifted from a script
    that already worked, and most carry a lesson from LESSONS.md (named in the comment above it).
    Read CONVENTIONS.md before adding a function.
#>

Set-StrictMode -Version Latest

$script:CheckResults = New-Object System.Collections.Generic.List[object]
$script:CheckStatuses = @('Pass', 'Fail', 'Warn', 'Fixed', 'Skip', 'Unknown')
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

#region Environment ---------------------------------------------------------------------------------

function Test-KitIsAdmin {
    <#
    .SYNOPSIS
        True when the current process is elevated on Windows. False elsewhere or on any error.
    .NOTES
        From ps-scripts Get-SecurityElevation. Scripts check unelevated and label which fixes need
        admin; they never use #Requires -RunAsAdministrator.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    try {
        if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { return $false }
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return [bool]$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-KitInteractive {
    <#
    .SYNOPSIS
        True when a person can answer a prompt: an interactive session not started with -NonInteractive.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if (-not [Environment]::UserInteractive) { return $false }
    $nonInteractive = [Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' }
    return -not $nonInteractive
}

function Update-KitSessionPath {
    <#
    .SYNOPSIS
        Reloads PATH from the machine and user environment, so tools that winget just installed are found.
    .NOTES
        Lesson L-008 (stale PATH after winget install). Windows only; does nothing elsewhere.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { return }
    if (-not $PSCmdlet.ShouldProcess('PATH for this session', 'Reload from machine and user settings')) { return }
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ';'
}

function Assert-KitTool {
    <#
    .SYNOPSIS
        Throws with the install command when a command-line tool is missing.
    .EXAMPLE
        Assert-KitTool -Name bw -InstallHint 'winget install Bitwarden.CLI'
    .NOTES
        From avd-landing-zone Test-AvdTooling. Reloads PATH once before giving up (lesson L-008).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [string] $InstallHint
    )
    if (Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue) { return }
    Update-KitSessionPath
    if (Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue) { return }
    $message = "'$Name' was not found on PATH."
    if ($InstallHint) { $message += " Install it with: $InstallHint" }
    throw $message
}

#endregion

#region Native commands and retry -------------------------------------------------------------------

function Invoke-KitNative {
    <#
    .SYNOPSIS
        Runs a command-line tool and returns its exit code, stdout and stderr separately.
    .DESCRIPTION
        Stderr never ends up in stdout, so a warning from a tool can't leak into a value you parse
        or a secret you read. By default a non-zero exit code throws; -AllowFailure returns it instead.
    .NOTES
        Lesson L-009: in Windows PowerShell 5.1 a tool writing to stderr under
        $ErrorActionPreference = 'Stop' throws NativeCommandError. This function relaxes the
        preference locally and checks $LASTEXITCODE itself.
    .EXAMPLE
        (Invoke-KitNative -FilePath git -ArgumentList 'rev-parse', 'HEAD').StdOut
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $FilePath,
        [string[]] $ArgumentList = @(),
        # Text piped to the tool's stdin.
        [string] $InputText,
        [switch] $AllowFailure
    )
    $ErrorActionPreference = 'Continue'
    if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
        $PSNativeCommandUseErrorActionPreference = $false
    }
    $stdout = New-Object System.Collections.Generic.List[string]
    $stderr = New-Object System.Collections.Generic.List[string]
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $previousEncoding = $OutputEncoding
        $OutputEncoding = $script:Utf8NoBom
        try { $raw = $InputText | & $FilePath @ArgumentList 2>&1 }
        finally { $OutputEncoding = $previousEncoding }
    } else {
        $raw = & $FilePath @ArgumentList 2>&1
    }
    $exitCode = $LASTEXITCODE
    foreach ($line in @($raw)) {
        if ($line -is [System.Management.Automation.ErrorRecord]) { $stderr.Add([string]$line.Exception.Message) }
        elseif ($null -ne $line) { $stdout.Add([string]$line) }
    }
    $result = [pscustomobject]@{
        FilePath = $FilePath
        ExitCode = $exitCode
        StdOut   = ($stdout -join "`n")
        StdErr   = ($stderr -join "`n")
    }
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        $detail = if ($result.StdErr) { ": $($result.StdErr)" } else { '' }
        throw "'$FilePath' exited with code $exitCode$detail"
    }
    return $result
}

function Get-KitHttpStatusCode {
    # Reads the HTTP status code from a web error on 5.1 (WebException) and 7 (HttpResponseException).
    param([Parameter(Mandatory)] $ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($exception) {
        $response = $null
        if ($exception.PSObject.Properties['Response']) { $response = $exception.Response }
        if ($response -and $response.PSObject.Properties['StatusCode']) { return [int]$response.StatusCode }
        if ($exception.PSObject.Properties['StatusCode'] -and $exception.StatusCode) { return [int]$exception.StatusCode }
        $exception = $exception.InnerException
    }
    return $null
}

function Get-KitRetryAfterDelay {
    # Reads a Retry-After header in seconds from a web error, or returns $null.
    param([Parameter(Mandatory)] $ErrorRecord)
    try {
        $response = $ErrorRecord.Exception.Response
        if (-not $response) { return $null }
        $value = $null
        if ($response.Headers -is [System.Net.WebHeaderCollection]) {
            $value = $response.Headers['Retry-After']
        } elseif ($response.Headers.RetryAfter) {
            if ($response.Headers.RetryAfter.Delta) { return [int]$response.Headers.RetryAfter.Delta.TotalSeconds }
            $value = [string]$response.Headers.RetryAfter
        }
        $seconds = 0
        if ($value -and [int]::TryParse([string]$value, [ref]$seconds)) { return $seconds }
    } catch {
        Write-Verbose "No Retry-After header: $($_.Exception.Message)"
    }
    return $null
}

function Test-KitTransientError {
    <#
    .SYNOPSIS
        True for errors worth retrying: HTTP 408, 429 and 5xx, and timeouts. False for everything else.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $ErrorRecord)
    $status = Get-KitHttpStatusCode -ErrorRecord $ErrorRecord
    if ($null -ne $status) { return ($status -eq 408 -or $status -eq 429 -or $status -ge 500) }
    $exception = $ErrorRecord.Exception
    while ($exception) {
        if ($exception -is [System.TimeoutException]) { return $true }
        if ($exception -is [System.Net.WebException] -and
            $exception.Status -eq [System.Net.WebExceptionStatus]::Timeout) { return $true }
        $exception = $exception.InnerException
    }
    return $false
}

function Invoke-KitWithRetry {
    <#
    .SYNOPSIS
        Runs a script block and retries it only on transient errors, honoring Retry-After.
    .DESCRIPTION
        4xx errors other than 408 and 429 fail at once: retrying a bad request or a denied call only
        hides the real problem. Delays double from -BaseDelaySeconds unless the server says otherwise.
    .NOTES
        Lessons from ai-brain known-errors (feed-transient-http-500) and avd-sandbox
        (retail prices 429, Cost Management 429). Replaces nme-automation's retry-everything helper.
    .EXAMPLE
        Invoke-KitWithRetry -Name 'NVD lookup' { Invoke-RestMethod -Uri $uri -Headers $headers }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][scriptblock] $ScriptBlock,
        [string] $Name = 'operation',
        [ValidateRange(1, 20)][int] $MaxAttempts = 4,
        [ValidateRange(0, 300)][double] $BaseDelaySeconds = 2,
        [ValidateRange(1, 3600)][int] $MaxDelaySeconds = 120,
        # Overrides Test-KitTransientError. Receives the ErrorRecord; return $true to retry.
        [scriptblock] $ShouldRetry
    )
    for ($attempt = 1; ; $attempt++) {
        try {
            return & $ScriptBlock
        } catch {
            $err = $_
            $retry = if ($ShouldRetry) { [bool](& $ShouldRetry $err) } else { Test-KitTransientError -ErrorRecord $err }
            if (-not $retry -or $attempt -ge $MaxAttempts) { throw }
            $delay = Get-KitRetryAfterDelay -ErrorRecord $err
            if ($null -eq $delay) { $delay = $BaseDelaySeconds * [math]::Pow(2, $attempt - 1) }
            $delay = [math]::Min([double]$delay, [double]$MaxDelaySeconds)
            Write-Warning ("{0}: attempt {1} of {2} failed ({3}); retrying in {4}s." -f $Name, $attempt, $MaxAttempts, $err.Exception.Message, $delay)
            Start-Sleep -Milliseconds ([int]($delay * 1000))
        }
    }
}

#endregion

#region Files ---------------------------------------------------------------------------------------

function Write-KitUtf8File {
    <#
    .SYNOPSIS
        Writes text as UTF-8 without a BOM, identically on Windows PowerShell 5.1 and PowerShell 7.
    .NOTES
        Lesson L-005: Set-Content/Out-File -Encoding UTF8 in 5.1 adds a BOM that breaks JSON parsers
        and hashes. The KitRules analyzer flags those calls and points here.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][AllowEmptyString()][AllowEmptyCollection()][string[]] $Value,
        # Joins lines with LF (the default) or CRLF.
        [ValidateSet('LF', 'CRLF')][string] $LineEnding = 'LF',
        [switch] $Append
    )
    $newline = if ($LineEnding -eq 'LF') { "`n" } else { "`r`n" }
    $text = ($Value -join $newline)
    if ($Value.Count -gt 1 -or ($Value.Count -eq 1 -and -not $text.EndsWith("`n"))) { $text += $newline }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $parent = Split-Path -Path $full -Parent
    if ($PSCmdlet.ShouldProcess($full, 'Write UTF-8 file')) {
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        if ($Append) { [IO.File]::AppendAllText($full, $text, $script:Utf8NoBom) }
        else { [IO.File]::WriteAllText($full, $text, $script:Utf8NoBom) }
    }
}

#endregion

#region Secrets -------------------------------------------------------------------------------------

function Invoke-KitBw {
    # The only place the kit calls the Bitwarden CLI, so tests can replace it with a mock.
    param([string[]] $ArgumentList, [string] $InputText)
    if ($PSBoundParameters.ContainsKey('InputText')) {
        return Invoke-KitNative -FilePath 'bw' -ArgumentList $ArgumentList -InputText $InputText -AllowFailure
    }
    return Invoke-KitNative -FilePath 'bw' -ArgumentList $ArgumentList -AllowFailure
}

function Get-KitBwSecret {
    # Reads the password (default) or notes field of a Bitwarden item. Returns $null when it can't, and says why.
    param(
        [Parameter(Mandatory)][string] $ItemName,
        [ValidateSet('Password', 'Notes')][string] $Field = 'Password',
        [switch] $NonInteractive
    )
    if (-not (Get-Command -Name 'bw' -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Warning 'Bitwarden CLI (bw) not found. Install it with: winget install Bitwarden.CLI'
        return $null
    }
    $state = $null
    try { $state = ((Invoke-KitBw -ArgumentList 'status').StdOut | ConvertFrom-Json).status } catch { $state = $null }
    if ($state -eq 'unauthenticated') {
        Write-Warning 'Bitwarden: not logged in. Run "bw login" once, then run this again.'
        return $null
    }
    $weUnlocked = $false
    $hadSession = [bool]$env:BW_SESSION
    if ($state -ne 'unlocked') {
        if ($NonInteractive -or -not (Test-KitInteractive)) {
            Write-Warning 'Bitwarden vault is locked and this run is non-interactive.'
            return $null
        }
        $answer = Read-Host "Bitwarden vault is locked. Unlock it to read '$ItemName'? [Y/n]"
        if ($answer -match '^\s*n') { return $null }
        # bw prompts for the master password itself; --raw prints only the session token.
        $unlock = Invoke-KitNative -FilePath 'bw' -ArgumentList 'unlock', '--raw' -AllowFailure
        if ($unlock.ExitCode -ne 0 -or -not $unlock.StdOut) {
            Write-Warning 'Bitwarden unlock failed.'
            return $null
        }
        $env:BW_SESSION = $unlock.StdOut.Trim()   # this process only
        $weUnlocked = $true
    }
    try {
        $bwField = if ($Field -eq 'Notes') { 'notes' } else { 'password' }
        $read = Invoke-KitBw -ArgumentList 'get', $bwField, '--', $ItemName
        $rawText = if ($null -eq $read.StdOut) { '' } else { $read.StdOut.Replace("`r`n", "`n").Replace("`r", "`n").Trim() }
        if ($read.ExitCode -ne 0 -or -not $rawText -or ($Field -eq 'Notes' -and $rawText -eq 'null')) {
            Write-Warning ("Bitwarden: could not read the {0} of '{1}'. Check that exactly one item has that name, or run 'bw sync'." -f $bwField, $ItemName)
            return $null
        }
        return $rawText
    } finally {
        if ($weUnlocked) {
            $null = Invoke-KitBw -ArgumentList 'lock'
            if (-not $hadSession) { Remove-Item Env:\BW_SESSION -ErrorAction SilentlyContinue }
        }
    }
}

function Get-KitSecret {
    <#
    .SYNOPSIS
        Reads a secret from the first source that has it, in the order the script allows.
    .DESCRIPTION
        One reader, several sources, because one size doesn't fit all (CONVENTIONS.md, Secrets):
          Bitwarden    login item's password (or Secure Note notes via -BitwardenField Notes), via
                       bw. Laptop scripts. Unlocks only when interactive, and locks the vault again
                       afterwards.
          AzKeyVault   Get-AzKeyVaultSecret. Cloud and CI, after Connect-AzAccount with a managed
                       identity or OIDC (the caller signs in; this function never does).
          Prompt       hidden Read-Host. One-off setup. Skipped when non-interactive.
          Environment  an environment variable. Fallback only: prints a warning when used.
        The value stays in memory. Messages name the item, never the value.
    .EXAMPLE
        $key = Get-KitSecret -Name 'NVD API Key' -Source Bitwarden, Environment -EnvironmentVariable NVD_API_KEY
    .NOTES
        Bitwarden logic from WinHealth v0.3.1. Lesson L-006: never build bw items from
        'bw get template item'; use New-KitBwSecret.
    #>
    [CmdletBinding()]
    [OutputType([string], [securestring])]
    param(
        # Bitwarden item name, Key Vault secret name, or prompt label.
        [Parameter(Mandatory)][string] $Name,
        [ValidateSet('Bitwarden', 'AzKeyVault', 'Prompt', 'Environment')]
        [string[]] $Source = @('Bitwarden'),
        [ValidateSet('Password', 'Notes')]
        [string] $BitwardenField = 'Password',
        [string] $EnvironmentVariable,
        [string] $VaultName,
        [switch] $NonInteractive,
        [switch] $AsSecureString,
        # Throw instead of returning $null when no source has the secret.
        [switch] $Required
    )
    $value = $null
    foreach ($s in $Source) {
        switch ($s) {
            'Bitwarden' {
                $value = Get-KitBwSecret -ItemName $Name -Field $BitwardenField -NonInteractive:$NonInteractive
            }
            'AzKeyVault' {
                if (-not $VaultName) { throw 'Get-KitSecret: -VaultName is required for the AzKeyVault source.' }
                if (-not (Get-Command -Name 'Get-AzKeyVaultSecret' -ErrorAction SilentlyContinue)) {
                    Write-Warning 'Az.KeyVault is not installed; skipping the Key Vault source.'
                } else {
                    try { $value = Get-AzKeyVaultSecret -VaultName $VaultName -Name $Name -AsPlainText -ErrorAction Stop }
                    catch { Write-Warning ("Key Vault '{0}': could not read secret '{1}': {2}" -f $VaultName, $Name, $_.Exception.Message) }
                }
            }
            'Prompt' {
                if ($NonInteractive -or -not (Test-KitInteractive)) {
                    Write-Verbose 'Skipping the prompt source: non-interactive run.'
                } else {
                    $secure = Read-Host -Prompt "Enter $Name (input is hidden)" -AsSecureString
                    $plain = (New-Object System.Net.NetworkCredential('', $secure)).Password
                    if ($plain) { $value = $plain }
                }
            }
            'Environment' {
                if (-not $EnvironmentVariable) { throw 'Get-KitSecret: -EnvironmentVariable is required for the Environment source.' }
                $fromEnv = [Environment]::GetEnvironmentVariable($EnvironmentVariable)
                if ($fromEnv) {
                    Write-Warning ("Using {0} from the environment for '{1}'. Prefer a vault (see CONVENTIONS.md, Secrets)." -f $EnvironmentVariable, $Name)
                    $value = $fromEnv
                }
            }
        }
        if ($value) { break }
    }
    if (-not $value) {
        if ($Required) { throw ("Secret '{0}' was not found in: {1}." -f $Name, ($Source -join ', ')) }
        return $null
    }
    if ($AsSecureString) {
        $secureValue = New-Object System.Security.SecureString
        foreach ($ch in $value.ToCharArray()) { $secureValue.AppendChar($ch) }
        $secureValue.MakeReadOnly()
        return $secureValue
    }
    return $value
}

function New-KitBwSecret {
    <#
    .SYNOPSIS
        Stores a secret as a Bitwarden login item (password field), refusing duplicate names.
    .NOTES
        Lesson L-006: an object from 'bw get template item' has no login property, so setting
        $item.login throws and a broken item is saved anyway. Built twice by hand (2026-12-14,
        2026-12-18). This builds the item from a hashtable instead. Needs an unlocked vault.
    .EXAMPLE
        New-KitBwSecret -Name 'NVD API Key' -Secret (Read-Host 'Key' -AsSecureString)
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][securestring] $Secret,
        [string] $UserName
    )
    $list = Invoke-KitBw -ArgumentList 'list', 'items', '--search', $Name
    if ($list.ExitCode -ne 0) { throw "Bitwarden: could not list items ($($list.StdErr)). Is the vault unlocked?" }
    # Assign first: Windows PowerShell 5.1 ConvertFrom-Json emits a JSON array as one object (L-001).
    $items = $list.StdOut | ConvertFrom-Json
    $existing = @($items | Where-Object { $_.name -eq $Name })
    if ($existing.Count -gt 0) {
        throw ("Bitwarden already has {0} item(s) named '{1}'. A second one makes 'bw get password' ambiguous; edit or delete the existing item first." -f $existing.Count, $Name)
    }
    $plain = (New-Object System.Net.NetworkCredential('', $Secret)).Password
    $item = [ordered]@{
        type           = 1
        name           = $Name
        notes          = $null
        favorite       = $false
        organizationId = $null
        folderId       = $null
        login          = [ordered]@{ username = $UserName; password = $plain; uris = @() }
    }
    if (-not $PSCmdlet.ShouldProcess($Name, 'Create Bitwarden login item')) { return }
    $json = $item | ConvertTo-Json -Depth 5 -Compress
    $plain = $null
    $encoded = Invoke-KitBw -ArgumentList 'encode' -InputText $json
    $json = $null
    if ($encoded.ExitCode -ne 0) { throw 'Bitwarden: bw encode failed.' }
    $created = Invoke-KitBw -ArgumentList 'create', 'item', $encoded.StdOut.Trim()
    if ($created.ExitCode -ne 0) { throw ("Bitwarden: could not create '{0}': {1}" -f $Name, $created.StdErr) }
    $null = Invoke-KitBw -ArgumentList 'sync'
    $check = Invoke-KitBw -ArgumentList 'get', 'password', $Name
    if ($check.ExitCode -ne 0) { throw ("Bitwarden: '{0}' was created but can't be read back." -f $Name) }
    Write-Verbose "Stored and verified Bitwarden item '$Name'."
}

#endregion

#region Check results and reports -------------------------------------------------------------------

function Clear-KitCheckResult {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PSCmdlet.ShouldProcess('check results', 'Clear')) { $script:CheckResults.Clear() }
}

function Add-KitCheckResult {
    <#
    .SYNOPSIS
        Records one check result. Shape merges avd-landing-zone Add-AvdCheckResult and WinHealth rows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Id,
        [Parameter(Mandatory)][string] $Category,
        [Parameter(Mandatory)][string] $Check,
        [Parameter(Mandatory)][ValidateSet('Pass', 'Fail', 'Warn', 'Fixed', 'Skip', 'Unknown')][string] $Status,
        [AllowEmptyString()][string] $Value = '',
        [AllowEmptyString()][string] $Detail = '',
        # What the reader should do about a Fail or Warn.
        [AllowEmptyString()][string] $Advice = '',
        [switch] $NeedsAdmin,
        # Rows for a detail table in the report (objects with the same properties).
        [object[]] $Items = @(),
        [hashtable] $Data = @{},
        [switch] $PassThru
    )
    $row = [pscustomobject][ordered]@{
        id         = $Id
        category   = $Category
        check      = $Check
        status     = $Status
        value      = $Value
        detail     = $Detail
        advice     = $Advice
        needsAdmin = [bool]$NeedsAdmin
        items      = @($Items | Where-Object { $null -ne $_ })
        data       = $Data
    }
    $script:CheckResults.Add($row)
    if ($PassThru) { $row }
}

function Get-KitCheckResult {
    <#
    .SYNOPSIS
        Emits each recorded check result. Collect with @(Get-KitCheckResult).
    .NOTES
        Lesson L-001: it emits items rather than 'return , $array', so piping it into Where-Object works.
    #>
    [CmdletBinding()]
    param([string[]] $Status)
    foreach ($row in $script:CheckResults) {
        if (-not $Status -or $Status -contains $row.status) { $row }
    }
}

function Write-KitCheckSummary {
    <#
    .SYNOPSIS
        Prints the results grouped by category, then a count per status.
    #>
    [CmdletBinding()]
    param()
    $colors = @{ Pass = 'Green'; Fixed = 'Green'; Warn = 'Yellow'; Fail = 'Red'; Skip = 'DarkGray'; Unknown = 'DarkYellow' }
    $rows = @(Get-KitCheckResult)
    foreach ($group in ($rows | Group-Object -Property category)) {
        Write-Host ''
        Write-Host "== $($group.Name)" -ForegroundColor White
        foreach ($r in $group.Group) {
            $line = '  [{0,-7}] {1}' -f $r.status, $r.check
            if ($r.value) { $line += " : $($r.value)" }
            Write-Host $line -ForegroundColor $colors[$r.status]
            if ($r.advice -and $r.status -in 'Fail', 'Warn') { Write-Host "            $($r.advice)" -ForegroundColor DarkGray }
        }
    }
    $counts = foreach ($s in $script:CheckStatuses) {
        $n = @($rows | Where-Object { $_.status -eq $s }).Count
        if ($n) { "$s $n" }
    }
    Write-Host ''
    Write-Host ('Summary: ' + ($counts -join ', '))
}

function ConvertTo-KitHtmlText {
    param([AllowNull()][object] $Value)
    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertTo-KitHtmlReport {
    param([Parameter(Mandatory)] $Report)
    $sb = New-Object System.Text.StringBuilder
    $e = { param($v) ConvertTo-KitHtmlText $v }
    [void]$sb.Append(@'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<style>
body{font-family:Segoe UI,system-ui,sans-serif;margin:2rem;max-width:1100px;color:#1b1b1b}
h1{margin-bottom:.2rem} .meta{color:#555;margin-bottom:1.5rem}
.row{border-left:6px solid #999;padding:.4rem .8rem;margin:.4rem 0;background:#fafafa}
.Pass,.Fixed{border-color:#2e7d32}.Warn{border-color:#f9a825}.Fail{border-color:#c62828}.Skip{border-color:#9e9e9e}.Unknown{border-color:#8d6e63}
.st{font-weight:600;display:inline-block;min-width:4.5rem}.detail{color:#444}.advice{color:#0d47a1}
table{border-collapse:collapse;margin:.4rem 0;font-size:.9rem}td,th{border:1px solid #ddd;padding:.2rem .5rem;text-align:left}
.admin{font-size:.8rem;color:#6a1b9a;margin-left:.5rem}
</style>
'@)
    [void]$sb.Append(('<title>{0}</title></head><body><h1>{0}</h1>' -f (& $e $Report.title)))
    [void]$sb.Append(('<div class="meta">{0} &middot; {1} &middot; {2}</div>' -f (& $e $Report.computer), (& $e $Report.generated), (& $e $Report.summary)))
    foreach ($group in ($Report.results | Group-Object -Property category)) {
        [void]$sb.Append(('<h2>{0}</h2>' -f (& $e $group.Name)))
        foreach ($r in $group.Group) {
            [void]$sb.Append(('<div class="row {0}"><span class="st">{0}</span> {1}' -f (& $e $r.status), (& $e $r.check)))
            if ($r.value) { [void]$sb.Append((': <b>{0}</b>' -f (& $e $r.value))) }
            if ($r.needsAdmin) { [void]$sb.Append('<span class="admin">fix needs admin</span>') }
            if ($r.detail) { [void]$sb.Append(('<div class="detail">{0}</div>' -f (& $e $r.detail))) }
            if ($r.advice) { [void]$sb.Append(('<div class="advice">{0}</div>' -f (& $e $r.advice))) }
            $items = @($r.items)
            if ($items.Count -gt 0) {
                $cols = @($items[0].PSObject.Properties.Name)
                [void]$sb.Append('<table><tr>')
                foreach ($c in $cols) { [void]$sb.Append(('<th>{0}</th>' -f (& $e $c))) }
                [void]$sb.Append('</tr>')
                foreach ($it in $items) {
                    [void]$sb.Append('<tr>')
                    foreach ($c in $cols) { [void]$sb.Append(('<td>{0}</td>' -f (& $e $it.$c))) }
                    [void]$sb.Append('</tr>')
                }
                [void]$sb.Append('</table>')
            }
            [void]$sb.Append('</div>')
        }
    }
    [void]$sb.Append('</body></html>')
    return $sb.ToString()
}

function Export-KitReport {
    <#
    .SYNOPSIS
        Writes the recorded check results as a JSON file and a self-contained HTML file.
    .DESCRIPTION
        Schema 'scriptkit.report/1': title, tool, version, computer, generated (UTC, ISO 8601),
        summary, results[]. HTML needs no internet and escapes every value. Both files are UTF-8
        without a BOM. Returns the two paths.
    .NOTES
        From WinHealth's HTML report writer, minus its Out-File BOM (lesson L-005).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Directory,
        [Parameter(Mandatory)][string] $Name,
        [string] $Title = $Name,
        [string] $Version = '0.0.0',
        [hashtable] $Extra = @{}
    )
    $rows = @(Get-KitCheckResult)
    $counts = foreach ($s in $script:CheckStatuses) {
        $n = @($rows | Where-Object { $_.status -eq $s }).Count
        if ($n) { "$s $n" }
    }
    $report = [ordered]@{
        schema    = 'scriptkit.report/1'
        title     = $Title
        tool      = $Name
        version   = $Version
        computer  = [Environment]::MachineName
        generated = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        summary   = ($counts -join ', ')
        results   = $rows
    }
    foreach ($k in $Extra.Keys) { $report[$k] = $Extra[$k] }
    $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
    $jsonPath = Join-Path $Directory "$Name-$stamp.json"
    $htmlPath = Join-Path $Directory "$Name-$stamp.html"
    if ($PSCmdlet.ShouldProcess($Directory, 'Write report')) {
        Write-KitUtf8File -Path $jsonPath -Value ($report | ConvertTo-Json -Depth 8) -WhatIf:$false
        Write-KitUtf8File -Path $htmlPath -Value (ConvertTo-KitHtmlReport -Report ([pscustomobject]$report)) -WhatIf:$false
    }
    [pscustomobject]@{ Json = $jsonPath; Html = $htmlPath }
}

#endregion

#region Run record and fixes ------------------------------------------------------------------------

function Open-KitRunRecord {
    <#
    .SYNOPSIS
        Starts a structured record of what this run did. Steps are added with Add-KitRunStep.
    .NOTES
        From avd-landing-zone Start-AvdRunJournal and ps-scripts Write-HealthLog (exit codes per step).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $Directory,
        [hashtable] $Parameters = @{}
    )
    $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
    $safeParams = @{}
    foreach ($k in $Parameters.Keys) {
        # Never record values of parameters that look like secrets.
        $safeParams[$k] = if ($k -match '(?i)key|token|secret|password|credential') { '<redacted>' } else { [string]$Parameters[$k] }
    }
    [pscustomobject]@{
        schema     = 'scriptkit.run/1'
        name       = $Name
        path       = (Join-Path $Directory "$Name-run-$stamp.json")
        started    = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        computer   = [Environment]::MachineName
        user       = [Environment]::UserName
        elevated   = (Test-KitIsAdmin)
        powershell = $PSVersionTable.PSVersion.ToString()
        parameters = $safeParams
        steps      = New-Object System.Collections.Generic.List[object]
        finished   = $null
        outcome    = $null
    }
}

function Add-KitRunStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Record,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][ValidateSet('Succeeded', 'Failed', 'Skipped', 'Declined')][string] $Status,
        [AllowNull()][Nullable[int]] $ExitCode,
        [AllowEmptyString()][string] $Detail = '',
        # Where the backup taken before this step lives, so the step can be undone.
        [AllowEmptyString()][string] $Backup = ''
    )
    $Record.steps.Add([pscustomobject][ordered]@{
            time     = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            name     = $Name
            status   = $Status
            exitCode = $ExitCode
            detail   = $Detail
            backup   = $Backup
        })
}

function Complete-KitRunRecord {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] $Record,
        [ValidateSet('Succeeded', 'Failed', 'Partial')][string] $Outcome = 'Succeeded'
    )
    $Record.finished = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $Record.outcome = $Outcome
    $out = [ordered]@{
        schema     = $Record.schema
        name       = $Record.name
        started    = $Record.started
        finished   = $Record.finished
        outcome    = $Record.outcome
        computer   = $Record.computer
        user       = $Record.user
        elevated   = $Record.elevated
        powershell = $Record.powershell
        parameters = $Record.parameters
        steps      = $Record.steps.ToArray()
    }
    if ($PSCmdlet.ShouldProcess($Record.path, 'Write run record')) {
        Write-KitUtf8File -Path $Record.path -Value ($out | ConvertTo-Json -Depth 6) -WhatIf:$false
    }
    return $Record.path
}

function Invoke-KitFix {
    <#
    .SYNOPSIS
        Applies one fix after confirming it, taking a backup first, and records the outcome.
    .DESCRIPTION
        ConfirmImpact is High, so each fix asks on its own ("one fix at a time") unless the caller
        passes -Confirm:$false. -WhatIf shows what would change. A fix that needs admin is skipped
        with a clear message when the session isn't elevated. Says plainly when a fix can't be undone.
    .NOTES
        Design rules from WinHealth and avd-landing-zone CONTRIBUTING; backup-before-change from
        HardeningKitty.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)][string] $Id,
        [Parameter(Mandatory)][string] $Description,
        [Parameter(Mandatory)][scriptblock] $Fix,
        # Returns a path or a short description of what it saved. Runs before the fix.
        [scriptblock] $Backup,
        [switch] $NeedsAdmin,
        [switch] $Irreversible,
        $Record
    )
    if ($NeedsAdmin -and -not (Test-KitIsAdmin)) {
        Write-Warning "$Id needs an elevated window; skipped. Run again as administrator to apply it."
        if ($Record) { Add-KitRunStep -Record $Record -Name $Id -Status Skipped -Detail 'needs admin' }
        return $false
    }
    $what = $Description
    if ($Irreversible) { $what += ' (this cannot be undone)' }
    if (-not $PSCmdlet.ShouldProcess($what, "Apply fix $Id")) {
        if ($Record -and -not $WhatIfPreference) { Add-KitRunStep -Record $Record -Name $Id -Status Declined }
        return $false
    }
    $backupInfo = ''
    try {
        if ($Backup) { $backupInfo = [string](& $Backup) }
        $null = & $Fix
        if ($Record) { Add-KitRunStep -Record $Record -Name $Id -Status Succeeded -Backup $backupInfo }
        return $true
    } catch {
        if ($Record) { Add-KitRunStep -Record $Record -Name $Id -Status Failed -Detail $_.Exception.Message -Backup $backupInfo }
        Write-Warning ("Fix {0} failed: {1}" -f $Id, $_.Exception.Message)
        return $false
    }
}

#endregion

#region GitHub --------------------------------------------------------------------------------------

function New-KitPullRequest {
    <#
    .SYNOPSIS
        Opens a pull request with gh, passing the body through a UTF-8 file so Markdown survives.
    .NOTES
        Lesson L-003: in PowerShell, --body "..." loses backticks and $ text. Recorded four times.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $Title,
        [Parameter(Mandatory)][string] $Body,
        [string] $Base,
        [string] $Head,
        [string] $Repo,
        [switch] $Draft
    )
    Assert-KitTool -Name gh -InstallHint 'winget install GitHub.cli'
    $bodyFile = [IO.Path]::Combine([IO.Path]::GetTempPath(), ('kit-pr-{0}.md' -f [guid]::NewGuid().ToString('N')))
    try {
        Write-KitUtf8File -Path $bodyFile -Value $Body -WhatIf:$false
        $ghArgs = @('pr', 'create', '--title', $Title, '--body-file', $bodyFile)
        if ($Base) { $ghArgs += @('--base', $Base) }
        if ($Head) { $ghArgs += @('--head', $Head) }
        if ($Repo) { $ghArgs += @('--repo', $Repo) }
        if ($Draft) { $ghArgs += '--draft' }
        if ($PSCmdlet.ShouldProcess($Title, 'Open pull request')) {
            return (Invoke-KitNative -FilePath gh -ArgumentList $ghArgs).StdOut.Trim()
        }
    } finally {
        Remove-Item -LiteralPath $bodyFile -ErrorAction SilentlyContinue
    }
}

#endregion

Export-ModuleMember -Function @(
    'Test-KitIsAdmin', 'Test-KitInteractive', 'Update-KitSessionPath', 'Assert-KitTool',
    'Invoke-KitNative', 'Test-KitTransientError', 'Invoke-KitWithRetry',
    'Write-KitUtf8File',
    'Get-KitSecret', 'New-KitBwSecret',
    'Clear-KitCheckResult', 'Add-KitCheckResult', 'Get-KitCheckResult', 'Write-KitCheckSummary', 'Export-KitReport',
    'Open-KitRunRecord', 'Add-KitRunStep', 'Complete-KitRunRecord', 'Invoke-KitFix',
    'New-KitPullRequest'
)
