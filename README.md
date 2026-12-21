# mysql-backup-rotate: MySQL and MariaDB backup script with daily, weekly and monthly rotation

mysql-backup-rotate is a free, open-source bash script for developers and server admins on cPanel hosting and VPS servers that backs up MySQL or MariaDB databases from cron as verified, gzip-compressed dumps and keeps daily, weekly and monthly copies. Built by [Muhammad Asim Saleem](https://www.asimsaleem.dev).

```bash
curl -fsSL -o ~/bin/mysql-backup-rotate.sh https://raw.githubusercontent.com/asimcreative/mysql-backup-rotate/main/mysql-backup-rotate.sh && chmod 700 ~/bin/mysql-backup-rotate.sh
```

[![CI](https://github.com/asimcreative/mysql-backup-rotate/actions/workflows/ci.yml/badge.svg)](https://github.com/asimcreative/mysql-backup-rotate/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Bash 4.2+](https://img.shields.io/badge/bash-4.2%2B-4EAA25?logo=gnubash&logoColor=white)
![MySQL / MariaDB](https://img.shields.io/badge/MySQL%20%7C%20MariaDB-supported-00758F?logo=mysql&logoColor=white)

## Features

- **No passwords in cron or `ps`**: credentials come from a MySQL option file passed as `--defaults-extra-file`.
- **One, several or all databases** (system schemas skipped automatically).
- **Consistent InnoDB dumps**: `mysqldump --single-transaction --quick --routines --triggers --events`, gzip-compressed, timestamped.
- **Degrades gracefully** on shared hosting: if the account lacks the privileges for events or routines, it retries without them and logs a warning instead of failing every night.
- **Verified**: every dump is checked for gzip integrity and mysqldump's "Dump completed" footer before it replaces anything, and gets a `.sha256` checksum file.
- **GFS rotation**: keep N daily, N weekly (e.g. Sundays) and N monthly (e.g. the 1st) copies. Deterministic, based on file names, tested.
- **Cron-friendly**: a lock against overlapping runs (`flock` when it is installed, otherwise a lock directory), log file, quiet mode, documented exit codes, optional upload hook (rclone, scp, ...) and failure notification hook.
- **Restore helper** with checksum verification and a confirmation prompt.

Single file, no dependencies beyond `bash`, `mysqldump`, `mysql` and `gzip`.

## Sample output

A real run against a local MySQL 8.4 test server with two small databases, `blog` and `shop`:

```text
$ mysql-backup-rotate.sh -f my.cnf -o ./backups
2026-12-17 12:01:12 [INFO] mysql-backup-rotate 1.0.1 starting (dir ./backups)
2026-12-17 12:01:14 [INFO] [blog] dumping to ./backups/blog/blog_2026-12-17_120113.sql.gz
2026-12-17 12:01:16 [INFO] [blog] ok: blog_2026-12-17_120113.sql.gz (743B)
2026-12-17 12:01:17 [INFO] [blog] rotation kept 1, deleted 0
2026-12-17 12:01:18 [INFO] [shop] dumping to ./backups/shop/shop_2026-12-17_120117.sql.gz
2026-12-17 12:01:19 [INFO] [shop] ok: shop_2026-12-17_120117.sql.gz (789B)
2026-12-17 12:01:19 [INFO] [shop] rotation kept 1, deleted 0
2026-12-17 12:01:19 [INFO] Finished: 2 database(s) backed up

$ mysql-backup-rotate.sh -f my.cnf -o ./backups --list
Backups in ./backups (keep daily=7 weekly=4 monthly=6)

DATABASE                 FILE                                                  SIZE  RETENTION
blog                     blog_2026-12-17_120113.sql.gz                         743B  daily
shop                     shop_2026-12-17_120117.sql.gz                         789B  daily
```

Each dump also gets a `.sha256` checksum file next to it. See [How rotation works](#how-rotation-works) for what is kept after many nights.

---

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [cPanel: Cron Jobs setup](#cpanel-cron-jobs-setup)
- [Usage](#usage)
- [Configuration](#configuration)
- [How rotation works](#how-rotation-works)
- [Routines, events and privileges](#routines-events-and-privileges)
- [Restoring](#restoring)
- [Hooks: off-site upload and notifications](#hooks-off-site-upload-and-notifications)
- [Exit codes](#exit-codes)
- [Troubleshooting](#troubleshooting)
- [Security notes](#security-notes)
- [FAQ](#faq)
- [Running the tests](#running-the-tests)
- [License](#license)

## Requirements

- Linux (cPanel shared hosting, VPS, dedicated). macOS works with bash 4.2+ from Homebrew.
- `bash` 4.2 or newer, `gzip`, and the MySQL/MariaDB client tools `mysqldump` and `mysql` (present on every cPanel server).
- Optional: `sha256sum` (or `shasum` / `openssl`) for checksums. Without any of them, backups still work and a warning is logged.
- A MySQL user that can read the databases (see [privileges](#routines-events-and-privileges)).
- Shell access for setup is convenient but not required: everything can be done with cPanel's File Manager and Cron Jobs.

## Quick start

```bash
# 1. Get the script (or upload it with File Manager)
mkdir -p ~/bin ~/.config/mysql-backup-rotate
curl -fsSL -o ~/bin/mysql-backup-rotate.sh \
  https://raw.githubusercontent.com/asimcreative/mysql-backup-rotate/main/mysql-backup-rotate.sh
chmod 700 ~/bin/mysql-backup-rotate.sh

# 2. Credentials in a MySQL option file, readable only by you
cat > ~/.my.cnf <<'EOF'
[client]
user=cpuser_backup
password="your-database-password"
host=localhost
EOF
chmod 600 ~/.my.cnf

# 3. Optional settings (defaults: all databases, ~/backups/mysql, 7/4/6)
curl -fsSL -o ~/.config/mysql-backup-rotate/backup.conf \
  https://raw.githubusercontent.com/asimcreative/mysql-backup-rotate/main/backup.conf.example
chmod 600 ~/.config/mysql-backup-rotate/backup.conf

# 4. See what would happen, then run it for real
~/bin/mysql-backup-rotate.sh --dry-run
~/bin/mysql-backup-rotate.sh
~/bin/mysql-backup-rotate.sh --list
```

Result:

```
~/backups/mysql/
├── cpuser_shop/
│   ├── cpuser_shop_2026-12-16_020001.sql.gz
│   └── cpuser_shop_2026-12-16_020001.sql.gz.sha256
├── cpuser_blog/
│   └── ...
└── mysql-backup-rotate.log
```

## cPanel: Cron Jobs setup

1. cPanel > **Advanced** > **Cron Jobs**.
2. **Cron Email**: enter an address you read. cPanel emails anything a cron job prints; with `--quiet` the script prints only warnings and errors, so you get mail only when something needs attention.
3. **Add New Cron Job**: pick a time from Common Settings or type the fields, and use this as the **Command** (replace `USERNAME`):

   ```
   /bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --quiet
   ```

Examples (minute, hour, day, month, weekday + command):

| When | Fields | Command |
|------|--------|---------|
| Daily at 02:15 | `15 2 * * *` | `/bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --quiet` |
| Every 6 hours | `0 */6 * * *` | `/bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --quiet` |
| Daily, one config per site | `30 3 * * *` | `/bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --config /home/USERNAME/.config/mysql-backup-rotate/shop.conf --quiet` |
| Daily, only two databases | `0 4 * * *` | `/bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --quiet USERNAME_shop USERNAME_blog` |

Tips:

- Use full paths: cron does not read your `.bashrc`.
- Several backups per day are fine; rotation keeps the newest of each day.
- Run at a quiet hour: `--single-transaction` does not lock InnoDB tables, but dumping still uses CPU and I/O, which counts against shared-hosting limits.
- A literal `%` in a cron command must be written as `\%`. This script never needs one.
- Disk space: backups count toward your cPanel disk quota. Check the size with `--list` and tune `KEEP_*`.

On a VPS, the same line goes into `crontab -e`:

```
15 2 * * * /bin/bash /home/USERNAME/bin/mysql-backup-rotate.sh --quiet
```

## Usage

```
mysql-backup-rotate.sh [options] [DATABASE ...]        back up, then rotate
mysql-backup-rotate.sh --list [options]                show backups and retention
mysql-backup-rotate.sh --rotate-only [options]         prune without dumping
mysql-backup-rotate.sh --restore FILE DATABASE [--yes] restore a backup
```

| Option | Description |
|--------|-------------|
| `-c, --config FILE` | Config file. Default search: `$MYSQL_BACKUP_CONFIG`, `~/.config/mysql-backup-rotate/backup.conf`, `backup.conf` next to the script. Optional. |
| `-f, --defaults-file FILE` | MySQL option file (default `~/.my.cnf`). |
| `-o, --dir DIR` | Backup directory (default `~/backups/mysql`). |
| `-d, --db NAME` | Database to back up; repeatable. Positional names work too. |
| `-x, --exclude NAME` | Skip a database when backing up all, and when pruning; repeatable. |
| `--keep-daily N` / `--keep-weekly N` / `--keep-monthly N` | Retention counts. |
| `--no-rotate` | Back up without pruning. |
| `--rotate-only` | Prune without dumping (all database folders, or the ones given, minus the excluded ones). |
| `-l, --list` | List backups with size and the tier that keeps each. |
| `--restore FILE DB` | Restore a `.sql.gz` into an existing database. |
| `-y, --yes` | Skip the restore confirmation. |
| `-n, --dry-run` | Print the plan (dump commands, files that rotation would delete); change nothing. |
| `-q, --quiet` | Only warnings and errors on the terminal (the log file still gets everything). |
| `-h, --help`, `-V, --version` | |

Examples:

```bash
mysql-backup-rotate.sh                                   # all databases
mysql-backup-rotate.sh cpuser_shop                       # one database
mysql-backup-rotate.sh -x cpuser_staging                 # all but one
mysql-backup-rotate.sh --keep-daily 14 --keep-monthly 12 # override retention
mysql-backup-rotate.sh --rotate-only --dry-run           # what would be pruned?
mysql-backup-rotate.sh --list
```

## Configuration

All settings are optional; defaults are shown. The file is `KEY=VALUE` lines and is **parsed, not executed**, so a typo cannot run commands. Flags override the file. See [`backup.conf.example`](backup.conf.example) for a commented version.

| Setting | Default | Description |
|---------|---------|-------------|
| `BACKUP_DIR` | `~/backups/mysql` | Root folder; one sub-folder per database. Keep it outside `public_html` (the script warns otherwise). |
| `DEFAULTS_FILE` | `~/.my.cnf` | MySQL option file with `[client]` credentials. |
| `DATABASES` | `all` | `all`, or a space-separated list. |
| `EXCLUDE_DATABASES` | (empty) | Skipped when `DATABASES=all`; `--rotate-only` does not prune their old backups. `information_schema`, `performance_schema`, `mysql`, `sys` are always skipped. |
| `KEEP_DAILY` | `7` | Days to keep (newest backup per day). Minimum 1. |
| `KEEP_WEEKLY` | `4` | Weekly copies (backups taken on `WEEKLY_DAY`). `0` disables. |
| `KEEP_MONTHLY` | `6` | Monthly copies (backups taken on `MONTHLY_DAY`). `0` disables. |
| `WEEKLY_DAY` | `7` | `1`=Monday ... `7`=Sunday; `0`/`sun`/`sunday` etc. also accepted. |
| `MONTHLY_DAY` | `1` | Day of month, 1-28. |
| `GZIP_LEVEL` | `6` | 1-9. |
| `DUMP_ROUTINES` | `auto` | `auto` / `yes` / `no`. See [privileges](#routines-events-and-privileges). |
| `DUMP_EVENTS` | `auto` | `auto` / `yes` / `no`. |
| `EXTRA_DUMP_OPTS` | `--no-tablespaces` | Extra mysqldump options, space-separated. |
| `VERIFY_DUMP` | `yes` | `yes` (gzip + footer), `gzip` (gzip only), `no`. |
| `MYSQL_BIN` / `MYSQLDUMP_BIN` | `mysql` / `mysqldump` | Full paths if needed. |
| `LOG_FILE` | `BACKUP_DIR/mysql-backup-rotate.log` | `off` disables. |
| `UPLOAD_CMD` | (empty) | Command run after each successful backup. |
| `NOTIFY_CMD` | (empty) | Command run when a run fails. |
| `NOTIFY_ON` | `failure` | `failure` or `always`. |

File names are always `<db>_YYYY-MM-DD_HHMMSS.sql.gz` in server local time. Rotation only ever touches files that match this pattern exactly, so other files you put in the folders are left alone.

## How rotation works

Rotation runs after each successful backup of a database (and never for a database whose backup just failed). It looks only at the timestamp in the file names, so the result does not depend on file modification times or on when the script runs.

For each database, newest first:

1. Only the **newest backup of each calendar day** is a candidate; older backups from the same day are removed.
2. **Daily**: the newest backup of each of the `KEEP_DAILY` most recent days that have a backup.
3. **Weekly**: the newest backup of each of the `KEEP_WEEKLY` most recent days that fall on `WEEKLY_DAY`.
4. **Monthly**: the newest backup of each of the `KEEP_MONTHLY` most recent days that are day `MONTHLY_DAY` of their month.
5. A file kept by any tier survives; everything else (and its `.sha256`) is deleted.

Example with the defaults (7 daily, 4 weekly on Sunday, 6 monthly on the 1st) after 120 nightly runs ending Wednesday 2026-12-16 (this exact case is in the test suite):

```
2026-12-16 ... 2026-12-10   daily   (7)    2026-12-13 is also weekly
2026-12-06, 11-29, 11-22    weekly         (with 12-13: 4 Sundays)
2026-12-01, 11-01, 10-01, 09-01  monthly   (only 4 exist yet; up to 6 kept)
=> 14 files kept, 106 deleted
```

Things to know:

- "Days that have a backup" means a missed night does not shorten retention: with `KEEP_DAILY=7` you always keep the 7 most recent backups that exist, never fewer because a run failed.
- Weekly and monthly copies come from backups **taken on that day**. If the Sunday run fails, that week has no weekly copy. Run the backup at least daily so those days are covered.
- `KEEP_DAILY` is at least 1, so the newest backup is never deleted.
- `--list` shows which tier keeps each file, and `--rotate-only --dry-run` shows exactly what would be deleted.
- Folders of databases that no longer exist are not touched by normal runs. Use `--rotate-only` (all folders) or delete them yourself.

## Routines, events and privileges

`--routines` (stored procedures/functions) and `--events` need privileges that shared-hosting MySQL users often do not have, especially on MySQL 8, where reading another user's routine definitions requires a global privilege that cPanel accounts cannot get.

With the default `auto`, the script tries the full dump; if mysqldump fails with an access-denied error mentioning events or routines, it retries without that option, and logs a warning such as:

```
[WARN] [cpuser_shop] no privilege to dump events; retrying without --events
[WARN] [cpuser_shop] backup does not include events
```

Your tables, data, views and triggers are still backed up. Set `DUMP_ROUTINES=yes` / `DUMP_EVENTS=yes` if a backup without them must count as a failure, or `no` if you do not use them and want to skip the retry.

Recommended setup on cPanel: create a dedicated MySQL user for backups (cPanel > MySQL Databases), add it to each database with **SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT** and **EXECUTE**, and put that user in the option file. Using a dedicated user means your main database password is not stored in another file, and the backup user cannot modify data. (Restoring needs a user with full privileges on the target database.)

`--no-tablespaces` is included by default: since MySQL 8.0.21, dumping tablespace information requires the `PROCESS` privilege, which shared hosting users do not have; Laravel/WordPress-style databases do not need it.

`--single-transaction` gives a consistent snapshot for **InnoDB** tables without locking them. MyISAM tables are dumped without a consistent snapshot; convert them to InnoDB if that matters.

## Restoring

```bash
mysql-backup-rotate.sh --restore ~/backups/mysql/cpuser_shop/cpuser_shop_2026-12-16_020001.sql.gz cpuser_shop
```

What it does:

1. Verifies the `.sha256` file if present (a mismatch aborts with exit 7).
2. Tests the gzip file.
3. Asks you to type the database name to confirm (`--yes` skips this; in cron/non-interactive use without `--yes` it refuses with exit 8).
4. Runs `gzip -dc FILE | mysql --defaults-extra-file=... DATABASE`.

Notes:

- The target database **must exist**. On cPanel, create it in MySQL Databases first; cPanel users usually cannot `CREATE DATABASE` in SQL.
- Tables contained in the dump are dropped and recreated; tables that are not in the dump are left alone.
- Restore into a new, empty database first (e.g. `cpuser_shop_restore`) when you only need to look at old data.
- `--restore FILE DB --dry-run` shows the command without running it.
- Manual restore, if you prefer: `gunzip -c FILE | mysql DB`.

## Hooks: off-site upload and notifications

A backup that only exists on the same server is lost with the server. Use the upload hook to copy each backup elsewhere.

Hooks are run with `bash -c`. Information is passed in environment variables, never pasted into the command string, so unusual file or database names cannot inject shell code. Single-quote the whole value in the config file.

**Upload after each backup** (`$BACKUP_FILE`, `$BACKUP_CHECKSUM_FILE`, `$BACKUP_DB`, `$BACKUP_DIR`):

```ini
# rclone (https://rclone.org), remote "offsite" set up with "rclone config"
UPLOAD_CMD='rclone copy "$BACKUP_FILE" "offsite:db-backups/$BACKUP_DB/" && rclone copy "$BACKUP_CHECKSUM_FILE" "offsite:db-backups/$BACKUP_DB/"'

# scp to another server with a key-based login
UPLOAD_CMD='scp -q "$BACKUP_FILE" "$BACKUP_CHECKSUM_FILE" backup@backup-host:/srv/db/'
```

A failing upload is logged and the run ends with exit code 6 (backups themselves are kept). rclone is a single binary that works without root, so it can be used on shared hosting if your host allows running your own binaries.

**Notify on failure** (`$BACKUP_STATUS`, `$BACKUP_EXIT_CODE`, `$BACKUP_FAILED_DBS`, `$BACKUP_SUMMARY`, `$BACKUP_LOG_FILE`, `$BACKUP_HOST`, `$BACKUP_DIR`; the summary line is also on stdin):

```ini
NOTIFY_CMD='mail -s "DB backup failed on $BACKUP_HOST" YOUR-EMAIL-ADDRESS'
NOTIFY_CMD='curl -fsS -m 10 --data-urlencode "text=$BACKUP_SUMMARY" https://hooks.example.com/your-webhook'
```

`NOTIFY_ON=always` also notifies on success, useful with "dead man's switch" monitoring services that alert when a ping does not arrive. On cPanel, the cron email already reports failures when you run with `--quiet`; the hook is for other channels.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Unexpected error |
| 2 | Invalid command line or setting |
| 3 | Configuration problem: option file missing, `mysqldump` not found, cannot list databases, nothing to back up |
| 4 | Another run is still in progress (lock held) |
| 5 | At least one database failed to back up (the others were still backed up) |
| 6 | All backups succeeded but the upload hook failed |
| 7 | Restore failed (file missing, checksum mismatch, mysql error) |
| 8 | Restore not confirmed |

## Troubleshooting

**`Access denied; you need (at least one of) the PROCESS privilege(s)`** Keep `--no-tablespaces` in `EXTRA_DUMP_OPTS` (the default).

**`Unknown table 'COLUMN_STATISTICS' in information_schema`** A MySQL 8 `mysqldump` is dumping a MariaDB or MySQL 5.7 server. Add `--column-statistics=0`: `EXTRA_DUMP_OPTS="--no-tablespaces --column-statistics=0"`.

**`Access denied for user ... (using password: YES)`** Check the option file: section must be `[client]`, quote passwords with special characters, use the full cPanel-prefixed user name, and make sure the user is added to the database. Test it directly: `mysql --defaults-extra-file=~/.my.cnf -e 'SHOW DATABASES'`.

**`No databases to back up`** The MySQL user cannot see any non-system database. Add it to the databases in cPanel > MySQL Databases.

**`Another run is in progress`** A previous run is still going (large databases, slow disk) or hung. Space out the cron schedule if runs overlap.

When `flock` (util-linux) is installed, the lock is a `flock` on `BACKUP_DIR/.mysql-backup-rotate.flock`. The kernel releases it when the run ends, even after a crash or `kill -9`, so it never goes stale; the empty file stays in place on purpose. Without `flock`, the lock is the directory `BACKUP_DIR/.mysql-backup-rotate.lock/`, which is removed automatically if the process that created it no longer exists. To force the directory lock (for example when `BACKUP_DIR` is on a network file system without `flock` support), set `MYSQL_BACKUP_ROTATE_LOCK=mkdir` in the cron line; `flock` forces `flock`, and `auto` (the default) picks it when available.

**`dump looks incomplete (no '-- Dump completed' footer)`** mysqldump stopped early (killed by a resource limit, lost connection). If you added `--skip-comments` yourself, set `VERIFY_DUMP=gzip`.

**Restore fails with `Access denied; you need ... SUPER ... privilege` or `DEFINER`** Views, triggers or routines in the dump name a `DEFINER` user that does not exist on this server (common after migrating between hosts). Restore with a user that has full privileges on the database, or remove the `DEFINER=...` clauses from the SQL before importing.

**`mysqldump: command not found` in cron** Set `MYSQLDUMP_BIN` and `MYSQL_BIN` to full paths (`command -v mysqldump` in Terminal shows them).

## Security notes

- Credentials live only in the option file (`chmod 600`); the script warns if it is readable by group or others. They are never on a command line, in `ps` output, in cron or in the log.
- Backups are created with `umask 077`: only your user can read them.
- Keep `BACKUP_DIR` outside `public_html`. A `.sql.gz` in a web root can be downloaded by anyone who guesses its name; the script warns about paths under `public_html` or `www`.
- The config file is parsed, not sourced: only known keys are accepted and no shell code is executed while reading it. Hooks are executed, by design; treat the config file like a script and keep it `chmod 600`.
- Database names that contain `/` or start with `-` or `.` are refused, so they cannot escape `BACKUP_DIR` or be read as options.
- Backups contain all your data, often including personal data and password hashes. Encrypt off-site copies (rclone's `crypt` remote, for example) and restrict who can access them.
- Test restores regularly. A backup you have never restored is a hope, not a backup.

## FAQ

### Is mysql-backup-rotate free?

Yes. It is open source under the MIT licence: one bash file with no dependencies beyond `bash`, `mysqldump`, `mysql` and `gzip`.

### Does it work on cPanel shared hosting?

Yes. Everything can be set up with cPanel's File Manager and Cron Jobs, without shell access (see [cPanel: Cron Jobs setup](#cpanel-cron-jobs-setup)). If the hosting account lacks the privileges to dump routines or events, the script retries without them and logs a warning instead of failing every night.

### Does it support MariaDB?

Yes. CI runs the integration tests against MySQL 8.0, MySQL 8.4 and MariaDB 11.4.

### How many backups does it keep?

By default the newest backup of each of the last 7 days, 4 weekly copies (Sundays) and 6 monthly copies (the 1st of the month). Change this with `--keep-daily`, `--keep-weekly` and `--keep-monthly` or the config file, and check the plan first with `--rotate-only --dry-run`.

### Where is the database password stored?

Only in a MySQL option file (`~/.my.cnf` by default, `chmod 600`) passed to mysqldump as `--defaults-extra-file`. It never appears on a command line, in `ps` output, in cron or in the log.

### How do I restore a backup?

Run `mysql-backup-rotate.sh --restore FILE DATABASE`. It verifies the `.sha256` checksum, tests the gzip file and asks you to type the database name before importing into the existing database (`--yes` skips the prompt). See [Restoring](#restoring).

## Running the tests

The test suite uses [bats](https://github.com/bats-core/bats-core) and stub `mysql`/`mysqldump` programs, so no database server is needed. It covers argument parsing, config parsing, the weekday calculation, GFS rotation on a temporary directory with 120 days of fake backups, dry runs, the privilege fallback, failure handling, hooks, locking and restore.

```bash
npx bats tests/      # or: bats tests/
```

`tests/integration.bats` runs against a real server and is skipped unless `MBR_IT_HOST` is set. It backs up with `DATABASES=all`, checks that system schemas are skipped, rotates real dumps, drops the database, restores the newest backup and compares the data, view and stored function with the original. It also checks that a tampered backup is refused:

```bash
MBR_IT_HOST=127.0.0.1 MBR_IT_USER=root MBR_IT_PASSWORD=... bats tests/integration.bats
```

CI runs the stub suite and shellcheck, and the integration tests against MySQL 8.0, MySQL 8.4 and MariaDB 11.4 service containers.

## License

[MIT](LICENSE) © 2026 Muhammad Asim Saleem · [asimsaleem.dev](https://www.asimsaleem.dev)
