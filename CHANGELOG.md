# Changelog

All notable changes to this project are documented in this file. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [1.0.2] - 2026-12-21

### Fixed

- `VERIFY_DUMP=yes` together with `--skip-comments` or `--compact` in `EXTRA_DUMP_OPTS` is now rejected with exit code 2 before anything is dumped. Those options remove the `-- Dump completed` footer that the check looks for, so every dump used to be rejected and deleted and no backup was kept. Use `VERIFY_DUMP=gzip` with them.
- Config file: a comment after a quoted value (`BACKUP_DIR="/srv/backups" # daily`) no longer keeps the quotes in the value, and two or more spaces before a comment no longer leave a trailing space. Both sent backups to a wrong directory such as `"/srv/backups"` with the quotes in its name.
- `--rotate-only` ignored `EXCLUDE_DATABASES` and `--exclude`, and deleted old backups of databases you had excluded. They are now left alone, and `--list` marks backups that rotation does not touch as "not rotated" instead of "pruned on next rotation".

## [1.0.1] - 2026-12-16

### Changed

- The lock against overlapping runs uses `flock` (util-linux) when it is installed. The kernel releases it when the run ends, even after a crash or `kill -9`, so it cannot go stale and no PID check is needed. Without `flock` the atomic `mkdir` lock with PID check is used as before. `MYSQL_BACKUP_ROTATE_LOCK=auto|flock|mkdir` overrides the choice, for example for a backup folder on a network file system.
- README: the static "tests" badge is removed.

### Fixed

- shellcheck warnings: an unused `LAST_BACKUP_FILE` variable (SC2034) is removed, and the intentional literal `"~/"` case pattern carries a targeted disable (SC2088).

### Added

- bats tests for the `flock` lock (taken and released, held by another run, forced `mkdir` mode, invalid setting).

## [1.0.0] - 2026-12-16

### Added

- `mysql-backup-rotate.sh`: backs up one, several or all MySQL/MariaDB databases with `mysqldump --single-transaction --quick --routines --triggers --events`, gzip compression and timestamped file names.
- Credentials read only from a MySQL option file via `--defaults-extra-file`.
- Automatic fallback when the account lacks privileges for events or routines (`DUMP_EVENTS` / `DUMP_ROUTINES` = `auto`, `yes`, `no`).
- Dump verification (gzip integrity and "Dump completed" footer) and a `.sha256` checksum file per backup.
- Deterministic GFS rotation: daily, weekly (configurable weekday) and monthly (configurable day of month) retention.
- `--dry-run`, `--list`, `--rotate-only` and `--restore FILE DB` with checksum verification and confirmation (`--yes` to skip).
- Upload hook and failure notification hook, lock against overlapping runs, log file, `--quiet` mode for cron, documented exit codes.
- `backup.conf.example` and `my.cnf.example`.
- bats test suite with stub `mysql` / `mysqldump` binaries.

[1.0.2]: https://github.com/asimcreative/mysql-backup-rotate/releases/tag/v1.0.2
[1.0.1]: https://github.com/asimcreative/mysql-backup-rotate/releases/tag/v1.0.1
[1.0.0]: https://github.com/asimcreative/mysql-backup-rotate/releases/tag/v1.0.0
