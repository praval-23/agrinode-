$ErrorActionPreference = 'Stop'

$harnessPath = Join-Path $PSScriptRoot 'market-idempotency.ps1'
$preflightPath = Join-Path $PSScriptRoot '..\src\db\market_idempotency_resume_preflight.sql'
$harnessText = Get-Content -LiteralPath $harnessPath -Raw
$preflightText = Get-Content -LiteralPath $preflightPath -Raw

foreach ($path in @($harnessPath, $PSCommandPath)) {
  $tokens = $null
  $parseErrors = $null
  [System.Management.Automation.Language.Parser]::ParseFile(
    $path,
    [ref]$tokens,
    [ref]$parseErrors
  ) | Out-Null
  if ($parseErrors.Count -gt 0) {
    throw "PowerShell parse failed for $path`: $($parseErrors[0].Message)"
  }
}

if ($harnessText -notmatch "\[ValidateSet\([^)]*'Resume'") {
  throw 'Resume is not exposed as an explicit harness action.'
}
$resumeMatch = [regex]::Match(
  $harnessText,
  "(?s)'Resume'\s*\{(.*?)\r?\n\s*'Diagnostics'\s*\{"
)
if (-not $resumeMatch.Success) {
  throw 'Could not isolate the Resume action for offline inspection.'
}
$resumeBody = $resumeMatch.Groups[1].Value
if ($resumeBody -match "Invoke-FixturePhase\s+'(?:setup|pass1)'") {
  throw 'Resume must never rerun fixture setup or Pass 1.'
}
foreach ($required in @(
  'Assert-MigrationHashes',
  'Assert-TestDatabase',
  'Invoke-ResumePreflight',
  'Invoke-Diagnostics ''delayed after Pass 1 diagnostics (captured during resumption)''',
  'foreach ($pass in 2..4)',
  "Invoke-FixturePhase 'invalid'",
  'Get-FileHash -LiteralPath $OriginalExperimentLog'
)) {
  if (-not $resumeBody.Contains($required)) {
    throw "Resume action is missing required guard or phase step: $required"
  }
}
if ($resumeBody.IndexOf('Invoke-ResumePreflight') -gt
  $resumeBody.IndexOf('Invoke-Diagnostics ''delayed after Pass 1 diagnostics (captured during resumption)''')) {
  throw 'Delayed diagnostics must follow the read-only preflight.'
}

foreach ($required in @(
  'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY',
  'agrinode_market_idempotency_test',
  '127.0.0.1',
  'inet_server_port() IS DISTINCT FROM 55432',
  'server_version_num',
  'IS DISTINCT FROM ''170012''',
  'v_expected_data_dir',
  'pg_catalog.lower',
  'another client is connected',
  'pg_stat_activity',
  'fixture relation inventory differs',
  'fixture index inventory differs',
  'fixture constraint inventory differs',
  'procedure.prorettype = ''void''::regtype',
  'AND NOT procedure.prosecdef',
  '74000000-0000-4000-8000-000000000001',
  '73000000-0000-4000-8000-000000000001',
  'fixture-source-a',
  'fixture-source-d',
  'pass_inputs differ from the exact 25 expected tuples',
  'stable row IDs',
  'Pass 1 dimension snapshots',
  'completed Pass 1 state',
  'market_sync_runs) <> 1',
  'market_sync_replay_windows) <> 1',
  'records_upserted = 4',
  'pages_succeeded = 3',
  'market_sync_replay_function_backup',
  '314c5f720a9c96924caaff8b7ae07ecf',
  '17815c530c1ae3e5f5b0098cd8ef0b1f',
  '92a4e4424c3e826b539e435e23d3e3ec',
  'ebaf7f8688d20d7f5e30b1ee9621e6b1',
  'original_state_snapshot',
  'TIMESTAMPTZ ''2026-11-26 22:07:32.494047+05:30''',
  'pg_catalog.md5(pg_catalog.to_jsonb(backup)::text)',
  'lease_owner IS NOT NULL',
  'RAISE EXCEPTION'
)) {
  if (-not $preflightText.Contains($required)) {
    throw "Read-only preflight is missing a required exact-state guard: $required"
  }
}
if ($preflightText.Contains('2026-11-26 20:28:31.493026+05:30') -or
  $preflightText.Contains('pg_catalog.md5(backup.function_definition)')) {
  throw 'Resume preflight contains the superseded timestamp or incomplete backup fingerprint expression.'
}
if ([regex]::Matches(
  $preflightText,
  [regex]::Escape('pg_catalog.md5(pg_catalog.to_jsonb(backup)::text)')
).Count -ne 2 -or
  [regex]::Matches(
    $preflightText,
    [regex]::Escape('TIMESTAMPTZ ''2026-11-26 22:07:32.494047+05:30''')
  ).Count -ne 1) {
  throw 'Resume preflight must use the complete-row fingerprint twice and the verified state timestamp once.'
}
if ($preflightText -match '(?im)^\s*(INSERT|UPDATE|DELETE|TRUNCATE|CREATE|ALTER|DROP|GRANT|REVOKE|CALL)\b' -or
  $preflightText -match '(?im)^\s*\\(connect|quit)\b') {
  throw 'Resume preflight must remain read-only and must not change psql connections or exit handling.'
}

Write-Output 'PASS: Resume is isolated to exact Pass 1 preflight, delayed diagnostics, Passes 2-4, and invalid-input checks.'
Write-Output 'PASS: offline refusal coverage detects missing identity, payload, run, snapshot, state, lease, or backup guards.'
