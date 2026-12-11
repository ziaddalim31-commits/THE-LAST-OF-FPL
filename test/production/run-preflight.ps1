param(
    [string]$DbUrl,
    [string]$ExpectedDb,
    [string]$ExpectedEnv = "production"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$preflight = Join-Path $root "production_preflight.sql"
$psql = "C:\Program Files\PostgreSQL\17\bin\psql.exe"

if (-not $DbUrl) {
    $envLine = Get-Content -LiteralPath (Join-Path $root ".env") | Where-Object { $_ -match '^PROD_SUPABASE_DB_URL=' } | Select-Object -First 1
    if (-not $envLine) { throw "PROD_SUPABASE_DB_URL missing" }
    $DbUrl = $envLine.Substring($envLine.IndexOf('=') + 1)
}
if (-not $ExpectedDb) {
    $ExpectedDb = ([uri]$DbUrl).AbsolutePath.Trim('/')
}
if ($ExpectedDb -notmatch '^[A-Za-z0-9_]+$') { throw "INVALID_EXPECTED_DB" }
if ($ExpectedEnv -notin @('production','local_test','scratch')) { throw "INVALID_EXPECTED_ENV" }

if (-not $env:PGPASSWORD) {
    $envLine = Get-Content -LiteralPath (Join-Path $root ".env") | Where-Object { $_ -match '^PROD_SUPABASE_DB_PASSWORD=' } | Select-Object -First 1
    if ($envLine -and $DbUrl -match 'supabase') {
        $env:PGPASSWORD = $envLine.Substring($envLine.IndexOf('=') + 1)
    }
}

$setConfig = "select set_config('app.acl_expected_env','$ExpectedEnv',false); select set_config('app.acl_expected_db','$ExpectedDb',false);"
& $psql -X -q -v ON_ERROR_STOP=1 -d $DbUrl -c $setConfig -f $preflight
exit $LASTEXITCODE