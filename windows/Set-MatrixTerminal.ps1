#requires -Version 7.0
# Research project, use at your own risk, no warranty.
# Configures the current user's Windows Terminal and PowerShell profile, and installs a set of
# command-line tools (fzf, zoxide, ripgrep, fd, jq, delta, lazygit, gh) with winget.
# Run it from a normal, non-elevated window: per-user installs and $PROFILE edits made from an
# elevated window can land in a different account's profile.
# Windows Terminal settings are rewritten as JSON; comments and formatting are not retained.
# -SkipTools leaves out the tool installs, the PSFzf module, the profile lines and the git pager.
[CmdletBinding()]
param([switch] $SkipTools)

$ErrorActionPreference = 'Stop'

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this from a normal (non-elevated) PowerShell window so it configures your own profile.'
}

# winget ids, installed only when missing.
$cliTools = @(
    'junegunn.fzf'            # fuzzy finder (Ctrl+T files, Ctrl+R history)
    'ajeetdsouza.zoxide'      # z <part of a folder name> to jump there
    'BurntSushi.ripgrep.MSVC' # rg: fast text search
    'sharkdp.fd'              # fd: fast file search
    'jqlang.jq'               # jq: read and filter JSON
    'dandavison.delta'        # readable git diffs
    'JesseDuffield.lazygit'   # git in a terminal UI
    'GitHub.cli'              # gh
)

function ConvertFrom-JsoncText {
    param([Parameter(Mandatory)][string] $Text)

    # Remove comments outside strings while preserving line breaks.
    $clean = [System.Text.StringBuilder]::new()
    $inString = $false
    $escaped = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            [void]$clean.Append($ch)
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
            continue
        }
        if ($ch -eq '"') {
            $inString = $true
            [void]$clean.Append($ch)
            continue
        }
        if ($ch -eq '/' -and $i + 1 -lt $Text.Length) {
            $next = $Text[$i + 1]
            if ($next -eq '/') {
                [void]$clean.Append('  ')
                $i += 2
                while ($i -lt $Text.Length -and $Text[$i] -ne "`n" -and $Text[$i] -ne "`r") {
                    [void]$clean.Append(' ')
                    $i++
                }
                if ($i -lt $Text.Length) { [void]$clean.Append($Text[$i]) }
                continue
            }
            if ($next -eq '*') {
                [void]$clean.Append('  ')
                $i += 2
                $closed = $false
                while ($i -lt $Text.Length) {
                    if ($Text[$i] -eq '*' -and $i + 1 -lt $Text.Length -and $Text[$i + 1] -eq '/') {
                        [void]$clean.Append('  ')
                        $i++
                        $closed = $true
                        break
                    }
                    $c = $Text[$i]
                    [void]$clean.Append($(if ($c -eq "`n" -or $c -eq "`r") { $c } else { ' ' }))
                    $i++
                }
                if (-not $closed) { throw 'Unterminated block comment in Windows Terminal settings.' }
                continue
            }
        }
        [void]$clean.Append($ch)
    }

    # JSONC permits trailing commas; remove them outside strings.
    $source = $clean.ToString()
    $result = [System.Text.StringBuilder]::new()
    $inString = $false
    $escaped = $false
    for ($i = 0; $i -lt $source.Length; $i++) {
        $ch = $source[$i]
        if ($inString) {
            [void]$result.Append($ch)
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
            continue
        }
        if ($ch -eq '"') {
            $inString = $true
            [void]$result.Append($ch)
        } elseif ($ch -eq ',') {
            $j = $i + 1
            while ($j -lt $source.Length -and [char]::IsWhiteSpace($source[$j])) { $j++ }
            if ($j -lt $source.Length -and ($source[$j] -eq '}' -or $source[$j] -eq ']')) {
                [void]$result.Append(' ')
            } else {
                [void]$result.Append($ch)
            }
        } else {
            [void]$result.Append($ch)
        }
    }
    return $result.ToString()
}

function Backup-IfPresent {
    param([Parameter(Mandatory)][string] $Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $backup = "$Path.bak.$script:BackupSuffix"
        Copy-Item -LiteralPath $Path -Destination $backup
        Write-Output "Backup: $backup"
    }
}

if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    throw 'LOCALAPPDATA is unavailable; cannot locate Windows Terminal settings.'
}

$settingsCandidates = @(
    (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
    (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json')
)
$settingsPath = $settingsCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $settingsPath) {
    throw 'Windows Terminal settings.json was not found in the standard per-user locations.'
}

$settings = (ConvertFrom-JsoncText (Get-Content -LiteralPath $settingsPath -Raw -Encoding utf8)) |
    ConvertFrom-Json -AsHashtable
if ($settings -isnot [System.Collections.IDictionary]) { throw 'Expected a JSON object in settings.json.' }

if (-not $settings.Contains('profiles') -or $null -eq $settings['profiles']) {
    $settings['profiles'] = [ordered]@{}
}
if ($settings['profiles'] -isnot [System.Collections.IDictionary]) { throw 'The profiles setting is not an object.' }
if (-not $settings['profiles'].Contains('defaults') -or $null -eq $settings['profiles']['defaults']) {
    $settings['profiles']['defaults'] = [ordered]@{}
}
if ($settings['profiles']['defaults'] -isnot [System.Collections.IDictionary]) {
    throw 'The profiles.defaults setting is not an object.'
}

$matrixScheme = [ordered]@{
    name = 'Matrix'; background = '#000000'; foreground = '#00FF41'
    cursorColor = '#00FF41'; selectionBackground = '#003B00'
    black = '#0D0208'; red = '#003B00'; green = '#008F11'; yellow = '#00FF41'
    blue = '#003B00'; purple = '#00CC33'; cyan = '#00FF41'; white = '#00FF41'
    brightBlack = '#006B00'; brightRed = '#00CC33'; brightGreen = '#00FF41'; brightYellow = '#39FF14'
    brightBlue = '#00CC33'; brightPurple = '#00FF41'; brightCyan = '#39FF14'; brightWhite = '#CCFFCC'
}
$settings['profiles']['defaults']['colorScheme'] = 'Matrix'
$schemes = @($settings['schemes'] | Where-Object { $null -ne $_ -and $_['name'] -ne 'Matrix' })
$settings['schemes'] = @($schemes) + @($matrixScheme)
$serializedSettings = ConvertTo-Json -InputObject $settings -Depth 100
$null = $serializedSettings | ConvertFrom-Json -AsHashtable

$rainPath = Join-Path $HOME 'matrix-rain.ps1'
$profilePath = $PROFILE
$profileDirectory = Split-Path -Parent $profilePath
if (-not (Test-Path -LiteralPath $profileDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $profileDirectory -Force | Out-Null
}

$beginMarker = '### BEGIN MATRIX SETUP ###'
$endMarker = '### END MATRIX SETUP ###'
$quotedRainPath = $rainPath.Replace("'", "''")
$profileBlock = @"
$beginMarker
function matrix {
    & '$quotedRainPath'
}
$endMarker
"@
$profileText = if (Test-Path -LiteralPath $profilePath -PathType Leaf) {
    Get-Content -LiteralPath $profilePath -Raw -Encoding utf8
} else { '' }

function Merge-ProfileBlock {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Text,
        [Parameter(Mandatory)][string] $Begin,
        [Parameter(Mandatory)][string] $End,
        [Parameter(Mandatory)][string] $Block,
        [Parameter(Mandatory)][string] $Name
    )
    $pattern = '(?s)' + [regex]::Escape($Begin) + '.*?' + [regex]::Escape($End)
    $found = [regex]::Matches($Text, $pattern)
    if ($found.Count -gt 1) { throw "Multiple $Name blocks found in the PowerShell profile; edit it manually first." }
    if ($found.Count -eq 1) {
        $m = $found[0]
        return $Text.Remove($m.Index, $m.Length).Insert($m.Index, $Block)
    }
    if ($Text.Contains($Begin) -or $Text.Contains($End)) {
        throw "An incomplete $Name block exists in the PowerShell profile; edit it manually first."
    }
    if ($Text.Length -gt 0 -and -not $Text.EndsWith("`n")) { $Text += [Environment]::NewLine }
    return $Text + $Block
}

$profileText = Merge-ProfileBlock -Text $profileText -Begin $beginMarker -End $endMarker -Block $profileBlock -Name 'Matrix'

if (-not $SkipTools) {
    # Each line checks that its tool is present, so the profile still loads on a PC without them.
    $toolsBlock = @'
### BEGIN CLI TOOLS ###
if (Get-Module -ListAvailable -Name PSFzf) {
    Import-Module PSFzf
    Set-PsFzfOption -PSReadlineChordProvider 'Ctrl+t' -PSReadlineChordReverseHistory 'Ctrl+r'
}
if (Get-Command zoxide -ErrorAction SilentlyContinue) {
    Invoke-Expression (& { (zoxide init powershell | Out-String) })
}
### END CLI TOOLS ###
'@
    $profileText = Merge-ProfileBlock -Text $profileText -Begin '### BEGIN CLI TOOLS ###' -End '### END CLI TOOLS ###' -Block $toolsBlock -Name 'CLI tools'
}

$rainScript = @'
$ErrorActionPreference = 'Stop'
$oldColor = $null
$oldCursor = $null
$oldPosition = $null
try {
    $oldColor = [Console]::ForegroundColor
    $oldCursor = [Console]::CursorVisible
    $oldPosition = [Console]::GetCursorPosition()
    $width = [Console]::WindowWidth
    $height = [Console]::WindowHeight
    if ($width -lt 1 -or $height -lt 2) { throw 'The terminal window is too small for the animation.' }

    $glyphs = 'アカサタナハマヤラワ012345789:・=*+-<>'
    $drops = [int[]]::new($width)
    for ($x = 0; $x -lt $width; $x++) { $drops[$x] = Get-Random -Minimum 0 -Maximum $height }
    Clear-Host
    [Console]::CursorVisible = $false
    while ($true) {
        for ($x = 0; $x -lt $width; $x++) {
            $y = $drops[$x]
            if ($y -ge 0 -and $y -lt $height) {
                $tail = $y - 4
                if ($tail -ge 0) {
                    [Console]::SetCursorPosition($x, $tail)
                    [Console]::ForegroundColor = [ConsoleColor]::DarkGreen
                    [Console]::Write(' ')
                }
                [Console]::SetCursorPosition($x, $y)
                [Console]::ForegroundColor = [ConsoleColor]::Green
                [Console]::Write($glyphs[(Get-Random -Minimum 0 -Maximum $glyphs.Length)])
            }
            $drops[$x]++
            if ($drops[$x] -ge $height) { $drops[$x] = - (Get-Random -Minimum 0 -Maximum $height) }
        }
        Start-Sleep -Milliseconds 70
    }
} finally {
    if ($null -ne $oldColor) { try { [Console]::ForegroundColor = $oldColor } catch {} }
    if ($null -ne $oldCursor) { try { [Console]::CursorVisible = $oldCursor } catch {} }
    if ($null -ne $oldPosition) {
        try {
            $x = [Math]::Min($oldPosition.Left, [Console]::BufferWidth - 1)
            $y = [Math]::Min($oldPosition.Top, [Console]::BufferHeight - 1)
            [Console]::SetCursorPosition([Math]::Max(0, $x), [Math]::Max(0, $y))
        } catch {}
    }
}
'@

$script:BackupSuffix = (Get-Date -Format 'yyyyMMdd-HHmmss') + '.' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Backup-IfPresent -Path $settingsPath
Backup-IfPresent -Path $profilePath
Backup-IfPresent -Path $rainPath

[System.IO.File]::WriteAllText($rainPath, $rainScript, [System.Text.UTF8Encoding]::new($false))
[System.IO.File]::WriteAllText($profilePath, $profileText, [System.Text.UTF8Encoding]::new($false))
$tempSettingsPath = "$settingsPath.tmp.$([guid]::NewGuid().ToString('N'))"
try {
    [System.IO.File]::WriteAllText($tempSettingsPath, $serializedSettings, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tempSettingsPath -Destination $settingsPath -Force
} finally {
    if (Test-Path -LiteralPath $tempSettingsPath) { Remove-Item -LiteralPath $tempSettingsPath -Force }
}

Write-Output 'Matrix theme configured. Open a new PowerShell 7 session and type matrix; press Ctrl+C to stop.'

if ($SkipTools) { return }

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'winget was not found. Install App Installer from the Microsoft Store, then run this again.'
}
$failed = [System.Collections.Generic.List[string]]::new()
foreach ($id in $cliTools) {
    $null = winget list --id $id --exact --source winget --accept-source-agreements --disable-interactivity 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Output "Already installed: $id"
        continue
    }
    Write-Output "Installing: $id"
    winget install --id $id --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "winget could not install $id (exit code $LASTEXITCODE)."
        $failed.Add($id)
    }
}

if (Get-Module -ListAvailable -Name PSFzf) {
    Write-Output 'Already installed: PSFzf module'
} else {
    Write-Output 'Installing: PSFzf module (current user)'
    Install-Module -Name PSFzf -Scope CurrentUser -Repository PSGallery -Force
}

# delta as git's pager. Undo with: git config --global --unset core.pager (and the others below).
$gitExe = Get-Command git -ErrorAction SilentlyContinue
if (-not $gitExe) {
    Write-Warning 'git was not found, so delta was not set as its pager.'
} else {
    $oldPager = git config --global --get core.pager
    if ($oldPager -and $oldPager -ne 'delta') { Write-Output "Replacing git core.pager (was: $oldPager)" }
    git config --global core.pager delta
    git config --global interactive.diffFilter 'delta --color-only'
    git config --global delta.navigate true
    git config --global merge.conflictStyle zdiff3
    Write-Output 'git now shows diffs through delta.'
}

if ($failed.Count -gt 0) {
    throw "These tools did not install: $($failed -join ', '). Run winget install --id <id> --exact to see why."
}
Write-Output 'CLI tools ready. Open a new terminal tab so PATH and the profile reload, then try Ctrl+T, Ctrl+R and z.'
