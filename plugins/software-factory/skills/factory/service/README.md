# Run the factory as a service

The loop is meant to run for days: it waits out usage limits and goes on by itself. As a service it also comes back after a reboot.

Whatever starts it, three things hold:

- One service per project; a second `factory start` for the same project refuses to run.
- It must run as the user who is signed in to Claude Code and to `gh`. It uses that sign-in and nothing else.
- Stop it with `factory stop`, not by killing it. A kill loses nothing, but the stage that ran is started again from its checkpoint.

## Linux: systemd user service

Copy [`software-factory.service`](software-factory.service) to `~/.config/systemd/user/software-factory@.service`. The part after `@` is the project folder, escaped with `systemd-escape --path`:

```bash
unit="software-factory@$(systemd-escape --path /home/me/code/my-project).service"
systemctl --user daemon-reload
systemctl --user enable --now "$unit"
loginctl enable-linger "$USER"        # keep it running without an open login session
journalctl --user -u "$unit" -f
```

## Windows: Task Scheduler

```powershell
$action  = New-ScheduledTaskAction -Execute "$env:USERPROFILE\.cargo\bin\factory.exe" -Argument "--project `"C:\code\my-project`" start"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName "software-factory my-project" -Action $action -Trigger $trigger -Settings $settings
Start-ScheduledTask -TaskName "software-factory my-project"
```

The task runs in the user's session, so Claude Code finds its sign-in. `factory --project C:\code\my-project status` shows what it does.

## macOS: launchd

A `LaunchAgent` in `~/Library/LaunchAgents` with `ProgramArguments` `factory --project <folder> start`, `RunAtLoad` and `KeepAlive` set to true does the same.
