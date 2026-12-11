[CmdletBinding()]
param(
    [ValidateSet(11,12,13,14,15,16,17)]
    [int]$PgVersion = 17,

    [string]$PsqlExe,

    [switch]$RunRollback
)

$ErrorActionPreference = 'Stop'

# Local-only v4.1.4 T22-T31 runner for the PostgreSQL 11-17 compatibility matrix.
# The password is requested interactively without echo, written to a private,
# randomly named temporary pgpass file (owner-only ACL), used only for this run,
# and deleted in finally. It is never stored in the repo or passed on the
# command line.
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'run-t22-t29.ps1 is Windows-only because it applies Windows ACLs to the temporary pgpass file.'
}

$testDirectory = [System.IO.Path]::GetFullPath($PSScriptRoot)
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $testDirectory '..\..'))
if (-not $PsqlExe) {
    $PsqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "PostgreSQL\$PgVersion\bin\psql.exe"
}
$PsqlExe = [System.IO.Path]::GetFullPath($PsqlExe)
$tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
$tempLeaf = 'fpl-t22-pgpass-' + [Guid]::NewGuid().ToString('N')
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

function Resolve-RepoSqlPath([string]$FileName) {
    $sqlFile = [System.IO.Path]::GetFullPath((Join-Path $repoRoot $FileName))
    $repoRootPrefix = $repoRoot.TrimEnd('\') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $sqlFile.StartsWith($repoRootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to run a SQL file outside the repository root.'
    }
    if (-not (Test-Path -LiteralPath $sqlFile -PathType Leaf)) {
        throw "Required repository SQL file not found: $FileName"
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
    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result
    return [pscustomobject]@{ Exit = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

function Assert-LocalTestTarget([string]$Phase) {
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5433','-U','postgres','-d','fpl_test','-w','-X','-qAt','-F','|','-v','ON_ERROR_STOP=1','-c','select current_database(), inet_server_addr(), inet_server_port(), current_setting(''server_version_num'');')
    $line = ($r.StdOut -join '').Trim()
    $parts = $line -split '\|'
    if ($r.Exit -ne 0 -or $parts.Count -ne 4 -or $parts[0] -ne 'fpl_test' -or $parts[1] -ne '127.0.0.1' -or $parts[2] -ne '5433') {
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
    Write-Host "TARGET VERIFIED: $Phase -> fpl_test|127.0.0.1|5433|PG$major"
}

function Assert-VersionGateStatic {
    # P1.5: authoritative static assertion against the REAL v4.1.4 files (no DB).
    # Fails if any file lacks the floor(server_version_num/10000) major-version
    # gate with 11..17 bounds. Complements T31 (a logic-mirror test).
    param([string]$RepoRoot)
    $files = @(
        'player_gameweek_history.migration.v4.1.4-acl.draft.sql',
        'acl_v4.1.4_snapshot.sql',
        'player_gameweek_history.migration.v4.1.4-acl.rollback.draft.sql'
    )
    foreach ($f in $files) {
        $path = Join-Path $RepoRoot $f
        if (-not (Test-Path -LiteralPath $path)) { throw "VERSIONGATE STATIC FAIL: missing file $f" }
        $text = Get-Content -LiteralPath $path -Raw
        if ($text -notmatch '/ 10000') { throw "VERSIONGATE STATIC FAIL: $f missing '/ 10000' major-version math" }
        if ($text -notmatch 'v_pg_major < 11' -or $text -notmatch 'v_pg_major > 17') {
            throw "VERSIONGATE STATIC FAIL: $f missing 'v_pg_major < 11' / 'v_pg_major > 17' bounds"
        }
    }
    Write-Host 'VERSIONGATE STATIC OK: real v4.1.4 files use floor(server_version_num/10000) with major 11..17 bounds.'
}

function Invoke-LocalSqlFile {
    param(
        [string]$Path,
        [string]$Label,
        [string]$ExpectedMarker
    )
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5433','-U','postgres','-d','fpl_test','-w','-X','-v','ON_ERROR_STOP=1','-c',(Get-LocalTargetGuardSql),'-f',$Path)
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

try {
    # P1.5: static version-gate assertion against the real migration files (no DB).
    Assert-VersionGateStatic $repoRoot

    if (-not (Test-Path -LiteralPath $PsqlExe -PathType Leaf)) {
        throw "psql.exe was not found for PostgreSQL $PgVersion at $PsqlExe"
    }

    # Remove inherited PostgreSQL/Supabase connection settings. The only
    # credential source below is this run's private temporary pgpass file.
    $connectionEnvironment = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })
    foreach ($entry in $connectionEnvironment) {
        $savedConnectionEnvironment[$entry.Name] = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
    }
    $connectionEnvironmentCaptured = $true
    foreach ($entry in $connectionEnvironment) {
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }

    $securePassword = Read-Host -Prompt 'Enter the local fpl_test PostgreSQL password' -AsSecureString
    if ($securePassword.Length -eq 0) {
        throw 'An empty PostgreSQL password was supplied.'
    }
    $passwordBstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
    $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordBstr)
    if ($plainPassword.Contains("`r") -or $plainPassword.Contains("`n")) {
        throw 'The password contains a line break that cannot be represented safely in a pgpass entry.'
    }

    $identitySid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $directoryAcl = [Security.AccessControl.DirectorySecurity]::new()
    $directoryAcl.SetAccessRuleProtection($true, $false)
    $directoryInheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [Security.AccessControl.InheritanceFlags]::ObjectInherit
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
    $pgpassLine = "127.0.0.1:5433:fpl_test:postgres:$escapedPassword`n"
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

    Set-Location -LiteralPath $repoRoot

    Assert-LocalTestTarget 'initial connection identity'
    Invoke-LocalSqlFile -Path (Resolve-TestSqlPath '00_setup.sql') -Label '00_setup.sql' -ExpectedMarker 'Setup complete'
    Assert-LocalTestTarget '00_setup.sql'
    Invoke-LocalSqlFile -Path (Resolve-TestSqlPath '01_apply_v4_1_1.sql') -Label '01_apply_v4_1_1.sql' -ExpectedMarker $null
    Assert-LocalTestTarget '01_apply_v4_1_1.sql'
    Invoke-LocalSqlFile -Path (Resolve-RepoSqlPath 'acl_v4.1.4_snapshot.sql') -Label 'acl_v4.1.4_snapshot.sql' -ExpectedMarker 'SNAPSHOT DONE'
    Assert-LocalTestTarget 'acl_v4.1.4_snapshot.sql'
    Invoke-LocalSqlFile -Path (Resolve-RepoSqlPath 'player_gameweek_history.migration.v4.1.4-acl.draft.sql') -Label 'v4.1.4 migration' -ExpectedMarker 'ACL SECURITY DEFINER INVENTORY'
    Assert-LocalTestTarget 'v4.1.4 migration'

    $tests = @(
        @{ File = 'T22_required_rpc_acl.sql';        Marker = 'T22 PASS' },
        @{ File = 'T23_definer_inventory.sql';      Marker = 'T23 PASS' },
        @{ File = 'T24_membership_matrix.sql';      Marker = 'T24 PASS' },
        @{ File = 'T25_rls_allowlist_identity.sql'; Marker = 'T25 PASS' },
        @{ File = 'T26_default_acl_snapshot.sql';   Marker = 'T26 PASS' },
        @{ File = 'T27_v414_rollback_prereq.sql';   Marker = 'T27 PASS' },
        @{ File = 'T28_granted_by_matrix.sql';      Marker = 'T28 PASS' },
        @{ File = 'T29_pg11_17_matrix.sql';         Marker = 'T29 PASS' },
        @{ File = 'T30_snapshot_null_owner.sql';    Marker = 'T30 PASS' },
        @{ File = 'T31_version_gate.sql';           Marker = 'T31 PASS' }
    )
    foreach ($t in $tests) {
        Invoke-LocalSqlFile -Path (Resolve-TestSqlPath $t.File) -Label $t.File -ExpectedMarker $t.Marker
        Write-Host "PASS: $($t.File) completed against fpl_test at 127.0.0.1:5433 (PG$PgVersion)."
    }

    if ($RunRollback) {
        Invoke-LocalSqlFile -Path (Resolve-RepoSqlPath 'player_gameweek_history.migration.v4.1.4-acl.rollback.draft.sql') -Label 'v4.1.4 rollback' -ExpectedMarker 'ROLLBACK DONE'
        Write-Host "PASS: v4.1.4 rollback completed against fpl_test at 127.0.0.1:5433 (PG$PgVersion)."
    }

    Write-Host "MATRIX PASS: PostgreSQL $PgVersion local v4.1.4 T22-T31 suite completed."
}
finally {
    if ($passwordBstr -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordBstr)
    }
    if ($null -ne $securePassword) {
        $securePassword.Dispose()
    }
    $plainPassword = $null
    $escapedPassword = $null
    $pgpassLine = $null

    if (Test-Path -LiteralPath $secureTempDirectory) {
        $resolvedTempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
        $resolvedTarget = [System.IO.Path]::GetFullPath($secureTempDirectory)
        $resolvedParent = [System.IO.Path]::GetDirectoryName($resolvedTarget).TrimEnd('\')
        if ($resolvedParent -ine $resolvedTempRoot -or
            -not ([System.IO.Path]::GetFileName($resolvedTarget)).StartsWith('fpl-t22-pgpass-')) {
            throw 'Refusing cleanup because the temporary target did not match the expected private directory.'
        }
        Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
    }

    Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
    Remove-Item Env:\PGCONNECT_TIMEOUT -ErrorAction SilentlyContinue
    if ($null -eq $savedPgOptions) {
        Remove-Item Env:\PGOPTIONS -ErrorAction SilentlyContinue
    } else {
        $env:PGOPTIONS = $savedPgOptions
    }

    if ($connectionEnvironmentCaptured) {
        foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
            Remove-Item -LiteralPath ('Env:\' + $entry.Name)
        }
        foreach ($name in $savedConnectionEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedConnectionEnvironment[$name], 'Process')
        }
    }
}