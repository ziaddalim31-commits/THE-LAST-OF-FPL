[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'run-remaining-tests.ps1 is Windows-only because it uses the local Windows PostgreSQL installation and ACLs.'
}

$testDirectory = [System.IO.Path]::GetFullPath($PSScriptRoot)
$psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
$psqlTimeoutMilliseconds = 180000
$savedConnectionEnvironment = @{}
$connectionEnvironmentCaptured = $false
$testNames = @('T1', 'T9', 'T10', 'T11', 'T12', 'T13', 'T15', 'T16', 'T17', 'T18')
$t1ApplicationName = 'fpl_v411_t1_' + [Guid]::NewGuid().ToString('N')
$t1SessionBApplicationName = $t1ApplicationName + '_b'
$results = [ordered]@{}
foreach ($name in $testNames) {
    $results[$name] = [pscustomobject]@{ Test = $name; Status = 'NOT RUN'; Reason = '' }
}
$failedTest = $null
$failureMessage = $null
$runnerFailure = $null

$testFiles = @{
    T9  = 'T9_preview_token.sql'
    T10 = 'T10_fixture_rejections.sql'
    T11 = 'T11_existing_fixture_membership.sql'
    T12 = 'T12_token_binding.sql'
    T13 = 'T13_snapshot_consistency.sql'
    T15 = 'T15_hold_persistence.sql'
    T16 = 'T16_current_fixture_roster.sql'
    T17 = 'T17_replay_token.sql'
    T18 = 'T18_acl_lockdown.sql'
}

function Get-LocalTargetGuardSql {
    return 'DO $$ BEGIN IF current_database() <> ''fpl_test'' OR inet_server_addr() <> inet ''127.0.0.1'' OR inet_server_port() <> 5433 THEN RAISE EXCEPTION ''Refusing non-local or unexpected PostgreSQL target''; END IF; END $$;'
}

function Resolve-TestSqlPath([string]$FileName) {
    $sqlFile = [System.IO.Path]::GetFullPath((Join-Path $testDirectory $FileName))
    $testRootPrefix = $testDirectory.TrimEnd('\') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $sqlFile.StartsWith($testRootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to run a SQL file outside test/pg.'
    }
    if (-not (Test-Path -LiteralPath $sqlFile -PathType Leaf)) {
        throw "Required test file not found: $FileName"
    }
    return $sqlFile
}

function Invoke-LocalSqlFiles([string[]]$FileNames) {
    $arguments = '-h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -v ON_ERROR_STOP=1'
    $targetGuard = Get-LocalTargetGuardSql
    foreach ($fileName in $FileNames) {
        $sqlFile = Resolve-TestSqlPath $fileName
        # Check identity on this same authenticated connection immediately
        # before each file, avoiding a second password prompt for a probe.
        $arguments += ' -c "' + $targetGuard + '" -f "' + $sqlFile + '"'
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = [Diagnostics.ProcessStartInfo]::new()
    $process.StartInfo.FileName = $psqlExe
    $process.StartInfo.Arguments = $arguments
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.CreateNoWindow = $false
    $processStarted = $false
    $phaseFailure = $null
    $cleanupErrors = [System.Collections.Generic.List[string]]::new()

    try {
        if (-not $process.Start()) { throw 'psql did not start.' }
        $processStarted = $true
        if (-not $process.WaitForExit($psqlTimeoutMilliseconds)) {
            throw "Timed out running $($FileNames -join ', ') after $($psqlTimeoutMilliseconds / 1000) seconds."
        }
        if ($process.ExitCode -ne 0) {
            throw "PostgreSQL phase failed (psql exit code $($process.ExitCode)): $($FileNames -join ', ')."
        }
    }
    catch {
        $phaseFailure = $_.Exception.Message
    }
    finally {
        if ($processStarted) {
            $stillRunning = $true
            try {
                $stillRunning = -not $process.HasExited
            }
            catch {
                $cleanupErrors.Add("Could not determine whether psql exited: $($_.Exception.Message)")
            }

            if ($stillRunning) {
                try {
                    $process.Kill()
                }
                catch {
                    $cleanupErrors.Add("Kill() failed for psql: $($_.Exception.Message); process and PostgreSQL disconnect are not confirmed.")
                }
                try {
                    if (-not $process.WaitForExit(5000)) {
                        $cleanupErrors.Add('psql remained alive after Kill() and the 5-second wait; process and PostgreSQL disconnect are not confirmed.')
                    }
                }
                catch {
                    $cleanupErrors.Add("Could not confirm psql termination: $($_.Exception.Message)")
                }
            }
        }
        try { $process.Dispose() }
        catch { $cleanupErrors.Add("Could not dispose the psql process handle: $($_.Exception.Message)") }
    }

    if ($phaseFailure -or $cleanupErrors.Count -gt 0) {
        $message = @()
        if ($phaseFailure) { $message += $phaseFailure }
        if ($cleanupErrors.Count -gt 0) { $message += ('Cleanup failures: ' + ($cleanupErrors -join ' | ')) }
        throw ($message -join ' ')
    }
}

function Invoke-T1Concurrency {
    Invoke-LocalSqlFiles @('00_setup.sql', '01_apply_v4_1_1.sql')

    $sessionAPath = Resolve-TestSqlPath 'T1_concurrency.sql'
    $sessionBPath = Resolve-TestSqlPath 'T1_concurrency_b.sql'
    $targetGuard = Get-LocalTargetGuardSql
    $sessionBWaitSql = 'DO $$ DECLARE deadline timestamptz := clock_timestamp() + interval ''30 seconds''; BEGIN LOOP PERFORM pg_stat_clear_snapshot(); IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = ''' + $t1ApplicationName + ''' AND state = ''active'' AND query ILIKE ''%T1_A_WAIT_FOR_B_LOCK%'') THEN EXIT; END IF; IF clock_timestamp() >= deadline THEN RAISE EXCEPTION ''Timed out waiting for T1 session A lock barrier''; END IF; PERFORM pg_sleep(0.05); END LOOP; END $$;'
    $sessionBMarkerSql = "select 'T1_SESSION_B_READY';"
    $sessionABarrierSql = 'DO $$ DECLARE deadline timestamptz := clock_timestamp() + interval ''30 seconds''; BEGIN /* T1_A_WAIT_FOR_B_LOCK */ LOOP PERFORM pg_stat_clear_snapshot(); IF EXISTS (SELECT 1 FROM pg_stat_activity b WHERE b.application_name = ''' + $t1SessionBApplicationName + ''' AND b.state = ''active'' AND b.wait_event_type = ''Lock'' AND b.query ILIKE ''%test_apply_gameweek%'' AND pg_backend_pid() = ANY(pg_blocking_pids(b.pid))) THEN EXIT; END IF; IF clock_timestamp() >= deadline THEN RAISE EXCEPTION ''T1_B_DID_NOT_BLOCK_ON_A_LOCK_WITHIN_30_SECONDS''; END IF; PERFORM pg_sleep(0.05); END LOOP; END $$;' + "`r`n\echo T1_A_CONFIRMED_B_BLOCKED"

    $sleepStatement = 'select pg_sleep(8);'
    $temporarySessionAPath = $null
    $sessionB = $null
    $sessionA = $null
    $sessionBStarted = $false
    $sessionAStarted = $false
    $t1Failure = $null
    $cleanupErrors = [System.Collections.Generic.List[string]]::new()
    try {
        # Creation and writing are inside this try so the finally block also
        # handles partial writes and later setup/start failures.
        $sessionASql = [System.IO.File]::ReadAllText($sessionAPath)
        if ([regex]::Matches($sessionASql, [regex]::Escape($sleepStatement)).Count -ne 1) {
            throw 'T1 session A must contain exactly one expected lock-hold statement; refusing to synthesize its barrier.'
        }
        $temporarySessionAPath = Join-Path ([System.IO.Path]::GetTempPath()) ('fpl-t1-session-a-' + [Guid]::NewGuid().ToString('N') + '.sql')
        $sessionASql = $sessionASql.Replace($sleepStatement, $sessionABarrierSql)
        [System.IO.File]::WriteAllText($temporarySessionAPath, $sessionASql, [System.Text.UTF8Encoding]::new($false))

        # Start B first. It authenticates once, verifies the fixed target,
        # reports readiness, and waits read-only for A's transaction barrier.
        $sessionBInfo = [Diagnostics.ProcessStartInfo]::new()
        $sessionBInfo.FileName = $psqlExe
        $sessionBInfo.Arguments = '-h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -qAt -v ON_ERROR_STOP=1 -c "' + $targetGuard + '" -c "' + $sessionBMarkerSql + '" -c "' + $sessionBWaitSql + '" -c "' + $targetGuard + '" -f "' + $sessionBPath + '"'
        $sessionBInfo.UseShellExecute = $false
        $sessionBInfo.CreateNoWindow = $false
        $sessionBInfo.RedirectStandardOutput = $true
        # stdin/stderr stay attached to the console for the hidden -W prompt.
        $sessionBInfo.EnvironmentVariables['PGAPPNAME'] = $t1SessionBApplicationName
        $sessionB = [Diagnostics.Process]::new()
        $sessionB.StartInfo = $sessionBInfo
        if (-not $sessionB.Start()) { throw 'T1 session B did not start.' }
        $sessionBStarted = $true

        $bReady = $false
        $bDeadline = [DateTime]::UtcNow.AddSeconds(30)
        $bReadTask = $sessionB.StandardOutput.ReadLineAsync()
        while ([DateTime]::UtcNow -lt $bDeadline -and -not $bReady) {
            if ($bReadTask.Wait(500)) {
                $line = $bReadTask.Result
                if ($null -eq $line) { break }
                if ($line.Trim() -eq 'T1_SESSION_B_READY') {
                    $bReady = $true
                    break
                }
                $bReadTask = $sessionB.StandardOutput.ReadLineAsync()
            }
            elseif ($sessionB.HasExited) {
                break
            }
        }
        if (-not $bReady) {
            throw 'T1 session B did not authenticate and enter its wait phase within 30 seconds.'
        }

        # B is authenticated and waiting. A now applies inside its transaction;
        # the synthesized barrier keeps A open until pg_blocking_pids proves B
        # is blocked by A on a lock while invoking test_apply_gameweek.
        $sessionAInfo = [Diagnostics.ProcessStartInfo]::new()
        $sessionAInfo.FileName = $psqlExe
        $sessionAInfo.Arguments = '-h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -a -v ON_ERROR_STOP=1 -c "' + $targetGuard + '" -f "' + $temporarySessionAPath + '"'
        $sessionAInfo.UseShellExecute = $false
        $sessionAInfo.CreateNoWindow = $false
        $sessionAInfo.RedirectStandardOutput = $true
        $sessionAInfo.EnvironmentVariables['PGAPPNAME'] = $t1ApplicationName
        $sessionA = [Diagnostics.Process]::new()
        $sessionA.StartInfo = $sessionAInfo
        if (-not $sessionA.Start()) { throw 'T1 session A did not start.' }
        $sessionAStarted = $true

        $aReady = $false
        $aDeadline = [DateTime]::UtcNow.AddSeconds(30)
        $aReadTask = $sessionA.StandardOutput.ReadLineAsync()
        while ([DateTime]::UtcNow -lt $aDeadline -and -not $aReady) {
            if ($aReadTask.Wait(500)) {
                $line = $aReadTask.Result
                if ($null -eq $line) { break }
                if ($line.Trim() -eq 'T1_A_CONFIRMED_B_BLOCKED') {
                    $aReady = $true
                    break
                }
                $aReadTask = $sessionA.StandardOutput.ReadLineAsync()
            }
            elseif ($sessionA.HasExited) {
                break
            }
        }
        if (-not $aReady) {
            throw 'T1 session A did not prove that B was blocked by A within 30 seconds.'
        }

        if (-not $sessionB.WaitForExit(15000)) {
            throw 'T1 session B exceeded its 15-second completion timeout.'
        }
        if (-not $sessionA.WaitForExit(15000)) {
            throw 'T1 session A exceeded its 15-second completion timeout.'
        }

        if (-not $sessionB.HasExited -or -not $sessionA.HasExited) {
            throw 'T1 process exit was not confirmed; redirected output will not be read.'
        }
        $sessionBOutput = $sessionB.StandardOutput.ReadToEnd()
        $sessionAOutput = $sessionA.StandardOutput.ReadToEnd()
        if ($sessionB.ExitCode -ne 0 -or $sessionBOutput -notmatch 'T1 SESSION B PASS') {
            throw "T1 session B assertion failed (exit code $($sessionB.ExitCode)). Output: $sessionBOutput"
        }
        if ($sessionA.ExitCode -ne 0 -or $sessionAOutput -notmatch 'T1 SESSION A PASS') {
            throw "T1 session A assertion failed (exit code $($sessionA.ExitCode)). Output: $sessionAOutput"
        }
        Write-Host 'T1 SESSION A/B PASS: B was confirmed blocked by A before A committed.'
    }
    catch {
        $t1Failure = $_.Exception.Message
    }
    finally {
        foreach ($item in @(
            [pscustomobject]@{ Name = 'A'; Process = $sessionA; Started = $sessionAStarted },
            [pscustomobject]@{ Name = 'B'; Process = $sessionB; Started = $sessionBStarted }
        )) {
            if ($null -eq $item.Process) { continue }

            if ($item.Started) {
                $isRunning = $true
                try { $isRunning = -not $item.Process.HasExited }
                catch { $cleanupErrors.Add("T1 $($item.Name): cannot determine process state: $($_.Exception.Message)") }

                if ($isRunning) {
                    try { $item.Process.Kill() }
                    catch { $cleanupErrors.Add("T1 $($item.Name): Kill() failed; process and PostgreSQL disconnect are not confirmed: $($_.Exception.Message)") }

                    try {
                        if (-not $item.Process.WaitForExit(5000)) {
                            $cleanupErrors.Add("T1 $($item.Name): process remained alive after Kill() and 5 seconds; process and PostgreSQL disconnect are not confirmed.")
                        }
                    }
                    catch {
                        $cleanupErrors.Add("T1 $($item.Name): termination could not be confirmed: $($_.Exception.Message)")
                    }
                }
            }

            try { $item.Process.Dispose() }
            catch { $cleanupErrors.Add("T1 $($item.Name): process handle cleanup failed: $($_.Exception.Message)") }
        }

        if ($null -ne $temporarySessionAPath) {
            try {
                if (Test-Path -LiteralPath $temporarySessionAPath) {
                    Remove-Item -LiteralPath $temporarySessionAPath -Force -ErrorAction Stop
                }
            }
            catch {
                $cleanupErrors.Add("T1 temporary A file cleanup failed at '$temporarySessionAPath': $($_.Exception.Message)")
            }
        }
    }

    if ($t1Failure -or $cleanupErrors.Count -gt 0) {
        $message = @()
        if ($t1Failure) { $message += "T1 failure: $t1Failure" }
        if ($cleanupErrors.Count -gt 0) { $message += ('T1 cleanup failures: ' + ($cleanupErrors -join ' | ')) }
        throw ($message -join ' ')
    }
}

try {
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
    }

    # Remove inherited PostgreSQL/Supabase connection settings. Every psql
    # process uses explicit local arguments and prompts with -W.
    $connectionEnvironment = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })
    foreach ($entry in $connectionEnvironment) {
        $savedConnectionEnvironment[$entry.Name] = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
    }
    $connectionEnvironmentCaptured = $true
    foreach ($entry in $connectionEnvironment) {
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }

    foreach ($testName in $testNames) {
        Write-Host "START: $testName"
        try {
            if ($testName -eq 'T1') {
                Invoke-T1Concurrency
            }
            else {
                Invoke-LocalSqlFiles @('00_setup.sql', '01_apply_v4_1_1.sql', $testFiles[$testName])
            }
            $results[$testName].Status = 'PASS'
            Write-Host "RESULT: PASS $testName"
        }
        catch {
            $results[$testName].Status = 'FAIL'
            $results[$testName].Reason = $_.Exception.Message
            $failedTest = $testName
            $failureMessage = $_.Exception.Message
            break
        }
    }
}
catch {
    $runnerFailure = $_.Exception.Message
}
finally {
    if ($connectionEnvironmentCaptured) {
        foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
            Remove-Item -LiteralPath ('Env:\' + $entry.Name)
        }
        foreach ($name in $savedConnectionEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedConnectionEnvironment[$name], 'Process')
        }
    }
}

$passedCount = @($results.Values | Where-Object { $_.Status -eq 'PASS' }).Count
$failedCount = @($results.Values | Where-Object { $_.Status -eq 'FAIL' }).Count
$notRunCount = @($results.Values | Where-Object { $_.Status -eq 'NOT RUN' }).Count

Write-Host ''
Write-Host 'FINAL TEST REPORT'
$results.Values | Format-Table -AutoSize
Write-Host "Counts: PASS=$passedCount FAIL=$failedCount NOT RUN=$notRunCount"
if ($failedTest) {
    Write-Host "STOPPED AT: $failedTest — $failureMessage"
}
if ($runnerFailure) {
    Write-Host "RUNNER ERROR: $runnerFailure"
}

if ($failedTest -or $runnerFailure) {
    exit 1
}
