#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
    Custom PSScriptAnalyzer rules: each one turns a lesson in LESSONS.md into a check that fails the
    build. Run them with:

        Invoke-ScriptAnalyzer -Path <file> -Settings kit/analyzer/PSScriptAnalyzerSettings.psd1

    (the settings file loads this module through CustomRulePath).

    Adding a rule: write a Measure-Kit* function that takes a ScriptBlockAst and returns
    DiagnosticRecords, add a fixture test in kit/tests/KitRules.Tests.ps1, and name the rule in the
    lesson's Guard field.
#>

Set-StrictMode -Version Latest

$script:HeaderText = 'Research project, use at your own risk, no warranty'

function ConvertTo-KitDiagnostic {
    param(
        [Parameter(Mandatory)][string] $Message,
        [Parameter(Mandatory)] $Extent,
        [Parameter(Mandatory)][string] $RuleName,
        [ValidateSet('Information', 'Warning', 'Error')][string] $Severity = 'Warning'
    )
    [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
        Message  = $Message
        Extent   = $Extent
        RuleName = $RuleName
        Severity = $Severity
    }
}

function Test-KitIsRootScript {
    # True for the outermost script block of a .ps1 file (not modules, manifests or nested blocks).
    param($Ast)
    if ($null -ne $Ast.Parent) { return $false }
    $file = $Ast.Extent.File
    if (-not $file) { return $true }
    return ([IO.Path]::GetExtension($file) -eq '.ps1')
}

function Get-KitCommandArgumentText {
    # The literal text of each argument of a command call, lower-cased.
    param($CommandAst)
    foreach ($el in $CommandAst.CommandElements) { ([string]$el.Extent.Text).Trim('"', "'").ToLowerInvariant() }
}

<#
.DESCRIPTION
    L-005: Set-Content, Add-Content and Out-File with -Encoding UTF8 write a BOM in Windows
    PowerShell 5.1. Use Write-KitUtf8File, or [IO.File]::WriteAllText with UTF8Encoding($false).
#>
function Measure-KitUtf8BomWrite {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    # The analyzer calls rules for every script block; search the whole file once, from the root.
    if ($null -ne $ScriptBlockAst.Parent) { return }
    $calls = $ScriptBlockAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -in @('Set-Content', 'Add-Content', 'Out-File')
        }, $true)
    foreach ($call in $calls) {
        $elements = @($call.CommandElements)
        for ($i = 0; $i -lt $elements.Count - 1; $i++) {
            $el = $elements[$i]
            if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and $el.ParameterName -like 'Enc*') {
                $value = if ($el.Argument) { $el.Argument.Extent.Text } else { $elements[$i + 1].Extent.Text }
                if ($value.Trim('"', "'") -match '^(?i)utf8$') {
                    ConvertTo-KitDiagnostic -RuleName 'KitUtf8BomWrite' -Extent $call.Extent -Message (
                        "$($call.GetCommandName()) -Encoding UTF8 writes a BOM in Windows PowerShell 5.1 (LESSONS.md L-005). Use Write-KitUtf8File.")
                }
            }
        }
    }
}

<#
.DESCRIPTION
    L-003: gh pr create/edit --body "<markdown>" loses backticks and $ text in PowerShell.
    Use --body-file (New-KitPullRequest does).
#>
function Measure-KitGhInlineBody {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    # The analyzer calls rules for every script block; search the whole file once, from the root.
    if ($null -ne $ScriptBlockAst.Parent) { return }
    $calls = $ScriptBlockAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('gh', 'gh.exe')
        }, $true)
    foreach ($call in $calls) {
        $words = @(Get-KitCommandArgumentText -CommandAst $call)
        if ($words -contains 'pr' -and ($words -contains '--body' -or $words -contains '-b')) {
            ConvertTo-KitDiagnostic -RuleName 'KitGhInlineBody' -Extent $call.Extent -Message (
                'gh pr --body from PowerShell mangles Markdown (LESSONS.md L-003). Use --body-file or New-KitPullRequest.')
        }
    }
}

<#
.DESCRIPTION
    L-006: building a Bitwarden item from 'bw get template item' fails (no login property) and
    still saves a broken item. Use New-KitBwSecret.
#>
function Measure-KitBwTemplateItem {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    # The analyzer calls rules for every script block; search the whole file once, from the root.
    if ($null -ne $ScriptBlockAst.Parent) { return }
    $calls = $ScriptBlockAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('bw', 'bw.exe')
        }, $true)
    foreach ($call in $calls) {
        $words = @(Get-KitCommandArgumentText -CommandAst $call)
        if (($words -join ' ') -match '\bget template item\b') {
            ConvertTo-KitDiagnostic -RuleName 'KitBwTemplateItem' -Extent $call.Extent -Message (
                "Don't build Bitwarden items from 'bw get template item' (LESSONS.md L-006). Use New-KitBwSecret.")
        }
    }
}

<#
.DESCRIPTION
    L-001: 'return , $x' sends the array as one object, so callers that pipe the result filter the
    array as a whole. Emit items instead.
#>
function Measure-KitReturnCommaArray {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    # The analyzer calls rules for every script block; search the whole file once, from the root.
    if ($null -ne $ScriptBlockAst.Parent) { return }
    $returns = $ScriptBlockAst.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.ReturnStatementAst] -and $n.Pipeline -and
            $n.Pipeline.Extent.Text -match '^\s*,'
        }, $true)
    foreach ($r in $returns) {
        ConvertTo-KitDiagnostic -RuleName 'KitReturnCommaArray' -Extent $r.Extent -Message (
            "'return , `$array' wraps the array in another array for piped callers (LESSONS.md L-001). Emit the items, or suppress this rule with a justification.")
    }
}

<#
.DESCRIPTION
    Every script declares the PowerShell it targets with #Requires -Version (CONVENTIONS.md).
#>
function Measure-KitRequiresVersion {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    if (-not (Test-KitIsRootScript -Ast $ScriptBlockAst)) { return }
    $req = $ScriptBlockAst.ScriptRequirements
    if (-not $req -or -not $req.RequiredPSVersion) {
        ConvertTo-KitDiagnostic -RuleName 'KitRequiresVersion' -Extent $ScriptBlockAst.Extent -Message (
            'Declare the target PowerShell on the first line: #Requires -Version 5.1 or #Requires -Version 7.4 (CONVENTIONS.md, Versions).')
    }
}

<#
.DESCRIPTION
    Every script starts with the research-project notice within its first 10 lines (CONVENTIONS.md).
#>
function Measure-KitHeader {
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.Language.ScriptBlockAst] $ScriptBlockAst)
    if (-not (Test-KitIsRootScript -Ast $ScriptBlockAst)) { return }
    $head = (($ScriptBlockAst.Extent.Text -split "`n") | Select-Object -First 10) -join "`n"
    if ($head -notmatch [regex]::Escape($script:HeaderText)) {
        $message = "The first 10 lines must include '$($script:HeaderText)' (CONVENTIONS.md, Header)."
        if ($head -match 'Personal project, not for production use') { $message += ' Replace the old personal-project line.' }
        ConvertTo-KitDiagnostic -RuleName 'KitHeader' -Extent $ScriptBlockAst.Extent -Message $message
    }
}

Export-ModuleMember -Function 'Measure-Kit*'
