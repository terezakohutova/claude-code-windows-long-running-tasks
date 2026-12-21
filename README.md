# Claude Code: long-running tasks on Windows

Claude Code can run a command in the background and tell you when it ends. For a few minutes that works well. For a job that runs an hour or more (a large copy, a zip and upload, a build, a dev server) two things on a Windows laptop tend to kill it:

1. **The harness stops background shells when the machine is low on memory.** It happened here with 2 to 7 GB of RAM free on a 32 GB machine, with no error from the job itself: the task simply ends, and the notification says the system was running low on memory. Starting it again the same way ends the same way.
2. **The laptop goes to sleep.** Close the lid or leave it alone on battery, and the job and the Claude Code session pause or drop.

The fix for the first one is to run the job **outside the harness**, as its own process, and have it leave a mark when it is done. The fix for the second is a power setting. This repo has a script for the first and the exact commands for the second, including how to undo them.

## The script

[long-task.ps1](long-task.ps1) runs on Windows PowerShell 5.1 and PowerShell 7, with no modules and no network.

```powershell
# Start: returns at once, the job keeps running in a hidden window
.\long-task.ps1 start -Name archive -Command 'robocopy C:\data D:\backup /E /R:1'

# Check now
.\long-task.ps1 status -Name archive

# Block until it is done (for a monitor or a background shell)
.\long-task.ps1 wait -Name archive
```

`start` writes a small `run.cmd` around your command and launches it with `Start-Process cmd.exe` in a hidden window. That process is not a child the harness tracks, so it keeps running when the shell that started it ends or is killed (a test kills the launcher and checks this). When the command ends, the wrapper writes `done.txt` with the exit code. It writes it under another name first and renames it, so nobody reads a half-written file.

Each job has a folder `<root>\<name>\`:

| File | What it is |
|---|---|
| `run.cmd` | the wrapper with your command |
| `job.json` | command, folder, start time, process id and the process's own start time |
| `output.log` | everything the command printed (stdout and stderr) |
| `done.txt` | `exit=<code>`, written only when the command has finished |

The root is `$env:LONG_TASK_ROOT`, or `-Root`, or by default `long-tasks` in your local application data folder (not the temp folder, which cleanup tools empty).

### Three states, and why "died" matters

`status` and `wait` report one of:

- **running**: the process is alive. It must be the same process: Windows reuses process ids, so the script also compares the process start time saved at launch. A different program that happens to get the same id later does not count as your job.
- **done**: `done.txt` exists. Exit code 0 is success, anything else is a failure, and an unreadable `done.txt` is never treated as success.
- **died**: the process is gone and `done.txt` was never written. That is what a killed job, a crash, a restart or a command that called `exit` without `/b` look like.

A watcher that only waits for `done.txt` would wait forever on a job that died. This is the point of the third state: silence is not success.

| Exit code of `status` / `wait` | Meaning |
|---|---|
| 0 | done, the command exited 0 |
| 1 | done, the command exited non-zero (or the code is unreadable) |
| 3 | died, or state unknown |
| 4 | still running (`status`), or the time limit ran out (`wait -TimeoutMinutes`) |
| 6 | no job of that name |
| 2 | bad arguments, or `start` refused |

On a failure or a dead job, the last five lines of `output.log` are printed too. `-Json` prints the state as one JSON line instead.

### Starting again

`start` refuses a name that is still running, always. For a name that is done or died it refuses too, unless you add `-Replace`: then the old folder is renamed with a time stamp and kept, never deleted.

### Writing the command

The command is written into `run.cmd` as it is, so it is **cmd syntax**: `&`, `|`, `>`, `)` work as in a batch file, several lines are fine, and a literal percent sign is `%%`. For a PowerShell or Python script, start it from there:

```powershell
.\long-task.ps1 start -Name zip -WorkDir D:\projects\site -Command 'powershell -NoProfile -File .\pack-and-upload.ps1'
.\long-task.ps1 start -Name train -Command 'python -u train.py --epochs 40'
```

End a multi-line command with `exit /b <code>` if you want a specific code; plain `exit` closes cmd before `done.txt` is written, and the job then reads as died. Non-ASCII text in the command, the output and the folder paths works (the wrapper switches the console to UTF-8). Paths with `%` or `"` are refused.

## Watching it from Claude Code

Do not run the job itself with `run_in_background`. Run the **watcher** that way: if the harness ends the watcher, the job does not care, and you just start another `wait`.

One notification when it ends, from a background shell:

```bash
powershell -NoProfile -File long-task.ps1 wait -Name archive -PollSeconds 60
```

Or with the Monitor tool, which tells you about every line the command prints. `wait` prints exactly one line, for every end state (done, failed, died, time limit), so the monitor is never silent on a crash. A monitor expires after at most 30 minutes, so give `wait` the same limit and arm it again while the result is "still running":

```bash
powershell -NoProfile -File long-task.ps1 wait -Name archive -PollSeconds 60 -TimeoutMinutes 25
```

A line for your project's instructions file that has worked well:

> A script that may run longer than about an hour: start it with `long-task.ps1 start`, never with `run_in_background`, and watch it with `long-task.ps1 wait`. Do not start it again when the watcher ends; check `status` first.

## Keeping a laptop awake

A running process does not stop Windows from sleeping. These are standard `powercfg` commands; they change the **current power plan** only, and each one has its undo next to it. Look at the current values first and write them down:

```powershell
powercfg /query SCHEME_CURRENT SUB_BUTTONS LIDACTION
powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE
powercfg /query SCHEME_CURRENT SUB_VIDEO VIDEOIDLE
```

`AC` is plugged in, `DC` is on battery. Times are in seconds, `0` means never.

| Goal | Set | Undo (example values; use the ones you wrote down) |
|---|---|---|
| Closing the lid on the charger does nothing | `powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0` | `... /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 1` (sleep) |
| Never sleep on the charger | `powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 0` | `... STANDBYIDLE 1800` (30 min) |
| On battery, sleep after 60 min instead of a few | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 3600` | `... /setdcvalueindex ... STANDBYIDLE 300` (5 min) |
| On battery, keep the display on 60 min | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOIDLE 3600` | `... /setdcvalueindex ... VIDEOIDLE 180` (3 min) |

After any change, apply it:

```powershell
powercfg /setactive SCHEME_CURRENT
```

The undo values are examples from one laptop, and defaults differ between machines; the values you wrote down are the real undo. Codes for `LIDACTION`: 0 do nothing, 1 sleep, 2 hibernate, 3 shut down.

Two things that are easy to miss:

- **Modern Standby laptops** (`powercfg /a` lists "Standby (S0 Low Power Idle)") can drop into standby soon after the **display** turns off on battery, even when sleep is set later. That is why the table has the display row. On such a laptop, a long job on battery is a gamble; plug it in.
- A closed lid on battery that does nothing keeps a hot laptop running in a bag. Set the lid action on battery (`/setdcvalueindex ... LIDACTION`) only if you mean it.

`powercfg /requests` shows what is currently keeping the machine awake, and `powercfg /lastwake` what woke it.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
```

32 tests start real hidden processes: success, failure codes, a killed job, `exit` without `/b`, a reused process id, a garbled `done.txt`, refusing a running name, `-Replace` keeping the old folder, `)`, `&`, `%%`, multi-line commands, Czech characters in the output and in the folder path, the work folder, the time limit, and a job that outlives its killed launcher. CI runs them on Windows with Windows PowerShell 5.1 and PowerShell 7. The power settings are not tested in CI; they are only documented.

## License

MIT, see [LICENSE](LICENSE).

---

## Česky

Dlouhá úloha spuštěná v Claude Code na pozadí na notebooku s Windows většinou neumře kvůli chybě v kódu. Umře, protože harness při nedostatku paměti sám ukončí background shelly (stalo se to i s 2 až 7 GB volné RAM z 32 GB), nebo protože notebook usne.

- **Skript [long-task.ps1](long-task.ps1)** spustí úlohu mimo harness jako samostatný skrytý proces (`Start-Process cmd.exe`). Po skončení zapíše `done.txt` s návratovým kódem. `status` a `wait` hlásí tři stavy: běží, hotovo (s kódem), umřela. Umřela znamená, že proces zmizel a `done.txt` nikdy nevznikl. Hlídač, který čeká jen na `done.txt`, by na mrtvou úlohu čekal věčně.
- **Hlídání:** na pozadí se pouští jen `wait`, ne úloha. Když harness zabije hlídače, úloze se nic nestane a stačí pustit nový `wait`. `wait` vypíše vždy právě jeden řádek, i při pádu, takže Monitor nikdy nemlčí.
- **Spánek:** tabulka `powercfg` výš (víko na nabíječce nic nedělá, na síti nikdy spát, na baterii až po 60 minutách) a u každého řádku příkaz zpět. Před změnou si opište současné hodnoty z `powercfg /query`, ty jsou to pravé „zpět“.

32 testů spouští skutečné procesy (i zabitou úlohu, recyklované ID procesu a češtinu v cestě), CI běží na Windows v PowerShellu 5.1 i 7.

---

<sub>Part of <a href="https://github.com/terezakohutova">Tereza Kohutová's collection</a> of tested tools for marketing work with Claude Code.</sub>
