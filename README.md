# Claude Code: long-running tasks on Windows

Claude Code can run a command in the background and tell you when it ends. For a few minutes that works well. For a job that runs an hour or more (a large copy, a zip and upload, a build, a dev server) two things on a Windows laptop tend to kill it:

1. **The harness stops background shells when the machine is low on memory.** It happened here with several gigabytes of RAM still free, with no error from the job itself: the task simply ends, and the notification says the system was running low on memory. Starting it again the same way ends the same way.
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

`start` writes your command to `command.cmd` and a small wrapper `run.cmd`, and launches the wrapper with `Start-Process cmd.exe` in a hidden window. That process is not a background task the harness tracks, so it keeps running when the shell that started it ends or is killed. The wrapper runs `command.cmd` in a cmd process of its own, with input from `NUL`, and when that ends it writes `done.txt` with the exit code and a token from `job.json`. It writes the file under another name first and renames it, so nobody reads a half-written file.

Because the command runs in its own process, the usual batch-file accidents cannot change the result the wrapper records: not `set ERRORLEVEL=0` (an `ERRORLEVEL` variable inherited from the environment is cleared too), not a `goto` to some label, not a plain `exit`. With input from `NUL`, a child that ends with a Ctrl+C code cannot leave the job hanging on "Terminate batch job (Y/N)?". This guards against mistakes, not against a command written to cheat: one that kills its own wrapper and writes a fake `done.txt`, or deletes `run.cmd`, can still mislead `status`.

What was tested: the job survives its launcher being killed, and the harness stopping the background shell that started it. What was not: quitting Claude Code completely. On the machine this was built on, the started process still belongs to the harness's Windows job object; if your setup kills that whole job object on exit, the job goes with it, and `status` then honestly says died.

Each job has a folder `<root>\<name>\`:

| File | What it is |
|---|---|
| `command.cmd` | your command, with `@echo off` in front |
| `run.cmd` | the wrapper that runs it and writes `done.txt` |
| `job.json` | command, folder, token, start time, process id of the wrapper and that process's own start time |
| `output.log` | everything the command printed (stdout and stderr) |
| `done.txt` | `exit=<code>` and the job's token, written by the wrapper after the command has returned |

The root is `-Root` if given, else `$env:LONG_TASK_ROOT`, else `long-tasks` in your local application data folder (not the temp folder, which cleanup tools empty). A relative path is relative to the current PowerShell location.

Job names are 1 to 64 letters, digits, dots, dashes and underscores, starting with a letter or digit and not ending with a dot. Windows device names (`con`, `nul`, `com1.txt`, ...) are refused, because they are not real folders. Folder paths may contain spaces, `&`, `^`, `!`, parentheses and non-ASCII letters; `%` and `"` are refused, and so is a root on a UNC path (`\\server\share`), because cmd cannot run in one; map a drive letter instead.

Options are written in full (`-Name`, not `-N`), each at most once, and `-Command`, `-WorkDir` and `-Replace` only with `start`. The script parses its arguments itself, so a typo, a repeated option or a missing value exits 2 with a message, never 1 (which would read as "the job failed"); with `-Json` that message comes as a JSON line with `"state":"error"`.

### Three states, and why "died" matters

`status` and `wait` report one of:

- **running**: the wrapper process is alive. That is checked first, so a `done.txt` the command wrote itself does not end the job early. It must be the same process: Windows reuses process ids, so the script also compares the process start time saved at launch. If `job.json` has no process id (the launcher was stopped in the middle of `start`), it looks for a `cmd.exe` running this job's `run.cmd`.
- **done**: the wrapper is gone and `done.txt` with this job's token exists. Exit code 0 is success, anything else is a failure, and an unreadable `done.txt` is never treated as success.
- **died**: the process is gone and `done.txt` was never written. That is what a killed job, a crash or a restart look like.

Two cases in between are reported as running, with a note. While a `start` or `-Replace` of the same name is under way, the folder can be missing or half-written for a moment, so a state that looks dead is checked again before it is reported. If someone killed only the wrapper (`taskkill /PID <pid>` without `/T`), the command itself may still run; `status` says so and names its process id, and the job ends as died because nobody is left to write `done.txt`. To stop a job, kill the whole tree: `taskkill /PID <pid from job.json> /T /F` (`start` prints this line).

"Done" means the command returned. A program it started with `start` and did not wait for can still be running, and may still hold `output.log` open. If you need to wait for it, use `start /wait` or call the program directly.

A watcher that only waits for `done.txt` would wait forever on a job that died. This is the point of the third state: silence is not success.

| Exit code of `status` / `wait` | Meaning |
|---|---|
| 0 | done, the command exited 0 |
| 1 | done, the command exited non-zero (or the code is unreadable) |
| 3 | died, or state unknown |
| 4 | still running (`status`), or the time limit ran out (`wait -TimeoutMinutes`) |
| 6 | no job of that name |
| 2 | bad arguments (unknown, repeated, misspelled or missing a value), or `start` refused or failed |

On a failure or a dead job, the last five lines of `output.log` are printed under the status line, in the same write. `-Json` prints only one JSON line (also for `start`, with `"state":"started"`, and for an argument error, with `"state":"error"`).

### Starting again

`start` refuses a name that is still running, always. For a name that is done or died it refuses too, unless you add `-Replace`: then the old folder is renamed to `<name>~<time stamp>` in one step and kept, never deleted. If a file in it is still in use, the rename fails and nothing moves. Two `start` calls for the same name at the same moment do not mix: a lock lets one through, and the other one exits 2.

### Writing the command

The command is written into `command.cmd` as it is, so it is **cmd syntax**: `&`, `|`, `>`, `)` work as in a batch file, several lines are fine, and a literal percent sign is `%%`. For a PowerShell or Python script, start it from there:

```powershell
.\long-task.ps1 start -Name zip -WorkDir D:\projects\site -Command 'powershell -NoProfile -ExecutionPolicy Bypass -File .\pack-and-upload.ps1'
.\long-task.ps1 start -Name train -Command 'python -u train.py --epochs 40'
```

The exit code is the one the command ends with; `exit /b 3` and `exit 3` both give 3. A line may be at most 8000 characters (cmd silently cuts lines over 8191, which would change the command; `start` refuses those). Because input comes from `NUL`, `timeout /t 30` fails at once with "Input redirection is not supported"; wait with `ping -n 31 127.0.0.1 >nul` instead, and do not run anything that asks a question. `%1` (and so `%*`) inside the command is an internal job token; the command takes no arguments of its own, so do not pass `%*` on to a program. Shells started by Claude Code set `NoDefaultCurrentDirectoryInExePath`, which the job inherits, so call a script in the work folder as `.\build.cmd`, not `build.cmd`.

If `start` itself is killed in the middle (within a second or so), the job may be left half-started; `status` then says what it found, and a wrapper that never got going can be stopped with `taskkill /PID <pid> /T /F` and started again with `-Replace`. The job's cmd writes all its output to `output.log`, so do not write to that file from the command (cmd will say the file is in use). Non-ASCII text in the command, the output and the folder paths works (the wrapper switches the console to UTF-8).

If PowerShell refuses to run the script (the default policy on some machines, or a file downloaded as a ZIP), run it with `powershell -NoProfile -ExecutionPolicy Bypass -File long-task.ps1 ...`, or unblock the file once with `Unblock-File .\long-task.ps1`.

## Watching it from Claude Code

Do not run the job itself with `run_in_background`. Run the **watcher** that way: if the harness ends the watcher, the job does not care, and you just start another `wait`.

One notification when it ends, from a background shell:

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File long-task.ps1 wait -Name archive -PollSeconds 60
```

Or with the Monitor tool, which tells you about every line the command prints. `wait` prints its result once, for every end state (done, failed, died, time limit): a status line, plus up to five log lines on a failure, in a single write, so it arrives as one event and the monitor is never silent on a crash. A monitor expires after its `timeout_ms` (5 minutes by default, 30 at most), so set `timeout_ms` to 1800000, give `wait` a shorter limit, and arm it again while the result is "still running":

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File long-task.ps1 wait -Name archive -PollSeconds 60 -TimeoutMinutes 25
```

A line you can put in your project's instructions file:

> A script that may run longer than about an hour: start it with `long-task.ps1 start`, never with `run_in_background`, and watch it with `long-task.ps1 wait`. Do not start it again when the watcher ends; check `status` first.

## Keeping a laptop awake

A running process does not stop Windows from sleeping. These are standard `powercfg` commands; they change the **current power plan** only, and each one has its undo next to it. Look at the current values first and write them down:

```powershell
powercfg /query SCHEME_CURRENT SUB_BUTTONS LIDACTION
powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE
powercfg /query SCHEME_CURRENT SUB_VIDEO VIDEOIDLE
```

`AC` is plugged in, `DC` is on battery. Times are in seconds, `0` means never. `/query` prints the values in hexadecimal ("Current DC Power Setting Index: 0x00000e10" is 3600 seconds); `/set...valueindex` takes decimal, so convert before you put an old value back (`[int]'0x00000e10'` in PowerShell gives 3600).

| Goal | Set | Undo (example values; use the ones you wrote down) |
|---|---|---|
| Closing the lid on the charger does nothing | `powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0` | `powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 1` (sleep) |
| Never sleep on the charger | `powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 0` | `powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 1800` (30 min) |
| On battery, sleep after 60 min instead of a few | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 3600` | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 300` (5 min) |
| On battery, keep the display on 60 min | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOIDLE 3600` | `powercfg /setdcvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOIDLE 180` (3 min) |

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

78 tests, most of them with real hidden processes: success, failure codes, a killed job, `exit` without `/b`, a reused process id and a garbled `done.txt` (both simulated with hand-written files), refusing a running name, `-Replace` keeping the old folder, `)`, `&`, `%%`, multi-line commands, Czech characters in the output and in the folder path, the work folder, the time limit and a job that outlives its killed launcher. They also cover what a blind review of the first version broke: a command that sets `ERRORLEVEL`, jumps to a wrapper label, changes the wrapper's variables or forges `done.txt`, a child ending with a Ctrl+C code, device names and trailing dots as job names, four parallel `start -Replace` of one name, a running job whose process id was never recorded, and a relative `-Root`. And what a second round broke: an `ERRORLEVEL` variable in the environment, typos in arguments, `&` and `^` in the root path, a line too long for cmd, a killed wrapper whose command runs on, `status` during repeated `-Replace`, and a lock file that cannot be created. And from a third round: repeated, abbreviated and value-less options, a UNC root, a too-long line under `-Replace` (it must not move the old job), and a dead job whose process id now belongs to another job's wrapper. CI runs them on Windows with Windows PowerShell 5.1 and PowerShell 7. The power settings are not tested in CI; they are only documented.

## License

MIT, see [LICENSE](LICENSE).

---

## Česky

Dlouhá úloha spuštěná v Claude Code na pozadí na notebooku s Windows většinou neumře kvůli chybě v kódu. Umře, protože harness při nedostatku paměti sám ukončí background shelly (stalo se to i s několika GB volné RAM), nebo protože notebook usne.

- **Skript [long-task.ps1](long-task.ps1)** spustí úlohu mimo harness jako samostatný skrytý proces (`Start-Process cmd.exe`). Příkaz běží ve vlastním cmd, takže výsledek omylem nepřepíše ani `set ERRORLEVEL`, ani `goto`, ani `exit` (proti příkazu, který podvádí schválně, to ochrana není). Úlohu zastavíte celou přes `taskkill /PID <pid> /T /F`. Vstup je z `NUL`, takže místo `timeout /t` čekejte přes `ping`. Kořen nesmí být UNC cesta a volby se píšou celé (`-Name`, ne `-N`); chyba v argumentech vrací 2, nikdy 1. Po skončení zapíše `done.txt` s návratovým kódem. `status` a `wait` hlásí tři stavy: běží, hotovo (s kódem), umřela. Umřela znamená, že proces zmizel a `done.txt` nikdy nevznikl. Hlídač, který čeká jen na `done.txt`, by na mrtvou úlohu čekal věčně.
- **Hlídání:** na pozadí se pouští jen `wait`, ne úloha. Když harness zabije hlídače, úloze se nic nestane a stačí pustit nový `wait`. `wait` vypíše výsledek vždy jednou, i při pádu (stavový řádek a při chybě konec logu), takže Monitor nikdy nemlčí. Monitoru dejte `timeout_ms` 1800000 a `wait` kratší limit.
- **Spánek:** tabulka `powercfg` výš (víko na nabíječce nic nedělá, na síti nikdy spát, na baterii až po 60 minutách) a u každého řádku příkaz zpět. Před změnou si opište současné hodnoty z `powercfg /query`, ty jsou to pravé „zpět“.

78 testů, většina se skutečnými procesy (zabitá úloha, zabitý jen wrapper, podvržený `done.txt`, souběžné starty, `&` a čeština v cestě; recyklované ID procesu je simulované), CI běží na Windows v PowerShellu 5.1 i 7.

---

<sub>Part of <a href="https://github.com/terezakohutova">Tereza Kohutová's collection</a> of tested tools for marketing work with Claude Code.</sub>
