[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('T2', 'T3', 'T4', 'T5', 'T6', 'T7', 'T8', 'T9', 'T10', 'T11', 'T12', 'T13', 'T15', 'T16', 'T17')]
    [string]$TestName
)

$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'run-isolated-test.ps1 is Windows-only because it uses the local Windows PostgreSQL installation.'
}

$testDirectory = [System.IO.Path]::GetFullPath($PSScriptRoot)
$psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
$inheritedConnectionEnvironment = @{}
$originalPath = $env:PATH

$testFileName = switch ($TestName) {
    'T2'  { 'T2_rollback.sql' }
    'T3'  { 'T3_duplicate.sql' }
    'T4'  { 'T4_boundary.sql' }
    'T5'  { 'T5_unstable_fpl.sql' }
    'T6'  { 'T6_gw14.sql' }
    'T7'  { 'T7_legacy_bypass.sql' }
    'T8'  { 'T8_existing_fixtures.sql' }
    'T9'  { 'T9_preview_token.sql' }
    'T10' { 'T10_fixture_rejections.sql' }
    'T11' { 'T11_existing_fixture_membership.sql' }
    'T12' { 'T12_token_binding.sql' }
    'T13' { 'T13_snapshot_consistency.sql' }
    'T15' { 'T15_hold_persistence.sql' }
    'T16' { 'T16_current_fixture_roster.sql' }
    'T17' { 'T17_replay_token.sql' }
}

function Assert-LocalTestTarget([string]$Phase) {
    $identity = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -qAt -F '|' -v ON_ERROR_STOP=1 -c 'select current_database(), inet_server_addr(), inet_server_port();'
    if ($LASTEXITCODE -ne 0 -or ($identity -join '').Trim() -ne 'fpl_test|127.0.0.1|5433') {
        throw "Target verification failed before $Phase; expected exactly fpl_test|127.0.0.1|5433."
    }
    Write-Host "TARGET VERIFIED: $Phase -> fpl_test|127.0.0.1|5433"
}

function Invoke-LocalSqlFile([string]$FileName) {
    $sqlFile = [System.IO.Path]::GetFullPath((Join-Path $testDirectory $FileName))
    $testRootPrefix = $testDirectory.TrimEnd('\') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $sqlFile.StartsWith($testRootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to run a SQL file outside test/pg.'
    }

    Assert-LocalTestTarget $FileName
    & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -v ON_ERROR_STOP=1 -f $sqlFile
    if ($LASTEXITCODE -ne 0) {
        throw "$FileName failed with psql exit code $LASTEXITCODE. Stopping."
    }
}

try {
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
    }

    # Ignore inherited PostgreSQL/Supabase settings. Each psql connection
    # prompts locally with -W and uses only the explicit local target below.
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
        $inheritedConnectionEnvironment[$entry.Name] = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }

    $env:PATH = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin') + ';' + $env:PATH

    Invoke-LocalSqlFile '00_setup.sql'
    Invoke-LocalSqlFile '01_apply_v4_1_1.sql'
    Invoke-LocalSqlFile $testFileName

    Write-Host "PASS: $TestName completed against fpl_test at 127.0.0.1:5433."
}
finally {
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }
    foreach ($name in $inheritedConnectionEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $inheritedConnectionEnvironment[$name], 'Process')
    }
    $env:PATH = $originalPath
}
