<#
    Live records, and why SessionEnd is not allowed to be load-bearing.

    The hook's SessionEnd branch is pure cleanup: it deletes the live record, the
    waiting flag, the status entry and the tab cache, and clears the tab glyph.
    All five leak when it does not run - and it frequently does not, because
    Claude Code cancels hooks that have not finished by the time it exits:

        SessionEnd hook [...] failed: Hook cancelled

    That fires for every registered hook, not just this one, and powershell.exe
    alone takes ~500 ms to start, so losing the race is normal. Before the pid
    was recorded, a leaked record was indistinguishable from a live one: `zt`
    listed a dead session as running, and Register-ZellijTerminal's auto-adopt
    would register the folder it pointed at.

    The rule lives in two languages, because the Command Palette reads these
    files directly and must not answer differently from `zt`. That pairing is
    what most of this file is about.
#>

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:RepoRoot 'module/ZellijTerminal/ZellijTerminal.psd1') -Force -ErrorAction SilentlyContinue
    $script:M = Get-Module ZellijTerminal

    $script:Core    = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'module/ZellijTerminal/Private/Core.ps1') -Raw
    $script:Hook    = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'hooks/claude-zj-hook.ps1') -Raw
    $script:ZtStore = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'cmdpal/ZellijTerminal.Palette/ZtStore.cs') -Raw

    # A pid that is genuinely gone, rather than a large number guessed to be
    # free. Guessing is how this kind of test passes locally and fails on the
    # one machine where the number happened to be in use.
    $script:DeadPid = (Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden).Id
    Start-Sleep -Milliseconds 300
}

Describe 'Deciding whether a record is alive' {

    It 'treats a record with no pid as alive' {
        # Set-ZtLive writes these: zt starts a command inside a Zellij pane and
        # never learns its pid. Absence of evidence is not evidence of death,
        # and guessing dead here would delete a running workspace's record.
        $rec = [pscustomobject]@{ key = 'a'; startedAt = (Get-Date).ToString('o') }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    # Not -ForEach @{ Pid = ... }: Pester binds each key as a variable, and $PID
    # is a read-only automatic. The failure is a confusing
    # "Cannot overwrite variable PID" from inside the test framework.
    It 'treats an empty or unparseable pid as alive: <Label>' -ForEach @(
        @{ Label = 'empty string';  Raw = '' }
        @{ Label = 'null';          Raw = $null }
        @{ Label = 'not a number';  Raw = 'not-a-number' }
        @{ Label = 'zero';          Raw = '0' }
    ) {
        $rec = [pscustomobject]@{ key = 'a'; pid = $Raw; startedAt = (Get-Date).ToString('o') }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    It 'treats a running pid as alive' {
        $rec = [pscustomobject]@{ key = 'a'; pid = "$PID"; startedAt = (Get-Date).ToString('o') }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    It 'treats a pid that is gone as dead' {
        $rec = [pscustomobject]@{ key = 'a'; pid = "$($script:DeadPid)"; startedAt = (Get-Date).ToString('o') }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeFalse
    }

    It 'treats a REUSED pid as dead, not as our session' {
        # The record claims to have been written in 2001, so the process holding
        # that pid today cannot be the one that wrote it. Without this guard a
        # leaked record is kept alive indefinitely by a stranger who happened to
        # inherit the number.
        $rec = [pscustomobject]@{ key = 'a'; pid = "$PID"; startedAt = '2001-01-01T00:00:00.0000000+00:00' }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeFalse
    }

    It 'accepts a pid written as a number as well as a string' {
        # The hook writes a string; nothing stops a future writer emitting a
        # number, and reading only one shape would treat the other as immortal.
        $rec = [pscustomobject]@{ key = 'a'; pid = $script:DeadPid; startedAt = (Get-Date).ToString('o') }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeFalse
    }
}

Describe 'startedAt means the same instant in every culture' {
    # PowerShell 7's ConvertFrom-Json hands back a DateTime; 5.1 hands back the
    # ISO string. Re-parsing the DateTime stringifies it invariantly (MM/dd) and
    # reads it back in the current culture (dd/MM), so under en-GB 8 November
    # became 11 August: older than the process, so a healthy session read as a
    # reused pid. Only on days 1-12 - later days throw, and the throw was caught.
    #
    # The dates are fixed and Get-Process is mocked so this bites on any day of
    # the month, not just the ones where the bug happens to be visible.

    BeforeAll {
        $script:HookAst = [System.Management.Automation.Language.Parser]::ParseInput($script:Hook, [ref]$null, [ref]$null)
        $script:HookAlive = $script:HookAst.Find({
            param($a)
            $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Test-ZtHookLiveRecordAlive'
        }, $true)

        $script:Cases = @{
            'as ConvertFrom-Json returns it' = { ('{"startedAt":"2026-11-08T19:00:34.9473338+00:00"}' | ConvertFrom-Json).startedAt }
            'as a DateTime'                  = { [datetime]::new(2026, 11, 8, 19, 0, 34, [DateTimeKind]::Utc).ToLocalTime() }
            'as the ISO string'              = { '2026-11-08T19:00:34.9473338+00:00' }
        }
    }

    BeforeEach {
        $script:OldCulture = [System.Globalization.CultureInfo]::CurrentCulture
        [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('en-GB')
        # Local on purpose: a real Process.StartTime is, whatever the machine's zone.
        $script:ProcStart = ([datetimeoffset]'2026-11-08T19:00:27+00:00').LocalDateTime
    }

    AfterEach { [System.Globalization.CultureInfo]::CurrentCulture = $script:OldCulture }

    It 'keeps a live session alive on a day under 13, <Label>' -ForEach @(
        @{ Label = 'as ConvertFrom-Json returns it' }
        @{ Label = 'as a DateTime' }
        @{ Label = 'as the ISO string' }
    ) {
        [System.Globalization.CultureInfo]::CurrentCulture.Name | Should -Be 'en-GB'
        $script:MockStart = $script:ProcStart
        Mock -ModuleName ZellijTerminal Get-Process { [pscustomobject]@{ StartTime = $script:MockStart } }

        $rec = [pscustomobject]@{ key = 'a'; pid = '4242'; startedAt = (& $script:Cases[$Label]) }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    It 'still catches a reused pid on those days' {
        # The guard against "fixing" this by no longer comparing at all.
        $script:MockStart = $script:ProcStart.AddMinutes(5)
        Mock -ModuleName ZellijTerminal Get-Process { [pscustomobject]@{ StartTime = $script:MockStart } }

        $rec = [pscustomobject]@{ key = 'a'; pid = '4242'; startedAt = (& $script:Cases['as ConvertFrom-Json returns it']) }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeFalse
    }

    It 'compares instants, whatever offset the record was written in' {
        $script:MockStart = $script:ProcStart
        Mock -ModuleName ZellijTerminal Get-Process { [pscustomobject]@{ StartTime = $script:MockStart } }

        $rec = '{"key":"a","pid":"4242","startedAt":"2026-11-08T23:00:34.0000000+04:00"}' | ConvertFrom-Json
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    It 'normalises a UTC value to local, because DateTime comparison ignores Kind' {
        $utc = [datetime]::new(2026, 11, 8, 19, 0, 34, [DateTimeKind]::Utc)
        $got = & $script:M { param($v) ConvertTo-ZtLocalTime $v } $utc
        $got.Kind | Should -Not -Be ([DateTimeKind]::Utc)
        $got.ToUniversalTime() | Should -Be $utc
    }

    It 'treats an unreadable startedAt as no evidence' {
        $script:MockStart = $script:ProcStart
        Mock -ModuleName ZellijTerminal Get-Process { [pscustomobject]@{ StartTime = $script:MockStart } }

        $rec = [pscustomobject]@{ key = 'a'; pid = '4242'; startedAt = 'not a date' }
        (& $script:M { param($r) Test-ZtLiveRecordAlive $r } $rec) | Should -BeTrue
    }

    It 'the hook reads it the same way, <Label>' -ForEach @(
        @{ Label = 'as ConvertFrom-Json returns it' }
        @{ Label = 'as a DateTime' }
        @{ Label = 'as the ISO string' }
    ) {
        $script:HookAlive | Should -Not -BeNullOrEmpty
        . ([scriptblock]::Create($script:HookAlive.Extent.Text))
        $script:MockStart = $script:ProcStart
        Mock Get-Process { [pscustomobject]@{ StartTime = $script:MockStart } }

        $rec = [pscustomobject]@{ key = 'a'; pid = '4242'; startedAt = (& $script:Cases[$Label]) }
        Test-ZtHookLiveRecordAlive $rec | Should -BeTrue
    }
}

Describe 'Get-ZtLive keeps dead records, because restore is built on them' {

    BeforeAll {
        $script:OldLocal = $env:LOCALAPPDATA
        $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("zt-live-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $script:Work 'ZellijTerminal\live') -Force | Out-Null
        $env:LOCALAPPDATA = $script:Work

        $live = Join-Path $script:Work 'ZellijTerminal\live'
        @{ key = 'alive'; cwd = 'C:\one'; pid = "$PID";               startedAt = (Get-Date).ToString('o') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $live 'alive.json') -Encoding UTF8
        @{ key = 'dead';  cwd = 'C:\two'; pid = "$($script:DeadPid)"; startedAt = (Get-Date).ToString('o') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $live 'dead.json') -Encoding UTF8
        @{ key = 'nopid'; cwd = 'C:\three';                           startedAt = (Get-Date).ToString('o') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $live 'nopid.json') -Encoding UTF8

        $script:Got = @(& $script:M { Get-ZtLive })
    }

    AfterAll {
        $env:LOCALAPPDATA = $script:OldLocal
        if ($script:Work -and (Test-Path -LiteralPath $script:Work)) {
            Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'returns every record, dead ones included' {
        # THE REGRESSION THIS BLOCKS. Filtering dead records out here looks like
        # tidying up, and silently guts `zt restore`: its whole input is records
        # left behind by sessions that never got to say goodbye, which by
        # definition have a dead pid. See Resume-ZellijTerminal.
        @($script:Got | ForEach-Object { $_.key } | Sort-Object) | Should -Be @('alive', 'dead', 'nopid')
    }

    It 'deletes nothing' {
        # Removal is `zt sync`'s job, and only there, so that a crash recovery is
        # never thrown away by something the user did not ask for.
        foreach ($n in @('alive', 'dead', 'nopid')) {
            (Test-Path -LiteralPath (Join-Path $script:Work "ZellijTerminal\live\$n.json")) | Should -BeTrue
        }
    }
}

Describe 'A dead session reads as stale, not running' {

    # The state ladder is what everything user-facing reads, and the pid only
    # matters because it feeds this decision.

    It 'requires the process to be alive before calling anything running' {
        # Record present AND tab present used to be sufficient. The tab survives
        # the session - the pane drops back to a shell - so a cancelled
        # SessionEnd left a dead session reading 'running' indefinitely, and
        # `zt go` would jump to it.
        $script:Core | Should -Match '\$hasTab -and \$rec -and \$recAlive.*running'
        $script:Core | Should -Match '\$hasTab -and \$rec\b.*stale'
    }

    It 'the palette applies the same ladder' {
        $script:ZtStore | Should -Match 'hasTab && liveAlive \? "running"'
        $script:ZtStore | Should -Match 'hasTab && live is not null \? "stale"'
    }

    It 'zt sync is what actually removes them, and says so' {
        $sync = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'module/ZellijTerminal/Public/Control.ps1') -Raw
        $sync | Should -Match "Where-Object \{ \`$_\.State -eq 'stale' \}"
    }
}

Describe 'The hook records the pid' {

    It 'writes CLAUDE_PID into the live record' {
        # Free: Claude Code sets CLAUDE_PID in the environment of everything it
        # spawns, and it is the pid of the claude process itself. Deriving it any
        # other way - a CIM parent-process query - would put ~200 ms on the
        # latency path of every hook event.
        $script:Hook | Should -Match 'pid\s*=\s*\$env:CLAUDE_PID'
    }

    It 'still takes the record out of live\ on SessionEnd' {
        # The pid makes SessionEnd optional, not pointless: when it does run it
        # is instant and exact, and nothing has to wait for a process to die.
        $script:Hook | Should -Match "if \(\`$hookEvent -eq 'SessionEnd'\) \{[\s\S]*?Move-Item -LiteralPath \`$liveFile[\s\S]*?Remove-Item -LiteralPath \`$liveFile"
    }

    It 'keeps the ended record where zt restart reads it' {
        # A session closed by hand must still be resumable. The hook and
        # Get-ZtEndedSessionId must agree on the directory, or restart silently
        # starts a blank conversation again.
        $script:Hook | Should -Match "Join-Path \`$liveBase 'ZellijTerminal\\ended'"
        $script:Core | Should -Match "Join-Path 'ended' \(\`$Key \+ '\.json'\)"
    }
}

Describe 'A claude workspace starts what its registry entry says' {

    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\module\ZellijTerminal\ZellijTerminal.psd1') -Force
    }

    It 'falls back to plain claude when the command is empty' {
        & (Get-Module ZellijTerminal) { Get-ZtClaudeCommand '' }    | Should -Be 'claude'
        & (Get-Module ZellijTerminal) { Get-ZtClaudeCommand '  ' }  | Should -Be 'claude'
        & (Get-Module ZellijTerminal) { Get-ZtClaudeCommand $null } | Should -Be 'claude'
    }

    It 'uses the registry command when there is one' {
        & (Get-Module ZellijTerminal) { Get-ZtClaudeCommand ' claude --model opus ' } |
            Should -Be 'claude --model opus'
    }

    It 'is what Start builds both the fresh and the resumed command from' {
        # A second hard-coded 'claude' in Start would make the field work for
        # one path and be silently ignored on the other - restart, usually.
        $control = Get-Content -Raw (Join-Path $PSScriptRoot '..\module\ZellijTerminal\Public\Control.ps1')
        $control | Should -Match '\$base = Get-ZtClaudeCommand \$ws\.Command'
        $control | Should -Not -Match '\$cmd = "claude '
    }
}

Describe 'Resuming only a conversation Claude actually saved' {
    # The hook records a session id at SessionStart; Claude writes nothing for a
    # session nobody typed into. `zt restart` resumed one of those on Z2 and the
    # tab was left at "No conversation found".

    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\module\ZellijTerminal\ZellijTerminal.psd1') -Force
        $script:CfgDir = Join-Path ([System.IO.Path]::GetTempPath()) ('zt-cc-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $script:CfgDir 'projects\C--work-web-api') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:CfgDir 'projects\C--work-web-api\saved-1.jsonl') -Value '{}'
        $script:OldCfg = $env:CLAUDE_CONFIG_DIR
        $env:CLAUDE_CONFIG_DIR = $script:CfgDir
    }

    AfterAll {
        $env:CLAUDE_CONFIG_DIR = $script:OldCfg
        Remove-Item -LiteralPath $script:CfgDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'finds a saved conversation in any project folder' {
        & (Get-Module ZellijTerminal) { Test-ZtClaudeTranscript 'saved-1' } | Should -BeTrue
    }

    It 'reports one that was never saved' {
        & (Get-Module ZellijTerminal) { Test-ZtClaudeTranscript 'never-typed-in' } | Should -BeFalse
        & (Get-Module ZellijTerminal) { Test-ZtClaudeTranscript '' } | Should -BeFalse
    }

    It 'defers to claude when there is nowhere to look' {
        $env:CLAUDE_CONFIG_DIR = Join-Path $script:CfgDir 'absent'
        try {
            & (Get-Module ZellijTerminal) { Test-ZtClaudeTranscript 'anything' } | Should -BeTrue
        } finally { $env:CLAUDE_CONFIG_DIR = $script:CfgDir }
    }

    It 'Start resumes a saved id and continues the folder otherwise' {
        $control = Get-Content -Raw (Join-Path $PSScriptRoot '..\module\ZellijTerminal\Public\Control.ps1')
        $control | Should -Match ([regex]::Escape('if ($sid -and (Test-ZtClaudeTranscript $sid))'))
        $control | Should -Match ([regex]::Escape('$cmd = "$base --continue --name'))
    }
}

Describe 'The rule is written in two languages and must not drift' {

    It 'both name the pid field and the startedAt guard' {
        $script:Core    | Should -Match "'pid'"
        $script:Core    | Should -Match "'startedAt'"
        $script:ZtStore | Should -Match '"pid"'
        $script:ZtStore | Should -Match '"startedAt"'
    }

    It 'both allow the same one second of slack against the recorded start' {
        # Different slack in the two readers is the drift that would matter: the
        # palette would call a session dead while zt called it running, on the
        # same file, with no way to tell which was right.
        $script:Core    | Should -Match 'AddSeconds\(1\)'
        $script:ZtStore | Should -Match 'AddSeconds\(1\)'
    }

    It 'both treat a missing pid as ALIVE' {
        # The inversion that would matter most. Treating "no pid" as dead would
        # delete every record zt itself wrote, i.e. every pwsh workspace.
        $script:Core    | Should -Match 'if \(-not \$recPid\) \{ return \$true \}'
        $script:ZtStore | Should -Match 'if \(raw\.Length == 0\) return true;'
    }

    It 'the palette never deletes a record' {
        # It is a reader. Writes go through zt, so the rules about what may be
        # removed live in one place - and a palette that pruned records would
        # destroy a crash recovery merely by being open.
        $script:ZtStore | Should -Match 'IsLiveRecordAlive\(live\)'
        $script:ZtStore | Should -Not -Match 'File\.Delete'
    }

    It 'each points at the other by name, so the pair is discoverable' {
        $script:Core    | Should -Match 'ZtStore\.cs'
        $script:ZtStore | Should -Match 'Test-ZtLiveRecordAlive'
    }
}

Describe 'Tabs in bar order, and zt move' {
    # query-tab-names lists tabs in CREATION order and ignores moves; list-tabs
    # carries the position. Measured on 0.45.1: after one move-tab, list-tabs
    # and dump-layout said home, alpha, gamma, beta while query-tab-names still
    # said home, alpha, beta, gamma. And move-tab WRAPS at the edges.

    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\module\ZellijTerminal\ZellijTerminal.psd1') -Force

        # A fake Zellij holding four tabs, that moves and wraps as 0.45.1 does.
        $script:Bar = $null
        function Reset-Bar {
            $script:Bar = [System.Collections.ArrayList]@(
                @{ Id = 0; Name = 'home' }, @{ Id = 1; Name = 'web-api' },
                @{ Id = 2; Name = 'web-frontend ~' }, @{ Id = 3; Name = 'docs' })
        }
        $script:FakeZellij = {
            param($Session, $ZArgs)
            if ($ZArgs[0] -eq 'list-tabs') {
                $lines = @('TAB_ID  POSITION  NAME')
                for ($i = 0; $i -lt $script:Bar.Count; $i++) { $lines += "$($script:Bar[$i].Id)  $i  $($script:Bar[$i].Name)" }
                # Rows deliberately NOT in position order.
                return [pscustomobject]@{ Ok = $true; Output = (@($lines[0]) + @($lines[1..($lines.Count - 1)] | Sort-Object -Descending)) -join "`n" }
            }
            if ($ZArgs[0] -eq 'move-tab') {
                $id = [int]$ZArgs[3]
                $at = -1; for ($i = 0; $i -lt $script:Bar.Count; $i++) { if ($script:Bar[$i].Id -eq $id) { $at = $i } }
                $tab = $script:Bar[$at]; $script:Bar.RemoveAt($at)
                $to = $at + 1; if ($ZArgs[1] -eq 'left') { $to = $at - 1 }
                if ($to -lt 0) { [void]$script:Bar.Add($tab) }
                elseif ($to -gt $script:Bar.Count) { $script:Bar.Insert(0, $tab) }
                else { $script:Bar.Insert($to, $tab) }
                return [pscustomobject]@{ Ok = $true; Output = '' }
            }
            return [pscustomobject]@{ Ok = $true; Output = '' }
        }
        function Get-Order { @($script:Bar | ForEach-Object { $_.Name -replace ' ~$', '' }) -join ', ' }
    }

    BeforeEach {
        Reset-Bar
        Mock -ModuleName ZellijTerminal Invoke-ZtZellij $script:FakeZellij
        # No name stands for the picker; it answers with docs.
        Mock -ModuleName ZellijTerminal Resolve-ZtTarget {
            $n = $Name; if (-not $n) { $n = 'docs' }
            [pscustomobject]@{ Id = $n; Tab = $n; State = 'running' }
        }
    }

    It 'reads rows in bar order with the glyph stripped' {
        $rows = @(& (Get-Module ZellijTerminal) { Get-ZtTabRows -Session 'claude' })
        @($rows | ForEach-Object { $_.Base }) -join ', ' | Should -Be 'home, web-api, web-frontend, docs'
        $rows[2].Name | Should -Be 'web-frontend ~' -Because 'go-to-tab-name needs the live string'
        $rows[2].Id   | Should -Be 2
    }

    It 'Get-ZtTabNames follows the bar, not creation order' {
        $script:Bar.Reverse(1, 3)
        (& (Get-Module ZellijTerminal) { Get-ZtTabNames -Session 'claude' }) -join ', ' |
            Should -Be 'home, docs, web-frontend, web-api'
    }

    It 'moves one place, and to first, last or a position' {
        Move-ZellijTerminalTab docs left 6>$null;  Get-Order | Should -Be 'home, web-api, docs, web-frontend'
        Move-ZellijTerminalTab docs first 6>$null; Get-Order | Should -Be 'home, docs, web-api, web-frontend'
        Move-ZellijTerminalTab docs last 6>$null;  Get-Order | Should -Be 'home, web-api, web-frontend, docs'
        Move-ZellijTerminalTab docs 3 6>$null;     Get-Order | Should -Be 'home, web-api, docs, web-frontend'
    }

    It 'never puts a project tab in front of home, and never wraps' {
        Move-ZellijTerminalTab web-api left 6>$null
        Get-Order | Should -Be 'home, web-api, web-frontend, docs' -Because 'one more left would WRAP it to the end'
        Move-ZellijTerminalTab web-api 1 6>$null
        Get-Order | Should -Be 'home, web-api, web-frontend, docs'
        Move-ZellijTerminalTab docs right 6>$null
        Get-Order | Should -Be 'home, web-api, web-frontend, docs' -Because 'right from the end would wrap to the front'
    }

    It 'takes the direction alone and asks which tab' {
        Move-ZellijTerminalTab first -ErrorAction Stop 6>$null
        Should -Invoke -ModuleName ZellijTerminal Resolve-ZtTarget -ParameterFilter { -not $Name }
        Get-Order | Should -Be 'home, docs, web-api, web-frontend'
    }

    It 'pad cycling reads list-tabs in position order, falling back to query-tab-names' {
        $tab = Get-Content -Raw (Join-Path $PSScriptRoot '..\scripts\zj-claude-tab.ps1')
        $tab | Should -Match "(?s)Invoke-Zellij @\('list-tabs'\).*?Sort-Object.*?Invoke-Zellij @\('query-tab-names'\)"
    }
}

Describe 'zt never types a launch command into a live Claude' {
    # A session with background work answers Ctrl+C - and /exit - with a dialog
    # that waits for Enter. Stop read that as done, Restart typed the launch
    # command, and it arrived in Claude as a message. The fake below holds one
    # tab with no live record, which is where nothing used to look at all.

    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\module\ZellijTerminal\ZellijTerminal.psd1') -Force

        $script:Shell  = "C:\Program Files\PowerShell\7\pwsh.exe -NoExit -Command x; claude --name 'web-api'"
        $script:Claude = 'C:\Users\me\.local\bin\claude.exe --name web-api'
        $script:FakeTab = {
            param($Session, $ZArgs)
            $out = ''
            switch ($ZArgs[0]) {
                'list-panes' {
                    $cmd = $script:Shell
                    if ($script:Up) { $cmd = $script:Claude }
                    $out = ConvertTo-Json @(
                        @{ id = 7; is_plugin = $true;  exited = $false; is_focused = $false; tab_name = 'web-api v' }
                        @{ id = 3; is_plugin = $false; exited = $false; is_focused = $true;  tab_name = 'web-api v'; pane_command = $cmd }
                        @{ id = 4; is_plugin = $false; exited = $false; is_focused = $true;  tab_name = 'docs'; pane_command = $script:Claude }
                    )
                }
                'dump-screen' {
                    if ($script:Dialog) { $out = "Background work is running`n > 1. Exit and stop tasks`n 2. Move to background and exit" }
                }
                'write' {
                    $script:Sent += "$($ZArgs[1..2] -join ' ') $($ZArgs[3])"
                    if ($ZArgs[3] -eq '3') {
                        $script:CtrlC++
                        if ($script:Dialog) { $script:Dialog = $false }
                        elseif ($script:CtrlC % 2 -eq 0 -and -not $script:Stubborn) {
                            if ($script:Background) { $script:Dialog = $true } else { $script:Up = $false }
                        }
                    }
                    if ($ZArgs[3] -eq '13' -and $script:Dialog) { $script:Dialog = $false; $script:Up = $false }
                }
                'write-chars' { $script:Typed += [pscustomobject]@{ Text = $ZArgs[-1]; IntoClaude = $script:Up } }
                'go-to-tab-name' { $script:Focused++ }
            }
            return [pscustomobject]@{ Ok = $true; Output = $out }
        }
    }

    BeforeEach {
        $script:Up = $true; $script:Dialog = $false; $script:Background = $false; $script:Stubborn = $false
        $script:CtrlC = 0; $script:Focused = 0; $script:Sent = @(); $script:Typed = @()
        $script:State = 'tab-only'; $script:Ended = $null
        Mock -ModuleName ZellijTerminal Invoke-ZtZellij $script:FakeTab
        Mock -ModuleName ZellijTerminal Test-ZtClientAttached { $true }
        Mock -ModuleName ZellijTerminal Remove-ZtLive { }
        Mock -ModuleName ZellijTerminal Set-ZtLive { }
        Mock -ModuleName ZellijTerminal Start-Sleep { }
        Mock -ModuleName ZellijTerminal Get-ZtEndedSessionId { if ($script:Up) { 'older' } else { 'just-stopped' } }
        Mock -ModuleName ZellijTerminal Test-ZtClaudeTranscript { $true }
        Mock -ModuleName ZellijTerminal Get-CimInstance { }
        Mock -ModuleName ZellijTerminal Resolve-ZtTarget {
            [pscustomobject]@{ Id = 'web-api'; Key = 'k'; Tab = 'web-api'; State = $script:State; Kind = 'claude'
                               Path = 'C:\code\web-api'; Session = $null; Command = '' }
        }
    }

    It 'judges a command line by its executable: <Line>' -ForEach @(
        @{ Line = 'C:\Users\a b\.local\bin\claude.exe --name x'; Want = $true }
        @{ Line = '"C:\Users\a b\.local\bin\claude.exe" --name x'; Want = $true }
        @{ Line = 'claude --resume 1'; Want = $true }
        @{ Line = 'C:\Program Files\nodejs\node.exe C:\npm\node_modules\@anthropic-ai\claude-code\cli.js'; Want = $true }
        @{ Line = "C:\Program Files\PowerShell\7\pwsh.exe -NoExit -Command claude --name 'x'"; Want = $false }
        @{ Line = 'pwsh -NoExit -Command C:\bin\claude.exe'; Want = $false }
        @{ Line = 'C:\Program Files\nodejs\node.exe server.js'; Want = $false }
        @{ Line = ''; Want = $false }
    ) {
        & (Get-Module ZellijTerminal) { param($l) Test-ZtClaudeCommandLine $l } $Line | Should -Be $Want
    }

    It 'start leaves a live Claude alone when the state is <_>' -ForEach 'tab-only', 'stale' {
        $script:State = $_
        Start-ZellijTerminal web-api -Confirm:$false 6>$null
        $script:Typed.Count | Should -Be 0
        $script:Sent.Count  | Should -Be 0
    }

    It 'start types into the tab once it is a shell' {
        $script:Up = $false
        Start-ZellijTerminal web-api -Confirm:$false 6>$null
        $script:Typed.Text | Should -Be "claude --name 'web-api'"
    }

    It 'stop answers the background-work dialog, in that pane, without moving focus' {
        $script:Background = $true
        Stop-ZellijTerminal web-api -Confirm:$false 6>$null
        $script:Up      | Should -BeFalse
        $script:Focused | Should -Be 0
        $script:Sent    | Should -Be @('--pane-id terminal_3 3', '--pane-id terminal_3 3', '--pane-id terminal_3 13')
        Should -Invoke -ModuleName ZellijTerminal Remove-ZtLive -Times 1
    }

    It 'restart types only after Claude has gone, and resumes the session just stopped' {
        $script:Background = $true
        Restart-ZellijTerminal web-api -Confirm:$false 6>$null
        $script:Typed.Count      | Should -Be 1
        $script:Typed.IntoClaude | Should -BeFalse
        $script:Typed.Text       | Should -Match '--resume just-stopped '
        $script:Focused          | Should -Be 0
    }

    It 'restart types nothing, and keeps the record, when Claude will not exit' {
        $script:Stubborn = $true
        # The clock jumps rather than the test waiting out the real deadline.
        $script:Now = [datetime]'2026-01-01'
        Mock -ModuleName ZellijTerminal Get-Date { $script:Now = $script:Now.AddSeconds(1); $script:Now }
        Restart-ZellijTerminal web-api -Confirm:$false -ErrorAction SilentlyContinue -ErrorVariable errs 6>$null
        "$errs" | Should -Match 'still running' -Because 'it must say so'
        $script:Typed.Count | Should -Be 0
        Should -Invoke -ModuleName ZellijTerminal Remove-ZtLive -Times 0
    }

    It 'falls back to the process table, by --name, when Zellij reports no command' {
        $script:Claude = $null
        Mock -ModuleName ZellijTerminal Get-CimInstance { [pscustomobject]@{ CommandLine = '"C:\bin\claude.exe" --name web-api' } }
        try {
            & (Get-Module ZellijTerminal) { [bool](Get-ZtTabClaude -Session s -Tab web-api) } | Should -BeTrue
            & (Get-Module ZellijTerminal) { [bool](Get-ZtTabClaude -Session s -Tab web) }     | Should -BeFalse
        } finally { $script:Claude = 'C:\Users\me\.local\bin\claude.exe --name web-api' }
    }
}

Describe 'A session nobody typed into, in a folder with nothing saved' {
    It 'finds saved conversations by folder: <Path> is <Want>' -ForEach @(
        @{ Path = 'C:\code\my.api_v2'; Want = $true }
        @{ Path = 'C:\code\empty';     Want = $false }
        @{ Path = 'C:\code\never';     Want = $false }
        @{ Path = 'C:\';               Want = $true }
    ) {
        $saved = $env:CLAUDE_CONFIG_DIR
        $env:CLAUDE_CONFIG_DIR = Join-Path $TestDrive 'cc'
        try {
            foreach ($d in 'C--code-my-api-v2', 'C--code-empty', 'C--') {
                $null = New-Item -ItemType Directory -Force (Join-Path $env:CLAUDE_CONFIG_DIR "projects/$d")
            }
            foreach ($d in 'C--code-my-api-v2', 'C--') { Set-Content (Join-Path $env:CLAUDE_CONFIG_DIR "projects/$d/x.jsonl") '{}' }
            & (Get-Module ZellijTerminal) { param($p) Test-ZtClaudeHistory $p } $Path | Should -Be $Want
        } finally { $env:CLAUDE_CONFIG_DIR = $saved }
    }

    It 'starts <Want> when the folder history is <History>' -ForEach @(
        @{ History = $false; Want = "claude --name 'web-api'" }
        @{ History = $true;  Want = "claude --continue --name 'web-api'" }
    ) {
        $script:History = $History; $script:Typed = ''
        Mock -ModuleName ZellijTerminal Resolve-ZtTarget {
            [pscustomobject]@{ Id = 'web-api'; Key = 'k'; Tab = 'web-api'; State = 'tab-only'; Kind = 'claude'
                               Path = 'C:\code\web-api'; Session = $null; Command = '' }
        }
        Mock -ModuleName ZellijTerminal Get-ZtTabClaude { }
        Mock -ModuleName ZellijTerminal Test-ZtClientAttached { $true }
        Mock -ModuleName ZellijTerminal Test-ZtClaudeTranscript { $false }
        Mock -ModuleName ZellijTerminal Test-ZtClaudeHistory { $script:History }
        Mock -ModuleName ZellijTerminal Set-ZtLive { }
        Mock -ModuleName ZellijTerminal Send-ZtKeys { $script:Typed = $Text; $true }
        Start-ZellijTerminal web-api -Resume -SessionId x -NoFocus -Confirm:$false 3>$null 6>$null
        $script:Typed | Should -Be $Want
    }
}

Describe 'zt restart -All touches only what is idle' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\module\ZellijTerminal\ZellijTerminal.psd1') -Force
        $script:M = Get-Module ZellijTerminal
        $script:NewWs = {
            param($Id, $State = 'running', $Kind = 'claude')
            $path = "C:\code\$Id"
            [pscustomobject]@{ Id = $Id; Key = (& $script:M { param($p) Get-ZtKey $p } $path); Tab = $Id; State = $State
                               Kind = $Kind; Path = $path; Session = "s-$Id"; Command = '' }
        }
        $script:NewSession = {
            param($Id, $Status, $For, $SessionPid = 1)
            [pscustomobject]@{ pid = $SessionPid; name = $Id; cwd = "C:\code\$Id"; kind = 'interactive'; status = $Status; waitingFor = $For }
        }
        $script:SavedPid  = $env:CLAUDE_PID
        $script:SavedPane = $env:ZELLIJ_PANE_ID
    }
    AfterAll { $env:CLAUDE_PID = $script:SavedPid; $env:ZELLIJ_PANE_ID = $script:SavedPane }

    BeforeEach {
        $env:CLAUDE_PID = $null; $env:ZELLIJ_PANE_ID = $null
        $script:Attached = $true; $script:Empty = @(); $script:Stopped = @(); $script:Started = @(); $script:NoReturn = @()
        $script:Ws = @(& $script:NewWs api); $script:Sessions = @(& $script:NewSession api idle)
        Mock -ModuleName ZellijTerminal Get-ZtWorkspaceRecords { $script:Ws }
        Mock -ModuleName ZellijTerminal Get-ZtClaudeSessions   { $script:Sessions }
        Mock -ModuleName ZellijTerminal Test-ZtClientAttached  { $script:Attached }
        Mock -ModuleName ZellijTerminal Get-ZtLive { }
        Mock -ModuleName ZellijTerminal Get-ZtEndedSessionId { }
        Mock -ModuleName ZellijTerminal Start-Sleep { }
        Mock -ModuleName ZellijTerminal Get-ZtTabClaude { if ($script:Empty -notcontains $Tab) { [pscustomobject]@{ Pane = 'terminal_3' } } }
        Mock -ModuleName ZellijTerminal Resolve-ZtTarget { $script:Ws | Where-Object Id -eq $Name }
        Mock -ModuleName ZellijTerminal Stop-ZellijTerminal  {
            # A handled error, which -ErrorVariable collects all the same.
            Get-Item 'C:\no\such\thing' -ErrorAction SilentlyContinue
            $script:Stopped += $Name; $script:Empty += $Name
        }
        Mock -ModuleName ZellijTerminal Start-ZellijTerminal {
            $script:Started += "$Name $SessionId"
            if ($script:NoReturn -notcontains $Name) { $script:Empty = @($script:Empty | Where-Object { $_ -ne $Name }) }
        }
    }

    It 'restarts the idle ones, resuming each, and names the rest with the reason' {
        $script:Ws = @('api', 'web', 'docs', 'gone' | ForEach-Object { & $script:NewWs $_ }) +
                     @((& $script:NewWs parked stopped), (& $script:NewWs loose unregistered))
        $script:Sessions = @((& $script:NewSession api idle), (& $script:NewSession web busy),
                             (& $script:NewSession docs waiting 'permission prompt'))
        $script:Empty = @('parked')
        $said = Invoke-ZellijTerminal restart -All 6>&1 | Out-String
        $script:Started | Should -Be @('api s-api', 'gone s-gone')
        $said | Should -Match 'Restarted 2: api, gone' -Because 'no reported status is not a reason to skip'
        $said | Should -Match 'web - busy'
        $said | Should -Match 'docs - waiting for you \(permission prompt\)'
        $said | Should -Match 'loose - not registered'
        $said | Should -Not -Match 'parked'
    }

    It 'still restarts when Claude cannot report status at all' {
        $script:Sessions = @()
        Restart-ZellijTerminal -All 6>$null
        $script:Stopped | Should -Be 'api'
    }

    It 'leaves a workspace alone when any session in its folder is busy' {
        $other = & $script:NewSession api busy; $other.name = 'something-else'
        $script:Sessions = @((& $script:NewSession api idle), $other)
        Restart-ZellijTerminal -All 6>$null
        $script:Stopped.Count | Should -Be 0
    }

    It 'leaves the session it is run from, found by <_>' -ForEach 'CLAUDE_PID', 'ZELLIJ_PANE_ID' {
        if ($_ -eq 'CLAUDE_PID') { $env:CLAUDE_PID = '1' } else { $env:ZELLIJ_PANE_ID = '3' }
        (Restart-ZellijTerminal -All 6>&1 | Out-String) | Should -Match 'from inside it'
        $script:Stopped.Count | Should -Be 0
    }

    It 'does nothing <Label>' -ForEach @(
        @{ Label = 'under -WhatIf';           P = @{ WhatIf = $true };  Att = $true;  Want = '' }
        @{ Label = 'with a name as well';     P = @{ Name = 'api' };    Att = $true;  Want = 'not both' }
        @{ Label = 'with no client attached'; P = @{};                  Att = $false; Want = 'Nothing is attached' }
    ) {
        $script:Attached = $Att
        Restart-ZellijTerminal -All @P -ErrorAction SilentlyContinue -ErrorVariable errs 6>$null
        $script:Stopped.Count | Should -Be 0
        "$errs" | Should -Match $Want
    }

    It 'counts a restart zt reported an error for as failed' {
        Mock -ModuleName ZellijTerminal Stop-ZellijTerminal { Write-Error 'still running' -ErrorAction Continue }
        $said = Restart-ZellijTerminal -All -ErrorAction SilentlyContinue 6>&1 | Out-String
        $said | Should -Match 'Failed 1: api'
        $script:Started.Count | Should -Be 0
    }

    It 'says so when Claude does not come back' {
        $script:NoReturn = @('api'); $script:Now = [datetime]'2026-01-01'
        Mock -ModuleName ZellijTerminal Get-Date { $script:Now = $script:Now.AddSeconds(5); $script:Now }
        $said = Restart-ZellijTerminal -All -ErrorAction SilentlyContinue -ErrorVariable errs 6>&1 | Out-String
        "$errs" | Should -Match 'has not come back'
        $said   | Should -Match 'Failed 1: api'
        $said   | Should -Not -Match 'Restarted'
    }
}
