function ConvertTo-NativeArgumentString {
  param([Parameter(Mandatory = $true)][AllowEmptyString()][string] $Value)

  if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
    return $Value
  }

  $builder = New-Object System.Text.StringBuilder
  [void]$builder.Append([char]34)
  $backslashCount = 0

  foreach ($character in $Value.ToCharArray()) {
    if ([int]$character -eq 92) {
      $backslashCount++
      continue
    }

    if ([int]$character -eq 34) {
      if ($backslashCount -gt 0) {
        [void]$builder.Append([char]92, ($backslashCount * 2))
      }
      [void]$builder.Append([char]92)
      [void]$builder.Append([char]34)
    } else {
      if ($backslashCount -gt 0) {
        [void]$builder.Append([char]92, $backslashCount)
      }
      [void]$builder.Append($character)
    }
    $backslashCount = 0
  }

  if ($backslashCount -gt 0) {
    [void]$builder.Append([char]92, ($backslashCount * 2))
  }
  [void]$builder.Append([char]34)
  return $builder.ToString()
}

function Invoke-NativeProcess {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $FilePath,
    [Parameter(Mandatory = $true)]
    [AllowEmptyCollection()]
    [string[]] $Arguments
  )

  $startInfo = New-Object System.Diagnostics.ProcessStartInfo
  $startInfo.FileName = $FilePath
  $startInfo.Arguments = (@(
    foreach ($argument in $Arguments) {
      ConvertTo-NativeArgumentString -Value $argument
    }
  ) -join ' ')
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.RedirectStandardError = $true

  $process = New-Object System.Diagnostics.Process
  $process.StartInfo = $startInfo
  try {
    if (-not $process.Start()) {
      throw "Could not start native process: $FilePath"
    }

    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $stdoutTask.Wait()
    $stderrTask.Wait()

    return [pscustomobject]@{
      ExitCode = $process.ExitCode
      StandardOutput = $stdoutTask.Result
      StandardError = $stderrTask.Result
    }
  } finally {
    $process.Dispose()
  }
}

function Invoke-NativeProcessLogged {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $FilePath,
    [Parameter(Mandatory = $true)]
    [AllowEmptyCollection()]
    [string[]] $Arguments,
    [Parameter(Mandatory = $true)]
    [string] $StandardOutputPath,
    [Parameter(Mandatory = $true)]
    [string] $StandardErrorPath,
    [Parameter(Mandatory = $true)]
    [string] $FailureLabel
  )

  $result = Invoke-NativeProcess -FilePath $FilePath -Arguments $Arguments
  $encoding = [System.Text.UTF8Encoding]::new($false)
  [System.IO.File]::WriteAllText($StandardOutputPath, $result.StandardOutput, $encoding)
  [System.IO.File]::WriteAllText($StandardErrorPath, $result.StandardError, $encoding)
  if ($result.ExitCode -ne 0) {
    throw "$FailureLabel failed with exit code $($result.ExitCode); see the separate stdout and stderr logs."
  }
  return $result
}

function Invoke-WithPostgresEnvironment {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $PassfilePath,
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $ApplicationName,
    [Parameter(Mandatory = $true)]
    [scriptblock] $ScriptBlock
  )

  $originalEnvironment = @{}
  foreach ($entry in Get-ChildItem Env: | Where-Object { $_.Name -match '^PG' }) {
    $originalEnvironment[$entry.Name] = $entry.Value
  }

  try {
    foreach ($name in @($originalEnvironment.Keys)) {
      Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue
    }
    $env:PGPASSFILE = $PassfilePath
    $env:PGAPPNAME = $ApplicationName
    & $ScriptBlock
  } finally {
    foreach ($entry in Get-ChildItem Env: | Where-Object { $_.Name -match '^PG' }) {
      Remove-Item -LiteralPath "Env:\$($entry.Name)" -ErrorAction SilentlyContinue
    }
    foreach ($name in $originalEnvironment.Keys) {
      Set-Item -LiteralPath "Env:\$name" -Value $originalEnvironment[$name]
    }
  }
}

function Format-NativeProcessOutput {
  param([Parameter(Mandatory = $true)][object] $Result)

  $sections = @()
  if (-not [string]::IsNullOrEmpty($Result.StandardOutput)) {
    $sections += "stdout:`r`n$($Result.StandardOutput)"
  }
  if (-not [string]::IsNullOrEmpty($Result.StandardError)) {
    $sections += "stderr:`r`n$($Result.StandardError)"
  }
  return ($sections -join [Environment]::NewLine)
}

Export-ModuleMember -Function Invoke-NativeProcess, Invoke-NativeProcessLogged, Invoke-WithPostgresEnvironment, Format-NativeProcessOutput
