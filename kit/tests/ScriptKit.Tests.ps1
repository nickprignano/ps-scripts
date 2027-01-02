#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
# Pester 6 tests for ScriptKit. Run with ./build.ps1 (it pins Pester and uses pwsh), never bare Invoke-Pester.

BeforeAll {
    $script:KitRoot = Split-Path -Path $PSScriptRoot -Parent
    Import-Module (Join-Path (Join-Path $script:KitRoot 'ScriptKit') 'ScriptKit.psd1') -Force
}

Describe 'Module surface' {
    It 'exports every function the manifest lists, and nothing else' {
        $manifest = Import-PowerShellDataFile (Join-Path (Join-Path $script:KitRoot 'ScriptKit') 'ScriptKit.psd1')
        $exported = @((Get-Command -Module ScriptKit).Name | Sort-Object)
        $exported | Should -Be @($manifest.FunctionsToExport | Sort-Object)
    }
    It 'targets Windows PowerShell 5.1 and later' {
        (Import-PowerShellDataFile (Join-Path (Join-Path $script:KitRoot 'ScriptKit') 'ScriptKit.psd1')).PowerShellVersion | Should -Be '5.1'
    }
}

Describe 'Write-KitUtf8File (L-005)' {
    It 'writes UTF-8 without a BOM' {
        $p = Join-Path $TestDrive 'a.json'
        Write-KitUtf8File -Path $p -Value ('{"name":"caf' + [char]0x00E9 + '"}')
        $bytes = [IO.File]::ReadAllBytes($p)
        $bytes[0] | Should -Not -Be 0xEF
        [Text.Encoding]::UTF8.GetString($bytes) | Should -BeLike '*caf*'
    }
    It 'joins lines with LF by default and ends with one newline' {
        $p = Join-Path $TestDrive 'b.txt'
        Write-KitUtf8File -Path $p -Value 'one', 'two'
        [IO.File]::ReadAllText($p) | Should -BeExactly "one`ntwo`n"
    }
    It 'creates the parent folder' {
        $p = Join-Path (Join-Path $TestDrive 'new') 'c.txt'
        Write-KitUtf8File -Path $p -Value 'x'
        Test-Path -LiteralPath $p | Should -BeTrue
    }
    It 'appends' {
        $p = Join-Path $TestDrive 'd.txt'
        Write-KitUtf8File -Path $p -Value 'a'
        Write-KitUtf8File -Path $p -Value 'b' -Append
        [IO.File]::ReadAllText($p) | Should -BeExactly "a`nb`n"
    }
}

Describe 'Check results (L-001)' {
    BeforeEach { Clear-KitCheckResult }
    It 'emits one item for one result, so piping filters rows, not the array' {
        Add-KitCheckResult -Id 'a' -Category 'Cat' -Check 'A' -Status Pass
        @(Get-KitCheckResult | Where-Object { $_.status -eq 'Pass' }).Count | Should -Be 1
        (Get-KitCheckResult | Select-Object -First 1).id | Should -Be 'a'
    }
    It 'filters by status' {
        Add-KitCheckResult -Id 'a' -Category 'Cat' -Check 'A' -Status Pass
        Add-KitCheckResult -Id 'b' -Category 'Cat' -Check 'B' -Status Fail
        @(Get-KitCheckResult -Status Fail).id | Should -Be @('b')
    }
    It 'rejects an unknown status' {
        { Add-KitCheckResult -Id 'a' -Category 'Cat' -Check 'A' -Status Broken } | Should -Throw
    }
}

Describe 'Export-KitReport' {
    BeforeAll {
        Clear-KitCheckResult
        Add-KitCheckResult -Id 'x' -Category 'Disk' -Check 'Free <space>' -Status Warn -Value '5 GB' -Advice 'Clean & tidy' `
            -Items @([pscustomobject]@{ Name = '<script>'; Size = 1 })
        $script:paths = Export-KitReport -Directory (Join-Path $TestDrive 'out') -Name 'Demo' -Version '1.2.3'
    }
    It 'writes JSON with the report schema, without a BOM' {
        $bytes = [IO.File]::ReadAllBytes($script:paths.Json)
        $bytes[0] | Should -Not -Be 0xEF
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        # Check the raw text: ConvertFrom-Json in PowerShell 7 turns date strings into DateTime.
        $text | Should -Match '"generated":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"'
        $json = $text | ConvertFrom-Json
        $json.schema | Should -Be 'scriptkit.report/1'
        $json.version | Should -Be '1.2.3'
        @($json.results).Count | Should -Be 1
    }
    It 'escapes every value in the HTML' {
        $html = [IO.File]::ReadAllText($script:paths.Html)
        $html | Should -Match 'Free &lt;space&gt;'
        $html | Should -Match 'Clean &amp; tidy'
        $html | Should -Not -Match '<td><script>'
    }
}

Describe 'Run record and fixes' {
    It 'records steps and redacts secret-looking parameters' {
        $r = Open-KitRunRecord -Name 'job' -Directory $TestDrive -Parameters @{ ApiKey = 'abc123'; Mode = 'x' }
        Add-KitRunStep -Record $r -Name 'step' -Status Succeeded -ExitCode 0
        $path = Complete-KitRunRecord -Record $r
        $text = [IO.File]::ReadAllText($path)
        $text | Should -Not -Match 'abc123'
        ($text | ConvertFrom-Json).steps[0].name | Should -Be 'step'
        ($text | ConvertFrom-Json).outcome | Should -Be 'Succeeded'
    }
    It 'runs the backup before the fix and records both' {
        $r = Open-KitRunRecord -Name 'fix' -Directory $TestDrive
        $script:order = @()
        $ok = Invoke-KitFix -Id 'f1' -Description 'test' -Backup { $script:order += 'backup'; 'saved.reg' } -Fix { $script:order += 'fix' } -Record $r -Confirm:$false
        $ok | Should -BeTrue
        $script:order | Should -Be @('backup', 'fix')
        $r.steps[0].backup | Should -Be 'saved.reg'
        $r.steps[0].status | Should -Be 'Succeeded'
    }
    It 'changes nothing under -WhatIf' {
        $script:ran = $false
        $ok = Invoke-KitFix -Id 'f2' -Description 'test' -Fix { $script:ran = $true } -WhatIf
        $ok | Should -BeFalse
        $script:ran | Should -BeFalse
    }
    It 'skips an admin-only fix when not elevated' {
        Mock -ModuleName ScriptKit Test-KitIsAdmin { $false }
        $script:ran = $false
        $ok = Invoke-KitFix -Id 'f3' -Description 'test' -Fix { $script:ran = $true } -NeedsAdmin -Confirm:$false -WarningAction SilentlyContinue
        $ok | Should -BeFalse
        $script:ran | Should -BeFalse
    }
    It 'records a failed fix without throwing' {
        $r = Open-KitRunRecord -Name 'fail' -Directory $TestDrive
        $ok = Invoke-KitFix -Id 'f4' -Description 'test' -Fix { throw 'boom' } -Record $r -Confirm:$false -WarningAction SilentlyContinue
        $ok | Should -BeFalse
        $r.steps[0].status | Should -Be 'Failed'
        $r.steps[0].detail | Should -Be 'boom'
    }
}

Describe 'Invoke-KitWithRetry' {
    BeforeAll {
        function New-HttpError([int] $Code) {
            $ex = New-Object System.Exception("HTTP $Code")
            $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $Code; Headers = $null })
            New-Object System.Management.Automation.ErrorRecord($ex, 'http', 'NotSpecified', $null)
        }
    }
    It 'retries 429 and 5xx, then succeeds' {
        $script:n = 0
        $codes = @(429, 503)
        $result = Invoke-KitWithRetry -BaseDelaySeconds 0 -WarningAction SilentlyContinue {
            $script:n++
            if ($script:n -le 2) { throw (New-HttpError $codes[$script:n - 1]) }
            'ok'
        }
        $result | Should -Be 'ok'
        $script:n | Should -Be 3
    }
    It 'does not retry a 404' {
        $script:n = 0
        { Invoke-KitWithRetry -BaseDelaySeconds 0 { $script:n++; throw (New-HttpError 404) } } | Should -Throw
        $script:n | Should -Be 1
    }
    It 'stops after MaxAttempts' {
        $script:n = 0
        { Invoke-KitWithRetry -MaxAttempts 3 -BaseDelaySeconds 0 -WarningAction SilentlyContinue { $script:n++; throw (New-HttpError 500) } } | Should -Throw
        $script:n | Should -Be 3
    }
    It 'treats plain errors as permanent' {
        $err = New-Object System.Management.Automation.ErrorRecord((New-Object System.Exception 'nope'), 'x', 'NotSpecified', $null)
        Test-KitTransientError -ErrorRecord $err | Should -BeFalse
    }
}

Describe 'Invoke-KitNative (L-009)' {
    BeforeAll {
        $script:shell = (Get-Process -Id $PID).Path
    }
    It 'returns stdout and exit code, and keeps stderr separate' {
        $r = Invoke-KitNative -FilePath $script:shell -ArgumentList '-NoProfile', '-Command', '[Console]::Out.WriteLine(''out''); [Console]::Error.WriteLine(''err''); exit 0'
        $r.ExitCode | Should -Be 0
        $r.StdOut | Should -Be 'out'
        $r.StdErr | Should -Match 'err'
    }
    It 'throws on a non-zero exit code, even under ErrorActionPreference Stop' {
        $ErrorActionPreference = 'Stop'
        { Invoke-KitNative -FilePath $script:shell -ArgumentList '-NoProfile', '-Command', 'exit 3' } | Should -Throw '*code 3*'
    }
    It 'returns the failure with -AllowFailure' {
        (Invoke-KitNative -FilePath $script:shell -ArgumentList '-NoProfile', '-Command', 'exit 3' -AllowFailure).ExitCode | Should -Be 3
    }
}

Describe 'Get-KitSecret' {
    It 'uses an environment variable only as a warned fallback' {
        $env:KIT_TEST_SECRET = 's3cret'
        try {
            $warnings = $null
            $v = Get-KitSecret -Name 'x' -Source Environment -EnvironmentVariable KIT_TEST_SECRET -WarningVariable warnings -WarningAction SilentlyContinue
            $v | Should -Be 's3cret'
            ($warnings -join ' ') | Should -Match 'KIT_TEST_SECRET'
            ($warnings -join ' ') | Should -Not -Match 's3cret'
        } finally { Remove-Item Env:\KIT_TEST_SECRET }
    }
    It 'returns $null when no source has it, and throws with -Required' {
        Get-KitSecret -Name 'x' -Source Environment -EnvironmentVariable KIT_TEST_MISSING | Should -BeNullOrEmpty
        { Get-KitSecret -Name 'x' -Source Environment -EnvironmentVariable KIT_TEST_MISSING -Required } | Should -Throw '*not found*'
    }
    It 'skips the prompt source in a non-interactive run' {
        Mock -ModuleName ScriptKit Read-Host { throw 'should not prompt' }
        Get-KitSecret -Name 'x' -Source Prompt -NonInteractive | Should -BeNullOrEmpty
    }
    It 'returns a SecureString on request' {
        $env:KIT_TEST_SECRET = 'abc'
        try {
            $s = Get-KitSecret -Name 'x' -Source Environment -EnvironmentVariable KIT_TEST_SECRET -AsSecureString -WarningAction SilentlyContinue
            $s | Should -BeOfType [securestring]
            (New-Object System.Net.NetworkCredential('', $s)).Password | Should -Be 'abc'
        } finally { Remove-Item Env:\KIT_TEST_SECRET }
    }

    Context 'Bitwarden source' {
        BeforeEach {
            # bw must exist on PATH for the source to be tried; a mock alone would be looser than real life (L-007).
            Mock -ModuleName ScriptKit Get-Command { [pscustomobject]@{ Name = 'bw' } } -ParameterFilter { $Name -eq 'bw' }
        }
        It 'reads the password when the vault is unlocked, and never locks a vault it did not unlock' {
            Mock -ModuleName ScriptKit Invoke-KitBw {
                switch ($ArgumentList[0]) {
                    'status' { [pscustomobject]@{ ExitCode = 0; StdOut = '{"status":"unlocked"}'; StdErr = '' } }
                    'get' { [pscustomobject]@{ ExitCode = 0; StdOut = "pw-value`n"; StdErr = '' } }
                    default { throw "unexpected bw $($ArgumentList -join ' ')" }
                }
            }
            Get-KitSecret -Name 'NVD API Key' | Should -Be 'pw-value'
            Should -Invoke -ModuleName ScriptKit Invoke-KitBw -ParameterFilter { $ArgumentList[0] -eq 'lock' } -Times 0
        }
        It 'does not prompt to unlock in a non-interactive run' {
            Mock -ModuleName ScriptKit Read-Host { throw 'should not prompt' }
            Mock -ModuleName ScriptKit Invoke-KitBw { [pscustomobject]@{ ExitCode = 0; StdOut = '{"status":"locked"}'; StdErr = '' } }
            Get-KitSecret -Name 'x' -NonInteractive -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        }
        It 'falls through to the next source when the item is missing' {
            Mock -ModuleName ScriptKit Invoke-KitBw {
                if ($ArgumentList[0] -eq 'status') { [pscustomobject]@{ ExitCode = 0; StdOut = '{"status":"unlocked"}'; StdErr = '' } }
                else { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Not found.' } }
            }
            $env:KIT_TEST_SECRET = 'from-env'
            try {
                Get-KitSecret -Name 'x' -Source Bitwarden, Environment -EnvironmentVariable KIT_TEST_SECRET -WarningAction SilentlyContinue | Should -Be 'from-env'
            } finally { Remove-Item Env:\KIT_TEST_SECRET }
        }
        It 'reads the notes field with -- separator and normalizes CRLF to LF' {
            $script:bwArgs = $null
            Mock -ModuleName ScriptKit Invoke-KitBw {
                switch ($ArgumentList[0]) {
                    'status' { [pscustomobject]@{ ExitCode = 0; StdOut = '{"status":"unlocked"}'; StdErr = '' } }
                    'get' {
                        $script:bwArgs = $ArgumentList
                        [pscustomobject]@{ ExitCode = 0; StdOut = "line1`r`nline2`r`n"; StdErr = '' }
                    }
                    default { throw "unexpected bw $($ArgumentList -join ' ')" }
                }
            }
            Get-KitSecret -Name '-leading-dash-item' -BitwardenField Notes | Should -BeExactly "line1`nline2"
            @($script:bwArgs) | Should -Be @('get', 'notes', '--', '-leading-dash-item')
        }
        It 'treats literal null from bw get notes as missing' {
            Mock -ModuleName ScriptKit Invoke-KitBw {
                switch ($ArgumentList[0]) {
                    'status' { [pscustomobject]@{ ExitCode = 0; StdOut = '{"status":"unlocked"}'; StdErr = '' } }
                    'get' { [pscustomobject]@{ ExitCode = 0; StdOut = "null`n"; StdErr = '' } }
                    default { throw "unexpected bw $($ArgumentList -join ' ')" }
                }
            }
            Get-KitSecret -Name 'Empty Note' -BitwardenField Notes -WarningVariable warn -WarningAction SilentlyContinue | Should -BeNullOrEmpty
            ($warn -join ' ') | Should -Match 'notes'
        }
    }
}

Describe 'New-KitBwSecret (L-006)' {
    It 'builds the item from a hashtable with a login password, then verifies it' {
        $script:encoded = $null
        Mock -ModuleName ScriptKit Invoke-KitBw {
            switch ($ArgumentList[0]) {
                'list' { [pscustomobject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' } }
                'encode' { $script:encoded = $InputText; [pscustomobject]@{ ExitCode = 0; StdOut = 'ZW5jb2RlZA=='; StdErr = '' } }
                'create' { [pscustomobject]@{ ExitCode = 0; StdOut = '{}'; StdErr = '' } }
                'sync' { [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
                'get' { [pscustomobject]@{ ExitCode = 0; StdOut = 'value'; StdErr = '' } }
            }
        }
        $secure = New-Object System.Security.SecureString
        'value'.ToCharArray() | ForEach-Object { $secure.AppendChar($_) }
        New-KitBwSecret -Name 'Test Key' -Secret $secure -Confirm:$false
        $item = $script:encoded | ConvertFrom-Json
        $item.type | Should -Be 1
        $item.name | Should -Be 'Test Key'
        $item.login.password | Should -Be 'value'
        Should -Invoke -ModuleName ScriptKit Invoke-KitBw -ParameterFilter { $ArgumentList[0] -eq 'get' } -Times 1
    }
    It 'refuses a name that already exists' {
        Mock -ModuleName ScriptKit Invoke-KitBw { [pscustomobject]@{ ExitCode = 0; StdOut = '[{"name":"Test Key"}]'; StdErr = '' } }
        $secure = New-Object System.Security.SecureString
        $secure.AppendChar('x')
        { New-KitBwSecret -Name 'Test Key' -Secret $secure -Confirm:$false } | Should -Throw '*already has*'
    }
}

Describe 'New-KitPullRequest (L-003)' {
    It 'passes the body through --body-file, never --body' {
        Mock -ModuleName ScriptKit Assert-KitTool { }
        $script:ghArgs = $null
        $script:bodySeen = $null
        Mock -ModuleName ScriptKit Invoke-KitNative {
            $script:ghArgs = $ArgumentList
            $file = $ArgumentList[[array]::IndexOf($ArgumentList, '--body-file') + 1]
            $script:bodySeen = [IO.File]::ReadAllText($file)
            [pscustomobject]@{ ExitCode = 0; StdOut = 'https://github.com/o/r/pull/1'; StdErr = '' }
        }
        $body = 'Uses `code` and $vars'
        New-KitPullRequest -Title 't' -Body $body -Confirm:$false | Should -Be 'https://github.com/o/r/pull/1'
        $script:ghArgs | Should -Contain '--body-file'
        $script:ghArgs | Should -Not -Contain '--body'
        $script:bodySeen | Should -Be "$body`n"
    }
}
