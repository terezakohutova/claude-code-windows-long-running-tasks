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

  # 5. 'exit' without /b ends cmd before done.txt: must read as died, not done.
  Invoke-LT @('start', '-Name', 'hardexit', '-Command', 'exit 5') | Out-Null
  $w = Wait-LT 'hardexit'
  Check "'exit 5' without /b -> died" ($w.code -eq 3 -and $w.out -match 'died') $w.out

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
  $aside = @(Get-ChildItem -LiteralPath $Root -Directory | Where-Object { $_.Name -like 'ok.*' })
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
}
finally {
  Write-Output ''
  Write-Output "$script:Passed passed, $script:Failed failed"
  Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $script:Failed
