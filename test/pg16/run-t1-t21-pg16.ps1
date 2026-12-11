[CmdletBinding()]
param(
    [ValidateSet(16)]
    [int]$PgVersion = 16,

    [string]$PsqlExe,

    [switch]$SkipT14
)

$ErrorActionPreference = 'Stop'

# Local-only v4.1.4 PG16 runner for the remaining T1-T21 suite.
# Target is HARDWIRED to fpl_test @ 127.0.0.1:5434 (PostgreSQL 16).
# The password is requested interactively without echo, written to a private,
# randomly named temporary pgpass file (owner-only ACL), used only for this run,
# and deleted in finally. It is never stored in the repo or passed on the CLI.
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'run-t1-t21-pg16.ps1 is Windows-only because it applies Windows ACLs to the temporary pgpass file.'
}

$testDirectory = [System.IO.Path]::GetFullPath($PSScriptRoot)
$projectRoot = [System.IO.Path]::GetFullPath((Join-Path $testDirectory '..\..'))
if (-not $PsqlExe) {
    $PsqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "PostgreSQL\$PgVersion\bin\psql.exe"
}
$PsqlExe = [System.IO.Path]::GetFullPath($PsqlExe)
$tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
$tempLeaf = 'fpl-v4-1-1-pgpass-' + [Guid]::NewGuid().ToString('N')
$secureTempDirectory = Join-Path $tempRoot $tempLeaf
$passFile = Join-Path $secureTempDirectory 'pgpass.conf'
$securePassword = $null
$plainPassword = $null
$escapedPassword = $null
$pgpassLine = $null
$passwordBstr = [IntPtr]::Zero
$savedConnectionEnvironment = @{}
$connectionEnvironmentCaptured = $false
$savedPgOptions = $env:PGOPTIONS
$savedRunLocal = $env:RUN_LOCAL_PG_INTEGRATION
$savedFplPass = $env:FPL_TEST_PGPASSFILE

function Get-LocalTargetGuardSql {
    return 'DO $$ BEGIN IF current_database() <> ''fpl_test'' OR inet_server_addr() <> inet ''127.0.0.1'' OR inet_server_port() <> 5434 THEN RAISE EXCEPTION ''Refusing non-local or unexpected PostgreSQL target''; END IF; END $$;'
}

function Resolve-TestSqlPath([string]$FileName) {
    $sqlFile = [System.IO.Path]::GetFullPath((Join-Path $testDirectory $FileName))
    $testRootPrefix = $testDirectory.TrimEnd('\') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $sqlFile.StartsWith($testRootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to run a SQL file outside test/pg16.'
    }
    if (-not (Test-Path -LiteralPath $sqlFile -PathType Leaf)) {
        throw "Required test file not found: $FileName"
    }
    return $sqlFile
}

function Invoke-PsqlCapture {
    param([string[]]$Arguments)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $psqlExe
    $psi.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    if (-not $proc.Start()) { throw 'psql did not start.' }
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    return [pscustomobject]@{
        Exit   = $proc.ExitCode
        StdOut = $stdoutTask.Result
        StdErr = $stderrTask.Result
    }
}

function Assert-LocalTestTarget([string]$Phase) {
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5434','-U','postgres','-d','fpl_test','-w','-X','-qAt','-F','|','-v','ON_ERROR_STOP=1','-c','select current_database(), inet_server_addr(), inet_server_port(), current_setting(''server_version_num'');')
    $line = ($r.StdOut -join '').Trim()
    $parts = $line -split '\|'
    if ($r.Exit -ne 0 -or $parts.Count -ne 4 -or $parts[0] -ne 'fpl_test' -or $parts[1] -ne '127.0.0.1' -or $parts[2] -ne '5434') {
        throw "Target verification failed before $Phase; exit=$($r.Exit); stdout=$($r.StdOut); stderr=$($r.StdErr)"
    }
    $serverVersion = 0
    if (-not [int]::TryParse($parts[3], [ref]$serverVersion)) {
        throw "Could not parse server_version_num before ${Phase}: $($parts[3])"
    }
    $major = [math]::Floor($serverVersion / 10000)
    if ($major -ne $PgVersion) {
        throw "PostgreSQL major version mismatch before ${Phase}: expected $PgVersion, found $major (server_version_num=$serverVersion)."
    }
    Write-Host "TARGET VERIFIED: $Phase -> fpl_test|127.0.0.1|5434|PG$major"
}

function Invoke-LocalSqlFile {
    param(
        [string]$Path,
        [string]$Label,
        [string]$ExpectedMarker
    )
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5434','-U','postgres','-d','fpl_test','-w','-X','-v','ON_ERROR_STOP=1','-c',(Get-LocalTargetGuardSql),'-f',$Path)
    if ($r.StdOut) { Write-Host $r.StdOut }
    if ($r.StdErr) { Write-Host $r.StdErr }
    if ($r.Exit -ne 0) {
        throw "$Label failed with psql exit code $($r.Exit). Stopping."
    }
    if ($ExpectedMarker) {
        $combined = "$($r.StdOut)`n$($r.StdErr)"
        if ($combined -notmatch [regex]::Escape($ExpectedMarker)) {
            throw "$Label did not emit the expected marker ($ExpectedMarker)."
        }
    }
}

function Reset-FplTest {
    Invoke-LocalSqlFile -Path (Resolve-TestSqlPath '00_setup.sql') -Label '00_setup.sql' -ExpectedMarker 'Setup complete'
    Invoke-LocalSqlFile -Path (Resolve-TestSqlPath '01_apply_v4_1_1.sql') -Label '01_apply_v4_1_1.sql' -ExpectedMarker $null
    Assert-LocalTestTarget 'reset'
}

try {
    if (-not (Test-Path -LiteralPath $PsqlExe -PathType Leaf)) {
        throw "psql.exe was not found for PostgreSQL $PgVersion at $PsqlExe"
    }

    # Remove inherited PostgreSQL/Supabase connection settings.
    $connectionEnvironment = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })
    foreach ($entry in $connectionEnvironment) {
        $savedConnectionEnvironment[$entry.Name] = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
    }
    $connectionEnvironmentCaptured = $true
    foreach ($entry in $connectionEnvironment) {
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }

    $securePassword = Read-Host -Prompt 'Enter the local fpl_test PostgreSQL password' -AsSecureString
    if ($securePassword.Length -eq 0) { throw 'An empty PostgreSQL password was supplied.' }
    $passwordBstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
    $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordBstr)
    if ($plainPassword.Contains("`r") -or $plainPassword.Contains("`n")) {
        throw 'The password contains a line break that cannot be represented safely in a pgpass entry.'
    }

    $identitySid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $directoryAcl = [Security.AccessControl.DirectorySecurity]::new()
    $directoryAcl.SetAccessRuleProtection($true, $false)
    $directoryInheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $directoryRule = [Security.AccessControl.FileSystemAccessRule]::new(
        $identitySid,
        [Security.AccessControl.FileSystemRights]::FullControl,
        $directoryInheritance,
        [Security.AccessControl.PropagationFlags]::None,
        [Security.AccessControl.AccessControlType]::Allow)
    [void]$directoryAcl.AddAccessRule($directoryRule)
    if (Test-Path -LiteralPath $secureTempDirectory) {
        throw 'The randomly selected temporary directory already exists; refusing to reuse it.'
    }
    [void][System.IO.Directory]::CreateDirectory($secureTempDirectory, $directoryAcl)

    $escapedPassword = $plainPassword.Replace('\', '\\').Replace(':', '\:')
    $pgpassLine = "127.0.0.1:5434:fpl_test:postgres:$escapedPassword`n"
    [System.IO.File]::WriteAllText($passFile, $pgpassLine, [System.Text.UTF8Encoding]::new($false))

    $fileAcl = [Security.AccessControl.FileSecurity]::new()
    $fileAcl.SetAccessRuleProtection($true, $false)
    $fileRule = [Security.AccessControl.FileSystemAccessRule]::new(
        $identitySid,
        [Security.AccessControl.FileSystemRights]::FullControl,
        [Security.AccessControl.AccessControlType]::Allow)
    [void]$fileAcl.AddAccessRule($fileRule)
    Set-Acl -LiteralPath $passFile -AclObject $fileAcl

    $env:PGPASSFILE = $passFile
    $env:PGCONNECT_TIMEOUT = '10'
    $env:PGOPTIONS = '-c app.acl_expected_env=local_test'
    $env:PATH = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "PostgreSQL\$PgVersion\bin") + ';' + $env:PATH

    Set-Location -LiteralPath $projectRoot

    Assert-LocalTestTarget 'initial connection identity'

    # ---- T1 (two sessions) ----
    Reset-FplTest
    $aOut = Join-Path $secureTempDirectory 'T1A.out'
    $aErr = Join-Path $secureTempDirectory 'T1A.err'
    $procA = Start-Process -FilePath $psqlExe -PassThru -NoNewWindow `
        -ArgumentList ('-h 127.0.0.1 -p 5434 -U postgres -d fpl_test -w -X -v ON_ERROR_STOP=1 -c "' + (Get-LocalTargetGuardSql) + '" -f "' + (Resolve-TestSqlPath 'T1_concurrency.sql') + '"') `
        -RedirectStandardOutput $aOut -RedirectStandardError $aErr
    # Synchronize B with A reaching pg_sleep(8); fall back to a short delay on timeout.
    $aReady = $false
    $aDeadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $aDeadline) {
        $chk = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5434','-U','postgres','-d','fpl_test','-w','-X','-qAt','-v','ON_ERROR_STOP=1','-c',"select count(*) from pg_stat_activity where query like 'select pg_sleep(8)%' and pid <> pg_backend_pid();")
        if ($chk.Exit -eq 0) {
            $sleepers = 0
            [void][int]::TryParse(($chk.StdOut -join '').Trim(), [ref]$sleepers)
            if ($sleepers -gt 0) { $aReady = $true; break }
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $aReady) {
        Write-Warning 'T1: session A did not reach pg_sleep(8) within 30s; using fallback delay before B.'
        Start-Sleep -Seconds 3
    }
    Invoke-LocalSqlFile -Path (Resolve-TestSqlPath 'T1_concurrency_b.sql') -Label 'T1_concurrency_b.sql' -ExpectedMarker 'T1 SESSION B PASS'
    $procA.WaitForExit()
    $procA.Refresh()
    $aCombined = ((Get-Content -LiteralPath $aOut -Raw -ErrorAction SilentlyContinue) + "`n" + (Get-Content -LiteralPath $aErr -Raw -ErrorAction SilentlyContinue))
    $exitA = $procA.ExitCode
    if ($null -ne $exitA -and $exitA -ne 0) { throw "T1 session A failed with exit code $exitA.`n$aCombined" }
    if ($aCombined -notmatch [regex]::Escape('T1 SESSION A PASS')) { throw "T1 session A did not emit 'T1 SESSION A PASS'.`n$aCombined" }
    Write-Host 'PASS: T1 (two sessions) completed against fpl_test at 127.0.0.1:5434 (PG16).'

    # ---- T2-T13, T15-T17 (each independent; reset before each) ----
    $independent = @(
        @{ File = 'T2_rollback.sql';                    Marker = 'T2 PASS' },
        @{ File = 'T3_duplicate.sql';                   Marker = 'T3 PASS' },
        @{ File = 'T4_boundary.sql';                    Marker = 'T4 PASS' },
        @{ File = 'T5_unstable_fpl.sql';                Marker = 'T5 PASS' },
        @{ File = 'T6_gw14.sql';                        Marker = 'T6 PASS' },
        @{ File = 'T7_legacy_bypass.sql';               Marker = 'T7 PASS' },
        @{ File = 'T8_existing_fixtures.sql';           Marker = 'T8 PASS' },
        @{ File = 'T9_preview_token.sql';               Marker = 'T9 PASS' },
        @{ File = 'T10_fixture_rejections.sql';         Marker = 'T10 PASS' },
        @{ File = 'T11_existing_fixture_membership.sql';Marker = 'T11 PASS' },
        @{ File = 'T12_token_binding.sql';              Marker = 'T12 PASS' },
        @{ File = 'T13_snapshot_consistency.sql';       Marker = 'T13 PASS' },
        @{ File = 'T15_hold_persistence.sql';           Marker = 'T15 PASS' },
        @{ File = 'T16_current_fixture_roster.sql';     Marker = 'T16 PASS' },
        @{ File = 'T17_replay_token.sql';               Marker = 'T17 PASS' }
    )
    foreach ($t in $independent) {
        Reset-FplTest
        Invoke-LocalSqlFile -Path (Resolve-TestSqlPath $t.File) -Label $t.File -ExpectedMarker $t.Marker
        Write-Host "PASS: $($t.File) completed against fpl_test at 127.0.0.1:5434 (PG16)."
    }

    # ---- T14 (Node/PostgreSQL integration; opt-out via -SkipT14) ----
    if (-not $SkipT14) {
        Reset-FplTest
        $env:RUN_LOCAL_PG_INTEGRATION = '1'
        $env:FPL_TEST_PGPASSFILE = $passFile
        Push-Location $projectRoot
        try {
            & node --test 'test/pg16/api-sql-token.integration.test.js'
            $t14Exit = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }
        if ($t14Exit -ne 0) { throw "T14 failed with exit code $t14Exit." }
        Write-Host 'PASS: T14 (node integration) completed against fpl_test at 127.0.0.1:5434 (PG16).'
    }
    else {
        Write-Host 'SKIP: T14 (node integration) per -SkipT14.'
    }

    # ---- T18-T21 (ACL tests; transactional, self-contained; reset once) ----
    Reset-FplTest
    $aclTests = @(
        @{ File = 'T18_acl_lockdown.sql';  Marker = 'T18 PASS' },
        @{ File = 'T19_acl_restore.sql';   Marker = 'T19 PASS' },
        @{ File = 'T20_acl_owner_gaps.sql';Marker = 'T20 PASS' },
        @{ File = 'T21_schema_usage.sql';  Marker = 'T21 PASS' }
    )
    foreach ($t in $aclTests) {
        Invoke-LocalSqlFile -Path (Resolve-TestSqlPath $t.File) -Label $t.File -ExpectedMarker $t.Marker
        Write-Host "PASS: $($t.File) completed against fpl_test at 127.0.0.1:5434 (PG16)."
    }

    Write-Host 'MATRIX PASS: PostgreSQL 16 local v4.1.4 T1-T21 suite completed.'
}
finally {
    if ($passwordBstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordBstr) }
    if ($null -ne $securePassword) { $securePassword.Dispose() }
    $plainPassword = $null
    $escapedPassword = $null
    $pgpassLine = $null

    if (Test-Path -LiteralPath $secureTempDirectory) {
        $resolvedTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
        $resolvedTarget = [System.IO.Path]::GetFullPath($secureTempDirectory)
        $resolvedParent = [System.IO.Path]::GetDirectoryName($resolvedTarget).TrimEnd('\')
        if ($resolvedParent -ine $resolvedTempRoot -or -not ([System.IO.Path]::GetFileName($resolvedTarget)).StartsWith('fpl-v4-1-1-pgpass-')) {
            throw 'Refusing cleanup because the temporary target did not match the expected private directory.'
        }
        Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
    }

    Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
    Remove-Item Env:\PGCONNECT_TIMEOUT -ErrorAction SilentlyContinue
    if ($null -eq $savedPgOptions) { Remove-Item Env:\PGOPTIONS -ErrorAction SilentlyContinue } else { $env:PGOPTIONS = $savedPgOptions }
    if ($null -eq $savedRunLocal) { Remove-Item Env:\RUN_LOCAL_PG_INTEGRATION -ErrorAction SilentlyContinue } else { $env:RUN_LOCAL_PG_INTEGRATION = $savedRunLocal }
    if ($null -eq $savedFplPass) { Remove-Item Env:\FPL_TEST_PGPASSFILE -ErrorAction SilentlyContinue } else { $env:FPL_TEST_PGPASSFILE = $savedFplPass }

    if ($connectionEnvironmentCaptured) {
        foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
            Remove-Item -LiteralPath ('Env:\' + $entry.Name)
        }
        foreach ($name in $savedConnectionEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedConnectionEnvironment[$name], 'Process')
        }
    }
}