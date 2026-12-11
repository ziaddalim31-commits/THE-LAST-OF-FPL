$ErrorActionPreference = 'Stop'

# This helper runs only the opt-in T14 integration test against its fixed local
# target. The V4.1.1 test harness must already be loaded in local fpl_test.
if (-not $IsWindows -and $PSVersionTable.PSVersion.Major -ge 6) {
    throw 'run-t14.ps1 is Windows-only because it applies Windows ACLs to the temporary pgpass file.'
}

$projectRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
$tempLeaf = 'fpl-v4-1-1-pgpass-' + [Guid]::NewGuid().ToString('N')
$secureTempDirectory = Join-Path $tempRoot $tempLeaf
$passFile = Join-Path $secureTempDirectory 'pgpass.conf'
$securePassword = $null
$plainPassword = $null
$passwordBstr = [IntPtr]::Zero
$testExitCode = 1

try {
    $psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
    }
    $psqlDirectory = [System.IO.Path]::GetDirectoryName($psqlExe)

    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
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
    $env:PATH = "$psqlDirectory;$env:PATH"
    $preflight = & $psqlExe -h 127.0.0.1 -p 5433 -U postgres -d fpl_test -w -X -qAt -F '|' -v ON_ERROR_STOP=1 -c "select current_database(), inet_server_addr(), inet_server_port();"
    if ($LASTEXITCODE -ne 0 -or ($preflight -join '').Trim() -ne 'fpl_test|127.0.0.1|5433') {
        throw 'PostgreSQL preflight did not confirm exactly fpl_test|127.0.0.1|5433.'
    }

    $env:RUN_LOCAL_PG_INTEGRATION = '1'
    $env:FPL_TEST_PGPASSFILE = $passFile
    Push-Location $projectRoot
    try {
        & node --test test/pg/api-sql-token.integration.test.js
        $testExitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }

    if ($testExitCode -ne 0) { throw "T14 failed with exit code $testExitCode." }
    Write-Host 'T14 passed. The temporary pgpass file will now be removed.'
}
finally {
    if ($passwordBstr -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordBstr)
    }
    if ($null -ne $securePassword) { $securePassword.Dispose() }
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

exit $testExitCode
