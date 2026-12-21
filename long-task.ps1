<#
.SYNOPSIS
  Run a long job on Windows outside the Claude Code harness, then check on it.

.DESCRIPTION
  start   Writes your command to command.cmd and a small wrapper run.cmd, and
          launches the wrapper as a separate hidden process. The launcher
          returns at once; the job keeps running when the shell that started
          it is closed or killed. The wrapper runs command.cmd in its own cmd
          process (stdin from NUL), and when that ends it writes done.txt with
          the exit code.
  status  Prints the state of a job: running, done (with the exit code) or
          died (the process is gone and never wrote done.txt).
  wait    Polls until the job is done or died, prints the result, exits.
          Meant as the command of a monitor or a background shell.

  Files of a job, in <Root>\<Name>\: command.cmd, run.cmd, job.json,
  output.log, done.txt.

  Exit codes of status and wait:
    0 done, command exited 0     1 done, command exited non-zero
    3 died (or state unknown)    4 still running (status) / timed out (wait)
    6 no such job                2 bad arguments, refused or failed
  start exits 0 when the job was launched, 2 otherwise.

.EXAMPLE
  .\long-task.ps1 start -Name archive -Command 'robocopy C:\data D:\backup /E'
  .\long-task.ps1 wait -Name archive
#>
# No param() block on purpose. PowerShell's own parameter binding fails with
# exit 1 on a typo, a repeated or ambiguous option or a missing value, and 1
# here means "the job failed". So every argument arrives in $args and is
# checked by hand; anything wrong exits 2.
#
#   <start|status|wait> -Name <name> [-Command <cmd>] [-WorkDir <dir>]
#     [-Root <dir>] [-Replace] [-PollSeconds <1-3600>] [-TimeoutMinutes <n>] [-Json]
#
# -Command   start: the command, in cmd syntax; several lines allowed; a
#            literal percent sign is %%.
# -WorkDir   start: folder the command runs in (default: current folder).
# -Root      folder holding the job folders (default: $env:LONG_TASK_ROOT,
#            else <local app data>\long-tasks); -Root wins over the variable.
# -Replace   start: move a finished or dead job of the same name aside to
#            <name>~<time stamp> instead of refusing. Never deletes.
# -PollSeconds, -TimeoutMinutes   wait: seconds between checks (default 30)
#            and a limit in minutes (default 0 = none).
# -Json      status / wait: print the state as one JSON line.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Action = $null; $Name = $null; $Command = $null; $WorkDir = $null; $Root = $null
$PollSeconds = '30'; $TimeoutMinutes = '0'; $Replace = $false; $Json = $false
# Before parsing, only to decide whether an error message should be JSON.
foreach ($a in $args) { if ("$a" -match '^-(?i:json)(:.*)?\z') { $Json = $true } }

function Fail([string]$Message) {
  [Console]::Error.WriteLine("long-task: $Message")
  if ($Json) {
    $o = [ordered]@{ name = $Name; state = 'error'; exit = $null; detail = $Message; dir = $null }
    Write-Output ((New-Object psobject -Property $o) | ConvertTo-Json -Compress)
  }
  exit 2
}

# An array passed in-process would be joined into one string; refuse it.
foreach ($a in $args) { if ($a -is [array]) { Fail "each argument must be a single value, not a list ('$($a -join ', ')')" } }
$argList = @($args | ForEach-Object { "$_" })

$valueOptions = @('name', 'command', 'workdir', 'root', 'pollseconds', 'timeoutminutes')
$switchOptions = @('replace', 'json')
$seen = @{}
$i = 0
while ($i -lt $argList.Count) {
  $tok = $argList[$i]
  if ($i -eq 0) {
    if ($tok -notin @('start', 'status', 'wait')) { Fail "the first argument must be start, status or wait (got '$tok')" }
    $Action = $tok.ToLowerInvariant(); $i++; continue
  }
  if ($tok -notmatch '^-([A-Za-z]+):?\z') { Fail "unexpected argument '$tok' (options are -Name, -Command, -WorkDir, -Root, -Replace, -PollSeconds, -TimeoutMinutes, -Json)" }
  $opt = $Matches[1].ToLowerInvariant()
  if ($seen.ContainsKey($opt)) { Fail "-$opt is given twice" }
  $seen[$opt] = $true
  if ($switchOptions -contains $opt) {
    if ($tok.EndsWith(':')) { Fail "-$opt is a switch and takes no value" }
    if ($opt -eq 'replace') { $Replace = $true } else { $Json = $true }
    $i++; continue
  }
  if ($valueOptions -notcontains $opt) { Fail "unknown option '$tok'" }
  if ($i + 1 -ge $argList.Count) { Fail "-$opt needs a value" }
  $val = $argList[$i + 1]
  switch ($opt) {
    'name'           { $Name = $val }
    'command'        { $Command = $val }
    'workdir'        { $WorkDir = $val }
    'root'           { $Root = $val }
    'pollseconds'    { $PollSeconds = $val }
    'timeoutminutes' { $TimeoutMinutes = $val }
  }
  $i += 2
}
if (-not $Action) { Fail "the first argument must be start, status or wait" }
if ($Action -ne 'start') {
  foreach ($o in @('command', 'workdir', 'replace')) { if ($seen.ContainsKey($o)) { Fail "-$o is only for start" } }
}
if (-not $Name) { Fail "-Name is required" }
$n = 0
if (-not [int]::TryParse($PollSeconds, [ref]$n) -or $n -lt 1 -or $n -gt 3600) { Fail "-PollSeconds must be a whole number from 1 to 3600" }
$PollSeconds = $n
if (-not [int]::TryParse($TimeoutMinutes, [ref]$n) -or $n -lt 0 -or $n -gt 100000) { Fail "-TimeoutMinutes must be a whole number from 0 to 100000" }
$TimeoutMinutes = $n

# Letters, digits, dot, dash, underscore; no leading or trailing dot (Windows
# drops a trailing dot, so 'job.' would be the folder of 'job'); \z, not $,
# so a trailing newline does not slip through.
if ($Name -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9._-]{0,62}[A-Za-z0-9_-])?\z') {
  Fail "name must be 1-64 characters: letters, digits, dot, dash, underscore; it must start with a letter or digit and must not end with a dot"
}
# Reserved device names (con, nul, com1.txt ...) are not real folders.
if ($Name -match '^(?i:con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?\z') {
  Fail "'$Name' is a reserved device name on Windows; pick another name"
}

function Resolve-UserPath([string]$Path) {
  # Relative paths are relative to the PowerShell location (after cd), not to
  # the process working folder.
  return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

try {
  if (-not $Root) { $Root = $env:LONG_TASK_ROOT }
  if (-not $Root) {
    $Root = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'long-tasks'
  }
  $Root = [IO.Path]::GetFullPath((Resolve-UserPath $Root))
} catch {
  Fail "cannot use the root folder '$Root': $($_.Exception.Message)"
}
if ($Root -match '[%"]') { Fail "the root folder path must not contain % or a double quote" }
# cmd cannot use a UNC path as its current folder, and the wrapper runs there.
if ($Root.StartsWith('\\')) { Fail "the root folder must be on a drive letter, not a UNC path ($Root); map a drive first" }

$JobDir   = Join-Path $Root $Name
$JobFile  = Join-Path $JobDir 'job.json'
$DoneFile = Join-Path $JobDir 'done.txt'
$LogFile  = Join-Path $JobDir 'output.log'
$RunFile  = Join-Path $JobDir 'run.cmd'
$CmdFile  = Join-Path $JobDir 'command.cmd'

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-StartTicks([System.Diagnostics.Process]$Process) {
  try { return $Process.StartTime.ToUniversalTime().Ticks } catch { return [long]0 }
}

function Read-JobFile {
  if (-not (Test-Path -LiteralPath $JobFile)) { return $null }
  try { return ([IO.File]::ReadAllText($JobFile) | ConvertFrom-Json) } catch { return $null }
}

function Get-Prop($Object, [string]$Prop) {
  if ($null -eq $Object) { return $null }
  if ($Object.PSObject.Properties.Name -contains $Prop) { return $Object.$Prop }
  return $null
}

# Returns $null (no done.txt from this job), or the exit code, or
# [int]::MinValue when done.txt is from this job but has no readable code.
function Read-Done($Job) {
  if (-not (Test-Path -LiteralPath $DoneFile)) { return $null }
  $text = ''
  try { $text = [IO.File]::ReadAllText($DoneFile) } catch { $text = '' }
  $token = Get-Prop $Job 'token'
  if ($token) {
    $t = [regex]::Match($text, '(?m)^token=(\S+)\s*$')
    if (-not $t.Success -or $t.Groups[1].Value -ne $token) { return $null }
  }
  $m = [regex]::Match($text, '(?m)^exit=(-?\d+)\s*$')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  return [int]::MinValue
}

function Test-JobAlive($Job) {
  $jobPid = Get-Prop $Job 'pid'
  if (-not $jobPid) { return $false }
  $p = Get-Process -Id ([int]$jobPid) -ErrorAction SilentlyContinue
  if (-not $p) { return $false }
  # The same PID can belong to a new process after the job ended.
  $ticks = [long](Get-Prop $Job 'processStartTicks')
  if ($ticks -eq 0) { return $false }
  return ((Get-StartTicks $p) -eq $ticks)
}

# Used only when no PID was recorded: look for a cmd.exe running this run.cmd.
function Find-WrapperProcess {
  try {
    $all = @(Get-CimInstance Win32_Process -Filter "Name = 'cmd.exe'" -ErrorAction Stop)
  } catch { return $null }
  foreach ($p in $all) {
    if ($p.CommandLine -and $p.CommandLine.IndexOf($RunFile, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $p.ProcessId }
  }
  return $null
}

# A start (or -Replace) of this name holds the lock right now.
function Test-StartInProgress {
  $lockFile = Join-Path $Root ".lock-$Name"
  if (-not (Test-Path -LiteralPath $lockFile -PathType Leaf)) { return $false }
  try {
    $fs = New-Object IO.FileStream($lockFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    $fs.Dispose()
    return $false
  } catch [IO.FileNotFoundException] { return $false
  } catch { return $true }
}

# The wrapper is gone, but the command it started may still run (someone
# killed only the wrapper). Its process has the wrapper as parent and was
# created after it.
function Find-OrphanCommand($Job) {
  $jobPid = Get-Prop $Job 'pid'
  $ticks = [long](Get-Prop $Job 'processStartTicks')
  if (-not $jobPid -or $ticks -eq 0) { return $null }
  try {
    $kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $([int]$jobPid)" -ErrorAction Stop)
  } catch { return $null }
  # Only the cmd.exe this wrapper started: it carries the job's token on its
  # command line, so the child of another job that got the same PID is not it.
  $limit = $ticks + [TimeSpan]::FromSeconds(30).Ticks
  foreach ($k in $kids) {
    $token = Get-Prop $Job 'token'
    if ($k.Name -ne 'cmd.exe' -or -not $k.CommandLine -or -not $token -or $k.CommandLine.IndexOf("lt-$token") -lt 0) { continue }
    if (-not $k.CreationDate) { continue }
    $c = $k.CreationDate.ToUniversalTime().Ticks
    if ($c -ge $ticks -and $c -le $limit) { return $k.ProcessId }
  }
  return $null
}

function Get-JobState {
  # Mid-way through a start or -Replace the folder can be missing, or job.json
  # can come from the old folder and done.txt from the new one. That is not a
  # dead job: a bad-looking answer is only given once it reads the same twice
  # in a row with no start in progress.
  $s = Get-JobStateOnce
  for ($i = 0; $i -lt 10; $i++) {
    if ($s.state -notin @('missing', 'died', 'unknown')) { return $s }
    if (Test-StartInProgress) {
      $s = @{ state = 'running'; code = 4; exit = $null; detail = 'a start of this name is in progress' }
      Start-Sleep -Milliseconds 300
      $s2 = Get-JobStateOnce
      if ($s2.state -notin @('missing', 'died', 'unknown')) { return $s2 }
      continue
    }
    Start-Sleep -Milliseconds 300
    $s2 = Get-JobStateOnce
    if ($s2.state -eq $s.state -and $s2.detail -eq $s.detail -and -not (Test-StartInProgress)) { return $s2 }
    $s = $s2
  }
  return $s
}

function Get-JobStateOnce {
  if (-not (Test-Path -LiteralPath $JobDir -PathType Container)) {
    return @{ state = 'missing'; code = 6; exit = $null; detail = "no job folder $JobDir" }
  }
  $job = Read-JobFile
  # The wrapper is alive -> running, whatever files the command wrote. The
  # wrapper writes done.txt before it exits, so once it is gone, done.txt
  # (with this job's token) is either there or will never come.
  if (Test-JobAlive $job) {
    return @{ state = 'running'; code = 4; exit = $null; detail = "pid $($job.pid)" }
  }
  $rc = Read-Done $job
  if ($null -ne $rc) {
    if ($rc -eq [int]::MinValue) {
      return @{ state = 'done'; code = 1; exit = $null; detail = 'done.txt has no exit code' }
    }
    $code = 1
    if ($rc -eq 0) { $code = 0 }
    return @{ state = 'done'; code = $code; exit = $rc; detail = '' }
  }
  if (-not (Get-Prop $job 'pid')) {
    $found = Find-WrapperProcess
    if ($found) {
      return @{ state = 'running'; code = 4; exit = $null; detail = "pid $found (found by its run.cmd; job.json has no pid)" }
    }
    return @{ state = 'unknown'; code = 3; exit = $null; detail = 'no process id was recorded and no process runs this job (the launcher stopped early?)' }
  }
  $orphan = Find-OrphanCommand $job
  if ($orphan) {
    return @{ state = 'running'; code = 4; exit = $null; detail = "the wrapper (pid $($job.pid)) was killed but the command (pid $orphan) still runs; no done.txt will be written, so this job will end as died. Stop it with: taskkill /PID $orphan /T /F" }
  }
  return @{ state = 'died'; code = 3; exit = $null; detail = "pid $($job.pid) is gone and done.txt was never written (killed, crashed or the machine restarted)" }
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
  $out = @($line)
  if ($S.state -in @('done', 'died', 'unknown') -and $S.code -ne 0 -and (Test-Path -LiteralPath $LogFile)) {
    try {
      $tail = @(Get-Content -LiteralPath $LogFile -Tail 5 -Encoding UTF8 -ErrorAction Stop)
      foreach ($t in $tail) { $out += "  | $t" }
    } catch { }
  }
  # One write, so a monitor gets the whole result as one event.
  Write-Output ($out -join [Environment]::NewLine)
}

function Write-JobFile($Job) {
  [IO.File]::WriteAllText($JobFile, ((New-Object psobject -Property $Job) | ConvertTo-Json), $Utf8NoBom)
}

switch ($Action) {
  'start' {
    if (-not $Command -or -not $Command.Trim()) { Fail "start needs -Command" }
    try {
      if (-not $WorkDir) { $WorkDir = (Get-Location).ProviderPath } else { $WorkDir = Resolve-UserPath $WorkDir }
    } catch { Fail "cannot use the work folder '$WorkDir': $($_.Exception.Message)" }
    if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) { Fail "work folder not found: $WorkDir" }
    $WorkDir = (Resolve-Path -LiteralPath $WorkDir).ProviderPath
    if ($WorkDir -match '[%"]') { Fail "the work folder path must not contain % or a double quote" }

    $body = ($Command -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
    foreach ($l in $body) {
      # cmd silently cuts longer lines, which would change the command.
      # Checked before anything on disk is touched.
      if ($l.Length -gt 8000) { Fail "a command line is $($l.Length) characters long; cmd cuts lines over 8191, so keep each line under 8000 (put long commands in a script file)" }
    }

    $lock = $null
    try {
      New-Item -ItemType Directory -Path $Root -Force | Out-Null
      # One start per name at a time. The lock file goes away when this
      # process ends, even if it is killed. Job names never start with a dot
      # and never contain ~, so neither the lock nor an aside folder can
      # clash with another job.
      try {
        $lock = New-Object IO.FileStream((Join-Path $Root ".lock-$Name"), [IO.FileMode]::OpenOrCreate,
          [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
      } catch {
        $hr = 0
        if ($_.Exception.InnerException) { $hr = $_.Exception.InnerException.HResult } else { $hr = $_.Exception.HResult }
        if (($hr -band 0xFFFF) -eq 32) { Fail "another start of '$Name' is in progress" }
        Fail "cannot create the lock file in $Root : $($_.Exception.Message)"
      }

      if (Test-Path -LiteralPath $JobDir) {
        # We hold the lock ourselves, so ask without the in-progress check.
        $s = Get-JobStateOnce
        if ($s.state -eq 'running') { Fail "job '$Name' is still running ($($s.detail))" }
        if (-not $Replace) { Fail "job '$Name' already exists ($($s.state)); use -Replace to move it aside, or another name" }
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
        $aside = Join-Path $Root "$Name~$stamp"
        $n = 1
        while (Test-Path -LiteralPath $aside) { $aside = Join-Path $Root "$Name~$stamp-$n"; $n++ }
        # One rename of the whole folder: it moves completely or not at all.
        try { [IO.Directory]::Move($JobDir, $aside) }
        catch { Fail "cannot move the old job folder aside (a file in it may still be in use): $($_.Exception.Message)" }
        Write-Output "long-task ${Name}: previous job moved to $aside"
      }
      New-Item -ItemType Directory -Path $JobDir | Out-Null

      $token = [guid]::NewGuid().ToString('N')
      $comspec = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
      # '@echo off' first, as in any batch file; 'echo on' in the command undoes
      # it. The command changes to the work folder itself (exit code 267, the
      # Windows code for "invalid directory", when that fails).
      $head = @('@echo off', "cd /d `"$WorkDir`" || exit /b 267")
      [IO.File]::WriteAllText($CmdFile, (($head + $body) -join "`r`n") + "`r`n", $Utf8NoBom)

      # The command runs in its own cmd process: its variables, labels,
      # goto and exit cannot touch the wrapper. stdin is NUL, so a
      # "Terminate batch job (Y/N)?" prompt cannot hang the job.
      # Paths inside the wrapper are always fully quoted or relative: the
      # command is started as .\command.cmd from the job folder, so a root
      # like C:\R&D cannot split the line. An ERRORLEVEL variable inherited
      # from the environment would hide the real exit code, so it is cleared.
      $lines = @(
        '@echo off',
        'set "ERRORLEVEL="',
        'chcp 65001 >nul',
        'cd /d "%~dp0"',
        "`"$comspec`" /d /c .\command.cmd lt-$token <nul >`"%~dp0output.log`" 2>&1",
        '>"%~dp0done.tmp" echo exit=%ERRORLEVEL%',
        ">>`"%~dp0done.tmp`" echo token=$token",
        '>>"%~dp0done.tmp" echo finished=%DATE% %TIME%',
        'move /y "%~dp0done.tmp" "%~dp0done.txt" >nul',
        'exit /b 0'
      )
      [IO.File]::WriteAllText($RunFile, (($lines -join "`r`n") + "`r`n"), $Utf8NoBom)

      $job = [ordered]@{
        name = $Name; command = $Command; workDir = $WorkDir; token = $token
        started = (Get-Date).ToString('o'); pid = $null; processStartTicks = 0
      }
      Write-JobFile $job

      $proc = Start-Process -FilePath $comspec -ArgumentList "/d /s /c `"`"$RunFile`" <nul`"" -WindowStyle Hidden -PassThru

      $job.pid = $proc.Id
      $job.processStartTicks = Get-StartTicks $proc
      Write-JobFile $job
    } catch {
      Fail "start failed: $($_.Exception.Message)"
    } finally {
      if ($lock) { $lock.Dispose() }
    }

    if ($Json) {
      $o = [ordered]@{ name = $Name; state = 'started'; exit = $null; detail = "pid $($job.pid)"; dir = $JobDir }
      Write-Output ((New-Object psobject -Property $o) | ConvertTo-Json -Compress)
      exit 0
    }
    Write-Output "long-task ${Name}: started, pid $($job.pid)"
    Write-Output "  folder: $JobDir"
    Write-Output "  check:  long-task.ps1 status -Name $Name    wait: long-task.ps1 wait -Name $Name"
    Write-Output "  stop:   taskkill /PID $($job.pid) /T /F"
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
      $sleep = $PollSeconds
      if ($deadline) {
        $left = [int][math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
        if ($left -lt $sleep) { $sleep = [math]::Max(1, $left) }
      }
      Start-Sleep -Seconds $sleep
    }
    Write-State $s
    exit $s.code
  }
}
