[CmdletBinding()]
param(
    [string]$EnvFile = ".env.local",
    [string]$ConnectionEnv = "TEST_SUPABASE_DB_URL",
    [string]$ProjectRefEnv = "TEST_SUPABASE_PROJECT_REF",
    [string]$DbNameEnv = "TEST_SUPABASE_DB_NAME",
    [string]$MarkerEnv = "TEST_HOSTED_MARKER",
    [switch]$SkipAudit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Read-DotEnv {
    param([string]$Path)
    $map = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $map }
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*#' -or $line -match '^\s*$') { continue }
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $key = $matches[1]
            $raw = $matches[2].Trim()
            if ($raw.StartsWith("'")) {
                $sb = New-Object System.Text.StringBuilder
                $i = 1
                $closed = $false
                while ($i -lt $raw.Length) {
                    $ch = $raw[$i]
                    if ($ch -eq "'") {
                        if ($i + 1 -lt $raw.Length -and $raw[$i + 1] -eq "'") { [void]$sb.Append("'"); $i += 2; continue }
                        $closed = $true
                        break
                    }
                    [void]$sb.Append($ch)
                    $i++
                }
                if ($closed) { $raw = $sb.ToString() } else { $raw = $raw.Substring(1) }
            } elseif ($raw.StartsWith('"')) {
                $sb = New-Object System.Text.StringBuilder
                $i = 1
                $closed = $false
                while ($i -lt $raw.Length) {
                    $ch = $raw[$i]
                    if ($ch -eq '"') { $closed = $true; break }
                    if ($ch -eq '\' -and $i + 1 -lt $raw.Length) { $i++; [void]$sb.Append($raw[$i]); $i++; continue }
                    [void]$sb.Append($ch)
                    $i++
                }
                if ($closed) { $raw = $sb.ToString() } else { $raw = $raw.Substring(1) }
            } else {
                $hash = $raw.IndexOf(' #')
                if ($hash -ge 0) { $raw = $raw.Substring(0, $hash).TrimEnd() }
            }
            $map[$key] = $raw
        }
    }
    return $map
}

function Get-Setting {
    param(
        [hashtable]$Map,
        [string]$Key,
        [string]$EnvName
    )
    $fromEnv = [Environment]::GetEnvironmentVariable($EnvName)
    if (-not [string]::IsNullOrWhiteSpace($fromEnv)) { return $fromEnv }
    if ($Map.ContainsKey($Key)) { return $Map[$Key] }
    return ""
}

function Fail {
    param([string]$Message)
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Quote-PsqlArg {
    param([string]$Value)
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

function Invoke-Psql {
    param(
        [string]$Exe,
        [string]$Conn,
        [string[]]$PsqlArgs
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $allArgs = @('-X', '-q', '-v', 'ON_ERROR_STOP=1', '-d', $Conn) + $PsqlArgs
    $psi.Arguments = ($allArgs | ForEach-Object { Quote-PsqlArg $_ }) -join ' '
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $outTask.Result
        StdErr   = $errTask.Result
    }
}

$map = Read-DotEnv -Path $EnvFile

$conn = Get-Setting -Map $map -Key $ConnectionEnv -EnvName $ConnectionEnv
$ref = Get-Setting -Map $map -Key $ProjectRefEnv -EnvName $ProjectRefEnv
$dbName = Get-Setting -Map $map -Key $DbNameEnv -EnvName $DbNameEnv
$marker = Get-Setting -Map $map -Key $MarkerEnv -EnvName $MarkerEnv
$pass = Get-Setting -Map $map -Key "TEST_SUPABASE_DB_PASSWORD" -EnvName "TEST_SUPABASE_DB_PASSWORD"

$fixedMarker = "TLF_TEST_2026_11_30_ZIAD_7F3A91"

if ([string]::IsNullOrWhiteSpace($conn)) { Fail "$ConnectionEnv is required (put it in .env.local or the environment)." }
if ([string]::IsNullOrWhiteSpace($ref)) { Fail "$ProjectRefEnv is required (put it in .env.local or the environment)." }
if ([string]::IsNullOrWhiteSpace($pass)) { Fail "TEST_SUPABASE_DB_PASSWORD is required (put it in .env.local, never in the URL)." }
if ([string]::IsNullOrWhiteSpace($dbName)) { $dbName = "postgres" }
if ([string]::IsNullOrWhiteSpace($marker)) { $marker = $fixedMarker }
if ($marker -ne $fixedMarker) { Fail "$MarkerEnv must be exactly '$fixedMarker' (no generated marker)." }

if ($conn -notmatch '^(postgres|postgresql)://') { Fail "$ConnectionEnv must be a postgres:// or postgresql:// URL." }
if ($ref -notmatch '^[a-z0-9]{20}$') { Fail "$ProjectRefEnv must be a 20-character Supabase project ref." }
if ($dbName -notmatch '^[A-Za-z0-9_]+$') { Fail "$DbNameEnv contains unsupported characters." }
if ($marker -notmatch '^[A-Za-z0-9._:-]+$') { Fail "$MarkerEnv contains unsupported characters." }

$uri = $null
try { $uri = New-Object System.Uri($conn) } catch { Fail "$ConnectionEnv is not a valid URL." }
$hostName = $uri.Host
$userInfo = $uri.UserInfo
if ($userInfo -and $userInfo.Contains(':')) {
    Fail "$ConnectionEnv must not contain a password; use TEST_SUPABASE_DB_PASSWORD."
}
$userName = $userInfo
$uriDb = $uri.LocalPath.Trim('/')
if (-not [string]::IsNullOrWhiteSpace($uriDb) -and $uriDb -ne $dbName) {
    Fail "Database mismatch: URL path '$uriDb' does not equal $DbNameEnv '$dbName'."
}

$expectedUser = "postgres.$ref"
$refInHost = $hostName -like "*.$ref.*" -or $hostName -eq "db.$ref.supabase.co"
$refInUser = $userName -eq $expectedUser
if (-not ($refInHost -or $refInUser)) {
    if (-not [string]::IsNullOrEmpty($userName) -and $userName.StartsWith("postgres.")) {
        Fail "PROJECT_REF_MISMATCH: connection username '$userName' does not match $ProjectRefEnv '$ref'. Refusing to connect."
    }
    Fail "PROJECT_REF_MISMATCH: '$ref' is not present in the connection host or username. Refusing to connect."
}

$prodRef = [Environment]::GetEnvironmentVariable("PROD_SUPABASE_PROJECT_REF")
if (-not [string]::IsNullOrWhiteSpace($prodRef) -and $prodRef -eq $ref) {
    Fail "PROJECT_REF_IS_PRODUCTION: $ProjectRefEnv equals PROD_SUPABASE_PROJECT_REF."
}

if ($hostName -notmatch '(^|\.)supabase\.co$' -and $hostName -notmatch '(^|\.)pooler\.supabase\.com$') {
    Fail "UNSUPPORTED_HOST: '$hostName' is not a Supabase host. Refusing to connect."
}

$psqlSource = $null
$psqlFixed = "C:\Program Files\PostgreSQL\16\bin\psql.exe"
if (Test-Path -LiteralPath $psqlFixed) {
    $psqlSource = $psqlFixed
} else {
    $psqlCmd = Get-Command psql -ErrorAction SilentlyContinue
    if ($psqlCmd) { $psqlSource = $psqlCmd.Source }
}
if ([string]::IsNullOrWhiteSpace($psqlSource)) {
    Fail "psql was not found at '$psqlFixed' or in PATH. Install the PostgreSQL 16 client (no Docker needed) and re-run."
}

$oldPgPassword = [Environment]::GetEnvironmentVariable("PGPASSWORD")
$gucSql = "select set_config('app.hosted_env','supabase_test',false), set_config('app.hosted_expected_db','$dbName',false), set_config('app.hosted_expected_project_ref','$ref',false), set_config('app.hosted_expected_marker','$marker',false);"

$env:PGPASSWORD = $pass

$results = @()
$stop = $false

try {
    if ($gucSql -notlike "*app.hosted_env*") {
        Fail "GUC setup SQL is missing app.hosted_env."
    }
    $pre = Invoke-Psql -Exe $psqlSource -Conn $conn -PsqlArgs @('-t', '-A', '-c', $gucSql, '-c', "select current_database() || '|' || current_setting('server_version_num') || '|' || coalesce(current_setting('app.hosted_env', true), '');")
    if ($pre.ExitCode -ne 0) {
        Fail "Preflight connection failed. Refusing to execute any file."
    }
    $raw = ($pre.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
    if ([string]::IsNullOrWhiteSpace($raw)) { Fail "Preflight returned no row." }
    $parts = $raw.Trim().Split('|')
    if ($parts.Count -lt 3) { Fail "Preflight output malformed (expected 3 fields)." }
    $actualDb = $parts[0].Trim()
    $actualEnv = $parts[2].Trim()
    if ($actualDb -ne $dbName -or $actualEnv -ne "supabase_test") {
        Fail "Preflight failed: database/GUC mismatch (expected db '$dbName', env 'supabase_test'; actual db '$actualDb', env '$actualEnv')."
    }
    Write-Host "Target: project_ref=$ref db=$dbName host=$hostName" -ForegroundColor Cyan
    Write-Host "Marker: $marker" -ForegroundColor Cyan
    Write-Host ""

    $files = @(
        "00_hosted_marker.sql",
        "01_hosted_preflight.sql",
        "02_hosted_baseline.sql",
        "03_player_gameweek_history.sql",
        "04_apply_gameweek_v4_1_1.hosted.sql",
        "05_test_admin.sql",
        "06_rls_public_read.sql",
        "07_seed_test.sql",
        "08_T33_hosted_permissions_audit.sql"
    )
    if ($files.Count -ne 9) { Fail "Internal error: expected 9 hosted files." }

    foreach ($file in $files) {
        if ($stop) { break }

        if ($gucSql -notlike "*app.hosted_expected_marker*") {
            Fail "GUC setup SQL does not carry the required marker for $file."
        }

        if ($file -eq "08_T33_hosted_permissions_audit.sql" -and $SkipAudit) {
            $results += [pscustomobject]@{ File = $file; Status = "SKIP" }
            Write-Host ("{0,-45} SKIP" -f $file) -ForegroundColor Yellow
            continue
        }

        $fileGucSql = $gucSql
        if ($file -eq "08_T33_hosted_permissions_audit.sql") {
            $adminId = [guid]::NewGuid().ToString()
            $nonAdminId = [guid]::NewGuid().ToString()
            $setup = @"
insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
values ('$adminId', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'hosted-admin-$marker@test.local', '', now(), now(), now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, false, false)
on conflict do nothing;
insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
values ('$nonAdminId', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'hosted-nonadmin-$marker@test.local', '', now(), now(), now(), '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, false, false)
on conflict do nothing;
insert into public.test_site_admins (user_id)
select id from auth.users where email = 'hosted-admin-$marker@test.local'
on conflict (user_id) do nothing;
"@
            $seed = Invoke-Psql -Exe $psqlSource -Conn $conn -PsqlArgs @('-c', $setup)
            if ($seed.ExitCode -ne 0) {
                $results += [pscustomobject]@{ File = $file; Status = "FAIL" }
                Write-Host ("{0,-45} FAIL (audit seed)" -f $file) -ForegroundColor Red
                if ($seed.StdErr) { $seed.StdErr -split "`r?`n" | Select-Object -Last 6 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
                $stop = $true
                break
            }
            $fileGucSql = "$gucSql select set_config('app.hosted_admin_user_id', (select id::text from auth.users where email = 'hosted-admin-$marker@test.local'), false), set_config('app.hosted_nonadmin_user_id', (select id::text from auth.users where email = 'hosted-nonadmin-$marker@test.local'), false);"
        }

        $out = Invoke-Psql -Exe $psqlSource -Conn $conn -PsqlArgs @('-c', $fileGucSql, '-f', (Join-Path $PSScriptRoot $file))
        if ($out.ExitCode -ne 0) {
            $results += [pscustomobject]@{ File = $file; Status = "FAIL" }
            Write-Host ("{0,-45} FAIL" -f $file) -ForegroundColor Red
            if ($out.StdErr) { $out.StdErr -split "`r?`n" | Select-Object -Last 8 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
            elseif ($out.StdOut) { $out.StdOut -split "`r?`n" | Select-Object -Last 8 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
            $stop = $true
        } else {
            $results += [pscustomobject]@{ File = $file; Status = "PASS" }
            Write-Host ("{0,-45} PASS" -f $file) -ForegroundColor Green
        }
    }
} finally {
    if ($null -eq $oldPgPassword) {
        Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
    } else {
        $env:PGPASSWORD = $oldPgPassword
    }
}

Write-Host ""
Write-Host "SUMMARY" -ForegroundColor Cyan
$results | Format-Table -AutoSize | Out-String | Write-Host

$failed = @($results | Where-Object { $_.Status -eq "FAIL" })
if ($failed.Count -gt 0) {
    Write-Host "RESULT: FAIL" -ForegroundColor Red
    exit 1
}
Write-Host "RESULT: PASS" -ForegroundColor Green
exit 0