param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('Start', 'VerifyCluster', 'Bootstrap', 'ApplyMigrations', 'Run', 'Resume', 'Diagnostics', 'Stop')]
  [string] $Action
)

$ErrorActionPreference = 'Stop'

$PostgresBin = 'C:\Program Files\PostgreSQL\17\bin'
$PsqlPath = Join-Path $PostgresBin 'psql.exe'
$InitdbPath = Join-Path $PostgresBin 'initdb.exe'
$PgCtlPath = Join-Path $PostgresBin 'pg_ctl.exe'
$PostgresPath = Join-Path $PostgresBin 'postgres.exe'
$Port = 55432
$Database = 'agrinode_market_idempotency_test'
if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
  throw 'LOCALAPPDATA is required to locate the isolated per-user harness directory.'
}
$HarnessDirectory = Join-Path $env:LOCALAPPDATA 'AgriNode\market-idempotency-pg17'
$DataDirectory = Join-Path $HarnessDirectory 'data'
$CredentialFile = Join-Path $HarnessDirectory 'market-idempotency.pgpass'
$InitdbPasswordFile = Join-Path $HarnessDirectory 'market-idempotency.initdb-password'
$LogDirectory = Join-Path $env:LOCALAPPDATA 'AgriNode\market-idempotency-results'
$RepositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Migration002 = Join-Path $RepositoryRoot 'backend\src\db\002_market_intelligence.sql'
$Migration003 = Join-Path $RepositoryRoot 'backend\src\db\003_market_historical_replay.sql'
$FixtureSql = Join-Path $RepositoryRoot 'backend\src\db\market_idempotency_fixture.sql'
$DiagnosticsSql = Join-Path $RepositoryRoot 'backend\src\db\market_idempotency_diagnostics.sql'
$ResumePreflightSql = Join-Path $RepositoryRoot 'backend\src\db\market_idempotency_resume_preflight.sql'
$OriginalExperimentLog = Join-Path $LogDirectory 'market-idempotency-20261126-220732.log'
$script:ResultLog = $null
Import-Module -Name (Join-Path $PSScriptRoot 'market-idempotency-native.psm1') -Force -ErrorAction Stop

function Assert-NoExternalDatabaseConfiguration {
  $blockedNames = @(
    'DATABASE_URL',
    'DIRECT_URL',
    'POSTGRES_URL',
    'POSTGRES_PRISMA_URL',
    'SUPABASE_URL',
    'SUPABASE_DB_URL',
    'SUPABASE_DATABASE_URL',
    'SUPABASE_SERVICE_ROLE_KEY',
    'GOVERNMENT_API_KEY',
    'PGHOST',
    'PGHOSTADDR',
    'PGPORT',
    'PGDATABASE',
    'PGUSER',
    'PGPASSWORD',
    'PGPASSFILE',
    'PGSERVICE',
    'PGSERVICEFILE',
    'PGOPTIONS',
    'PGSSLMODE',
    'PGTARGETSESSIONATTRS'
  )

  $configuredNames = @()
  foreach ($name in $blockedNames) {
    if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
      $configuredNames += $name
    }
  }
  if ($configuredNames.Count -gt 0) {
    throw "Unset external database, Supabase, government API, and libpq variables before using this harness: $($configuredNames -join ', '). Values are not read or printed."
  }
}

function Protect-CredentialFile {
  param([Parameter(Mandatory = $true)][string] $Path)

  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $acl = [System.Security.AccessControl.FileSecurity]::new()
  $acl.SetOwner($identity.User)
  $acl.SetAccessRuleProtection($true, $false)
  $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
    $identity.User,
    [System.Security.AccessControl.FileSystemRights]::FullControl,
    [System.Security.AccessControl.AccessControlType]::Allow
  )
  $acl.AddAccessRule($rule)
  Set-Acl -LiteralPath $Path -AclObject $acl

  $verifiedAcl = Get-Acl -LiteralPath $Path
  $verifiedRules = @($verifiedAcl.GetAccessRules(
    $true,
    $true,
    [Security.Principal.SecurityIdentifier]
  ))
  if (-not $verifiedAcl.AreAccessRulesProtected -or
    $verifiedRules.Count -ne 1 -or
    $verifiedRules[0].IdentityReference -ne $identity.User -or
    $verifiedRules[0].AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow -or
    $verifiedRules[0].FileSystemRights -ne [System.Security.AccessControl.FileSystemRights]::FullControl) {
    throw "Could not verify owner-only access to credential file: $Path"
  }
}

function Assert-CredentialFile {
  if (-not (Test-Path -LiteralPath $CredentialFile -PathType Leaf)) {
    throw 'The protected local PostgreSQL credential file is missing.'
  }
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $acl = Get-Acl -LiteralPath $CredentialFile
  $rules = @($acl.GetAccessRules(
    $true,
    $true,
    [Security.Principal.SecurityIdentifier]
  ))
  if (-not $acl.AreAccessRulesProtected -or
    $rules.Count -ne 1 -or
    $rules[0].IdentityReference -ne $identity.User -or
    $rules[0].AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow -or
    $rules[0].FileSystemRights -ne [System.Security.AccessControl.FileSystemRights]::FullControl) {
    throw 'The local PostgreSQL credential file does not have the required owner-only ACL.'
  }
}

function New-DatabasePassword {
  $bytes = New-Object byte[] 48
  $generator = [Security.Cryptography.RandomNumberGenerator]::Create()
  try {
    $generator.GetBytes($bytes)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
  } finally {
    $generator.Dispose()
    [Array]::Clear($bytes, 0, $bytes.Length)
  }
}

function Assert-Tools {
  foreach ($path in @($PsqlPath, $InitdbPath, $PgCtlPath, $PostgresPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      throw "Required PostgreSQL 17 tool is missing: $path"
    }
  }

  foreach ($tool in @(
    @{ Path = $PsqlPath; Name = 'psql' },
    @{ Path = $InitdbPath; Name = 'initdb' },
    @{ Path = $PgCtlPath; Name = 'pg_ctl' },
    @{ Path = $PostgresPath; Name = 'postgres' }
  )) {
    $versionResult = Invoke-NativeProcess -FilePath $tool.Path -Arguments @('--version')
    $versionPattern = '^' + [regex]::Escape($tool.Name) + ' \(PostgreSQL\) 17\.'
    $versionLine = @(
      $versionResult.StandardOutput,
      $versionResult.StandardError
    ) | ForEach-Object { $_ -split '\r?\n' } |
      Where-Object { $_ -match $versionPattern } |
      Select-Object -First 1
    if ($versionResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($versionLine)) {
      $versionOutput = Format-NativeProcessOutput -Result $versionResult
      throw "The harness requires PostgreSQL 17 $($tool.Name); exit code $($versionResult.ExitCode). Output:`r`n$versionOutput"
    }
  }
}

function Get-NormalizedDataDirectory {
  if (-not (Test-Path -LiteralPath $DataDirectory -PathType Container)) {
    throw "The isolated PostgreSQL data directory does not exist: $DataDirectory"
  }
  return ((Resolve-Path -LiteralPath $DataDirectory).Path -replace '\\', '/').TrimEnd('/')
}

function Invoke-PsqlNative {
  param(
    [Parameter(Mandatory = $true)]
    [string[]] $Arguments,
    [Parameter(Mandatory = $true)]
    [string] $Label
  )

  $previousPgpassFile = [Environment]::GetEnvironmentVariable('PGPASSFILE', 'Process')
  try {
    if (Test-Path -LiteralPath $CredentialFile -PathType Leaf) {
      Assert-CredentialFile
      $env:PGPASSFILE = $CredentialFile
    }
    $processResult = Invoke-NativeProcess -FilePath $PsqlPath -Arguments $Arguments
  } finally {
    if ($null -eq $previousPgpassFile) {
      Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
    } else {
      $env:PGPASSFILE = $previousPgpassFile
    }
  }
  $outputText = $processResult.StandardOutput
  $errorText = $processResult.StandardError
  $diagnosticText = Format-NativeProcessOutput -Result $processResult
  $heading = "===== $Label (psql exit code $($processResult.ExitCode)) ====="

  if ($script:ResultLog) {
    Add-Content -LiteralPath $script:ResultLog -Value "`r`n$heading"
    if (-not [string]::IsNullOrEmpty($diagnosticText)) {
      Add-Content -LiteralPath $script:ResultLog -Value $diagnosticText
    }
  } else {
    Write-Host $heading
    if (-not [string]::IsNullOrEmpty($diagnosticText)) {
      Write-Host $diagnosticText
    }
  }

  return [pscustomobject]@{
    ExitCode = $processResult.ExitCode
    OutputText = $outputText
    ErrorText = $errorText
    DiagnosticText = $diagnosticText
  }
}

function Invoke-Psql {
  param(
    [Parameter(Mandatory = $true)]
    [string] $DatabaseName,
    [Parameter(Mandatory = $true)]
    [string[]] $ExtraArguments,
    [string] $Label = 'psql'
  )

  $arguments = @(
    '-X', '-w', '-v', 'ON_ERROR_STOP=1',
    '-h', '127.0.0.1', '-p', "$Port",
    '-U', 'postgres', '-d', $DatabaseName
  ) + $ExtraArguments
  $result = Invoke-PsqlNative -Arguments $arguments -Label $Label
  if ($result.ExitCode -ne 0) {
    throw "$Label failed with psql exit code $($result.ExitCode). Complete psql output:`r`n$($result.DiagnosticText)"
  }
}

function Get-ClusterIdentity {
  $query = @"
SELECT coalesce(current_database(), 'NULL')
  || '|' || coalesce(host(inet_server_addr()), 'NULL')
  || '|' || coalesce(inet_server_port()::text, 'NULL')
  || '|' || coalesce(current_setting('server_version_num', true), 'NULL')
  || '|' || coalesce(current_setting('data_directory', true), 'NULL')
  || '|' || coalesce((EXISTS (
    SELECT 1
    FROM pg_catalog.pg_hba_file_rules
    WHERE type = 'host'
      AND address = '127.0.0.1'
      AND database @> ARRAY['all']::text[]
      AND user_name @> ARRAY['all']::text[]
      AND auth_method = 'scram-sha-256'
  ))::text, 'NULL')
  || '|' || coalesce(EXISTS (
    SELECT 1
    FROM pg_catalog.pg_hba_file_rules
    WHERE type = 'local'
      AND database @> ARRAY['all']::text[]
      AND user_name @> ARRAY['all']::text[]
      AND auth_method = 'scram-sha-256'
  )::text, 'NULL')
  || '|' || coalesce((NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_hba_file_rules
    WHERE auth_method IS DISTINCT FROM 'scram-sha-256'
      OR error IS NOT NULL
  ))::text, 'NULL')
  || '|' || coalesce((
    SELECT (coalesce(rolpassword, '') LIKE 'SCRAM-SHA-256$%')::text
    FROM pg_catalog.pg_authid
    WHERE rolname = 'postgres'
  ), 'NULL');
"@.Trim()

  $arguments = @(
    '-X', '-w', '-A', '-t', '-q',
    '-h', '127.0.0.1', '-p', "$Port",
    '-U', 'postgres', '-d', 'postgres',
    '-c', $query
  )
  $result = Invoke-PsqlNative -Arguments $arguments -Label 'query PostgreSQL cluster identity'
  if ($result.ExitCode -ne 0) {
    throw "Could not query local PostgreSQL cluster identity fields; psql exit code $($result.ExitCode). Output:`r`n$($result.DiagnosticText)"
  }
  if ([string]::IsNullOrWhiteSpace($result.OutputText)) {
    return $null
  }
  return $result.OutputText.Trim()
}

function Get-ClusterIdentityFailures {
  param(
    [AllowNull()]
    [string] $Identity,
    [Parameter(Mandatory = $true)]
    [string] $ExpectedDatabase,
    [Parameter(Mandatory = $true)]
    [string] $ExpectedAddress,
    [Parameter(Mandatory = $true)]
    [int] $ExpectedPort,
    [Parameter(Mandatory = $true)]
    [string] $ExpectedDataDirectory
  )

  if ([string]::IsNullOrWhiteSpace($Identity)) {
    return @('identity-output')
  }
  $parts = @($Identity -split '\|')
  if ($parts.Count -ne 9) {
    return @('identity-field-count')
  }

  $failedChecks = New-Object 'System.Collections.Generic.List[string]'
  if (-not [string]::Equals($parts[0], $ExpectedDatabase, [StringComparison]::Ordinal)) {
    $failedChecks.Add('database')
  }
  if (-not [string]::Equals($parts[1], $ExpectedAddress, [StringComparison]::Ordinal)) {
    $failedChecks.Add('server-address')
  }
  if (-not [string]::Equals($parts[2], [string]$ExpectedPort, [StringComparison]::Ordinal)) {
    $failedChecks.Add('server-port')
  }

  $serverVersion = 0
  $versionIsNumeric = $parts[3] -cmatch '^[0-9]{1,9}$'
  if ($versionIsNumeric) {
    $versionIsNumeric = [int]::TryParse($parts[3], [ref]$serverVersion)
  }
  if (-not $versionIsNumeric -or $serverVersion -lt 170000 -or $serverVersion -ge 180000) {
    $failedChecks.Add('postgresql-major-version')
  }

  $observedDataDirectory = ($parts[4] -replace '\\', '/').TrimEnd('/')
  $normalizedExpectedDataDirectory = ($ExpectedDataDirectory -replace '\\', '/').TrimEnd('/')
  if (-not [string]::Equals(
    $observedDataDirectory,
    $normalizedExpectedDataDirectory,
    [StringComparison]::OrdinalIgnoreCase
  )) {
    $failedChecks.Add('data-directory')
  }
  if (-not [string]::Equals($parts[5], 'true', [StringComparison]::Ordinal)) {
    $failedChecks.Add('scram-host-rules')
  }
  if (-not [string]::Equals($parts[6], 'true', [StringComparison]::Ordinal)) {
    $failedChecks.Add('scram-local-rules')
  }
  if (-not [string]::Equals($parts[7], 'true', [StringComparison]::Ordinal)) {
    $failedChecks.Add('scram-hba-configuration')
  }
  if (-not [string]::Equals($parts[8], 'true', [StringComparison]::Ordinal)) {
    $failedChecks.Add('postgres-role-scram-password')
  }
  return $failedChecks.ToArray()
}

function Get-TestDatabaseIdentityFailures {
  param([AllowNull()][string] $Identity)

  if ([string]::IsNullOrWhiteSpace($Identity)) {
    return @('identity-output')
  }
  $parts = @($Identity -split '\|')
  $fieldNames = @('database', 'server-address', 'server-port', 'postgresql-major-version')
  if ($parts.Count -ne $fieldNames.Count) {
    return @('identity-field-count')
  }
  $failedChecks = New-Object 'System.Collections.Generic.List[string]'
  for ($index = 0; $index -lt $fieldNames.Count; $index++) {
    if (-not [string]::Equals($parts[$index], 'true', [StringComparison]::Ordinal)) {
      $failedChecks.Add($fieldNames[$index])
    }
  }
  return $failedChecks.ToArray()
}

function Assert-ClusterProcessIdentity {
  $statusResult = Invoke-NativeProcess -FilePath $PgCtlPath -Arguments @('-D', $DataDirectory, 'status')
  $statusOutput = Format-NativeProcessOutput -Result $statusResult
  if ($statusResult.ExitCode -ne 0) {
    throw "The dedicated data directory does not report a running PostgreSQL instance; pg_ctl exit code $($statusResult.ExitCode). Output:`r`n$statusOutput"
  }
  $pidMatch = [regex]::Match($statusOutput, '(?i)\(PID:\s*(\d+)\)')
  if (-not $pidMatch.Success) {
    throw 'Could not identify the PostgreSQL server PID from the dedicated pg_ctl status.'
  }
  $serverPid = [int]$pidMatch.Groups[1].Value
  $process = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $serverPid" -ErrorAction Stop
  if (-not $process -or
    [string]::IsNullOrWhiteSpace($process.ExecutablePath) -or
    (($process.ExecutablePath -replace '\\', '/') -ine ($PostgresPath -replace '\\', '/'))) {
    throw 'The process recorded by the isolated data directory is not the expected PostgreSQL 17 executable.'
  }
  $normalizedCommandLine = $process.CommandLine -replace '\\', '/'
  $normalizedDataDirectory = (Get-NormalizedDataDirectory) -replace '\\', '/'
  if ($normalizedCommandLine -notmatch [regex]::Escape($normalizedDataDirectory)) {
    throw 'The PostgreSQL process command line does not identify the dedicated data directory.'
  }

  $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
  if ($listeners.Count -eq 0 -or
    @($listeners | Where-Object {
      $_.OwningProcess -ne $serverPid -or $_.LocalAddress -ne '127.0.0.1'
    }).Count -gt 0) {
    throw "The listener on port $Port is not exclusively owned by the verified loopback PostgreSQL process."
  }
  return $serverPid
}

function Assert-ClusterIdentity {
  [void](Assert-ClusterProcessIdentity)
  $expectedDataDirectory = Get-NormalizedDataDirectory
  $identity = Get-ClusterIdentity
  $failedChecks = @(
    Get-ClusterIdentityFailures `
      -Identity $identity `
      -ExpectedDatabase 'postgres' `
      -ExpectedAddress '127.0.0.1' `
      -ExpectedPort $Port `
      -ExpectedDataDirectory $expectedDataDirectory
  )
  if ($failedChecks.Count -gt 0) {
    throw "Refusing to continue: cluster identity checks failed: $($failedChecks -join ', ')."
  }
  Write-Host "Verified isolated PostgreSQL 17 cluster: 127.0.0.1:$Port, data directory $expectedDataDirectory"
}

function Assert-TestDatabase {
  Assert-ClusterIdentity
  $query = @"
SELECT coalesce((current_database() = '$Database')::text, 'NULL')
  || '|' || coalesce((inet_server_addr() = '127.0.0.1'::inet)::text, 'NULL')
  || '|' || coalesce((inet_server_port() = $Port)::text, 'NULL')
  || '|' || coalesce((
    current_setting('server_version_num', true)::integer / 10000 = 17
  )::text, 'NULL');
"@.Trim()
  $arguments = @(
    '-X', '-w', '-A', '-t', '-q',
    '-h', '127.0.0.1', '-p', "$Port",
    '-U', 'postgres', '-d', $Database,
    '-c', $query
  )
  $result = Invoke-PsqlNative -Arguments $arguments -Label 'query test database identity'
  if ($result.ExitCode -ne 0) {
    throw "Could not query target database identity fields; psql exit code $($result.ExitCode). Output:`r`n$($result.DiagnosticText)"
  }
  $failedChecks = @(Get-TestDatabaseIdentityFailures -Identity $result.OutputText.Trim())
  if ($failedChecks.Count -gt 0) {
    throw "Refusing to continue: target database identity checks failed: $($failedChecks -join ', ')."
  }
}

function Assert-MigrationHashes {
  $expected = @(
    @{
      Path = $Migration002
      Hash = '1F888B5179B39BBE79F15061DE2D367E9CF434E1F9172544E7852DC449D1CF56'
    },
    @{
      Path = $Migration003
      Hash = '52A132E17292A1D6C99B7F1FA80A9716CF0DDE92E0E2415DC35DD8485B053278'
    }
  )
  foreach ($migration in $expected) {
    $path = $migration.Path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      throw "Required migration file is missing: $path"
    }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actual -cne $migration.Hash) {
      throw "Migration SHA-256 mismatch; refusing all migration application. File: $path; expected $($migration.Hash); actual $actual"
    }
  }
  Write-Host 'Both migration SHA-256 checks matched the approved values.'
}

function Invoke-FixturePhase {
  param([Parameter(Mandatory = $true)][string] $Phase)
  $dataDirectory = Get-NormalizedDataDirectory
  Invoke-Psql -DatabaseName $Database -Label "fixture phase $Phase" -ExtraArguments @(
    '-v', "expected_data_dir=$dataDirectory",
    '-v', "phase=$Phase",
    '-f', $FixtureSql
  )
}

function Invoke-Diagnostics {
  param([Parameter(Mandatory = $true)][string] $Label)
  $dataDirectory = Get-NormalizedDataDirectory
  Invoke-Psql -DatabaseName $Database -Label $Label -ExtraArguments @(
    '-v', "expected_data_dir=$dataDirectory",
    '-f', $DiagnosticsSql
  )
}

function Invoke-ResumePreflight {
  $dataDirectory = Get-NormalizedDataDirectory
  Invoke-Psql -DatabaseName $Database -Label 'read-only Pass 1 resume preflight' -ExtraArguments @(
    '-v', "expected_data_dir=$dataDirectory",
    '-f', $ResumePreflightSql
  )
}

$originalPgpassFile = [Environment]::GetEnvironmentVariable('PGPASSFILE', 'Process')
try {
  Assert-NoExternalDatabaseConfiguration
  Assert-Tools

  switch ($Action) {
  'Start' {
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      throw 'LOCALAPPDATA is required to locate the isolated per-user data directory.'
    }
    if (Test-Path -LiteralPath $DataDirectory) {
      throw "Refusing to initialize an existing data directory: $DataDirectory. No files were removed."
    }
    if ((Test-Path -LiteralPath $CredentialFile) -or (Test-Path -LiteralPath $InitdbPasswordFile)) {
      throw "Refusing to overwrite an existing harness credential file in $HarnessDirectory."
    }
    $listener = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue
    if ($listener) {
      throw "Port $Port is already listening. Choose a separately reviewed unused port; the harness will not connect to it."
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
      throw 'Run this command from a non-elevated Windows account. PostgreSQL initdb must not run as an administrator.'
    }

    $parentDirectory = Split-Path -Parent $DataDirectory
    New-Item -ItemType Directory -Path $parentDirectory -Force | Out-Null
    $initdbSucceeded = $false
    try {
      $databasePassword = New-DatabasePassword
      [System.IO.File]::WriteAllText($InitdbPasswordFile, '', [System.Text.Encoding]::ASCII)
      Protect-CredentialFile -Path $InitdbPasswordFile
      [System.IO.File]::WriteAllText(
        $InitdbPasswordFile,
        "$databasePassword`r`n",
        [System.Text.Encoding]::ASCII
      )
      [System.IO.File]::WriteAllText($CredentialFile, '', [System.Text.Encoding]::ASCII)
      Protect-CredentialFile -Path $CredentialFile
      [System.IO.File]::WriteAllText(
        $CredentialFile,
        "127.0.0.1:${Port}:*:postgres:$databasePassword`r`n",
        [System.Text.Encoding]::ASCII
      )
      $initResult = Invoke-NativeProcess -FilePath $InitdbPath -Arguments @(
        '-D', $DataDirectory,
        '-U', 'postgres',
        '--auth-local=scram-sha-256',
        '--auth-host=scram-sha-256',
        "--pwfile=$InitdbPasswordFile"
      )
      $initExitCode = $initResult.ExitCode
      $initOutputText = Format-NativeProcessOutput -Result $initResult
      if (-not [string]::IsNullOrEmpty($initOutputText)) {
        Write-Host $initOutputText
      }
      if ($initExitCode -ne 0) {
        throw "initdb failed with exit code $initExitCode. Complete output:`r`n$initOutputText`r`nThe data directory was not removed; inspect it before any further action."
      }
      $initdbSucceeded = $true
    } catch {
      if (-not $initdbSucceeded -and (Test-Path -LiteralPath $CredentialFile -PathType Leaf)) {
        Remove-Item -LiteralPath $CredentialFile -Force
        Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
      }
      throw
    } finally {
      if (Test-Path -LiteralPath $InitdbPasswordFile -PathType Leaf) {
        Remove-Item -LiteralPath $InitdbPasswordFile -Force
      }
      $databasePassword = $null
    }

    $logPath = Join-Path $parentDirectory 'postgresql-17.log'
    $serverOptions = "-h 127.0.0.1 -p $Port -c listen_addresses=127.0.0.1 -c autovacuum=off -c track_counts=on"
    $startToken = [Guid]::NewGuid().ToString('N')
    $startStdoutPath = Join-Path $HarnessDirectory "pg_ctl-start-$startToken.stdout.tmp"
    $startStderrPath = Join-Path $HarnessDirectory "pg_ctl-start-$startToken.stderr.tmp"
    $startArguments = @(
      '-D', "`"$DataDirectory`"",
      '-l', "`"$logPath`"",
      '-o', "`"$serverOptions`"",
      '-w', 'start'
    )
    $startExitCode = $null
    $startOutputSections = @()
    $startProcess = $null
    try {
      $startProcess = Start-Process `
        -FilePath $PgCtlPath `
        -ArgumentList $startArguments `
        -PassThru `
        -NoNewWindow `
        -RedirectStandardOutput $startStdoutPath `
        -RedirectStandardError $startStderrPath
      $startProcess.WaitForExit()
      $startExitCode = $startProcess.ExitCode
      if (Test-Path -LiteralPath $startStdoutPath -PathType Leaf) {
        $stdoutText = (Get-Content -LiteralPath $startStdoutPath -Raw).TrimEnd()
        if (-not [string]::IsNullOrEmpty($stdoutText)) {
          $startOutputSections += "stdout:`r`n$stdoutText"
        }
      }
      if (Test-Path -LiteralPath $startStderrPath -PathType Leaf) {
        $stderrText = (Get-Content -LiteralPath $startStderrPath -Raw).TrimEnd()
        if (-not [string]::IsNullOrEmpty($stderrText)) {
          $startOutputSections += "stderr:`r`n$stderrText"
        }
      }
    } finally {
      if ($null -ne $startProcess) {
        $startProcess.Dispose()
      }
      foreach ($capturePath in @($startStdoutPath, $startStderrPath)) {
        if (Test-Path -LiteralPath $capturePath -PathType Leaf) {
          Remove-Item -LiteralPath $capturePath -Force
        }
      }
    }
    $startOutput = $startOutputSections -join [Environment]::NewLine
    if (-not [string]::IsNullOrEmpty($startOutput)) {
      Write-Host $startOutput
    }
    if ($null -eq $startExitCode) {
      throw "pg_ctl start did not return an exit code. The isolated data directory was retained: $DataDirectory"
    }
    if ($startExitCode -ne 0) {
      throw "pg_ctl start failed with exit code $startExitCode. Complete output:`r`n$startOutput`r`nThe default PostgreSQL service was not touched."
    }
    Assert-ClusterIdentity
    Write-Host 'The isolated server is running on loopback only. No database or migration has been created or applied.'
  }

  'VerifyCluster' {
    Assert-ClusterIdentity
  }

  'Bootstrap' {
    Assert-ClusterIdentity
    $rolesResult = Invoke-PsqlNative -Arguments @(
      '-X', '-w', '-A', '-t', '-q', '-h', '127.0.0.1', '-p', "$Port",
      '-U', 'postgres', '-d', 'postgres',
      '-c', "SELECT count(*) = 0 FROM pg_roles WHERE rolname IN ('anon', 'authenticated', 'service_role');"
    ) -Label 'verify bootstrap roles'
    if ($rolesResult.ExitCode -ne 0 -or $rolesResult.OutputText.Trim() -cne 't') {
      throw "Expected a fresh isolated cluster with no Supabase-compatible roles; psql exit code $($rolesResult.ExitCode). Output:`r`n$($rolesResult.DiagnosticText)"
    }
    $databaseResult = Invoke-PsqlNative -Arguments @(
      '-X', '-w', '-A', '-t', '-q', '-h', '127.0.0.1', '-p', "$Port",
      '-U', 'postgres', '-d', 'postgres',
      '-c', "SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = '$Database');"
    ) -Label 'verify target database absence'
    if ($databaseResult.ExitCode -ne 0 -or $databaseResult.OutputText.Trim() -cne 'f') {
      throw "Target database $Database already exists or could not be verified; psql exit code $($databaseResult.ExitCode). Output:`r`n$($databaseResult.DiagnosticText)"
    }

    foreach ($role in @('anon', 'authenticated', 'service_role')) {
      Invoke-Psql -DatabaseName postgres -Label "create local role $role" -ExtraArguments @(
        '-c', "CREATE ROLE $role NOLOGIN"
      )
    }
    Invoke-Psql -DatabaseName postgres -Label "create local database $Database" -ExtraArguments @(
      '-c', "CREATE DATABASE $Database"
    )
    Assert-TestDatabase
    Write-Host 'Created only the fixed local test database and three NOLOGIN compatibility roles.'
  }

  'ApplyMigrations' {
    Assert-MigrationHashes
    Assert-TestDatabase
    $marketObjectsResult = Invoke-PsqlNative -Arguments @(
      '-X', '-w', '-A', '-t', '-q', '-h', '127.0.0.1', '-p', "$Port",
      '-U', 'postgres', '-d', $Database,
      '-c', "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relname LIKE 'market_%';"
    ) -Label 'verify empty market schema'
    if ($marketObjectsResult.ExitCode -ne 0 -or $marketObjectsResult.OutputText.Trim() -cne '0') {
      throw "Market schema objects already exist or could not be verified; psql exit code $($marketObjectsResult.ExitCode). Output:`r`n$($marketObjectsResult.DiagnosticText)"
    }
    Invoke-Psql -DatabaseName $Database -Label 'apply exact migration 002' -ExtraArguments @('-f', $Migration002)
    Invoke-Psql -DatabaseName $Database -Label 'apply exact migration 003' -ExtraArguments @('-f', $Migration003)
    Assert-TestDatabase
    Write-Host 'Applied the repository migration 002 and migration 003 files unchanged to the verified local database.'
  }

  'Run' {
    Assert-MigrationHashes
    Assert-TestDatabase
    $migrationsResult = Invoke-PsqlNative -Arguments @(
      '-X', '-w', '-A', '-t', '-q', '-h', '127.0.0.1', '-p', "$Port",
      '-U', 'postgres', '-d', $Database,
      '-c', "SELECT to_regclass('public.market_price_records') IS NOT NULL AND to_regclass('public.market_sync_replay_windows') IS NOT NULL AND to_regprocedure('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)') IS NOT NULL;"
    ) -Label 'verify migrations before fixture'
    if ($migrationsResult.ExitCode -ne 0 -or $migrationsResult.OutputText.Trim() -cne 't') {
      throw "Exact migrations 002 and 003 are not present or could not be verified; psql exit code $($migrationsResult.ExitCode). Output:`r`n$($migrationsResult.DiagnosticText)"
    }

    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    $script:ResultLog = Join-Path $LogDirectory ("market-idempotency-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Set-Content -LiteralPath $script:ResultLog -Value "AgriNode local PostgreSQL idempotency results`r`nTarget: 127.0.0.1:$Port/$Database`r`nData directory: $(Get-NormalizedDataDirectory)"
    Invoke-FixturePhase 'setup'

    foreach ($pass in 1..4) {
      Invoke-Diagnostics "before pass $pass"
      Invoke-FixturePhase "pass$pass"
      Invoke-Diagnostics "after pass $pass"
    }

    Invoke-FixturePhase 'invalid'
    Invoke-Diagnostics 'final after invalid-input cursor checks'
    Write-Host "Fixture assertions passed. Results: $script:ResultLog"
    Write-Host 'The isolated PostgreSQL instance remains running until the explicit Stop action.'
  }

  'Resume' {
    Assert-MigrationHashes
    Assert-TestDatabase

    if (-not (Test-Path -LiteralPath $OriginalExperimentLog -PathType Leaf)) {
      throw "The original experiment log is missing; refusing Resume: $OriginalExperimentLog"
    }
    $originalLogHash = (Get-FileHash -LiteralPath $OriginalExperimentLog -Algorithm SHA256).Hash
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    $resumeLogName = 'market-idempotency-resume-{0}-{1}.log' -f `
      (Get-Date -Format 'yyyyMMdd-HHmmss'), [Guid]::NewGuid().ToString('N')
    $resumeLogPath = Join-Path $LogDirectory $resumeLogName
    if (Test-Path -LiteralPath $resumeLogPath) {
      throw "Refusing to overwrite an existing resumption log: $resumeLogPath"
    }
    $script:ResultLog = $resumeLogPath
    Set-Content -LiteralPath $script:ResultLog -Value @(
      'AgriNode local PostgreSQL idempotency resumption'
      "Target: 127.0.0.1:$Port/$Database"
      "Data directory: $(Get-NormalizedDataDirectory)"
      "Original experiment log: $OriginalExperimentLog"
      "Original experiment log SHA-256: $originalLogHash"
      'Resume preflight: exact completed Pass 1 state only'
      'WAL note: cumulative measurements may include activity from the interruption.'
    )

    try {
      Invoke-ResumePreflight
      $currentOriginalLogHash = (Get-FileHash -LiteralPath $OriginalExperimentLog -Algorithm SHA256).Hash
      if ($currentOriginalLogHash -cne $originalLogHash) {
        throw 'The original experiment log changed during the read-only preflight; refusing further work.'
      }

      Invoke-Diagnostics 'delayed after Pass 1 diagnostics (captured during resumption)'
      foreach ($pass in 2..4) {
        Invoke-Diagnostics "before pass $pass"
        Invoke-FixturePhase "pass$pass"
        Invoke-Diagnostics "after pass $pass"
      }

      Invoke-FixturePhase 'invalid'
      Invoke-Diagnostics 'final after invalid-input cursor checks'

      $currentOriginalLogHash = (Get-FileHash -LiteralPath $OriginalExperimentLog -Algorithm SHA256).Hash
      if ($currentOriginalLogHash -cne $originalLogHash) {
        throw 'The original experiment log changed during resumption.'
      }
      Write-Host "Resumption assertions passed. New results: $script:ResultLog"
      Write-Host "The original experiment log was preserved: $OriginalExperimentLog"
      Write-Host 'The isolated PostgreSQL instance remains running until the explicit Stop action.'
    } finally {
      $currentOriginalLogHash = (Get-FileHash -LiteralPath $OriginalExperimentLog -Algorithm SHA256).Hash
      if ($currentOriginalLogHash -cne $originalLogHash) {
        throw 'The original experiment log SHA-256 changed; no database recovery or cleanup was attempted.'
      }
    }
  }

  'Diagnostics' {
    Assert-TestDatabase
    Invoke-Diagnostics 'read-only storage and statistics diagnostics'
  }

  'Stop' {
    Assert-ClusterIdentity
    $serverPid = Assert-ClusterProcessIdentity
    $stopResult = Invoke-NativeProcess -FilePath $PgCtlPath -Arguments @(
      '-D', $DataDirectory, '-m', 'fast', '-w', 'stop'
    )
    $stopExitCode = $stopResult.ExitCode
    $stopOutputText = Format-NativeProcessOutput -Result $stopResult
    if (-not [string]::IsNullOrEmpty($stopOutputText)) {
      Write-Host $stopOutputText
    }
    if ($stopExitCode -ne 0) {
      throw "Could not stop the verified isolated PostgreSQL instance; pg_ctl exit code $stopExitCode. Complete output:`r`n$stopOutputText"
    }
    $processAfterStop = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $serverPid" -ErrorAction SilentlyContinue
    if ($processAfterStop) {
      throw 'The verified PostgreSQL process is still present after pg_ctl reported shutdown; credential file retained.'
    }
    $remainingListeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    if (@($remainingListeners | Where-Object { $_.OwningProcess -eq $serverPid }).Count -gt 0) {
      throw 'The verified PostgreSQL process still owns the test port after shutdown; credential file retained.'
    }
    if (Test-Path -LiteralPath $CredentialFile -PathType Leaf) {
      Remove-Item -LiteralPath $CredentialFile -Force
    }
    Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
    Write-Host "Stopped only the isolated cluster at $DataDirectory. The default PostgreSQL service was not controlled."
    Write-Host 'Removed the owner-only temporary libpq credential file. The isolated data directory and logs were retained.'
  }
  }
} finally {
  if ($null -eq $originalPgpassFile) {
    Remove-Item Env:\PGPASSFILE -ErrorAction SilentlyContinue
  } else {
    $env:PGPASSFILE = $originalPgpassFile
  }
}
