[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$projectRef = 'rheacskuxmrxcoxvycmf'
$pgBin = 'C:\Program Files\PostgreSQL\17\bin'
$pgDump = Join-Path $pgBin 'pg_dump.exe'
$pgRestore = Join-Path $pgBin 'pg_restore.exe'

foreach ($tool in @($pgDump, $pgRestore)) {
    if (!(Test-Path -LiteralPath $tool -PathType Leaf)) {
        throw "Required PostgreSQL client tool not found: $tool"
    }
}

$pgDumpVersion = (& $pgDump --version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $pgDumpVersion -notmatch 'PostgreSQL\s+17\.') {
    throw "Expected PostgreSQL 17 pg_dump; found '$pgDumpVersion'"
}

$pgRestoreVersion = (& $pgRestore --version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $pgRestoreVersion -notmatch 'PostgreSQL\s+17\.') {
    throw "Expected PostgreSQL 17 pg_restore; found '$pgRestoreVersion'"
}

Write-Host "Production project: $projectRef"
Write-Host 'In Supabase Dashboard, confirm this project, then copy its Session pooler hostname.'
$confirmation = Read-Host "Type BACKUP $projectRef to continue"
if ($confirmation -cne "BACKUP $projectRef") {
    throw 'Project confirmation did not match; no backup was started.'
}

$poolerHost = (Read-Host 'Session pooler hostname').Trim().TrimEnd('.')
if ($poolerHost -notmatch '^[A-Za-z0-9.-]+\.pooler\.supabase\.com$') {
    throw 'Expected a hostname ending in .pooler.supabase.com; no backup was started.'
}

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$migrationPath = Join-Path $repoRoot 'backend\src\db\002_market_intelligence.sql'
if (!(Test-Path -LiteralPath $migrationPath -PathType Leaf)) {
    throw "Current market migration file not found: $migrationPath"
}

$backupRoot = [System.IO.Path]::GetFullPath(
    (Join-Path $env:LOCALAPPDATA 'AgriNode-Production-Backups')
)
if ($backupRoot.StartsWith(
    $repoRoot.TrimEnd('\') + '\',
    [System.StringComparison]::OrdinalIgnoreCase
)) {
    throw 'Backup destination resolves inside the Git repository.'
}

$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$backupDirectory = Join-Path $backupRoot "$projectRef-$timestamp"
if (Test-Path -LiteralPath $backupDirectory) {
    throw "Backup directory already exists: $backupDirectory"
}

New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null

$directoryAcl = New-Object System.Security.AccessControl.DirectorySecurity
$directoryAcl.SetAccessRuleProtection($true, $false)
$currentUserSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$directoryAcl.SetOwner($currentUserSid)
$allowedSids = @(
    $currentUserSid,
    (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')),
    (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544'))
)
foreach ($sid in $allowedSids) {
    $accessRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $sid,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    $directoryAcl.AddAccessRule($accessRule) | Out-Null
}
Set-Acl -LiteralPath $backupDirectory -AclObject $directoryAcl

$archivePath = Join-Path $backupDirectory "$projectRef-full.dump"
$archiveTocPath = Join-Path $backupDirectory 'archive-toc.txt'
$reportPath = Join-Path $backupDirectory 'backup-report.txt'
$checksumPath = Join-Path $backupDirectory "$projectRef-full.dump.sha256"
$connectionInfo = "host=$poolerHost port=5432 dbname=postgres user=postgres.$projectRef sslmode=require"
$dumpArguments = @(
    '--format=custom',
    '--file', $archivePath,
    '--dbname', $connectionInfo,
    '--password'
)

Write-Host 'pg_dump will now prompt for the database password. Enter it only in that hidden prompt.'
& $pgDump @dumpArguments
if ($LASTEXITCODE -ne 0) {
    throw "pg_dump failed with exit code $LASTEXITCODE. Any partial archive was left in place."
}

$tocLines = @(& $pgRestore --list $archivePath)
if ($LASTEXITCODE -ne 0 -or $tocLines.Count -eq 0) {
    throw 'pg_restore --list could not read the archive.'
}
$tocLines | Set-Content -LiteralPath $archiveTocPath -Encoding utf8

$schemas = @(
    foreach ($line in $tocLines) {
        if ($line -match '^\d+;\s+\d+\s+\d+\s+SCHEMA\s+-\s+(\S+)') {
            $Matches[1]
        }
    }
) | Sort-Object -Unique

$requiredCommerceTables = @('profiles', 'listings', 'orders', 'settlements', 'logistics')
$verifiedCommerceTables = @()
foreach ($table in $requiredCommerceTables) {
    $escapedTable = [System.Text.RegularExpressions.Regex]::Escape($table)
    $tableDefinitionPattern = "^\d+;\s+\d+\s+\d+\s+TABLE\s+public\s+$escapedTable(?:\s|$)"
    $tableDataPattern = "^\d+;\s+\d+\s+\d+\s+TABLE DATA\s+public\s+$escapedTable(?:\s|$)"
    $hasDefinition = @($tocLines | Where-Object { $_ -match $tableDefinitionPattern }).Count -gt 0
    $hasTableData = @($tocLines | Where-Object { $_ -match $tableDataPattern }).Count -gt 0
    if (!$hasDefinition -or !$hasTableData) {
        throw "Archive is missing a table definition or data section for public.$table"
    }
    $verifiedCommerceTables += $table
}

if ($schemas -notcontains 'public') {
    throw 'Archive TOC does not list the public schema.'
}

Write-Host 'Checking archive readability by streaming its restored SQL representation to NUL.'
& $pgRestore --file NUL $archivePath
if ($LASTEXITCODE -ne 0) {
    throw "Full archive readability check failed with exit code $LASTEXITCODE."
}

$archiveInfo = Get-Item -LiteralPath $archivePath
if ($archiveInfo.Length -le 0) {
    throw 'The verified archive is empty.'
}

$archiveHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
"$archiveHash  $([System.IO.Path]::GetFileName($archivePath))" |
    Set-Content -LiteralPath $checksumPath -Encoding ascii

$migrationHash = (Get-FileHash -LiteralPath $migrationPath -Algorithm SHA256).Hash

$tocEntryCount = @($tocLines | Where-Object { $_ -match '^\d+;' }).Count
$schemaText = $schemas -join ', '
$commerceText = $verifiedCommerceTables -join ', '
$archiveSizeMiB = [Math]::Round($archiveInfo.Length / 1MB, 2)
$report = @(
    "Project ref: $projectRef",
    "Archive: $archivePath",
    "Size bytes: $($archiveInfo.Length)",
    "Size MiB: $archiveSizeMiB",
    "SHA-256: $archiveHash",
    "pg_dump: $pgDumpVersion",
    "pg_restore: $pgRestoreVersion",
    "Schemas listed in archive: $schemaText",
    "TOC entries: $tocEntryCount",
    "Commerce table definitions and data sections verified: $commerceText",
    'Dump scope: all dumpable schemas and data in the postgres database; no schema or table filters.',
    'Not included: cluster-wide globals/roles/tablespaces, Supabase project settings/secrets, Storage object contents, or server binaries/configuration.',
    "Current migration SHA-256: $migrationHash",
    'pg_restore --list: PASS',
    'Full archive readability via pg_restore to NUL: PASS',
    "Checksum file: $checksumPath",
    "Archive TOC file: $archiveTocPath"
)
$report | Set-Content -LiteralPath $reportPath -Encoding utf8

Write-Output ''
Write-Output 'BACKUP VERIFICATION: PASS'
$report | ForEach-Object { Write-Output $_ }
Write-Output "Report: $reportPath"
