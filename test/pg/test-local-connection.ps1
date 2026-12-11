$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'test-local-connection.ps1 is Windows-only because it uses the local Windows PostgreSQL installation.'
}

$psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
$savedConnectionEnvironment = @{}

try {
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
    }

    # Prevent inherited PostgreSQL or Supabase settings from selecting another
    # service or credential source. They are restored unchanged in finally.
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
        $savedConnectionEnvironment[$entry.Name] = [Environment]::GetEnvironmentVariable($entry.Name, 'Process')
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }

    # The only database connection in this script. The query reads identity
    # metadata and does not change database state. psql prompts for the
    # password directly without echoing it or storing it in a file.
    $identity = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -W -X -qAt -F '|' -v ON_ERROR_STOP=1 -c 'select current_database(), inet_server_addr(), inet_server_port();'
    if ($LASTEXITCODE -ne 0) {
        throw "Local connection probe failed with psql exit code $LASTEXITCODE."
    }
    if (($identity -join '').Trim() -ne 'fpl_test|127.0.0.1|5433') {
        throw 'Connected endpoint did not match exactly fpl_test|127.0.0.1|5433.'
    }

    Write-Host 'PASS: connected to fpl_test at 127.0.0.1:5433.'
}
finally {
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
        Remove-Item -LiteralPath ('Env:\' + $entry.Name)
    }
    foreach ($name in $savedConnectionEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedConnectionEnvironment[$name], 'Process')
    }
}
