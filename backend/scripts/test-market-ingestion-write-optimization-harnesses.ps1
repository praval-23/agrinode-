$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptDirectory = $PSScriptRoot
$benchmarkPath = Join-Path $scriptDirectory 'market-ingestion-write-optimization-benchmark.ps1'
$provisionPath = Join-Path $scriptDirectory 'market-ingestion-write-optimization-provision.ps1'
$nativeModulePath = Join-Path $scriptDirectory 'market-idempotency-native.psm1'
$filesToParse = @($benchmarkPath, $provisionPath, $nativeModulePath)

foreach ($path in $filesToParse) {
  $tokens = $null
  $parseErrors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile(
    $path,
    [ref]$tokens,
    [ref]$parseErrors
  )
  if ($parseErrors.Count -gt 0) {
    throw "PowerShell parse failed for $path at line $($parseErrors[0].Extent.StartLineNumber): $($parseErrors[0].Message)"
  }
}
Write-Output 'PASS: benchmark, provisioner, and native module parse without errors.'

$benchmarkText = Get-Content -LiteralPath $benchmarkPath -Raw
$requiredBenchmarkPatterns = @(
  'host\(inet_server_addr\(\)\)',
  'function Invoke-DiagnosticSnapshot',
  'price_heap_bytes',
  'price_table_bytes',
  'price_index_bytes',
  'market_relation_storage',
  'wal\.wal_records',
  'wal\.wal_fpi',
  'wal\.wal_bytes',
  'n_live_tup',
  'n_dead_tup',
  'n_tup_ins',
  'n_tup_upd',
  'n_tup_hot_upd',
  'last_autovacuum',
  'autoanalyze_count',
  'index_stats\.idx_scan',
  'duplicate_identity_count',
  'before-pass-1',
  'after-pass-\$pass',
  "measurement = 'page'",
  "measurement = 'pass'",
  'Invoke-WithPostgresEnvironment',
  'current_database\(\)',
  "current_setting\('server_version_num'\)",
  "current_setting\('data_directory'\)",
  'Win32_Process',
  'Get-NetTCPConnection',
  '\$protectedPorts = @\(5432, 55432\)'
)
foreach ($pattern in $requiredBenchmarkPatterns) {
  if ($benchmarkText -notmatch $pattern) {
    throw "Benchmark regression check failed; missing expected feature pattern: $pattern"
  }
}
if ($benchmarkText -match 'inet_server_addr\(\)::text') {
  throw 'Benchmark identity query regressed to casting inet_server_addr() directly to text.'
}
Write-Output 'PASS: address comparison, diagnostics, independent timers, and environment guard are present.'

$provisionText = Get-Content -LiteralPath $provisionPath -Raw
$authorizationPosition = $provisionText.IndexOf('if (-not $AuthorizeProvisioning)')
$readConfirmationPosition = $provisionText.IndexOf('Read-Host')
$nativeProvisionPosition = $provisionText.IndexOf('Invoke-NativeProcessLogged')
if ($authorizationPosition -lt 0 -or $readConfirmationPosition -lt $authorizationPosition -or
    $nativeProvisionPosition -lt $readConfirmationPosition) {
  throw 'Provisioner regression check failed: an explicit switch and interactive approval must precede native processes.'
}
foreach ($pattern in @(
  'Port = 55442',
  'Port = 55443',
  'Port = 55444',
  '\$protectedPorts = @\(5432, 55432\)',
  'Assert-ProvisionedServerIdentity',
  'Win32_Process',
  'Get-NetTCPConnection',
  'listen_addresses=127\.0\.0\.1',
  'Test-PathWithinDirectory',
  'Baseline migration checksum mismatch',
  'failed-or-partial'
)) {
  if ($provisionText -notmatch $pattern) {
    throw "Provisioner regression check failed; missing expected guard: $pattern"
  }
}
if ($provisionText -match 'pg_ctl(?:\.exe)?[^`r`n]*\bstop\b|Stop-Process|Remove-Item') {
  throw 'Provisioner regression check failed: stop/cleanup behavior must not be added.'
}
Write-Output 'PASS: provisioner is gated, uses only approved ports, and has identity/no-cleanup guards.'

Import-Module -Name $nativeModulePath -Force -ErrorAction Stop
$temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) (
  'agri-3oc-harness-tests-' + [guid]::NewGuid().ToString('N')
)
New-Item -ItemType Directory -Path $temporaryDirectory -ErrorAction Stop | Out-Null
$originalPostgresEnvironment = @{}
foreach ($entry in Get-ChildItem Env: | Where-Object { $_.Name -match '^PG' }) {
  $originalPostgresEnvironment[$entry.Name] = $entry.Value
}

try {
  $stdoutPath = Join-Path $temporaryDirectory 'notice.stdout.log'
  $stderrPath = Join-Path $temporaryDirectory 'notice.stderr.log'
  $noticeResult = Invoke-NativeProcessLogged -FilePath $env:ComSpec `
    -Arguments @('/d', '/c', 'echo benign-stdout & echo NOTICE: benign-stderr 1>&2') `
    -StandardOutputPath $stdoutPath -StandardErrorPath $stderrPath `
    -FailureLabel 'offline successful stderr test'
  $stdoutText = Get-Content -LiteralPath $stdoutPath -Raw
  $stderrText = Get-Content -LiteralPath $stderrPath -Raw
  if ($noticeResult.ExitCode -ne 0 -or $stdoutText -notmatch 'benign-stdout' -or
      $stderrText -notmatch 'NOTICE: benign-stderr') {
    throw 'Successful stderr NOTICE handling or separate native output logs failed.'
  }
  Write-Output 'PASS: native stderr NOTICE is logged separately without treating success as failure.'

  $failureStdout = Join-Path $temporaryDirectory 'failure.stdout.log'
  $failureStderr = Join-Path $temporaryDirectory 'failure.stderr.log'
  $nonzeroThrew = $false
  try {
    [void](Invoke-NativeProcessLogged -FilePath $env:ComSpec `
      -Arguments @('/d', '/c', 'echo benign-nonzero-stderr 1>&2 & exit /b 23') `
      -StandardOutputPath $failureStdout -StandardErrorPath $failureStderr `
      -FailureLabel 'offline nonzero exit test')
  } catch {
    $nonzeroThrew = $_.Exception.Message -match 'exit code 23'
  }
  if (-not $nonzeroThrew -or
      (Get-Content -LiteralPath $failureStderr -Raw) -notmatch 'benign-nonzero-stderr') {
    throw 'Nonzero native exit handling did not preserve stderr and fail explicitly.'
  }
  Write-Output 'PASS: nonzero native exit codes fail explicitly and retain stderr.'

  $env:PGHOST = 'offline.invalid'
  $env:PGPASSWORD = 'offline-test-sentinel'
  $env:PGDATABASE = 'offline_test_database'
  $environmentRestoredAfterSuccess = $false
  Invoke-WithPostgresEnvironment -PassfilePath 'C:\offline-test\pgpass' `
    -ApplicationName 'offline-environment-success-test' -ScriptBlock {
      if ($env:PGPASSFILE -cne 'C:\offline-test\pgpass' -or
          $env:PGAPPNAME -cne 'offline-environment-success-test' -or
          -not [string]::IsNullOrWhiteSpace($env:PGPASSWORD)) {
        throw 'Sanitized PostgreSQL environment was not established.'
      }
    }
  $environmentRestoredAfterSuccess = (
    $env:PGHOST -ceq 'offline.invalid' -and
    $env:PGPASSWORD -ceq 'offline-test-sentinel' -and
    $env:PGDATABASE -ceq 'offline_test_database'
  )
  if (-not $environmentRestoredAfterSuccess) {
    throw 'PostgreSQL environment was not restored after successful completion.'
  }

  $environmentExceptionRestored = $false
  try {
    Invoke-WithPostgresEnvironment -PassfilePath 'C:\offline-test\pgpass' `
      -ApplicationName 'offline-environment-test' -ScriptBlock {
        if ($env:PGPASSFILE -cne 'C:\offline-test\pgpass' -or
            $env:PGAPPNAME -cne 'offline-environment-test' -or
            -not [string]::IsNullOrWhiteSpace($env:PGPASSWORD)) {
          throw 'Sanitized PostgreSQL environment was not established.'
        }
        throw 'synthetic offline failure'
      }
  } catch {
    $environmentExceptionRestored = $_.Exception.Message -eq 'synthetic offline failure'
  }
  if (-not $environmentExceptionRestored -or $env:PGHOST -cne 'offline.invalid' -or
      $env:PGPASSWORD -cne 'offline-test-sentinel' -or
      $env:PGDATABASE -cne 'offline_test_database') {
    throw 'PostgreSQL environment was not restored after an exception.'
  }
  Write-Output 'PASS: inherited PostgreSQL environment is sanitized and restored after success and failure.'
} finally {
  foreach ($entry in Get-ChildItem Env: | Where-Object { $_.Name -match '^PG' }) {
    Remove-Item -LiteralPath "Env:\$($entry.Name)" -ErrorAction SilentlyContinue
  }
  foreach ($name in $originalPostgresEnvironment.Keys) {
    Set-Item -LiteralPath "Env:\$name" -Value $originalPostgresEnvironment[$name]
  }
  Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction Stop
  Remove-Module -Name 'market-idempotency-native' -ErrorAction SilentlyContinue
}
