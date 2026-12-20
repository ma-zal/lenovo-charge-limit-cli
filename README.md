# Lenovo Charge Limit CLI

Some Lenovo IdeaPad and Yoga laptops let you charge the battery to either
about 60% in Conservation Mode or 100% in normal mode.

Lenovo Charge Limit CLI works around this limitation by switching between
the two modes automatically. With this Windows command-line tool, you can
choose **any whole percentage from 60% to 100%** as your charge limit.

For example, `max-charge 80` starts a background process that turns on
Conservation Mode when the battery reaches 80%.

If you prefer a graphical interface, see the sister project
[Lenovo Charge Limit](https://github.com/ma-zal/lenovo-charge-limit).

## Features

- Check the battery level and charging settings from PowerShell or Command Prompt.
- Set a limit from 60% to 100% in steps of one percentage point.
- Keep a custom limit after you close the terminal or restart Windows.
- Run without administrator rights.

## Requirements

- Windows with Windows PowerShell 5.1.
- A Lenovo laptop that supports Conservation Mode through the
  **Lenovo ACPI-Compliant Virtual Power Controller** driver.
- Windows Task Scheduler for custom limits from 61% to 99%.

Tested on a **Lenovo Yoga Slim 7 14ARE05 (82A2)** running Windows 11 with
Modern Standby. Other IdeaPad and Yoga models may use different drivers or
charge levels.

## Usage

| Command | Result |
| --- | --- |
| `max-charge` | Show the current settings without changing them. |
| `max-charge 60` | Remove any custom limit and turn on Conservation Mode. |
| `max-charge 80` | Set a custom limit of 80%. You can use any whole number from 61 to 99. |
| `max-charge 100` | Remove any custom limit and allow a full charge. |

## How it works

The laptop handles the 60% and 100% settings on its own. For a custom limit,
the watcher checks the battery every 30 seconds and switches between these
two modes. You can close the terminal after you set the limit.

With an **80% limit**, the watcher stops charging at 80% or higher. It allows
charging again when the level drops **below 77%**. This gap prevents frequent
switching near the limit. When the watcher starts or resumes after sleep or
display shutdown, it allows charging at any level below 80%.

Setting a limit below the current battery level does not drain the battery.

## Limitations

- **The display matters.** When the display turns off, the watcher turns on
  Conservation Mode, even if Windows stays awake. Charging above about 60%
  can resume when the display turns back on.
- **The watcher runs only while you are signed in.** It also turns on
  Conservation Mode before sleep, hibernation, shutdown or sign-out. After
  you sign back in, Windows may take up to five minutes to restart the watcher.
- **Rapid Charge turns off** when Conservation Mode turns on. If you want
  Rapid Charge again, select `max-charge 100` and enable Rapid Charge manually
  in Lenovo Vantage.

## Troubleshooting

| Problem | What to check |
| --- | --- |
| Windows cannot find `max-charge`. | Run `.\max-charge.cmd` from the installation folder. Check your user Path and reopen the terminal. |
| The script cannot open `\\.\EnergyDrv`. | Check Device Manager for the Lenovo driver listed under [Requirements](#requirements). |
| The status shows `watcher NOT RUNNING`. | Task Scheduler retries every five minutes. To restart the watcher now, set your custom limit again. |
| The limit stopped working after you moved the files. | Set the limit again from the new folder. The scheduled task stores the full path to the script. Update your user Path if needed. |

For details, open `%LOCALAPPDATA%\max-charge.log` in a text editor. The log
records watcher activity, charging changes and errors.

## Uninstallation

1. Run `max-charge 100` before deleting the files. This stops the watcher,
   removes the scheduled task and allows a full charge. Use `max-charge 60`
   instead if you want to keep Conservation Mode on.
2. Delete both files and remove their folder from your user Path if you added it.
3. Optionally delete `%LOCALAPPDATA%\max-charge.log`.
