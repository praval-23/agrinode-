[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$PostgresBinDirectory,

  [Parameter(Mandatory = $true)]
  [string]$DataRoot,

  [Parameter(Mandatory = $true)]
  [string]$LogRoot,

  [Parameter(Mandatory = $true)]
  [string]$InitdbPasswordFile,

  [Parameter(Mandatory = $true)]
  [string]$CredentialPassfile,

  [Parameter(Mandatory = $true)]
  [string]$AuthorizationId,

  [switch]$AuthorizeProvisioning
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $AuthorizeProvisioning) {
  throw 'The -AuthorizeProvisioning switch is required.'
}
if ([string]::IsNullOrWhiteSpace($AuthorizationId)) {
  throw 'A non-empty AuthorizationId is required for the audit log.'
}
$confirmation = Read-Host "Authorization ${AuthorizationId}: type PROVISION-PHASE-3O-C-CLUSTERS to continue"
if ($confirmation -cne 'PROVISION-PHASE-3O-C-CLUSTERS') {
  throw 'Provisioning confirmation did not match; no cluster commands were run.'
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$PostgresBinDirectory = [IO.Path]::GetFullPath($PostgresBinDirectory)
$DataRoot = [IO.Path]::GetFullPath($DataRoot)
$LogRoot = [IO.Path]::GetFullPath($LogRoot)
$InitdbPasswordFile = [IO.Path]::GetFullPath($InitdbPasswordFile)
$CredentialPassfile = [IO.Path]::GetFullPath($CredentialPassfile)
$nativeModule = Join-Path $PSScriptRoot 'market-idempotency-native.psm1'
Import-Module -Name $nativeModule -Force -ErrorAction Stop

function Test-PathWithinDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Directory
  )

  $normalizedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\') + '\'
  $normalizedDirectory = [IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
  return $normalizedPath.StartsWith($normalizedDirectory, [StringComparison]::OrdinalIgnoreCase)
}

if ((Test-PathWithinDirectory -Path $DataRoot -Directory $repoRoot) -or
    (Test-PathWithinDirectory -Path $LogRoot -Directory $repoRoot) -or
    (Test-PathWithinDirectory -Path $InitdbPasswordFile -Directory $repoRoot) -or
    (Test-PathWithinDirectory -Path $CredentialPassfile -Directory $repoRoot)) {
  throw 'Cluster data, logs, and credential files must be outside the repository.'
}
if (-not (Test-Path -LiteralPath $DataRoot -PathType Container)) {
  throw "Approved data root must already exist: $DataRoot"
}
if (-not (Test-Path -LiteralPath $LogRoot -PathType Container)) {
  throw "Approved log root must already exist: $LogRoot"
}
if ((Test-PathWithinDirectory -Path $LogRoot -Directory $DataRoot) -or
    (Test-PathWithinDirectory -Path $DataRoot -Directory $LogRoot)) {
  throw 'Cluster data and provisioning logs must use separate directory trees.'
}
foreach ($credentialFile in @($InitdbPasswordFile, $CredentialPassfile)) {
  if (-not (Test-Path -LiteralPath $credentialFile -PathType Leaf)) {
    throw "Required approved credential file is missing: $credentialFile"
  }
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
    throw 'Credential files must have protected ACLs granting full control only to the current Windows user.'
  }
}

Assert-PrivateCredentialFile -Path $InitdbPasswordFile
Assert-PrivateCredentialFile -Path $CredentialPassfile

$blockedEnvironmentNames = @(
  'DATABASE_URL', 'DIRECT_URL', 'POSTGRES_URL',
  'SUPABASE_URL', 'SUPABASE_DB_URL', 'SUPABASE_SERVICE_ROLE_KEY',
  'GOVERNMENT_API_KEY'
)
$configuredExternalNames = @($blockedEnvironmentNames | Where-Object {
  -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($_, 'Process'))
})
if ($configuredExternalNames.Count -gt 0) {
  throw "Unset external connection/credential variables before provisioning: $($configuredExternalNames -join ', '). Values are not read or printed."
}

$binaryNames = @('postgres.exe', 'initdb.exe', 'pg_ctl.exe', 'psql.exe', 'createdb.exe')
$binaries = @{}
foreach ($name in $binaryNames) {
  $path = Join-Path $PostgresBinDirectory $name
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    throw "Approved PostgreSQL binary is missing: $path"
  }
  $binaries[$name] = [IO.Path]::GetFullPath($path)
}

$repoFiles = [ordered]@{
  'backend/src/db/002_market_intelligence.sql' = '1f888b5179b39bbe79f15061de2d367e9cf434e1f9172544e7852dc449d1cf56'
  'backend/src/db/003_market_historical_replay.sql' = '52a132e17292a1d6c99b7f1fa80a9716cf0dde92e0e2415dc35dd8485b053278'
}
foreach ($relativePath in $repoFiles.Keys) {
  $path = Join-Path $repoRoot $relativePath
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
    throw "Required baseline migration is missing: $relativePath"
  }
  $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -cne $repoFiles[$relativePath]) {
    throw "Baseline migration checksum mismatch: $relativePath"
  }
}

$clusters = @(
  [pscustomobject]@{
    Name = 'reference'; Port = 55442
    DataDirectory = Join-Path $DataRoot 'reference-r1'
    DatabaseNames = @(
      'agrinode_market_write_reference_5_r1',
      'agrinode_market_write_reference_5_r2',
      'agrinode_market_write_reference_5_r3',
      'agrinode_market_write_reference_10000_r1',
      'agrinode_market_write_reference_10000_r2',
      'agrinode_market_write_reference_10000_r3',
      'agrinode_market_write_reference_50000_r1',
      'agrinode_market_write_reference_50000_r2',
      'agrinode_market_write_reference_50000_r3'
    )
  },
  [pscustomobject]@{
    Name = 'treatment'; Port = 55443
    DataDirectory = Join-Path $DataRoot 'treatment-r1'
    DatabaseNames = @(
      'agrinode_market_write_treatment_5_r1',
      'agrinode_market_write_treatment_5_r2',
      'agrinode_market_write_treatment_5_r3',
      'agrinode_market_write_treatment_10000_r1',
      'agrinode_market_write_treatment_10000_r2',
      'agrinode_market_write_treatment_10000_r3',
      'agrinode_market_write_treatment_50000_r1',
      'agrinode_market_write_treatment_50000_r2',
      'agrinode_market_write_treatment_50000_r3'
    )
  },
  [pscustomobject]@{
    Name = 'rollback'; Port = 55444
    DataDirectory = Join-Path $DataRoot 'rollback-r1'
    DatabaseNames = @('agrinode_market_write_rollback_r1')
  }
)

$protectedPorts = @(5432, 55432)
$provisioningPorts = @($clusters | ForEach-Object { $_.Port })
if (@($provisioningPorts | Where-Object { $_ -in $protectedPorts }).Count -gt 0) {
  throw 'Provisioning port configuration overlaps a protected PostgreSQL service.'
}
$directoryPaths = @($clusters | ForEach-Object { [IO.Path]::GetFullPath($_.DataDirectory) })
if (@($directoryPaths | Select-Object -Unique).Count -ne $clusters.Count) {
  throw 'Reference, treatment, and rollback data directories must be distinct.'
}
foreach ($cluster in $clusters) {
  if (-not (Test-PathWithinDirectory -Path $cluster.DataDirectory -Directory $DataRoot)) {
    throw "Cluster data directory escaped the approved data root: $($cluster.DataDirectory)"
  }
  if (Test-Path -LiteralPath $cluster.DataDirectory) {
    throw "Refusing to reuse or remove existing PostgreSQL data directory: $($cluster.DataDirectory)"
  }
  $listener = @(Get-NetTCPConnection -State Listen -LocalPort $cluster.Port -ErrorAction SilentlyContinue)
  if ($listener.Count -gt 0) {
    throw "Port $($cluster.Port) is already occupied; no PostgreSQL command was started."
  }
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run this harness as a non-elevated Windows account; initdb must not run as Administrator.'
}

$runId = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N'))
$runDirectory = Join-Path $LogRoot $runId
if (Test-Path -LiteralPath $runDirectory) {
  throw "Refusing to overwrite existing provisioning logs: $runDirectory"
}
New-Item -ItemType Directory -Path $runDirectory -ErrorAction Stop | Out-Null
$audit = [ordered]@{
  run_id = $runId
  authorization_id = $AuthorizationId
  status = 'starting'
  started_at_utc = [DateTime]::UtcNow.ToString('o')
  postgres_executable = $binaries['postgres.exe']
  data_root = $DataRoot
  ports = @(55442, 55443, 55444)
  databases = @($clusters | ForEach-Object { $_.DatabaseNames })
  credentials = 'explicit local files; secret values are not recorded'
}
$audit | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $runDirectory 'provisioning.json') -Encoding UTF8

$script:processNumber = 0
function Invoke-LoggedTool {
  param(
    [Parameter(Mandatory = $true)][string]$ToolPath,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$LogDirectory,
    [Parameter(Mandatory = $true)][string]$Label
  )

  $script:processNumber++
  $prefix = '{0:D4}-{1}' -f $script:processNumber, ($Label -replace '[^A-Za-z0-9._-]', '-')
  return Invoke-NativeProcessLogged -FilePath $ToolPath -Arguments $Arguments `
    -StandardOutputPath (Join-Path $LogDirectory ($prefix + '.stdout.log')) `
    -StandardErrorPath (Join-Path $LogDirectory ($prefix + '.stderr.log')) `
    -FailureLabel $Label
}

function Assert-ProvisionedServerIdentity {
  param([Parameter(Mandatory = $true)][pscustomobject]$Cluster)

  $pidPath = Join-Path $Cluster.DataDirectory 'postmaster.pid'
  if (-not (Test-Path -LiteralPath $pidPath -PathType Leaf)) {
    throw "Started server has no PID file in its assigned data directory: $($Cluster.DataDirectory)"
  }
  $pidLines = Get-Content -LiteralPath $pidPath
  if ($pidLines.Count -lt 6 -or $pidLines[0] -notmatch '^\d+$' -or
    [IO.Path]::GetFullPath($pidLines[1].Trim()) -ine [IO.Path]::GetFullPath($Cluster.DataDirectory) -or
    $pidLines[3] -notmatch '^\d+$' -or [int]$pidLines[3] -ne $Cluster.Port -or
    $pidLines[5].Trim() -ne '127.0.0.1') {
    throw "Started server PID file does not match the approved identity for $($Cluster.Name)."
  }
  $serverPid = [int]$pidLines[0]
  $process = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $serverPid"
  if ($null -eq $process -or [IO.Path]::GetFullPath($process.ExecutablePath) -ine $binaries['postgres.exe']) {
    throw "Started server PID $serverPid is not the approved PostgreSQL executable."
  }
  $escapedDirectory = [regex]::Escape([IO.Path]::GetFullPath($Cluster.DataDirectory).TrimEnd('\'))
  if ($process.CommandLine -notmatch "(?i)(?:-D\s+`"?$escapedDirectory`"?|--pgdata(?:=|\s+)`"?$escapedDirectory`"?)") {
    throw "Started server process does not identify its approved data directory: $($Cluster.Name)"
  }
  $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Cluster.Port -ErrorAction Stop)
  if ($listeners.Count -eq 0 -or
    @($listeners | Where-Object { $_.LocalAddress -notin @('127.0.0.1', '::1') }).Count -gt 0 -or
    @($listeners | Where-Object { $_.OwningProcess -ne $serverPid }).Count -gt 0 -or
    @($listeners | Where-Object { $_.LocalAddress -eq '127.0.0.1' }).Count -eq 0) {
    throw "Provisioned PostgreSQL port $($Cluster.Port) is not exclusively bound to loopback by its expected process."
  }
}

try {
  $versionOutput = Invoke-NativeProcessLogged -FilePath $binaries['postgres.exe'] -Arguments @('--version') `
    -StandardOutputPath (Join-Path $runDirectory 'postgres-version.stdout.log') `
    -StandardErrorPath (Join-Path $runDirectory 'postgres-version.stderr.log') `
    -FailureLabel 'PostgreSQL executable version check'
  if ($versionOutput.StandardOutput -notmatch 'PostgreSQL\) 17\.12\s*$') {
    throw "Approved PostgreSQL executable must be version 17.12 exactly; see $runDirectory"
  }

  Invoke-WithPostgresEnvironment -PassfilePath $CredentialPassfile `
    -ApplicationName 'agri-3oc-provision' -ScriptBlock {
      foreach ($cluster in $clusters) {
        $clusterLogs = Join-Path $runDirectory $cluster.Name
        New-Item -ItemType Directory -Path $clusterLogs -ErrorAction Stop | Out-Null
        New-Item -ItemType Directory -Path $cluster.DataDirectory -ErrorAction Stop | Out-Null
        [void](Invoke-LoggedTool -ToolPath $binaries['initdb.exe'] -LogDirectory $clusterLogs `
          -Label "initdb-$($cluster.Name)" -Arguments @(
            '-D', $cluster.DataDirectory,
            '-U', 'postgres',
            '--auth-local=scram-sha-256',
            '--auth-host=scram-sha-256',
            "--pwfile=$InitdbPasswordFile"
          ))
        $serverLog = Join-Path $clusterLogs 'postgresql.log'
        $serverOptions = "-h 127.0.0.1 -p $($cluster.Port) -c listen_addresses=127.0.0.1 -c track_counts=on"
        [void](Invoke-LoggedTool -ToolPath $binaries['pg_ctl.exe'] -LogDirectory $clusterLogs `
          -Label "start-$($cluster.Name)" -Arguments @(
            '-D', $cluster.DataDirectory,
            '-l', $serverLog,
            '-o', $serverOptions,
            '-w', '-t', '60', 'start'
          ))
        Assert-ProvisionedServerIdentity -Cluster $cluster
        $audit.status = "server-started-$($cluster.Name)"
        $audit | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $runDirectory 'provisioning.json') -Encoding UTF8

        [void](Invoke-LoggedTool -ToolPath $binaries['psql.exe'] -LogDirectory $clusterLogs `
          -Label "bootstrap-roles-$($cluster.Name)" -Arguments @(
            '-X', '-w', '-v', 'ON_ERROR_STOP=1', '-h', '127.0.0.1',
            '-p', "$($cluster.Port)", '-U', 'postgres', '-d', 'postgres',
            '-c', 'create role anon nologin; create role authenticated nologin; create role service_role nologin;'
          ))
        foreach ($database in $cluster.DatabaseNames) {
          [void](Invoke-LoggedTool -ToolPath $binaries['createdb.exe'] -LogDirectory $clusterLogs `
            -Label "createdb-$database" -Arguments @(
              '-h', '127.0.0.1', '-p', "$($cluster.Port)", '-U', 'postgres', '-w', $database
            ))
          foreach ($migration in @(
            'backend/src/db/002_market_intelligence.sql',
            'backend/src/db/003_market_historical_replay.sql'
          )) {
            [void](Invoke-LoggedTool -ToolPath $binaries['psql.exe'] -LogDirectory $clusterLogs `
              -Label "apply-$database-$(Split-Path -Leaf $migration)" -Arguments @(
                '-X', '-w', '-v', 'ON_ERROR_STOP=1', '-h', '127.0.0.1',
                '-p', "$($cluster.Port)", '-U', 'postgres', '-d', $database,
                '-f', (Join-Path $repoRoot $migration)
              ))
          }
        }
      }
    }
  $audit.status = 'complete'
  $audit.finished_at_utc = [DateTime]::UtcNow.ToString('o')
  $audit | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $runDirectory 'provisioning.json') -Encoding UTF8
  Write-Output "Isolated clusters provisioned. No cleanup or stop action was performed. Logs: $runDirectory"
} catch {
  $audit.status = 'failed-or-partial'
  $audit.failure = $_.Exception.Message
  $audit.finished_at_utc = [DateTime]::UtcNow.ToString('o')
  $audit | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $runDirectory 'provisioning.json') -Encoding UTF8
  throw
}
