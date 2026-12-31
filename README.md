# abb_notifications

Customized email alerts for **Synology Active Backup for Business (ABB)**.

> **Status: alpha (v0.4-alpha-r2).** Tested only on a single real NAS. This is an independent project, not affiliated with or endorsed by Synology.

## Automatic device detection

The script finds devices on its own by reading the backup history in the ABB database, so you don't have to list what to monitor.

A device that has never attempted a backup is not in the database: it is added at its first recorded attempt, successful or not. Devices already detected are never removed automatically.

## Safety

The ABB database is opened read-only and is never modified. The script does not touch system files, ABB or DSM: it writes only to its own data folder, by default `/volume1/@abb_notifications` (on the volume used by ABB).

## How notifications work

The script runs every hour as a DSM scheduled task, and an email is sent only when there is something new.

- **After installation:** a first email lists the devices that already have problems.
- **Failed backup:** notified at the first failure, then every 7 days until a backup succeeds again.
- **No successful backup for 7 days:** notified even without failed attempts, for example when a device is switched off or disconnected.
- **New device in the logs, or device no longer there:** notified once.
- **Monthly summary:** on the 1st of each month you receive the status of all devices, even with no news. The first one arrives the month after installation.

Each device is tracked separately, and a successful backup resets its alerts.

## Installation

You need a NAS with ABB, `bash` and `sqlite3`.

### 1. Email prerequisite

In **Control Panel > Notification > Email**, set up the mail server and the recipient. Both DSM notifications and the script's emails use it.

### 2. Copy the script to the NAS

Copy `abb_notifications.sh` to a folder that only administrators can write to, for example `/volume1/scripts/`. This matters because the script runs as `root`. Keep Unix (LF) line endings.

The script is longer than the 8192 characters accepted by the Task Scheduler box, so the task runs it from this file.

**Alternative without copying files:** use the compressed copy, built as follows.

#### build_paste.sh

Builds the compressed copy of `abb_notifications.sh` that you can paste into the DSM Task Scheduler, which accepts at most 8192 characters.

**Requirements:** `bash`, `gzip` and `base64`.

**Usage**

```bash
bash build_paste.sh                      # abb_notifications.sh -> abb_notifications_paste.sh
bash build_paste.sh input.sh             # input.sh -> input_paste.sh
bash build_paste.sh input.sh output.sh   # custom output name
```

An existing output file is overwritten.

**What it does**

1. Checks the input for syntax errors, non-ASCII characters and Windows line endings.
2. Compresses the script and adds a configuration block, using the input's version and default values.
3. Verifies that the compressed content matches the input and fits the limit.

**Workflow**

1. Edit `abb_notifications.sh`, never the compressed file.
2. Run `bash build_paste.sh`.
3. Paste the whole output file into the script box in step 3 below, instead of the command. The NAS needs `gzip` and either `base64` or `openssl`.
4. If you had changed settings in the old task, set them again in the configuration block.
5. Test with `DRY_RUN=1`, then set it back to `0`.

**Common errors**

| Message | What to do |
|---|---|
| `input file not found` | Run it from the script's folder or give the path |
| `non-ASCII characters or Windows line endings` | Remove accented or special characters and save with LF line endings |
| `syntax error` | Fix the line reported by Bash |
| `default for ... not found` | Keep settings in the form `NAME="${NAME:-value}"` |
| `over the limit` | Shorten the script, for example by removing comments |

### 3. Create the scheduled task

Open **Control Panel > Task Scheduler > Create > Scheduled Task > User-defined script**.

**General**

- Task name: for example `ABBNotifications`.
- User: `root` (needed to read the ABB database).
- Enabled: checked.

**Schedule**

- Run on the following days: daily.
- First run time: `00:00`.
- Continue running within the same day: checked.
- Repeat: every hour.
- Last run time: `23:00`.

**Task Settings**

- Check **Send run details by email** and enter the recipient address.
- Check **Send run details only when the script terminates abnormally**. The script deliberately ends this way when it has news, an error or a monthly summary. Without this option you would get an email every hour.
- In **Run command > User-defined script**, enter (adjusting the path):

```bash
DRY_RUN=1 bash /volume1/scripts/abb_notifications.sh
```
Or the compressed code obtained with the script.


Save with **OK**.

### 4. Test and activate

1. Select the task and click **Run**. In dry run mode the script writes nothing and always sends an email with the status of all devices.
2. Check the email: there must be no `ERROR:` lines, and every device with at least one recorded backup attempt in ABB must be listed.
3. Edit the task, remove `DRY_RUN=1` and save. The script now works on its own.

The first real run creates the data folder and emails the devices that already have problems.

### 5. Optional: avoid duplicate DSM emails

If DSM already emails you at every failed backup, you can turn that off once you have confirmed that the script works.

1. Open **Control Panel > Notification**, **Rules** tab. Default rules cannot be edited, so create a new one, for example `Critical - no backup`.
2. Select all events in the **Critical** category except the one for failed backup tasks.
3. In the **Email** tab, choose the new rule as the one to notify.

Before excluding an event, check that it does not also cover backups that this script does not monitor, such as Hyper Backup.

## Per-device exceptions

The first real run creates `specific_rule.txt`, reachable over SSH:

```bash
sudo vi /volume1/@abb_notifications/specific_rule.txt
```

Add one line per device in the form `DAYS NAME`:

```text
# never notify (for example, a decommissioned device)
0 Old MacBook
# remind every day (critical device)
1 SERVER-01
# remind every 3 days
3 OFFICE-PC-01
```

Use the name shown in `general_rule.txt` (case insensitive). Changes apply from the next run. A wrong name or an invalid line is reported by email.

## Configuration

Settings are optional and go in front of the command in the task, for example:

```bash
GENERAL_DAYS=3 SUMMARY_DAY=0 bash /volume1/scripts/abb_notifications.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `GENERAL_DAYS` | `7` | Days between reminders (at least 1) |
| `NO_BACKUP_DAYS` | `7` | Days without a successful backup before warning; `0` disables it |
| `SUMMARY_DAY` | `1` | Day of the month (1-28) for the summary; `0` disables it |
| `DATA_DIR` | `@abb_notifications` on the ABB volume | Folder for the script's files |
| `DRY_RUN` | `0` | `1` = write nothing and always report |
| `ACTIVITY_DB` | auto-detected | Path of the ABB `activity.db` |

## Files in the data folder

| File | Purpose |
|---|---|
| `general_rule.txt` | All detected devices and the date each was first found |
| `specific_rule.txt` | Your exceptions |
| `summary.txt` | Status of every device at the last run |
| `state/` | Internal state; do not edit |

## Limitations

- The ABB database is **not a documented interface**: an ABB update could break the script.
- Success, warning and partial results count as successful; errors count as failed. Aborted backups are not counted as failures, but the "no successful backup" warning still applies.
- Devices are identified by name, ignoring case.
- If DSM fails to deliver an email, the script does not resend it before the next reminder, if there is one.

## Reporting issues

Include your DSM and ABB versions and the error message. Remove device names and other private data before posting logs.
