<#
.SYNOPSIS
  Run a long job on Windows outside the Claude Code harness, then check on it.

.DESCRIPTION
  start   Writes a small cmd wrapper for the command and launches it as a
          separate hidden process. The launcher returns at once; the job keeps
          running when the shell that started it is closed or killed. When the
          command ends, the wrapper writes done.txt with its exit code.
  status  Prints the state of a job: running, done (with the exit code) or
          died (the process is gone and never wrote done.txt).
  wait    Polls until the job is done or died, prints one line, exits.
          Meant as the command of a monitor or a background shell.

  Files of a job, in <Root>\<Name>\: run.cmd, job.json, output.log, done.txt.

  Exit codes of status and wait:
    0 done, command exited 0     1 done, command exited non-zero
    3 died (or state unknown)    4 still running (status) / timed out (wait)
    6 no such job                2 bad arguments or refused
  start exits 0 when the job was launched, 2 when it refused.

.EXAMPLE
  .\long-task.ps1 start -Name archive -Command 'robocopy C:\data D:\backup /E'
  .\long-task.ps1 wait -Name archive
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet('start', 'status', 'wait')]
  [string]$Action,

  [Parameter(Mandatory = $true)]
  [string]$Name,

  # start: the command, in cmd syntax. Several lines are allowed.
  # A literal percent sign must be written as %%.
  [string]$Command,

  # start: folder the command runs in. Default: the current folder.
  [string]$WorkDir,

  # Folder that holds the job folders. Default: $env:LONG_TASK_ROOT, else
  # <local app data>\long-tasks.
  [string]$Root,

  # start: if a finished or dead job of the same name exists, move its folder
  # aside (renamed with a time stamp) instead of refusing. Never deletes.
  [switch]$Replace,

  # wait: seconds between checks, and an optional limit in minutes (0 = none).
  [ValidateRange(1, 3600)]
  [int]$PollSeconds = 30,
  [ValidateRange(0, 100000)]
  [int]$TimeoutMinutes = 0,

  # status / wait: print the state as one JSON line instead of text.
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

function Fail([string]$Message) {
  [Console]::Error.WriteLine("long-task: $Message")
  exit 2
}

if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
  Fail "name must be 1-64 characters: letters, digits, dot, dash, underscore (first one a letter or digit)"
}

if (-not $Root) { $Root = $env:LONG_TASK_ROOT }
if (-not $Root) {
  $Root = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'long-tasks'
}
$Root = [IO.Path]::GetFullPath($Root)
if ($Root -match '[%"]') { Fail "the root folder path must not contain % or a double quote" }

$JobDir   = Join-Path $Root $Name
$JobFile  = Join-Path $JobDir 'job.json'
$DoneFile = Join-Path $JobDir 'done.txt'
$LogFile  = Join-Path $JobDir 'output.log'
$RunFile  = Join-Path $JobDir 'run.cmd'

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-StartTicks([System.Diagnostics.Process]$Process) {
  try { return $Process.StartTime.ToUniversalTime().Ticks } catch { return [long]0 }
}

function Read-Done {
  if (-not (Test-Path -LiteralPath $DoneFile)) { return $null }
  $text = ''
  try { $text = [IO.File]::ReadAllText($DoneFile) } catch { $text = '' }
  $m = [regex]::Match($text, '(?m)^exit=(-?\d+)\s*$')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  return [int]::MinValue   # done, but the exit code is unreadable
}

function Test-JobAlive($Job) {
  if (-not $Job -or -not $Job.pid) { return $false }
  $p = Get-Process -Id ([int]$Job.pid) -ErrorAction SilentlyContinue
  if (-not $p) { return $false }
  # The same PID can belong to a new process after the job ended.
  if ([long]$Job.processStartTicks -eq 0) { return $false }
  return ((Get-StartTicks $p) -eq [long]$Job.processStartTicks)
}

function Get-JobState {
  if (-not (Test-Path -LiteralPath $JobDir)) {
    return @{ state = 'missing'; code = 6; exit = $null; detail = "no job folder $JobDir" }
  }
  $job = $null
  if (Test-Path -LiteralPath $JobFile) {
    try { $job = [IO.File]::ReadAllText($JobFile) | ConvertFrom-Json } catch { $job = $null }
  }
  # done.txt, then the process, then done.txt again: the job may end between
  # the two checks, and that must read as done, not as died.
  $rc = Read-Done
  if ($null -eq $rc) {
    if (Test-JobAlive $job) {
      return @{ state = 'running'; code = 4; exit = $null; detail = "pid $($job.pid)" }
    }
    $rc = Read-Done
  }
  if ($null -ne $rc) {
    if ($rc -eq [int]::MinValue) {
      return @{ state = 'done'; code = 1; exit = $null; detail = 'done.txt has no exit code' }
    }
    $code = 1
    if ($rc -eq 0) { $code = 0 }
    return @{ state = 'done'; code = $code; exit = $rc; detail = '' }
  }
  if (-not $job -or -not $job.pid) {
    return @{ state = 'unknown'; code = 3; exit = $null; detail = 'no process id was recorded (the launcher stopped early?)' }
  }
  return @{ state = 'died'; code = 3; exit = $null; detail = "pid $($job.pid) is gone and done.txt was never written (killed, crashed, restarted, or the command used 'exit' without /b)" }
}

function Write-State($S) {
  if ($Json) {
    $o = [ordered]@{ name = $Name; state = $S.state; exit = $S.exit; detail = $S.detail; dir = $JobDir }
    Write-Output ((New-Object psobject -Property $o) | ConvertTo-Json -Compress)
    return
  }
  $line = "long-task ${Name}: $($S.state)"
  if ($null -ne $S.exit) { $line += " exit=$($S.exit)" }
  if ($S.detail) { $line += " ($($S.detail))" }
  Write-Output $line
  if ($S.state -in @('done', 'died', 'unknown') -and $S.code -ne 0 -and (Test-Path -LiteralPath $LogFile)) {
    $tail = @(Get-Content -LiteralPath $LogFile -Tail 5 -Encoding UTF8 -ErrorAction SilentlyContinue)
    foreach ($t in $tail) { Write-Output "  | $t" }
  }
}

switch ($Action) {
  'start' {
    if (-not $Command -or -not $Command.Trim()) { Fail "start needs -Command" }
    if (-not $WorkDir) { $WorkDir = (Get-Location).ProviderPath }
    if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) { Fail "work folder not found: $WorkDir" }
    $WorkDir = (Resolve-Path -LiteralPath $WorkDir).ProviderPath
    if ($WorkDir -match '[%"]') { Fail "the work folder path must not contain % or a double quote" }

    if (Test-Path -LiteralPath $JobDir) {
      $s = Get-JobState
      if ($s.state -eq 'running') { Fail "job '$Name' is still running ($($s.detail))" }
      if (-not $Replace) { Fail "job '$Name' already exists ($($s.state)); use -Replace to move it aside, or another name" }
      $aside = "$JobDir.$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
      $n = 1
      while (Test-Path -LiteralPath $aside) { $aside = "$JobDir.$((Get-Date).ToString('yyyyMMdd-HHmmss'))-$n"; $n++ }
      Move-Item -LiteralPath $JobDir -Destination $aside
      Write-Output "long-task ${Name}: previous job moved to $aside"
    }
    New-Item -ItemType Directory -Path $JobDir -Force | Out-Null

    $body = ($Command -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
    $lines = @(
      '@echo off',
      'chcp 65001 >nul',
      'set "LT_DIR=%~dp0"',
      "cd /d `"$WorkDir`"",
      'if errorlevel 1 (',
      '  >"%LT_DIR%done.tmp" echo exit=267',
      '  goto :lt_finish',
      ')',
      'call :lt_job >"%LT_DIR%output.log" 2>&1',
      '>"%LT_DIR%done.tmp" echo exit=%ERRORLEVEL%',
      ':lt_finish',
      '>>"%LT_DIR%done.tmp" echo finished=%DATE% %TIME%',
      'move /y "%LT_DIR%done.tmp" "%LT_DIR%done.txt" >nul',
      'exit /b 0',
      '',
      ':lt_job'
    ) + $body
    [IO.File]::WriteAllText($RunFile, (($lines -join "`r`n") + "`r`n"), $Utf8NoBom)

    $job = [ordered]@{
      name = $Name; command = $Command; workDir = $WorkDir
      started = (Get-Date).ToString('o'); pid = $null; processStartTicks = 0
    }
    [IO.File]::WriteAllText($JobFile, ((New-Object psobject -Property $job) | ConvertTo-Json), $Utf8NoBom)

    $comspec = $env:ComSpec
    if (-not $comspec) { $comspec = Join-Path $env:SystemRoot 'System32\cmd.exe' }
    $proc = Start-Process -FilePath $comspec -ArgumentList "/d /s /c `"`"$RunFile`"`"" -WindowStyle Hidden -PassThru

    $job.pid = $proc.Id
    $job.processStartTicks = Get-StartTicks $proc
    [IO.File]::WriteAllText($JobFile, ((New-Object psobject -Property $job) | ConvertTo-Json), $Utf8NoBom)

    Write-Output "long-task ${Name}: started, pid $($proc.Id)"
    Write-Output "  folder: $JobDir"
    Write-Output "  check:  long-task.ps1 status -Name $Name    wait: long-task.ps1 wait -Name $Name"
    exit 0
  }

  'status' {
    $s = Get-JobState
    Write-State $s
    exit $s.code
  }

  'wait' {
    $deadline = $null
    if ($TimeoutMinutes -gt 0) { $deadline = (Get-Date).AddMinutes($TimeoutMinutes) }
    while ($true) {
      $s = Get-JobState
      if ($s.state -ne 'running') { break }
      if ($deadline -and (Get-Date) -ge $deadline) {
        $s.detail = "still running after $TimeoutMinutes min, $($s.detail)"
        break
      }
      Start-Sleep -Seconds $PollSeconds
    }
    Write-State $s
    exit $s.code
  }
}
