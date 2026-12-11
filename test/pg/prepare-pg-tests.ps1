$ErrorActionPreference = 'Stop'

# Prepares only the local V4.1.1 PostgreSQL test harness. This script does not
# run T14 or any other test.
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'prepare-pg-tests.ps1 is Windows-only because it applies Windows ACLs to the temporary pgpass file.'
}

$projectRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
$tempLeaf = 'fpl-v4-1-1-pgpass-' + [Guid]::NewGuid().ToString('N')
$secureTempDirectory = Join-Path $tempRoot $tempLeaf
$passFile = Join-Path $secureTempDirectory 'pgpass.conf'
$psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
$securePassword = $null
$plainPassword = $null
$escapedPassword = $null
$pgpassLine = $null
$passwordBstr = [IntPtr]::Zero

function Assert-LocalTestTarget([string]$Phase) {
    $identity = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -w -X -qAt -F '|' -v ON_ERROR_STOP=1 -c 'select current_database(), inet_server_addr(), inet_server_port();'
    if ($LASTEXITCODE -ne 0 -or ($identity -join '').Trim() -ne 'fpl_test|127.0.0.1|5433') {
        throw "Target verification failed before $Phase; expected exactly fpl_test|127.0.0.1|5433."
    }
    Write-Host "TARGET VERIFIED: $Phase -> fpl_test|127.0.0.1|5433"
}

function Invoke-LocalSqlFile([string]$RelativePath) {
    $sqlFile = [System.IO.Path]::GetFullPath((Join-Path $projectRoot $RelativePath))
    if (-not $sqlFile.StartsWith($projectRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to run a SQL file outside the project directory.'
    }
    & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -w -X -v ON_ERROR_STOP=1 -f $sqlFile
    if ($LASTEXITCODE -ne 0) {
        throw "$RelativePath failed with psql exit code $LASTEXITCODE."
    }
}

try {
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
    }

    # Remove inherited PostgreSQL/Supabase connection settings. The only
    # credential source below is this run's private temporary pgpass file.
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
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
        [Security.AccessControl.AccessControlType]::Allow
    )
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
        [Security.AccessControl.AccessControlType]::Allow
    )
    [void]$fileAcl.AddAccessRule($fileRule)
    Set-Acl -LiteralPath $passFile -AclObject $fileAcl

    $env:PGPASSFILE = $passFile
    $env:PATH = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin') + ';' + $env:PATH

    Assert-LocalTestTarget 'initial connection identity'

    Assert-LocalTestTarget '00_setup.sql'
    Invoke-LocalSqlFile 'test/pg/00_setup.sql'
    Assert-LocalTestTarget '00_setup verification'
    $setupCheck = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -w -X -qAt -v ON_ERROR_STOP=1 -c "select count(*) from information_schema.tables where table_schema='public' and table_name in ('gameweeks','players','matches','gameweek_byes','player_gameweek_history');"
    if ($LASTEXITCODE -ne 0 -or ($setupCheck -join '').Trim() -ne '5') {
        throw '00_setup.sql verification failed; expected all five test tables.'
    }
    Write-Host 'SETUP VERIFIED: all five test tables exist.'

    Assert-LocalTestTarget '01_apply_v4_1_1.sql'
    Invoke-LocalSqlFile 'test/pg/01_apply_v4_1_1.sql'

    Assert-LocalTestTarget 'test_apply_api_payload verification'
    $functionCheck = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -w -X -qAt -v ON_ERROR_STOP=1 -c "select to_regprocedure('public.test_apply_api_payload(jsonb)') is not null;"
    if ($LASTEXITCODE -ne 0 -or ($functionCheck -join '').Trim() -ne 't') {
        throw 'Function verification failed: public.test_apply_api_payload(jsonb) is absent.'
    }
    Write-Host 'PREPARATION COMPLETE: public.test_apply_api_payload(jsonb) exists. No tests were run.'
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
            -not ([System.IO.Path]::GetFileName($resolvedTarget)).StartsWith('fpl-v4-1-1-pgpass-')) {
            throw 'Refusing cleanup because the temporary target did not match the expected private directory.'
        }
        Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
    }
}
