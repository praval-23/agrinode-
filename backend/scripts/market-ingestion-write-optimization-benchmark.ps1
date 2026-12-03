[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$PsqlPath,

  [Parameter(Mandatory = $true)]
  [string]$PostgresExecutablePath,

  [Parameter(Mandatory = $true)]
  [string]$CredentialPassfile,

  [Parameter(Mandatory = $true)]
  [string]$LocalRole,

  [Parameter(Mandatory = $true)]
  [ValidateSet('5', '10000', '50000')]
  [int]$Scale,

  [Parameter(Mandatory = $true)]
  [ValidateRange(1, 3)]
  [int]$Replication,

  [Parameter(Mandatory = $true)]
  [string]$ReferenceDataDirectory,

  [Parameter(Mandatory = $true)]
  [string]$TreatmentDataDirectory,

  [Parameter(Mandatory = $true)]
  [string]$LogRoot,

  [Parameter(Mandatory = $true)]
  [string]$AuthorizationId,

  [switch]$AuthorizeDatabaseExecution,
  [switch]$AuthorizeBenchmarkRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $AuthorizeDatabaseExecution -or -not $AuthorizeBenchmarkRun) {
  throw 'Both -AuthorizeDatabaseExecution and -AuthorizeBenchmarkRun are required.'
}
if ([string]::IsNullOrWhiteSpace($AuthorizationId)) {
  throw 'A non-empty AuthorizationId is required for the audit log.'
}
if (-not (Test-Path -LiteralPath $PsqlPath -PathType Leaf)) {
  throw "psql executable not found: $PsqlPath"
}
if (-not (Test-Path -LiteralPath $PostgresExecutablePath -PathType Leaf)) {
  throw "PostgreSQL server executable not found: $PostgresExecutablePath"
}
if (-not (Test-Path -LiteralPath $CredentialPassfile -PathType Leaf)) {
  throw "Approved local libpq passfile not found: $CredentialPassfile"
}

$confirmation = Read-Host "Authorization ${AuthorizationId}: type RUN-PHASE-3O-C-LOCAL-BENCHMARK to continue"
if ($confirmation -cne 'RUN-PHASE-3O-C-LOCAL-BENCHMARK') {
  throw 'Authorization confirmation did not match; no database commands were run.'
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$CredentialPassfile = [IO.Path]::GetFullPath($CredentialPassfile)
function Test-PathWithinDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Directory
  )

  $normalizedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\') + '\'
  $normalizedDirectory = [IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
  return $normalizedPath.StartsWith($normalizedDirectory, [StringComparison]::OrdinalIgnoreCase)
}

if (Test-PathWithinDirectory -Path $CredentialPassfile -Directory $repoRoot) {
  throw 'The approved credential passfile must be outside the repository and review ZIP.'
}
$nativeModule = Join-Path $PSScriptRoot 'market-idempotency-native.psm1'
Import-Module -Name $nativeModule -Force -ErrorAction Stop
if ([IO.Path]::GetFullPath((Split-Path -Parent $PsqlPath)) -ine
    [IO.Path]::GetFullPath((Split-Path -Parent $PostgresExecutablePath))) {
  throw 'psql.exe and postgres.exe must come from the same approved PostgreSQL installation directory.'
}

function Assert-PrivateCredentialFile {
  param([Parameter(Mandatory = $true)][string]$Path)

  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $acl = Get-Acl -LiteralPath $Path
  $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
  if (-not $acl.AreAccessRulesProtected -or $rules.Count -ne 1 -or
    $rules[0].IdentityReference -ne $identity.User -or
    $rules[0].AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow -or
    $rules[0].FileSystemRights -ne [System.Security.AccessControl.FileSystemRights]::FullControl) {
    throw 'The approved passfile must have protected ACLs granting full control only to the current Windows user.'
  }
}

function Assert-NoExternalConnectionEnvironment {
  $blockedNames = @(
    'DATABASE_URL', 'DIRECT_URL', 'POSTGRES_URL',
    'SUPABASE_URL', 'SUPABASE_DB_URL', 'SUPABASE_SERVICE_ROLE_KEY',
    'GOVERNMENT_API_KEY'
  )
  $configured = @($blockedNames | Where-Object {
    -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($_, 'Process'))
  })
  if ($configured.Count -gt 0) {
    throw "Unset external connection/credential variables before using this harness: $($configured -join ', '). Values are not read or printed."
  }
}

Assert-PrivateCredentialFile -Path $CredentialPassfile
Assert-NoExternalConnectionEnvironment
if ([string]::IsNullOrWhiteSpace($LocalRole) -or $LocalRole -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
  throw 'LocalRole must be a non-empty SQL role identifier.'
}
$databaseFiles = [ordered]@{
  'backend/src/db/002_market_intelligence.sql' = '1f888b5179b39bbe79f15061de2d367e9cf434e1f9172544e7852dc449d1cf56'
  'backend/src/db/003_market_historical_replay.sql' = '52a132e17292a1d6c99b7f1fa80a9716cf0dde92e0e2415dc35dd8485b053278'
  'backend/src/db/004_market_ingestion_write_optimization.sql' = '1ddd037a934e30fbcbebc91115237130dd37bd06d800f78e8759a032babf550c'
  'backend/src/db/004_market_ingestion_write_optimization_validation.sql' = '709f0e9edb0ea7173a70eb4fa3a5eafd8aa754e78af89f139f853c811e307a24'
  'backend/src/db/004_market_ingestion_write_optimization_behavioral_validation.sql' = '5e3eca9e67bde0c332a7460adc9b3881ae02dfa25aea7aece8013a98b5ffd58d'
  'backend/src/db/market_idempotency_reference_fixture.sql' = 'f38d73555bcedd28274f5bab1ff2a962ef4cf9b8089551d412647909c95ee1c1'
  'backend/src/db/market_idempotency_optimized_fixture.sql' = 'cc31a5f004709f369fefce7aa358695d96bb925fac75f883e56d155bcaba59d3'
}

foreach ($relativePath in $databaseFiles.Keys) {
  $filePath = Join-Path $repoRoot $relativePath
  if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
    throw "Required SQL artifact is missing: $relativePath"
  }
  $actualHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
  $expectedHash = $databaseFiles[$relativePath]
  if ($expectedHash -notmatch '^[0-9a-f]{64}$' -or $actualHash -cne $expectedHash) {
    throw "SQL checksum mismatch or unset approved checksum for $relativePath (actual $actualHash)"
  }
}

function Resolve-NormalizedDirectory {
  param([Parameter(Mandatory = $true)][string]$Path)
  $resolved = [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar)
  if (-not (Test-Path -LiteralPath $resolved -PathType Container)) {
    throw "Expected existing PostgreSQL data directory: $resolved"
  }
  return $resolved
}

$referenceDirectory = Resolve-NormalizedDirectory $ReferenceDataDirectory
$treatmentDirectory = Resolve-NormalizedDirectory $TreatmentDataDirectory
if ($referenceDirectory -ieq $treatmentDirectory) {
  throw 'Reference and treatment PostgreSQL data directories must be distinct.'
}
if ((Test-PathWithinDirectory -Path $referenceDirectory -Directory $repoRoot) -or
    (Test-PathWithinDirectory -Path $treatmentDirectory -Directory $repoRoot)) {
  throw 'PostgreSQL data directories must be outside the repository.'
}

$protectedPorts = @(5432, 55432)
$benchmarkPorts = @(55442, 55443)
if (@($benchmarkPorts | Where-Object { $_ -in $protectedPorts }).Count -gt 0) {
  throw 'Benchmark port configuration overlaps a protected PostgreSQL service.'
}
foreach ($port in $benchmarkPorts) {
  $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
  if ($listeners.Count -eq 0) {
    throw "Expected the approved isolated PostgreSQL server to be listening on loopback port $port."
  }
}

$runId = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N'))
$resolvedLogRoot = [IO.Path]::GetFullPath($LogRoot)
if (Test-PathWithinDirectory -Path $resolvedLogRoot -Directory $repoRoot) {
  throw 'Benchmark logs must be stored outside the repository.'
}
if (-not (Test-Path -LiteralPath $resolvedLogRoot -PathType Container)) {
  throw "Approved benchmark log root must already exist: $resolvedLogRoot"
}
if ((Test-PathWithinDirectory -Path $resolvedLogRoot -Directory $referenceDirectory) -or
    (Test-PathWithinDirectory -Path $resolvedLogRoot -Directory $treatmentDirectory) -or
    (Test-PathWithinDirectory -Path $referenceDirectory -Directory $resolvedLogRoot) -or
    (Test-PathWithinDirectory -Path $treatmentDirectory -Directory $resolvedLogRoot)) {
  throw 'Benchmark logs and PostgreSQL data directories must use separate directory trees.'
}
$runDirectory = Join-Path $resolvedLogRoot $runId
if (Test-Path -LiteralPath $runDirectory) {
  throw "Refusing to overwrite existing benchmark logs: $runDirectory"
}
New-Item -ItemType Directory -Path $runDirectory -ErrorAction Stop | Out-Null
$referenceLogs = Join-Path $runDirectory 'reference'
$treatmentLogs = Join-Path $runDirectory 'treatment'
New-Item -ItemType Directory -Path $referenceLogs -ErrorAction Stop | Out-Null
New-Item -ItemType Directory -Path $treatmentLogs -ErrorAction Stop | Out-Null
$audit = [ordered]@{
  run_id = $runId
  authorization_id = $AuthorizationId
  started_at_utc = [DateTime]::UtcNow.ToString('o')
  scale = $Scale
  replication = $Replication
  reference_port = 55442
  treatment_port = 55443
  reference_data_directory = $referenceDirectory
  treatment_data_directory = $treatmentDirectory
  psql_path = [IO.Path]::GetFullPath($PsqlPath)
  postgres_executable_path = [IO.Path]::GetFullPath($PostgresExecutablePath)
}
$audit | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runDirectory 'run.json') -Encoding UTF8

$script:processNumber = 0
function Invoke-PsqlLogged {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$LogDirectory,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [string]$Label = 'psql'
  )

  $script:processNumber++
  $safeLabel = $Label -replace '[^A-Za-z0-9._-]', '-'
  $prefix = '{0:D4}-port-{1}-{2}-{3}' -f $script:processNumber, $Port, $Database, $safeLabel
  $stdoutPath = Join-Path $LogDirectory ($prefix + '.stdout.log')
  $stderrPath = Join-Path $LogDirectory ($prefix + '.stderr.log')
  $allArguments = @(
    '-X', '-w', '-v', 'ON_ERROR_STOP=1',
    '-h', '127.0.0.1', '-p', "$Port",
    '-U', $LocalRole, '-d', $Database
  ) + $Arguments
  $result = Invoke-NativeProcessLogged `
    -FilePath ([IO.Path]::GetFullPath($PsqlPath)) `
    -Arguments $allArguments `
    -StandardOutputPath $stdoutPath `
    -StandardErrorPath $stderrPath `
    -FailureLabel "$Label ($Database on port $Port)"
  return $result.StandardOutput
}

function Assert-PostgresProcessIdentity {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$ExpectedDirectory
  )

  $pidPath = Join-Path $ExpectedDirectory 'postmaster.pid'
  if (-not (Test-Path -LiteralPath $pidPath -PathType Leaf)) {
    throw "PostgreSQL PID identity file is missing from approved data directory: $ExpectedDirectory"
  }
  $pidLines = Get-Content -LiteralPath $pidPath
  if ($pidLines.Count -lt 6 -or $pidLines[0] -notmatch '^\d+$' -or $pidLines[3] -notmatch '^\d+$') {
    throw "PostgreSQL PID identity file is incomplete: $pidPath"
  }
  $serverPid = [int]$pidLines[0]
  $pidDirectory = [IO.Path]::GetFullPath($pidLines[1].Trim())
  if ($pidDirectory -ine $ExpectedDirectory -or [int]$pidLines[3] -ne $Port -or
    $pidLines[5].Trim() -ne '127.0.0.1') {
    throw "PostgreSQL PID file does not match the approved directory, port, and loopback address: $pidPath"
  }

  $serverProcess = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $serverPid"
  if ($null -eq $serverProcess -or
    [IO.Path]::GetFullPath($serverProcess.ExecutablePath) -ine [IO.Path]::GetFullPath($PostgresExecutablePath)) {
    throw "PostgreSQL PID $serverPid is not running the exact approved executable."
  }
  $escapedDirectory = [regex]::Escape($ExpectedDirectory.TrimEnd('\'))
  if ($serverProcess.CommandLine -notmatch "(?i)(?:-D\s+`"?$escapedDirectory`"?|--pgdata(?:=|\s+)`"?$escapedDirectory`"?)") {
    throw "PostgreSQL PID $serverPid command line does not identify the approved data directory."
  }

  $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
  if ($listeners.Count -eq 0 -or
    @($listeners | Where-Object { $_.LocalAddress -notin @('127.0.0.1', '::1') }).Count -gt 0 -or
    @($listeners | Where-Object { $_.OwningProcess -ne $serverPid }).Count -gt 0 -or
    @($listeners | Where-Object { $_.LocalAddress -eq '127.0.0.1' }).Count -eq 0) {
    throw "Port $Port must have only loopback listeners owned by PostgreSQL PID $serverPid."
  }
}

function Assert-ServerIdentity {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$ExpectedDirectory,
    [Parameter(Mandatory = $true)][string]$LogDirectory
  )
  $identityQuery = "select current_database() || '|' || current_setting('port') || '|' || current_setting('server_version_num') || '|' || coalesce(host(inet_server_addr()), '') || '|' || current_setting('data_directory')"
  $output = Invoke-PsqlLogged -Port $Port -Database $Database -LogDirectory $LogDirectory -Arguments @('-A', '-t', '-c', $identityQuery)
  $fields = $output.Trim() -split '\|', 5
  $actualDirectory = if ($fields.Count -eq 5) { [IO.Path]::GetFullPath($fields[4].Trim()) } else { '' }
  if ($fields.Count -ne 5 -or
      $fields[0] -cne $Database -or
      [int]$fields[1] -ne $Port -or
      $fields[2] -cne '170012' -or
      $fields[3] -cne '127.0.0.1' -or
      $actualDirectory -ine $ExpectedDirectory) {
    throw "PostgreSQL identity mismatch for $Database on port $Port; see its preflight logs."
  }
  Assert-PostgresProcessIdentity -Port $Port -ExpectedDirectory $ExpectedDirectory
}

function Assert-TreatmentPreMigrationState {
  param(
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$LogDirectory
  )
  $query = @"
select
  pg_catalog.to_regprocedure('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)') is not null
  and pg_catalog.pg_get_function_result(pg_catalog.to_regprocedure('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)')::oid) = 'integer'
  and pg_catalog.to_regprocedure('public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)') is null
  and pg_catalog.to_regprocedure('public.market_upsert_commodities_v2(jsonb)') is null
  and pg_catalog.to_regprocedure('public.market_upsert_locations_v2(jsonb)') is null
  and not exists (select 1 from public.market_price_records)
  and not exists (select 1 from public.market_commodities)
  and not exists (select 1 from public.market_locations)
  and not exists (select 1 from public.market_sync_runs)
  and not exists (select 1 from public.market_sync_state)
  and not exists (select 1 from public.market_sync_replay_windows)
  and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'market_sync_runs'
      and column_name = 'price_records_inserted'
  );
"@
  $output = Invoke-PsqlLogged -Port 55443 -Database $Database -LogDirectory $LogDirectory `
    -Arguments @('-A', '-t', '-c', $query)
  if ($output.Trim() -cne 't') {
    throw "Treatment database is not a clean migrations-002/003-only target; see $LogDirectory"
  }
}

function Invoke-SqlFile {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$LogDirectory,
    [Parameter(Mandatory = $true)][string]$RelativeFile,
    [hashtable]$Variables = @{}
  )
  $arguments = @()
  foreach ($name in $Variables.Keys) {
    $arguments += @('-v', "$name=$($Variables[$name])")
  }
  $arguments += @('-f', (Join-Path $repoRoot $RelativeFile))
  [void](Invoke-PsqlLogged -Port $Port -Database $Database -LogDirectory $LogDirectory -Arguments $arguments)
}

function Invoke-SqlCommand {
  param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$LogDirectory,
    [Parameter(Mandatory = $true)][string]$Sql
  )
  [void](Invoke-PsqlLogged -Port $Port -Database $Database -LogDirectory $LogDirectory -Arguments @('-c', $Sql))
}

function Add-TimingRecord {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][object]$Record
  )

  if (Test-Path -LiteralPath $Path -PathType Leaf) {
    $Record | Export-Csv -LiteralPath $Path -Append -NoTypeInformation -Encoding UTF8
  } else {
    $Record | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
  }
}

function Invoke-DiagnosticSnapshot {
  param(
    [Parameter(Mandatory = $true)][string]$Arm,
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Database,
    [Parameter(Mandatory = $true)][string]$LogDirectory,
    [Parameter(Mandatory = $true)][string]$FixtureSchema,
    [Parameter(Mandatory = $true)][string]$SnapshotLabel
  )

  $mutationCounterColumns = if ($Arm -eq 'treatment') {
    'run.price_records_inserted, run.price_records_updated, run.price_records_unchanged'
  } else {
    'null::integer as price_records_inserted, null::integer as price_records_updated, null::integer as price_records_unchanged'
  }
  $sql = @"
select 'database_sizes' as section,
  pg_catalog.current_database() as database_name,
  pg_catalog.clock_timestamp() as measured_at,
  pg_catalog.pg_database_size(pg_catalog.current_database()) as database_bytes,
  pg_catalog.pg_relation_size('public.market_price_records') as price_heap_bytes,
  pg_catalog.pg_table_size('public.market_price_records') as price_table_bytes,
  pg_catalog.pg_indexes_size('public.market_price_records') as price_index_bytes,
  pg_catalog.pg_total_relation_size('public.market_price_records') as price_total_bytes;

select 'market_relation_storage' as section,
  namespace.nspname as schema_name, relation.relname as relation_name,
  relation.relkind, pg_catalog.pg_relation_size(relation.oid) as relation_bytes,
  pg_catalog.pg_table_size(relation.oid) as table_bytes,
  pg_catalog.pg_indexes_size(relation.oid) as index_bytes,
  pg_catalog.pg_total_relation_size(relation.oid) as total_bytes
from pg_catalog.pg_class as relation
join pg_catalog.pg_namespace as namespace on namespace.oid = relation.relnamespace
where namespace.nspname = 'public'
  and relation.relname like 'market_%'
  and relation.relkind in ('r', 'p', 'm')
order by relation.relname;

select 'wal_stats' as section, pg_catalog.clock_timestamp() as measured_at,
  wal.wal_records, wal.wal_fpi, wal.wal_bytes
from pg_catalog.pg_stat_wal as wal;

select 'table_activity' as section, pg_catalog.clock_timestamp() as measured_at,
  table_stats.relname, table_stats.n_live_tup, table_stats.n_dead_tup,
  table_stats.n_tup_ins, table_stats.n_tup_upd, table_stats.n_tup_hot_upd,
  table_stats.last_autovacuum, table_stats.autovacuum_count,
  table_stats.last_autoanalyze, table_stats.autoanalyze_count,
  table_stats.last_vacuum, table_stats.last_analyze,
  table_stats.n_mod_since_analyze
from pg_catalog.pg_stat_user_tables as table_stats
where table_stats.schemaname = 'public'
  and table_stats.relname like 'market_%'
order by table_stats.relname;

select 'index_activity' as section, pg_catalog.clock_timestamp() as measured_at,
  index_stats.relname, index_stats.indexrelname, index_stats.idx_scan,
  index_stats.idx_tup_read, index_stats.idx_tup_fetch,
  pg_catalog.pg_relation_size(index_stats.indexrelid) as index_bytes
from pg_catalog.pg_stat_user_indexes as index_stats
where index_stats.schemaname = 'public'
  and index_stats.relname like 'market_%'
order by index_stats.relname, index_stats.indexrelname;

select 'run_counters' as section, run.id, run.sync_key, run.status,
  run.pages_succeeded, run.records_received, run.records_upserted,
  $mutationCounterColumns
from ${FixtureSchema}.pass_results as fixture
join public.market_sync_runs as run on run.id = fixture.run_id
order by fixture.pass_number;

select 'duplicate_identity_count' as section, count(*) as duplicate_identity_groups
from (
  select price.source, price.source_resource_id, price.source_record_key
  from public.market_price_records as price
  group by price.source, price.source_resource_id, price.source_record_key
  having count(*) > 1
) as duplicates;

select 'duplicate_identities' as section, price.source, price.source_resource_id,
  price.source_record_key, count(*) as stored_rows
from public.market_price_records as price
group by price.source, price.source_resource_id, price.source_record_key
having count(*) > 1
order by price.source, price.source_resource_id, price.source_record_key;
"@
  [void](Invoke-PsqlLogged -Port $Port -Database $Database -LogDirectory $LogDirectory `
    -Arguments @('-A', '-t', '-c', $sql) -Label "diagnostics $Arm $SnapshotLabel")
}

$referenceDatabase = "agrinode_market_write_reference_${Scale}_r${Replication}"
$treatmentDatabase = "agrinode_market_write_treatment_${Scale}_r${Replication}"
Invoke-WithPostgresEnvironment `
  -PassfilePath $CredentialPassfile `
  -ApplicationName "agri-3oc-benchmark-$Scale-$Replication" `
  -ScriptBlock {
    Assert-ServerIdentity -Port 55442 -Database $referenceDatabase `
      -ExpectedDirectory $referenceDirectory -LogDirectory $referenceLogs
    Assert-ServerIdentity -Port 55443 -Database $treatmentDatabase `
      -ExpectedDirectory $treatmentDirectory -LogDirectory $treatmentLogs

    # Alternate arm order by replication; diagnostics are outside every timer.
    $arms = if (($Replication % 2) -eq 1) { @('reference', 'treatment') } else { @('treatment', 'reference') }
    foreach ($arm in $arms) {
      if ($arm -eq 'reference') {
        $port = 55442
        $database = $referenceDatabase
        $dataDirectory = $referenceDirectory
        $logs = $referenceLogs
        $timings = Join-Path $referenceLogs 'timings.csv'
        $fixture = 'backend/src/db/market_idempotency_reference_fixture.sql'
        $fixtureSchema = 'market_idempotency_reference'
      } else {
        $port = 55443
        $database = $treatmentDatabase
        $dataDirectory = $treatmentDirectory
        $logs = $treatmentLogs
        $timings = Join-Path $treatmentLogs 'timings.csv'
        $fixture = 'backend/src/db/market_idempotency_optimized_fixture.sql'
        $fixtureSchema = 'market_idempotency_optimized'
      }

      $variables = @{
        expected_data_dir = $dataDirectory
        expected_database = $database
        expected_port = "$port"
        fixture_scale = "$Scale"
        fixture_replication = "$Replication"
      }

      if ($arm -eq 'treatment') {
        Assert-TreatmentPreMigrationState -Database $database -LogDirectory $logs
        Invoke-SqlFile -Port $port -Database $database -LogDirectory $logs `
          -RelativeFile 'backend/src/db/004_market_ingestion_write_optimization.sql'
        Invoke-SqlFile -Port $port -Database $database -LogDirectory $logs `
          -RelativeFile 'backend/src/db/004_market_ingestion_write_optimization_validation.sql' `
          -Variables $variables
      }

      Invoke-SqlFile -Port $port -Database $database -LogDirectory $logs `
        -RelativeFile $fixture -Variables $variables
      Invoke-DiagnosticSnapshot -Arm $arm -Port $port -Database $database `
        -LogDirectory $logs -FixtureSchema $fixtureSchema -SnapshotLabel 'before-pass-1'

      $startDate = if ($Scale -eq 5) { [datetime]'2025-11-18' } else { [datetime]'2025-11-01' }
      $dateCount = if ($Scale -eq 5) { 3 } else { [int]($Scale / 1000) }
      for ($pass = 1; $pass -le 4; $pass++) {
        $passWatch = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-SqlCommand -Port $port -Database $database -LogDirectory $logs `
          -Sql "select * from $fixtureSchema.start_pass($pass)"
        for ($day = 0; $day -lt $dateCount; $day++) {
          $reportingDate = $startDate.AddDays($day).ToString('yyyy-MM-dd')
          $pageWatch = [System.Diagnostics.Stopwatch]::StartNew()
          Invoke-SqlCommand -Port $port -Database $database -LogDirectory $logs `
            -Sql "select * from $fixtureSchema.run_pass_date($pass, DATE '$reportingDate')"
          $pageWatch.Stop()
          Add-TimingRecord -Path $timings -Record ([pscustomobject]@{
            measurement = 'page'
            arm = $arm
            scale = $Scale
            replication = $Replication
            pass = $pass
            reporting_date = $reportingDate
            elapsed_ms = $pageWatch.Elapsed.TotalMilliseconds
            measured_at_utc = [DateTime]::UtcNow.ToString('o')
          })
        }
        Invoke-SqlCommand -Port $port -Database $database -LogDirectory $logs `
          -Sql "select * from $fixtureSchema.finish_pass($pass)"
        $passWatch.Stop()
        Add-TimingRecord -Path $timings -Record ([pscustomobject]@{
          measurement = 'pass'
          arm = $arm
          scale = $Scale
          replication = $Replication
          pass = $pass
          reporting_date = ''
          elapsed_ms = $passWatch.Elapsed.TotalMilliseconds
          measured_at_utc = [DateTime]::UtcNow.ToString('o')
        })
        Invoke-DiagnosticSnapshot -Arm $arm -Port $port -Database $database `
          -LogDirectory $logs -FixtureSchema $fixtureSchema -SnapshotLabel "after-pass-$pass"
      }

      if ($arm -eq 'treatment' -and $Scale -eq 5 -and $Replication -eq 1) {
        Invoke-SqlFile -Port $port -Database $database -LogDirectory $logs `
          -RelativeFile 'backend/src/db/004_market_ingestion_write_optimization_behavioral_validation.sql' `
          -Variables @{ expected_data_dir = $dataDirectory }
      }
    }
  }

$audit.finished_at_utc = [DateTime]::UtcNow.ToString('o')
$audit | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runDirectory 'run.json') -Encoding UTF8
Write-Output "Benchmark completed; reference and treatment logs: $runDirectory"
