$ErrorActionPreference = 'Stop'

$nativeModule = Join-Path $PSScriptRoot 'market-idempotency-native.psm1'
$harnessPath = Join-Path $PSScriptRoot 'market-idempotency.ps1'
Import-Module -Name $nativeModule -Force

$tokens = $null
$parseErrors = $null
$harnessAst = [System.Management.Automation.Language.Parser]::ParseFile(
  $harnessPath,
  [ref]$tokens,
  [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
  throw "Could not parse the harness: $($parseErrors[0].Message)"
}

foreach ($functionName in @('Invoke-PsqlNative', 'Invoke-Psql')) {
  $functionAst = $harnessAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
      $node.Name -eq $functionName
  }, $true)
  if ($null -eq $functionAst) {
    throw "Could not find harness function $functionName."
  }
  Invoke-Expression $functionAst.Extent.Text
}

$PsqlPath = $env:ComSpec
$CredentialFile = Join-Path $env:TEMP ("missing-market-idempotency-{0}.pgpass" -f [Guid]::NewGuid().ToString('N'))
$Port = 55432
$script:ResultLog = $null

$success = Invoke-PsqlNative -Arguments @(
  '/d',
  '/c',
  'echo harmless successful stdout simulation & echo NOTICE: harmless successful stderr simulation 1>&2'
) -Label 'offline successful stderr test'
if ($success.ExitCode -ne 0 -or
  $success.OutputText -notmatch 'harmless successful stdout simulation' -or
  $success.ErrorText -notmatch 'NOTICE: harmless successful stderr simulation') {
  throw 'Successful stderr output was not preserved without terminating the harness.'
}
Write-Output 'PASS: successful stderr notice is retained without termination.'

$failure = Invoke-PsqlNative -Arguments @(
  '/d',
  '/c',
  'echo ERROR: harmless nonzero stderr simulation 1>&2 & exit /b 23'
) -Label 'offline nonzero exit test'
if ($failure.ExitCode -ne 23 -or
  $failure.ErrorText -notmatch 'ERROR: harmless nonzero stderr simulation') {
  throw 'Nonzero exit code or stderr output was not preserved.'
}

$script:MockNativeResult = $failure
function Invoke-PsqlNative {
  param([string[]] $Arguments, [string] $Label)
  return $script:MockNativeResult
}

$threwForNonzeroExit = $false
try {
  Invoke-Psql -DatabaseName 'unused-offline-test' -ExtraArguments @('-c', 'SELECT 1') -Label 'offline nonzero assertion'
} catch {
  $threwForNonzeroExit = $_.Exception.Message -match 'psql exit code 23'
  if (-not $threwForNonzeroExit) {
    throw
  }
}
if (-not $threwForNonzeroExit) {
  throw 'Invoke-Psql did not terminate for a nonzero native exit code.'
}
Write-Output 'PASS: nonzero exit code is retained and terminates the psql wrapper.'

Remove-Module -Name 'market-idempotency-native' -ErrorAction SilentlyContinue
