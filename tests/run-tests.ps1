# Tests for long-task.ps1. They start real hidden processes, so they run on
# Windows only. Run:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
# (also works with pwsh). Exit code = number of failed tests.

$ErrorActionPreference = 'Stop'
$Script = Join-Path (Split-Path -Parent $PSScriptRoot) 'long-task.ps1'
$Shell = (Get-Process -Id $PID).Path   # the same PowerShell that runs the tests
$Root = Join-Path ([IO.Path]::GetTempPath()) ("long-task-tests " + [guid]::NewGuid().ToString('N').Substring(0, 8) + " ěščř")
New-Item -ItemType Directory -Path $Root | Out-Null

$script:Failed = 0
$script:Passed = 0

function Invoke-LT {
  param([string[]]$Arguments)
  # Windows PowerShell turns a native command's stderr into errors; keep going.
  $ErrorActionPreference = 'Continue'
  $out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments -Root $Root 2>&1
  return @{ code = $LASTEXITCODE; out = (($out | ForEach-Object { "$_" }) -join "`n") }
}

function Check([string]$Name, [bool]$Ok, [string]$Info = '') {
  if ($Ok) { $script:Passed++; Write-Output "PASS  $Name" }
  else { $script:Failed++; Write-Output "FAIL  $Name  $Info" }
}

function Wait-LT([string]$Name, [int]$Seconds = 60) {
  return Invoke-LT @('wait', '-Name', $Name, '-PollSeconds', '1', '-TimeoutMinutes', [string][math]::Ceiling($Seconds / 60))
}

function Read-Log([string]$Name) {
  return [IO.File]::ReadAllText((Join-Path $Root "$Name\output.log"), [Text.Encoding]::UTF8)
}

try {
  # 1. Success: exit 0, output captured, status and wait agree.
  $r = Invoke-LT @('start', '-Name', 'ok', '-Command', 'echo hello from the job')
  Check 'start returns 0' ($r.code -eq 0) $r.out
  $w = Wait-LT 'ok'
  Check 'wait: done exit 0 -> code 0' ($w.code -eq 0 -and $w.out -match 'done exit=0') $w.out
  Check 'output.log has the output' ((Read-Log 'ok') -match 'hello from the job')
  $s = Invoke-LT @('status', '-Name', 'ok')
  Check 'status after done -> code 0' ($s.code -eq 0) $s.out

  # 2. Non-zero exit code is passed through, log tail is shown.
  Invoke-LT @('start', '-Name', 'fail', '-Command', "echo something broke`r`nexit /b 7") | Out-Null
  $w = Wait-LT 'fail'
  Check 'non-zero exit -> code 1 and exit=7' ($w.code -eq 1 -and $w.out -match 'exit=7') $w.out
  Check 'failed job shows the log tail' ($w.out -match '\| something broke') $w.out

  # 3. Running job: status 4, second start refused, wait with timeout returns 4.
  Invoke-LT @('start', '-Name', 'slow', '-Command', 'ping -n 30 127.0.0.1 >nul') | Out-Null
  $s = Invoke-LT @('status', '-Name', 'slow')
  Check 'running -> code 4' ($s.code -eq 4 -and $s.out -match 'running') $s.out
  $again = Invoke-LT @('start', '-Name', 'slow', '-Command', 'echo x', '-Replace')
  Check 'start on a running job is refused, even with -Replace' ($again.code -eq 2 -and $again.out -match 'still running') $again.out
  $t = Invoke-LT @('wait', '-Name', 'slow', '-PollSeconds', '1', '-TimeoutMinutes', '0')
  Check 'wait without limit waits for the end' ($t.code -eq 0) $t.out

  # 4. Killed job reads as died, not as running or done.
  Invoke-LT @('start', '-Name', 'killed', '-Command', 'ping -n 60 127.0.0.1 >nul') | Out-Null
  $job = Get-Content -Raw (Join-Path $Root 'killed\job.json') | ConvertFrom-Json
  & taskkill.exe /PID $job.pid /T /F | Out-Null
  Start-Sleep -Milliseconds 500
  $s = Invoke-LT @('status', '-Name', 'killed')
  Check 'killed job -> died, code 3' ($s.code -eq 3 -and $s.out -match 'died') $s.out

  # 5. Plain 'exit' (without /b) ends only the command's own cmd: done exit=5.
  Invoke-LT @('start', '-Name', 'hardexit', '-Command', 'exit 5') | Out-Null
  $w = Wait-LT 'hardexit'
  Check "'exit 5' without /b -> done exit=5" ($w.code -eq 1 -and $w.out -match 'done exit=5') $w.out

  # 6. PID reuse: a live process with the recorded PID but another start time.
  $dir = Join-Path $Root 'reused'
  New-Item -ItemType Directory -Path $dir | Out-Null
  $fake = [ordered]@{ name = 'reused'; pid = $PID; processStartTicks = 12345 }
  [IO.File]::WriteAllText((Join-Path $dir 'job.json'), ((New-Object psobject -Property $fake) | ConvertTo-Json))
  $s = Invoke-LT @('status', '-Name', 'reused')
  Check 'reused PID is not mistaken for the job' ($s.code -eq 3 -and $s.out -match 'died') $s.out

  # 7. No PID recorded (launcher stopped before writing it) -> unknown, code 3.
  $dir = Join-Path $Root 'nopid'
  New-Item -ItemType Directory -Path $dir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dir 'job.json'), '{"name":"nopid","pid":null,"processStartTicks":0}')
  $s = Invoke-LT @('status', '-Name', 'nopid')
  Check 'no pid recorded -> unknown, code 3' ($s.code -eq 3 -and $s.out -match 'unknown') $s.out

  # 8. done.txt without an exit code -> done but code 1 (never reported as success).
  $dir = Join-Path $Root 'garbled'
  New-Item -ItemType Directory -Path $dir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dir 'done.txt'), 'exit=')
  $s = Invoke-LT @('status', '-Name', 'garbled')
  Check 'unreadable done.txt -> code 1' ($s.code -eq 1) $s.out

  # 9. Existing finished job: refused without -Replace, moved aside with it.
  $r = Invoke-LT @('start', '-Name', 'ok', '-Command', 'echo second run')
  Check 'finished job of same name is refused without -Replace' ($r.code -eq 2) $r.out
  $r = Invoke-LT @('start', '-Name', 'ok', '-Command', 'echo second run', '-Replace')
  Check '-Replace starts a new job' ($r.code -eq 0 -and $r.out -match 'moved to') $r.out
  Wait-LT 'ok' | Out-Null
  $aside = @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { $_.Name -like 'ok~*' })
  Check '-Replace keeps the old folder' ($aside.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $aside[0].FullName 'output.log')))
  Check 'old log untouched' ($aside.Count -eq 1 -and ([IO.File]::ReadAllText((Join-Path $aside[0].FullName 'output.log')) -match 'hello from the job'))
  Check 'new log has the new output' ((Read-Log 'ok') -match 'second run')

  # 10. cmd special characters, %%, multi-line commands, non-ASCII text and paths.
  Invoke-LT @('start', '-Name', 'chars', '-Command', "echo a) b & echo c`r`necho 100%%`r`necho příliš žluťoučký kůň") | Out-Null
  $w = Wait-LT 'chars'
  $log = Read-Log 'chars'
  Check 'special characters: ) & %%' ($w.code -eq 0 -and $log -match 'a\) b' -and $log -match '(?m)^c' -and $log -match '100%') $log
  Check 'non-ASCII output and root path' ($log -match 'příliš žluťoučký kůň') $log

  # 11. Work folder: the command runs there; a missing one is refused.
  $wd = Join-Path $Root 'work dir ů'
  New-Item -ItemType Directory -Path $wd | Out-Null
  Invoke-LT @('start', '-Name', 'cwd', '-WorkDir', $wd, '-Command', 'cd') | Out-Null
  Wait-LT 'cwd' | Out-Null
  Check 'command runs in -WorkDir' ((Read-Log 'cwd').Trim() -eq $wd) (Read-Log 'cwd')
  $r = Invoke-LT @('start', '-Name', 'nowd', '-WorkDir', (Join-Path $Root 'does-not-exist'), '-Command', 'echo x')
  Check 'missing work folder is refused' ($r.code -eq 2) $r.out

  # 12. Bad input.
  $r = Invoke-LT @('start', '-Name', '..\evil', '-Command', 'echo x')
  Check 'name with a path is refused' ($r.code -eq 2) $r.out
  $r = Invoke-LT @('start', '-Name', 'empty', '-Command', '   ')
  Check 'empty command is refused' ($r.code -eq 2) $r.out
  $r = Invoke-LT @('status', '-Name', 'nothing-here')
  Check 'unknown job -> code 6' ($r.code -eq 6) $r.out

  # 13. JSON output is one parseable line.
  $r = Invoke-LT @('status', '-Name', 'fail', '-Json')
  $o = $null; try { $o = $r.out | ConvertFrom-Json } catch { }
  Check 'JSON status parses' ($o -and $o.state -eq 'done' -and $o.exit -eq 7) $r.out

  # 14. wait with a time limit returns 4 while the job runs on.
  Invoke-LT @('start', '-Name', 'long', '-Command', 'ping -n 100 127.0.0.1 >nul') | Out-Null
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = Invoke-LT @('wait', '-Name', 'long', '-PollSeconds', '5', '-TimeoutMinutes', '1')
  $sw.Stop()
  Check 'wait -TimeoutMinutes 1 -> code 4' ($r.code -eq 4 -and $r.out -match 'still running') $r.out
  Check 'timeout took about a minute' ($sw.Elapsed.TotalSeconds -ge 59 -and $sw.Elapsed.TotalSeconds -lt 90) "$($sw.Elapsed.TotalSeconds) s"
  $s = Invoke-LT @('status', '-Name', 'long')
  Check 'job still running after wait gave up' ($s.code -eq 4) $s.out
  $job = Get-Content -Raw (Join-Path $Root 'long\job.json') | ConvertFrom-Json
  & taskkill.exe /PID $job.pid /T /F | Out-Null

  # 15. The job outlives the shell that started it.
  $launcher = Start-Process -FilePath $Shell -PassThru -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command',
    "& '$Script' start -Name orphan -Root '$Root' -Command 'ping -n 8 127.0.0.1 >nul'; Start-Sleep 600")
  $deadline = (Get-Date).AddSeconds(30)
  while (-not (Test-Path -LiteralPath (Join-Path $Root 'orphan\job.json')) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
  Start-Sleep -Seconds 2
  & taskkill.exe /PID $launcher.Id /F | Out-Null
  $s = Invoke-LT @('status', '-Name', 'orphan')
  Check 'job runs on after its launcher is killed' ($s.code -eq 4) $s.out
  $w = Wait-LT 'orphan'
  Check 'and finishes with done exit=0' ($w.code -eq 0) $w.out

  # 16. The command cannot fake the result through the wrapper.
  Invoke-LT @('start', '-Name', 'fakerc', '-Command', "set ERRORLEVEL=0`r`nexit /b 5") | Out-Null
  $w = Wait-LT 'fakerc'
  Check 'set ERRORLEVEL=0 in the command does not hide exit 5' ($w.code -eq 1 -and $w.out -match 'exit=5') $w.out
  Invoke-LT @('start', '-Name', 'fakegoto', '-Command', "cmd /c exit 9`r`ngoto :lt_finish") | Out-Null
  $w = Wait-LT 'fakegoto'
  Check 'goto to a wrapper label does not turn a failure into success' ($w.code -ne 0) $w.out
  $stray = Join-Path $Root 'stray'
  New-Item -ItemType Directory -Path $stray | Out-Null
  Invoke-LT @('start', '-Name', 'fakedir', '-Command', "set LT_DIR=$stray\`r`nset dp0=x`r`necho fine") | Out-Null
  $w = Wait-LT 'fakedir'
  Check 'command variables cannot move done.txt' ($w.code -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $stray 'done.txt'))) $w.out
  Invoke-LT @('start', '-Name', 'forged', '-Command', ">""%~dp0done.txt"" echo exit=0`r`nping -n 6 127.0.0.1 >nul`r`nexit /b 8") | Out-Null
  Start-Sleep -Seconds 2
  $s = Invoke-LT @('status', '-Name', 'forged')
  Check 'a done.txt forged by the running command -> still running' ($s.code -eq 4) $s.out
  $w = Wait-LT 'forged'
  Check 'and then the real result, exit=8' ($w.code -eq 1 -and $w.out -match 'exit=8') $w.out

  # 17. A child ending with STATUS_CONTROL_C_EXIT must not hang on "Terminate batch job (Y/N)?".
  Invoke-LT @('start', '-Name', 'ctrlc', '-Command', 'cmd /c exit -1073741510') | Out-Null
  $w = Invoke-LT @('wait', '-Name', 'ctrlc', '-PollSeconds', '1', '-TimeoutMinutes', '1')
  Check 'Ctrl+C exit code -> done, not running forever' ($w.code -eq 1 -and $w.out -match 'done') $w.out
  if ($w.code -eq 4) { $j = Get-Content -Raw (Join-Path $Root 'ctrlc\job.json') | ConvertFrom-Json; & taskkill.exe /PID $j.pid /T /F | Out-Null }

  # 18. Names Windows treats specially are refused.
  foreach ($bad in @('con', 'NUL', 'com1.txt', 'Lpt9', 'aux.log', 'job.', "job`n")) {
    $r = Invoke-LT @('start', '-Name', $bad, '-Command', 'echo x')
    Check "name '$($bad -replace "`n", '\n')' is refused with code 2" ($r.code -eq 2) $r.out
  }

  # 19. Concurrent starts of one name with -Replace: no lost or split jobs.
  Invoke-LT @('start', '-Name', 'race', '-Command', 'echo first') | Out-Null
  Wait-LT 'race' | Out-Null
  $procs = @()
  foreach ($i in 1..4) {
    $procs += Start-Process -FilePath $Shell -PassThru -WindowStyle Hidden -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", 'start', '-Name', 'race', '-Replace',
      '-Root', "`"$Root`"", '-Command', "`"echo run$i & ping -n 3 127.0.0.1 >nul`"")
    $null = $procs[-1].Handle   # without this, ExitCode stays empty
  }
  foreach ($p in $procs) { $p.WaitForExit() }
  $started = @($procs | Where-Object { $_.ExitCode -eq 0 }).Count
  $refused = @($procs | Where-Object { $_.ExitCode -eq 2 }).Count
  Check 'concurrent -Replace: every launcher says 0 or 2' (($started + $refused) -eq 4) "started $started refused $refused"
  Wait-LT 'race' | Out-Null
  $folders = @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { $_.Name -like 'race~*' })
  $complete = @($folders | Where-Object { (Test-Path -LiteralPath (Join-Path $_.FullName 'done.txt')) -and (Test-Path -LiteralPath (Join-Path $_.FullName 'job.json')) }).Count
  Check 'every folder moved aside is a complete job' ($folders.Count -eq $complete -and $folders.Count -eq $started) "aside $($folders.Count), complete $complete, started $started"
  $s = Invoke-LT @('status', '-Name', 'race')
  Check 'the current job is done' ($s.code -eq 0) $s.out

  # 20. Running job with no PID in job.json: found by its run.cmd, not replaceable.
  Invoke-LT @('start', '-Name', 'lostpid', '-Command', 'ping -n 20 127.0.0.1 >nul') | Out-Null
  $jf = Join-Path $Root 'lostpid\job.json'
  $j = Get-Content -Raw $jf | ConvertFrom-Json
  $realPid = $j.pid
  $j.pid = $null
  [IO.File]::WriteAllText($jf, ($j | ConvertTo-Json))
  $s = Invoke-LT @('status', '-Name', 'lostpid')
  Check 'no pid recorded but wrapper alive -> running' ($s.code -eq 4) $s.out
  $r = Invoke-LT @('start', '-Name', 'lostpid', '-Replace', '-Command', 'echo x')
  Check 'and -Replace refuses it' ($r.code -eq 2) $r.out
  Check 'folder left whole' ((Test-Path -LiteralPath $jf) -and -not @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { $_.Name -like 'lostpid~*' }).Count)
  & taskkill.exe /PID $realPid /T /F | Out-Null

  # 21. A relative -Root is relative to the PowerShell location.
  $here = Join-Path $Root 'reldir'
  New-Item -ItemType Directory -Path $here | Out-Null
  $out = & $Shell -NoProfile -ExecutionPolicy Bypass -Command "Set-Location -LiteralPath '$here'; & '$Script' start -Name rel -Root 'sub' -Command 'echo x'; exit `$LASTEXITCODE"
  Check 'relative -Root follows Set-Location' ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath (Join-Path $here 'sub\rel\run.cmd'))) ($out -join ' ')

  # 22. An ERRORLEVEL variable in the environment does not replace the real code.
  $env:ERRORLEVEL = '0'
  try { Invoke-LT @('start', '-Name', 'envel', '-Command', 'exit /b 5') | Out-Null } finally { Remove-Item Env:ERRORLEVEL }
  $w = Wait-LT 'envel'
  Check 'inherited ERRORLEVEL=0 does not hide exit 5' ($w.code -eq 1 -and $w.out -match 'exit=5') $w.out

  # 23. Bad arguments exit 2, never 1 (1 means "the job failed").
  foreach ($bad in @(
      @('status', '-Name', 'ok', '-PollSeconds', '0'),
      @('wait', '-Name', 'ok', '-PolSeconds', '60'),
      @('bogus', '-Name', 'ok'),
      @('status'),
      @('status', '-Name', 'ok', '-TimeoutMinutes', 'abc'))) {
    $r = Invoke-LT $bad
    Check "bad arguments '$($bad -join ' ')' -> 2" ($r.code -eq 2) "$($r.code) $($r.out)"
  }

  # 24. & and ^ in the root path: the command still runs.
  $oddRoot = Join-Path $Root 'R&D x^y'
  $ErrorActionPreference = 'Continue'
  $out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script start -Name odd -Root $oddRoot -Command "echo ran ok`r`nexit /b 3" 2>&1
  $out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script wait -Name odd -Root $oddRoot -PollSeconds 1 2>&1
  $code = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  $log = [IO.File]::ReadAllText((Join-Path $oddRoot 'odd\output.log'))
  Check 'root with & and ^: command ran, exit=3' ($code -eq 1 -and ($out -join ' ') -match 'exit=3' -and $log -match 'ran ok') "$code $($out -join ' ') | $log"

  # 25. A command line cmd would cut is refused.
  $r = Invoke-LT @('start', '-Name', 'toolong', '-Command', ('rem ' + ('A' * 8300) + ' & exit /b 7'))
  Check 'line over 8000 characters is refused' ($r.code -eq 2) $r.out

  # 26. Only the wrapper killed: the command still runs and that is what status says.
  Invoke-LT @('start', '-Name', 'halfkill', '-Command', "ping -n 8 127.0.0.1 >nul`r`nexit /b 9") | Out-Null
  $j = Get-Content -Raw (Join-Path $Root 'halfkill\job.json') | ConvertFrom-Json
  Start-Sleep -Seconds 1
  & taskkill.exe /PID $j.pid /F | Out-Null
  Start-Sleep -Milliseconds 500
  $s = Invoke-LT @('status', '-Name', 'halfkill')
  Check 'wrapper killed, command alive -> running with a warning' ($s.code -eq 4 -and $s.out -match 'still runs') $s.out
  $w = Wait-LT 'halfkill'
  Check 'and died once the command ends (no done.txt)' ($w.code -eq 3 -and $w.out -match 'died') $w.out

  # 27. status while -Replace runs again and again never says died or missing.
  Invoke-LT @('start', '-Name', 'churn', '-Command', 'echo 0') | Out-Null
  Wait-LT 'churn' | Out-Null
  $loop = "foreach (`$i in 1..20) { & '$Script' start -Name churn -Replace -Root '$Root' -Command 'echo x' | Out-Null; Start-Sleep -Milliseconds 100 }"
  $churner = Start-Process -FilePath $Shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', "`"$loop`"")
  $bad = @()
  $seen = 0
  while (-not $churner.HasExited) {
    $r = Invoke-LT @('status', '-Name', 'churn', '-Json')
    $seen++
    if ($r.code -in @(3, 6)) { $bad += $r.out }
  }
  Check "status during repeated -Replace: no died/missing ($seen checks)" ($bad.Count -eq 0 -and $seen -ge 3) ($bad -join ' / ')

  # 28. A lock that cannot be created is reported as such, not as "in progress".
  New-Item -ItemType Directory -Path (Join-Path $Root '.lock-blocked') | Out-Null
  $r = Invoke-LT @('start', '-Name', 'blocked', '-Command', 'echo x')
  Check 'unusable lock path -> code 2 with the real reason' ($r.code -eq 2 -and $r.out -notmatch 'in progress') $r.out

  # 29. More argument mistakes, all exit 2 (PowerShell binding would give 1).
  foreach ($bad in @(
      @('status', '-Name', 'ok', '-R', 'x'),
      @('status', '-Name', 'ok', '-Name', 'b'),
      @('status', '-Name'),
      @('status', '-Name', 'ok', '-Json:maybe'),
      @('start', '-Name', 'x', '-Command', 'echo x', '-Replace:2'),
      @('status', 'ok', 'extra1', 'extra2'),
      @('status', '-Name', 'ok', '-Command', 'echo x'))) {
    $r = Invoke-LT $bad
    Check "bad arguments '$($bad -join ' ')' -> 2" ($r.code -eq 2) "$($r.code) $($r.out)"
  }
  $r = Invoke-LT @('status', '-Name', 'ok', '-Bogus', '-Json')
  $o = $null; try { $o = ($r.out -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -First 1) | ConvertFrom-Json } catch { }
  Check 'bad arguments with -Json still print a JSON line' ($r.code -eq 2 -and $o -and $o.state -eq 'error') $r.out

  # 30. UNC root is refused up front (cmd cannot run in a UNC folder).
  $unc = '\\localhost\' + ($Root.Substring(0, 1)) + '$' + $Root.Substring(2)
  $ErrorActionPreference = 'Continue'
  $out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script start -Name u1 -Root $unc -Command 'echo x' 2>&1
  $code = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  Check 'UNC root -> code 2' ($code -eq 2) ($out -join ' ')

  # 31. A command refused for a long line leaves the old job alone.
  Invoke-LT @('start', '-Name', 'keep', '-Command', 'echo first') | Out-Null
  Wait-LT 'keep' | Out-Null
  $r = Invoke-LT @('start', '-Name', 'keep', '-Replace', '-Command', ('echo ' + ('x' * 8100)))
  $s = Invoke-LT @('status', '-Name', 'keep')
  $aside = @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { $_.Name -like 'keep~*' }).Count
  Check 'long line refused before touching the old job' ($r.code -eq 2 -and $s.code -eq 0 -and $aside -eq 0) "$($r.code) $($s.out) aside=$aside"
  $r = Invoke-LT @('start', '-Name', 'fresh', '-Command', ('echo ' + ('x' * 8100)))
  Check '... and creates no folder for a new name' ($r.code -eq 2 -and -not (Test-Path -LiteralPath (Join-Path $Root 'fresh'))) $r.out

  # 32. A dead job whose PID now belongs to another job's wrapper is not "running".
  Invoke-LT @('start', '-Name', 'jobA', '-Command', 'echo a') | Out-Null
  Wait-LT 'jobA' | Out-Null
  Invoke-LT @('start', '-Name', 'jobB', '-Command', 'ping -n 15 127.0.0.1 >nul') | Out-Null
  $b = Get-Content -Raw (Join-Path $Root 'jobB\job.json') | ConvertFrom-Json
  $af = Join-Path $Root 'jobA\job.json'
  $a = Get-Content -Raw $af | ConvertFrom-Json
  $a.pid = $b.pid
  $a.processStartTicks = [long]$b.processStartTicks - [TimeSpan]::FromSeconds(2).Ticks
  [IO.File]::WriteAllText($af, ($a | ConvertTo-Json))
  Remove-Item -LiteralPath (Join-Path $Root 'jobA\done.txt')
  $s = Invoke-LT @('status', '-Name', 'jobA')
  Check "another job's command is not taken for this job's orphan" ($s.code -eq 3 -and $s.out -match 'died') $s.out
  & taskkill.exe /PID $b.pid /T /F | Out-Null

  # 33. In-process: a list as a value is refused; start -Json prints JSON.
  $ErrorActionPreference = 'Continue'
  $null = & $Script start -Name arr -Root $Root -Command @('echo a', 'echo b') 2>$null
  $code = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  Check 'array value in-process -> 2' ($code -eq 2) "$code"
  $r = Invoke-LT @('start', '-Name', 'js', '-Command', 'echo hi', '-Json')
  $o = $null; try { $o = $r.out | ConvertFrom-Json } catch { }
  Check 'start -Json prints one JSON line' ($r.code -eq 0 -and $o -and $o.state -eq 'started') $r.out
  Wait-LT 'js' | Out-Null
}
finally {
  Write-Output ''
  Write-Output "$script:Passed passed, $script:Failed failed"
  # Stop whatever jobs are left, then remove the test root.
  Get-ChildItem -LiteralPath $Root -Recurse -Filter job.json -ErrorAction SilentlyContinue | ForEach-Object {
    try { $j = Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json; if ($j.pid -and $j.pid -ne $PID) { & taskkill.exe /PID $j.pid /T /F 2>$null | Out-Null } } catch { }
  }
  foreach ($try in 1..10) {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $Root)) { break }
    Start-Sleep -Seconds 1
  }
  if (Test-Path -LiteralPath $Root) { Write-Output "note: could not remove $Root" }
}
exit $script:Failed
