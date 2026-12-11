[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Local-only T19 runner. The password is requested interactively without echo,
# written to a private, randomly named temporary pgpass file (owner-only ACL),
# used only for this run, and deleted in finally. It is never stored in the
# repo, never passed on the command line, and never written to the transcript.
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'run-t19.ps1 is Windows-only because it applies Windows ACLs to the temporary pgpass file.'
}

$testDirectory = [System.IO.Path]::GetFullPath($PSScriptRoot)
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $testDirectory '..\..'))
$psqlExe = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin\psql.exe'
$tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\')
$tempLeaf = 'fpl-t19-pgpass-' + [Guid]::NewGuid().ToString('N')
$secureTempDirectory = Join-Path $tempRoot $tempLeaf
$passFile = Join-Path $secureTempDirectory 'pgpass.conf'
$securePassword = $null
$plainPassword = $null
$escapedPassword = $null
$pgpassLine = $null
$passwordBstr = [IntPtr]::Zero
$savedConnectionEnvironment = @{}
$connectionEnvironmentCaptured = $false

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
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5433','-U','postgres','-d','fpl_test','-w','-X','-qAt','-F','|','-v','ON_ERROR_STOP=1','-c','select current_database(), inet_server_addr(), inet_server_port();')
    if ($r.Exit -ne 0 -or ($r.StdOut -join '').Trim() -ne 'fpl_test|127.0.0.1|5433') {
        throw "Target verification failed before $Phase; exit=$($r.Exit); stdout=$($r.StdOut); stderr=$($r.StdErr)"
    }
    Write-Host "TARGET VERIFIED: $Phase -> fpl_test|127.0.0.1|5433"
}

function Invoke-LocalSqlFile([string]$FileName) {
    $sqlFile = Resolve-TestSqlPath $FileName
    $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5433','-U','postgres','-d','fpl_test','-w','-X','-v','ON_ERROR_STOP=1','-c',(Get-LocalTargetGuardSql),'-f',$sqlFile)
    if ($r.StdOut) { Write-Host $r.StdOut }
    if ($r.StdErr) { Write-Host $r.StdErr }
    if ($r.Exit -ne 0) {
        throw "$FileName failed with psql exit code $($r.Exit). Stopping."
    }
}

try {
    if (-not (Test-Path -LiteralPath $psqlExe -PathType Leaf)) {
        throw 'PostgreSQL 17 psql.exe was not found in the standard local installation directory.'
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
    $env:PATH = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\17\bin') + ';' + $env:PATH

    Set-Location -LiteralPath $repoRoot

    Assert-LocalTestTarget 'initial connection identity'
    Invoke-LocalSqlFile '00_setup.sql'
    Assert-LocalTestTarget '00_setup.sql'
    Invoke-LocalSqlFile '01_apply_v4_1_1.sql'
    Assert-LocalTestTarget '01_apply_v4_1_1.sql'

    $tests = @(
        @{ File = 'T19_acl_restore.sql';    Verify = 'T19 VERIFY';                 Pass = 'T19 PASS' },
        @{ File = 'T20_acl_owner_gaps.sql'; Verify = 'T20 POSITIVE CASES PASS';     Pass = 'T20 PASS' },
        @{ File = 'T21_schema_usage.sql';   Verify = 'T21 POSITIVE ROLE PATH PASS'; Pass = 'T21 PASS' }
    )
    foreach ($t in $tests) {
        $r = Invoke-PsqlCapture @('-h','127.0.0.1','-p','5433','-U','postgres','-d','fpl_test','-w','-X','-v','ON_ERROR_STOP=1','-c',(Get-LocalTargetGuardSql),'-f',(Resolve-TestSqlPath $t.File))
        if ($r.StdOut) { Write-Host $r.StdOut }
        if ($r.StdErr) { Write-Host $r.StdErr }
        if ($r.Exit -ne 0) {
            throw "$($t.File) failed with psql exit code $($r.Exit)."
        }
        $combined = "$($r.StdOut)`n$($r.StdErr)"
        if ($combined -notmatch $t.Verify) {
            throw "$($t.File) did not emit the expected verification marker ($($t.Verify))."
        }
        if ($combined -notmatch $t.Pass) {
            throw "$($t.File) did not emit the expected $($t.Pass) marker."
        }
        Write-Host "PASS: $($t.File) completed against fpl_test at 127.0.0.1:5433."
    }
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
            -not ([System.IO.Path]::GetFileName($resolvedTarget)).StartsWith('fpl-t19-pgpass-')) {
            throw 'Refusing cleanup because the temporary target did not match the expected private directory.'
        }
        Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
    }

    Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
    Remove-Item Env:\PGCONNECT_TIMEOUT -ErrorAction SilentlyContinue

    if ($connectionEnvironmentCaptured) {
        foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(PG|SUPABASE)' })) {
            Remove-Item -LiteralPath ('Env:\' + $entry.Name)
        }
        foreach ($name in $savedConnectionEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedConnectionEnvironment[$name], 'Process')
        }
    }
}