# run_daily_analysis.ps1 - scheduled once daily (task: ClaudeStockSignalDaily).
#
# ASCII ONLY ON PURPOSE. Do not put Chinese in this file.
#   The scheduled task runs it through run_ps_hidden.vbs, which launches
#   powershell.exe (Windows PowerShell 5.1). 5.1 reads a BOM-less .ps1 as the ANSI
#   code page (CP936 on this box), so any Chinese literal gets shredded and the
#   script dies with "The string is missing the terminator" before it can log
#   anything at all. Same warning, same reason, as
#   000_Agent\007_dashboard\run_ledger_sweep.ps1 (found the hard way 2026-08-27:
#   the task was registered, reported LastTaskResult=1, and produced no log -
#   registration is not proof that it runs).
#
# WHY THIS EXISTS (2026-09-03)
#   The LLM analysis moved from Gemini to Claude on a SUBSCRIPTION (local
#   `claude -p`, not a metered API key). GitHub Actions cannot reach that
#   subscription, so commit 10b91dd disabled the Actions cron and the daily
#   analysis now has to run on this machine.
#
# WHAT IT RUNS
#   python -X utf8 update.py --last 3
#     Step 1 download new transcripts (skips ones already on disk)
#     Step 2 batch analyse - ONLY episodes with no row in episode_analysis, so a
#            normal day is 0-1 Claude calls, never the full 691-episode back
#            catalogue
#     Step 3 fill entry prices + performance snapshot
#     Step 4 regenerate the HTML reports
#   NO --send. Mail stays a deliberate manual act; see notifier.py's ad gate.
#
#   Then, ONLY if update.py exited 0:
#     (2026-09-15) gooaye-site build.py -> backtest.html, commit+push if changed
#       (see the BACKTEST block; cannot fail the run)
#     gh workflow run publish-pages.yml
#     The database is what update.py writes; the PUBLIC SITE is built by GitHub
#     Actions. Disabling the Actions cron (10b91dd) killed the publish half too,
#     so from 2026-08-30 to 2026-09-09 the database kept updating daily while
#     the site sat frozen. Nobody noticed for 10 days. This dispatch is the
#     missing half. It is fire-and-forget and CANNOT fail the run.
#
# SMOKE MODE (how to prove the Claude leg really runs without burning quota)
#   Put an episode id (e.g. EP689) in ops\_smoke_request.txt. The next run
#   analyses that ONE episode through the real analyzer, then blanks the sentinel
#   file (blanks - never deletes; nothing in this repo deletes files). Because the
#   episode already has an episode_analysis row, save_result() returns -1 and
#   nothing is written to the database: a real Claude call, zero DB mutation.
#
# MISSED-RUN VISIBILITY (the point of last_run_status.json)
#   The task is LogonType=Interactive like all 10 sibling Claude tasks, so it
#   simply does not fire while nobody is logged in. This script does NOT try to
#   fix that. It makes it VISIBLE: every run rewrites ops\last_run_status.json
#   with last_attempt / last_success / days_since_last_success, and every run
#   logs a "STALE:" line when the previous success is more than 2 days old. One
#   look at that file answers "when did this last actually work".
#
# HONEST LIMITS - do not paper over these:
#   - Nothing here alerts Daniel. It writes a log and a status file; something
#     has to read them.
#   - A run that finds no new episode is NOT a failure and NOT a success of the
#     analysis step. It is logged as NO-NEW-EPISODES with the population count,
#     never as a bare OK. A green line with no population number is a lie.
#   - `python` is resolved from PATH, same as daily_db_backup.ps1 does.

# 'Stop' for OUR OWN cmdlets (a failed Set-Location or Get-Content must not be
# shrugged off), but see Invoke-Py below: the two `& python ... 2>&1` calls run
# with 'Continue', because under 'Stop' every stderr LINE from the child becomes a
# terminating error - and analyzer.py prints an informational [env] line to stderr
# on EVERY Claude call ("removed ANTHROPIC_API_KEY from the child env, keeping the
# OAuth subscription"). The first run of this script died on exactly that line.
# Child-process failure is judged by exit code and by the population line, never
# by "stderr was non-empty".
param(
    # 2026-09-15: mail normally goes out only on Sunday/Thursday (see the MAIL
    # block near the end). -ForceSend mails today regardless - for a manual
    # catch-up or for proving the mail leg works. The scheduled task does NOT
    # pass this.
    [switch]$ForceSend,
    # 2026-12-09: TEST ONLY. Pretend today is this date (yyyy-MM-dd) for the
    # mail-day / catch-up decision, so the catch-up logic can be exercised for
    # any weekday. The scheduled task does NOT pass this.
    [string]$AsOfDate = ''
)
$ErrorActionPreference = 'Stop'

$ScriptPath = $MyInvocation.MyCommand.Path
$Here    = Split-Path -Parent $ScriptPath
$Proj    = Split-Path -Parent $Here
$LogDir  = Join-Path $Here 'logs'
$Log     = Join-Path $LogDir ('daily_' + (Get-Date -Format 'yyyy-MM') + '.log')
$Status  = Join-Path $Here 'last_run_status.json'
$Smoke   = Join-Path $Here '_smoke_request.txt'
$LastN   = 3

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

# Run python and return its merged stdout+stderr; sets $script:PyExit.
function Invoke-Py([string[]]$PyArgs) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $o = & python -X utf8 @PyArgs 2>&1
        $script:PyExit = $LASTEXITCODE
        return $o
    }
    finally { $ErrorActionPreference = $saved }
}

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $Log -Value $line -Encoding UTF8
}

function Read-Status {
    if (Test-Path $Status) {
        try { return (Get-Content -Path $Status -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}

function Write-Status([string]$result, [string]$detail, [bool]$success) {
    $prev = Read-Status
    $now  = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $lastSuccess = $null
    if ($success) { $lastSuccess = $now }
    elseif ($prev -and $prev.last_success) { $lastSuccess = $prev.last_success }

    $days = -1
    if ($lastSuccess) {
        $days = [int][math]::Floor(((Get-Date) - [datetime]::Parse($lastSuccess)).TotalDays)
    }
    $obj = [ordered]@{
        task                     = 'ClaudeStockSignalDaily'
        script                   = $ScriptPath
        last_attempt             = $now
        last_attempt_result      = $result
        last_attempt_detail      = $detail
        last_success             = $lastSuccess
        days_since_last_success  = $days
        note                     = 'LogonType=Interactive: the task does not fire while nobody is logged in. Compare last_success against today to spot a silent gap.'
    }
    $obj | ConvertTo-Json -Depth 4 | Set-Content -Path $Status -Encoding UTF8
}

# --- staleness check up front, so a gap is visible even if this run also fails --
$prev = Read-Status
if ($prev -and $prev.last_success) {
    $gap = ((Get-Date) - [datetime]::Parse([string]$prev.last_success)).TotalDays
    if ($gap -gt 2) {
        Write-Log ('STALE: last successful run was {0} ({1:N1} days ago)' -f $prev.last_success, $gap)
    }
} elseif ($prev) {
    Write-Log 'STALE: no successful run has ever been recorded in last_run_status.json'
}

Set-Location -Path $Proj
$prevEnc = [Console]::OutputEncoding
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

try {
    # ---- smoke mode -------------------------------------------------------
    $smokeEp = ''
    if (Test-Path $Smoke) { $smokeEp = (Get-Content -Path $Smoke -Raw -Encoding UTF8).Trim() }

    if ($smokeEp) {
        $t = Get-ChildItem -Path (Join-Path $Proj 'transcripts') -Filter ($smokeEp + '_*.md') -ErrorAction SilentlyContinue | Select-Object -First 1
        # Blank the sentinel first: a crash below must not turn into a smoke run
        # every single day from now on.
        Set-Content -Path $Smoke -Value '' -Encoding UTF8
        if (-not $t) {
            Write-Log ('SMOKE FAILED: no transcript found for {0}' -f $smokeEp)
            Write-Status 'SMOKE_FAILED' ('no transcript for ' + $smokeEp) $false
            exit 1
        }
        Write-Log ('SMOKE START: one real Claude analysis of {0} ({1})' -f $smokeEp, $t.Name)
        $out  = Invoke-Py @((Join-Path $Proj 'main.py'), $t.FullName)
        $code = $script:PyExit
        foreach ($l in $out) { Write-Log ('  | ' + $l) }
        if ($code -ne 0) {
            Write-Log ('SMOKE FAILED: exit={0}' -f $code)
            Write-Status 'SMOKE_FAILED' ('exit ' + $code) $false
            exit $code
        }
        $sig = ($out | Where-Object { $_ -match '^Signals\s*:' }) -join ' / '
        if (-not $sig) { $sig = 'NO Signals LINE FROM main.py - SUSPICIOUS' }
        Write-Log ('SMOKE OK: {0} :: {1}' -f $smokeEp, $sig)
        Write-Status 'SMOKE_OK' ($smokeEp + ' :: ' + $sig) $true
        exit 0
    }

    # ---- normal daily run -------------------------------------------------
    Write-Log ('RUN START: update.py --last {0} (no --send)' -f $LastN)
    $out  = Invoke-Py @((Join-Path $Proj 'update.py'), '--last', [string]$LastN)
    $code = $script:PyExit
    foreach ($l in $out) { Write-Log ('  | ' + $l) }

    if ($code -ne 0) {
        Write-Log ('RUN FAILED: exit={0}' -f $code)
        Write-Status 'FAILED' ('update.py exit ' + $code) $false
        exit $code
    }

    # Keep the population numbers. batch.py's tail line is the only place that
    # says how many episodes were actually looked at, and a run that analysed 0
    # episodes must stay distinguishable from a run that analysed 3.
    #
    # The line being matched is Chinese, but THIS FILE MUST STAY ASCII (see the
    # header), so the pattern is written with .NET regex \uXXXX escapes:
    #   U+5B8C U+6210 = 'done'      U+5171 = 'total'      U+96C6 = 'episodes'
    #   U+5206 U+6790 = 'analysed'  U+8DF3 U+904E = 'skipped'
    #   U+5931 U+6557 = 'failed'    U+FF5C = the fullwidth vertical bar separator
    # i.e. what batch.py prints: done|total N episodes|analysed D|skipped S|failed F
    $summaryPat = '\u5b8c\u6210\uff5c\u5171\s*(\d+)\s*\u96c6\uff5c\u5206\u6790\s*(\d+)\uff5c\u8df3\u904e\s*(\d+)\uff5c\u5931\u6557\s*(\d+)'
    # 'no new episodes' - update.py's other exit from Step 2
    $noNewPat   = '\u7121\u65b0\u96c6\u6578'

    $pop = $null; $anal = $null; $skip = $null; $fail = $null
    foreach ($l in $out) {
        if ([string]$l -match $summaryPat) {
            $pop  = [int]$Matches[1]; $anal = [int]$Matches[2]
            $skip = [int]$Matches[3]; $fail = [int]$Matches[4]
        }
    }

    if ($null -ne $pop) {
        Write-Log ('POPULATION: episodes_considered={0} analysed={1} skipped_already_done={2} failed={3}' -f $pop, $anal, $skip, $fail)
    } elseif (@($out | Where-Object { [string]$_ -match $noNewPat }).Count -gt 0) {
        $pop = 0; $anal = 0; $skip = 0; $fail = 0
        Write-Log 'POPULATION: episodes_considered=0 (update.py found no episode files in the --last window)'
    } else {
        Write-Log 'POPULATION: NO BATCH SUMMARY LINE FOUND - SUSPICIOUS. Cannot tell how many episodes were considered; treating this run as FAILED rather than reporting a green tick with no population number.'
        Write-Status 'FAILED' 'no batch summary line in update.py output' $false
        exit 1
    }

    # 2026-12-09: ONE FAILED EPISODE NO LONGER STOPS THE RUN. On Sun 12/06 EP720
    # failed (claude -p exit=1), the old code exited right here, and backtest,
    # publish and the Sunday mail never ran. The other episodes ARE in the
    # database and the failed one is simply absent (batch.py retries it next
    # run), so we carry on, and only the final status/exit code says PARTIAL.
    $partial = ($fail -gt 0)
    if ($partial) {
        Write-Log ('RUN FINISHED WITH FAILURES: {0} episode(s) failed to analyse - see the piped lines above for each reason. Continuing to backtest/publish/mail with the episodes that did succeed; the failed one is retried next run.' -f $fail)
    } elseif ($anal -eq 0) {
        Write-Log ('RUN OK BUT NOTHING ANALYSED: 0 episodes went to Claude (considered={0}, all already in episode_analysis). This is NOT a check that passed - no analysis happened this run.' -f $pop)
    } else {
        Write-Log ('RUN OK: {0} of {1} considered episode(s) analysed by Claude this run' -f $anal, $pop)
    }

    # ---- backtest page (2026-09-15) ----------------------------------------
    # Daniel ruled "merge it into the existing site" on 2026-09-15. The
    # backtest page is built by a SEPARATE project, 300_Projects\gooaye-site
    # (python -X utf8 build.py -> site\index.html). It reads the same database;
    # build.py resolves DATABASE_URL by itself (env var, else the dotenv file
    # named in its config.json). NOTHING here touches or prints that value.
    #
    # The public site is built by GitHub Actions from THIS repo, so the page
    # has to be inside this repo: site\index.html is copied to backtest.html
    # at the repo root, and publish-pages.yml / update.yml copy it into
    # _site\backtest.html (check_site_payload.py whitelists that name). It is
    # committed and pushed ONLY when the bytes actually changed, and the commit
    # names backtest.html explicitly so nobody else's uncommitted work in this
    # working tree gets swept in.
    #
    # Same rule as publish and mail below: by now the analysis has succeeded
    # and is in the database. A backtest failure (build.py non-zero, git
    # conflict, no network) is logged and carried into last_run_status.json as
    # backtest=FAILED, but it must NOT stop the publish dispatch or the mail.
    # Status values: BUILT (new bytes committed+pushed) / UNCHANGED / FAILED.
    #
    # This block runs BEFORE the publish dispatch on purpose: the dispatch
    # checks out origin/master, so the push has to land first.
    $backtest = 'FAILED'
    $btProj   = Join-Path (Split-Path -Parent $Proj) 'gooaye-site'
    $btSrc    = Join-Path $btProj 'site\index.html'
    $btDst    = Join-Path $Proj 'backtest.html'
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # (2026-09-16) hold flag: while ops\backtest_hold.flag exists the page is
        # NOT rebuilt/pushed (Daniel 09-15: demo first, go live only after he
        # replies). Delete the flag to resume the daily refresh.
        $btHold = Join-Path $PSScriptRoot 'backtest_hold.flag'
        if (Test-Path $btHold) {
            $backtest = 'HELD'
            Write-Log 'BACKTEST HELD: ops\backtest_hold.flag present, page not rebuilt or pushed (delete the flag to resume)'
            throw 'HELD'
        }
        if (-not (Test-Path (Join-Path $btProj 'build.py'))) {
            throw ('gooaye-site not found at ' + $btProj)
        }
        Write-Log 'BACKTEST START: gooaye-site build.py'
        Push-Location $btProj
        try {
            $bout  = Invoke-Py @((Join-Path $btProj 'build.py'))
            $bcode = $script:PyExit
        }
        finally { Pop-Location }
        foreach ($l in $bout) { Write-Log ('  bt| ' + $l) }
        if ($bcode -ne 0) { throw ('build.py exit ' + $bcode) }
        if (-not (Test-Path $btSrc)) { throw ('build.py exit 0 but ' + $btSrc + ' is missing') }

        $newHash = (Get-FileHash -Path $btSrc -Algorithm SHA256).Hash
        $oldHash = ''
        if (Test-Path $btDst) { $oldHash = (Get-FileHash -Path $btDst -Algorithm SHA256).Hash }
        if ($newHash -eq $oldHash) {
            $backtest = 'UNCHANGED'
            Write-Log 'BACKTEST UNCHANGED: site\index.html is byte-identical to backtest.html, nothing to commit'
        } else {
            Copy-Item -Path $btSrc -Destination $btDst -Force
            # Another session may hold .git\index.lock (a sibling agent
            # committing transcripts); wait 10 s and retry, up to 6 times.
            $gitOk = $false
            $stamp = Get-Date -Format 'yyyy-MM-dd'
            $msg   = ('backtest.html: daily refresh ' + $stamp + ' (auto, run_daily_analysis.ps1)')
            for ($i = 1; $i -le 6; $i++) {
                $gout = & git add -- backtest.html 2>&1
                if ($LASTEXITCODE -eq 0) {
                    $gout = & git commit -m $msg -- backtest.html 2>&1
                    if ($LASTEXITCODE -eq 0) { $gitOk = $true; break }
                }
                if (($gout -join ' ') -match 'index\.lock') {
                    Write-Log ('BACKTEST: git index.lock busy (try {0}/6), waiting 10 s' -f $i)
                    Start-Sleep -Seconds 10
                } else {
                    break
                }
            }
            if (-not $gitOk) {
                foreach ($l in $gout) { Write-Log ('  git| ' + $l) }
                throw 'git add/commit of backtest.html failed'
            }
            $pout = & git push origin HEAD:master 2>&1
            if ($LASTEXITCODE -ne 0) {
                foreach ($l in $pout) { Write-Log ('  git| ' + $l) }
                throw 'git push failed (commit is local; next run will push it together with that day''s refresh)'
            }
            $backtest = 'BUILT'
            Write-Log 'BACKTEST OK: backtest.html committed and pushed; publish-pages.yml below will ship it'
        }
    }
    catch {
        if ($_.Exception.Message -ne 'HELD') {
            $backtest = 'FAILED'
            Write-Log ('BACKTEST FAILED: {0}. Analysis, publish and mail are unaffected - only the backtest page was not refreshed.' -f $_.Exception.Message)
        }
    }
    finally { $ErrorActionPreference = $savedEap }

    # ---- publish the public site (2026-09-09) -----------------------------
    # Reached when update.py exited 0. Since 2026-12-09 also when some episode
    # failed (PARTIAL): what is published is what is in the database, and a
    # failed episode just has no row yet - it shows up after tomorrow's retry.
    #
    # WHY IT CANNOT FAIL THE RUN: by this point the analysis has already
    # succeeded and is already committed to the database. A failed dispatch (no
    # network, gh logged out, token scope revoked, gh not on PATH) must not turn
    # a successful analysis into a red run. It is logged, and carried into
    # last_run_status.json as publish=..., so a silent publish outage is still
    # VISIBLE - which is exactly the failure mode that hid for 10 days.
    #
    # ErrorActionPreference is forced to Continue around the call for the same
    # reason Invoke-Py does it: under 'Stop' every stderr LINE from a child
    # process becomes a terminating error, and gh writes progress to stderr.
    #
    # COST: repo Jack20773/stock-signal is PUBLIC, so Actions minutes are free.
    # This is not a metered API call.
    #
    # ASYNC: `gh workflow run` only DISPATCHES - it returns as soon as GitHub
    # accepts the request and does NOT wait for the ~9 minute build. To check
    # what actually happened:
    #   gh run list --workflow=publish-pages.yml --limit 3
    $publish = 'UNKNOWN'
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $ghOut  = & gh workflow run publish-pages.yml --repo Jack20773/stock-signal 2>&1
        $ghExit = $LASTEXITCODE
        if ($ghExit -eq 0) {
            $publish = 'DISPATCHED'
            Write-Log 'PUBLISH: dispatched publish-pages.yml (async, build takes ~9 min). Verify with: gh run list --workflow=publish-pages.yml --limit 3'
        } else {
            $publish = ('FAILED_EXIT_' + $ghExit)
            Write-Log ('PUBLISH FAILED: gh exit={0}. The ANALYSIS DID SUCCEED and is in the database - only the site publish did not fire. gh output follows.' -f $ghExit)
            foreach ($l in $ghOut) { Write-Log ('  gh| ' + $l) }
        }
    }
    catch {
        $publish = 'FAILED_EXCEPTION'
        Write-Log ('PUBLISH FAILED (exception): {0}. Analysis unaffected; only the site publish did not fire.' -f $_.Exception.Message)
    }
    finally { $ErrorActionPreference = $savedEap }

    # ---- mail the report (2026-09-15) ---------------------------------------
    # Daniel ruled "turn it on" on 2026-09-15 00:28 (Discord 1549094513316864043).
    # When the Actions cron was disabled on 8/30, analysis and mail were switched
    # off together. On 9/3 analysis came back on this machine but mail was left
    # as a manual act; he was asked whether to automate it, never answered, and
    # nobody asked again - 12 days, 4 issues never sent.
    #
    # Cadence = the old cron: Sunday and Thursday ("0 0 * * 0" / "0 0 * * 4" UTC
    # = 08:00 Taipei). The command is verbatim the old workflow's mail step:
    #   notifier.py --no-fill --detail-url ...
    # The ad gate (2026-09-03) lives inside notifier.py right before send_email;
    # nothing is re-judged here. Anything that should have mailed but did
    # not (login failure, gate held everything, population 0) exits 2 = MAIL FAILED,
    # so the catch-up below tries again the next day (2026-12-10).
    #
    # Same rule as publish: by now the analysis has succeeded and is in the
    # database, so a mail failure must not paint the run red - but it is logged
    # and carried into last_run_status.json as mail=, so "never went out" stays
    # VISIBLE. Manual catch-up on any day: run this script with -ForceSend.
    $mail = 'SKIPPED_NOT_MAIL_DAY'
    $today = (Get-Date).Date
    if ($AsOfDate) { $today = [datetime]::ParseExact($AsOfDate, 'yyyy-MM-dd', $null) }
    $dow  = $today.DayOfWeek
    # CATCH-UP (2026-12-08 one-day version, widened 2026-12-09).
    # The one-day version only looked at YESTERDAY, so Sun 12/06 missed ->
    # only Mon 12/07 could catch it up; a second failing day lost the issue
    # for good. Now, like anacron / systemd Persistent=true: find the most
    # recent mail day BEFORE today (Sun/Thu, at most 4 days back, look 7), and
    # if no 'MAIL OK' line is logged on/after it, mail today. It keeps retrying
    # every day until a MAIL OK lands (MAIL FAILED does not count). One mail
    # covers it: the issue is "latest episodes", so it supersedes the miss.
    $catchUp = $false
    $lastMailDay = $null
    for ($k = 1; $k -le 7; $k++) {
        $d = $today.AddDays(-$k)
        if ($d.DayOfWeek -eq 'Sunday' -or $d.DayOfWeek -eq 'Thursday') { $lastMailDay = $d; break }
    }
    if ($lastMailDay) {
        $okSince = @(Get-ChildItem -Path $LogDir -Filter 'daily_*.log' | Select-String -Pattern '^(\d{4}-\d{2}-\d{2}) \d{2}:\d{2}:\d{2}\s+MAIL OK' | Where-Object { [datetime]::ParseExact($_.Matches[0].Groups[1].Value, 'yyyy-MM-dd', $null) -ge $lastMailDay })
        if ($okSince.Count -eq 0) {
            $catchUp = $true
            Write-Log ('MAIL CATCH-UP: last mail day {0} has no MAIL OK logged on/after it - mailing today.' -f $lastMailDay.ToString('yyyy-MM-dd'))
        }
    }
    if ($ForceSend -or $catchUp -or $dow -eq 'Sunday' -or $dow -eq 'Thursday') {
        Write-Log ('MAIL START: notifier.py --no-fill --detail-url (day={0}, force={1}, catchup={2})' -f $dow, [bool]$ForceSend, $catchUp)
        $mout  = Invoke-Py @((Join-Path $Proj 'notifier.py'), '--no-fill', '--detail-url', 'https://Jack20773.github.io/stock-signal/')
        $mcode = $script:PyExit
        foreach ($l in $mout) { Write-Log ('  mail| ' + $l) }
        if ($mcode -eq 0) {
            $mail = 'SENT'
            Write-Log 'MAIL OK: notifier.py exit 0 (the main list was really sent; since 2026-12-10 notifier exits 2 when nothing went out).'
        } elseif ($mcode -eq 3) {
            # Main list went out, subscribers did not. Starts with MAIL OK on purpose:
            # a catch-up would mail the main list twice.
            $mail = 'SENT_SUBSCRIBERS_FAILED'
            Write-Log 'MAIL OK (PARTIAL): main list sent, but 0 subscribers were - see the mail| lines above. Not retried automatically.'
        } else {
            $mail = ('FAILED_EXIT_' + $mcode)
            Write-Log ('MAIL FAILED: notifier.py exit={0}. Analysis and publish are unaffected - only the mail did not go out.' -f $mcode)
        }
    }

    $detail = ('considered=' + $pop + ' analysed=' + $anal + ' skipped=' + $skip + ' failed=' + $fail + ' backtest=' + $backtest + ' publish=' + $publish + ' mail=' + $mail)
    if ($partial) {
        Write-Status 'PARTIAL' $detail $false
        exit 1
    }
    Write-Status 'OK' $detail $true
    exit 0
}
catch {
    Write-Log ('RUN CRASHED: {0}' -f $_.Exception.Message)
    Write-Status 'CRASHED' ([string]$_.Exception.Message) $false
    exit 1
}
finally {
    [Console]::OutputEncoding = $prevEnc
}
