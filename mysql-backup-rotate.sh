#!/usr/bin/env bash
#
# mysql-backup-rotate - dependable MySQL/MariaDB backups with GFS rotation.
#
# Dumps one, several or all databases with mysqldump, compresses them with
# gzip, writes a SHA-256 checksum next to every file and prunes old copies
# using a deterministic daily / weekly / monthly (GFS) policy.
#
# Credentials are read from a MySQL option file (--defaults-extra-file), so
# passwords never appear in the process list, in cron or in this script.
#
# Copyright (c) 2026 Muhammad Asim Saleem
# Released under the MIT License. See LICENSE for details.

set -Eeuo pipefail

VERSION="1.0.2"
PROG="mysql-backup-rotate"

# ---------------------------------------------------------------------------
# Exit codes (documented in README.md)
# ---------------------------------------------------------------------------
EXIT_OK=0
EXIT_ERROR=1          # unexpected error
EXIT_USAGE=2          # bad command line or invalid setting
EXIT_CONFIG=3         # option file / binaries / connection problem
EXIT_LOCKED=4         # another run is still in progress
EXIT_BACKUP_FAILED=5  # at least one database could not be backed up
EXIT_UPLOAD_FAILED=6  # backups OK, but the upload hook failed
EXIT_RESTORE_FAILED=7 # restore failed (bad file, checksum mismatch, mysql error)
EXIT_ABORTED=8        # restore not confirmed

# System schemas that are never dumped when DATABASES=all.
SYSTEM_SCHEMAS="information_schema performance_schema mysql sys"

# ---------------------------------------------------------------------------
# Defaults (overridden by the config file, then by command-line flags)
# ---------------------------------------------------------------------------
BACKUP_DIR="${HOME}/backups/mysql"
DEFAULTS_FILE="${HOME}/.my.cnf"
DATABASES="all"
EXCLUDE_DATABASES=""
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
WEEKLY_DAY=7
MONTHLY_DAY=1
GZIP_LEVEL=6
DUMP_ROUTINES="auto"
DUMP_EVENTS="auto"
EXTRA_DUMP_OPTS="--no-tablespaces"
VERIFY_DUMP="yes"
MYSQL_BIN="mysql"
MYSQLDUMP_BIN="mysqldump"
LOG_FILE=""
UPLOAD_CMD=""
NOTIFY_CMD=""
NOTIFY_ON="failure"

CONFIG_KEYS="BACKUP_DIR DEFAULTS_FILE DATABASES EXCLUDE_DATABASES KEEP_DAILY
KEEP_WEEKLY KEEP_MONTHLY WEEKLY_DAY MONTHLY_DAY GZIP_LEVEL DUMP_ROUTINES
DUMP_EVENTS EXTRA_DUMP_OPTS VERIFY_DUMP MYSQL_BIN MYSQLDUMP_BIN LOG_FILE
UPLOAD_CMD NOTIFY_CMD NOTIFY_ON"

# Runtime state
MODE="backup"
DRY_RUN=0
QUIET=0
ASSUME_YES=0
NO_ROTATE=0
CONFIG_FILE=""
RESTORE_FILE=""
RESTORE_DB=""
LOG_PATH=""
LOCK_DIR=""
LOCK_FILE=""
LOCK_KIND=""
LOCK_HELD=0
CURRENT_PARTIAL=""
MADE_TMP=""
LAST_BACKUP_BASE=""
DUMP_ARGS=()
TMP_FILES=()
FAILED_DBS=()
UPLOAD_FAILED_DBS=()
OK_COUNT=0
NOTIFIED=0

# Command-line overrides (applied after the config file is loaded)
CLI_DIR=""
CLI_DEFAULTS_FILE=""
CLI_KEEP_DAILY=""
CLI_KEEP_WEEKLY=""
CLI_KEEP_MONTHLY=""
CLI_DBS=()
CLI_EXCLUDES=()

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

log() {
    local level=$1
    shift
    local line
    line="$(timestamp) [$level] $*"
    case "$level" in
        ERROR | WARN) printf '%s\n' "$line" >&2 ;;
        *) if [[ $QUIET -eq 0 ]]; then printf '%s\n' "$line"; fi ;;
    esac
    if [[ -n "$LOG_PATH" && $DRY_RUN -eq 0 ]]; then
        printf '%s\n' "$line" >>"$LOG_PATH" 2>/dev/null || true
    fi
}
info() { log INFO "$@"; }
warn() { log WARN "$@"; }
error() { log ERROR "$@"; }

die() {
    local code=$1
    shift
    error "$@"
    exit "$code"
}

plan() { printf '[dry-run] %s\n' "$*"; }

usage() {
    cat <<EOF
$PROG $VERSION - MySQL/MariaDB backups with daily/weekly/monthly rotation

Usage:
  $PROG [options] [DATABASE ...]        back up, then rotate
  $PROG --list [options]                show backups and what rotation keeps
  $PROG --rotate-only [options]         prune old backups without dumping
  $PROG --restore FILE DATABASE [--yes] restore a .sql.gz into a database

Options:
  -c, --config FILE         Config file (KEY=VALUE). Default search order:
                            \$MYSQL_BACKUP_CONFIG,
                            ~/.config/mysql-backup-rotate/backup.conf,
                            backup.conf next to this script.
  -f, --defaults-file FILE  MySQL option file with [client] user/password
                            (passed as --defaults-extra-file). Default ~/.my.cnf
  -o, --dir DIR             Backup directory. Default ~/backups/mysql
  -d, --db NAME             Database to back up (repeatable). Default: all
  -x, --exclude NAME        Database to skip when backing up all (repeatable)
      --keep-daily N        Daily copies to keep (>= 1). Default 7
      --keep-weekly N       Weekly copies to keep. Default 4
      --keep-monthly N      Monthly copies to keep. Default 6
      --no-rotate           Back up but do not prune
      --rotate-only         Prune only, do not dump
  -l, --list                List backups with their retention tier
      --restore FILE DB     Restore FILE into the existing database DB
  -y, --yes                 Do not ask for confirmation (restore)
  -n, --dry-run             Show what would happen; change nothing
  -q, --quiet               Only print warnings and errors (ideal for cron)
  -h, --help                Show this help
  -V, --version             Show version

Exit codes:
  0 ok, 1 unexpected error, 2 usage/invalid setting, 3 config/credentials,
  4 another run in progress, 5 a backup failed, 6 upload hook failed,
  7 restore failed, 8 restore not confirmed
EOF
}

# ---------------------------------------------------------------------------
# Pure helpers (also used by the test suite)
# ---------------------------------------------------------------------------

# weekday_of YYYY MM DD -> sets REPLY to 1 (Monday) .. 7 (Sunday).
# Pure bash (Sakamoto's method), no GNU date, no subshell.
weekday_of() {
    local y=$((10#$1)) m=$((10#$2)) d=$((10#$3))
    local -a t=(0 3 2 5 0 3 5 1 4 6 2 4)
    if ((m < 3)); then
        y=$((y - 1))
    fi
    REPLY=$(((y + y / 4 - y / 100 + y / 400 + t[m - 1] + d) % 7))
    if ((REPLY == 0)); then
        REPLY=7
    fi
}

# iso_weekday YYYY MM DD -> prints 1 (Monday) .. 7 (Sunday).
iso_weekday() {
    weekday_of "$@"
    printf '%s\n' "$REPLY"
}

# normalize_weekday VALUE -> 1..7, accepts 0-7 and English day names.
normalize_weekday() {
    local v
    v=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$v" in
        1 | mon | monday) echo 1 ;;
        2 | tue | tuesday) echo 2 ;;
        3 | wed | wednesday) echo 3 ;;
        4 | thu | thursday) echo 4 ;;
        5 | fri | friday) echo 5 ;;
        6 | sat | saturday) echo 6 ;;
        0 | 7 | sun | sunday) echo 7 ;;
        *) return 1 ;;
    esac
}

# parse_stamp DB BASENAME -> sets REPLY to YYYY-MM-DD_HHMMSS if BASENAME is
# a backup file produced by this tool for DB, otherwise returns 1.
parse_stamp() {
    local db=$1 name=$2 rest
    [[ "$name" == "${db}_"* ]] || return 1
    rest=${name#"${db}_"}
    [[ "$rest" =~ ^([0-9]{4})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])_([01][0-9]|2[0-3])[0-5][0-9][0-5][0-9]\.sql\.gz$ ]] || return 1
    REPLY=${rest%.sql.gz}
}

# backup_stamp DB BASENAME -> prints the timestamp, or returns 1.
backup_stamp() {
    parse_stamp "$@" || return 1
    printf '%s\n' "$REPLY"
}

# gfs_classify DB KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY WEEKLY_DAY MONTHLY_DAY
#   stdin : backup basenames for DB (any order, non-matching names ignored)
#   stdout: "<basename><TAB><tiers>" newest first, tiers is a comma list of
#           daily/weekly/monthly, or "-" when rotation would delete the file.
#
# Rules (deterministic, based only on the timestamp in the file name):
#   * Only the newest backup of any calendar day can be kept.
#   * daily  : the newest backup of each of the KEEP_DAILY most recent days.
#   * weekly : the newest backup of each of the KEEP_WEEKLY most recent days
#              that fall on WEEKLY_DAY (1=Mon .. 7=Sun).
#   * monthly: the newest backup of each of the KEEP_MONTHLY most recent days
#              whose day-of-month equals MONTHLY_DAY.
gfs_classify() {
    local db=$1 kd=$2 kw=$3 km=$4 wday=$5 mday=$6
    local nd=0 nw=0 nm=0 name stamp date prev="" tiers
    local -a names=()
    while IFS= read -r name; do
        if [[ -n "$name" ]] && parse_stamp "$db" "$name"; then
            names+=("$name")
        fi
    done
    ((${#names[@]} > 0)) || return 0

    while IFS= read -r name; do
        parse_stamp "$db" "$name"
        stamp=$REPLY
        date=${stamp%%_*}
        tiers=""
        if [[ "$date" != "$prev" ]]; then
            prev=$date
            if ((nd < kd)); then
                tiers="daily"
                nd=$((nd + 1))
            fi
            weekday_of "${date:0:4}" "${date:5:2}" "${date:8:2}"
            if ((nw < kw && REPLY == wday)); then
                tiers="${tiers:+$tiers,}weekly"
                nw=$((nw + 1))
            fi
            if ((nm < km && 10#${date:8:2} == mday)); then
                tiers="${tiers:+$tiers,}monthly"
                nm=$((nm + 1))
            fi
        fi
        printf '%s\t%s\n' "$name" "${tiers:--}"
    done < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort -r)
}

# human_size BYTES -> 1.2K / 3.4M / 5.6G
human_size() {
    awk -v b="$1" 'BEGIN {
        split("B K M G T", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%dB\n", b; else printf "%.1f%s\n", b, u[i]
    }'
}

is_yes() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        1 | y | yes | true | on) return 0 ;;
        *) return 1 ;;
    esac
}

expand_home() {
    local v=$1
    # shellcheck disable=SC2088 # a literal "~/" prefix is matched on purpose
    case "$v" in
        "~") v=$HOME ;;
        "~/"*) v="$HOME/${v#"~/"}" ;;
    esac
    v=${v//\$\{HOME\}/$HOME}
    v=${v//\$HOME/$HOME}
    printf '%s\n' "$v"
}

# ---------------------------------------------------------------------------
# Config file: KEY=VALUE lines, parsed (never sourced/executed).
# ---------------------------------------------------------------------------

# parse_value RAW -> sets REPLY to the value without quotes and without a
# trailing " # comment". A "#" inside quotes belongs to the value.
parse_value() {
    local raw=$1 q re
    for q in '"' "'"; do
        [[ "$raw" == "$q"* ]] || continue
        # In this order: simple value, value with inner quotes, the same + comment.
        for re in "^${q}([^${q}]*)${q}([[:space:]]+#.*)?\$" "^${q}(.*)${q}\$" "^${q}(.*)${q}[[:space:]]+#[^${q}]*\$"; do
            if [[ "$raw" =~ $re ]]; then
                REPLY=${BASH_REMATCH[1]}
                return 0
            fi
        done
    done
    REPLY=${raw%%[[:space:]]#*}
    REPLY=${REPLY%"${REPLY##*[![:space:]]}"}
}

load_config() {
    local file=$1 line key value lineno=0
    [[ -f "$file" ]] || die "$EXIT_CONFIG" "Config file not found: $file"
    [[ -r "$file" ]] || die "$EXIT_CONFIG" "Config file not readable: $file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line=${line%$'\r'}
        # trim leading whitespace
        line=${line#"${line%%[![:space:]]*}"}
        [[ -z "$line" || "$line" == \#* ]] && continue
        line=${line#export }
        if [[ ! "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            warn "Ignoring malformed line $lineno in $file"
            continue
        fi
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        # trim trailing whitespace
        value=${value%"${value##*[![:space:]]}"}
        parse_value "$value"
        value=$REPLY
        if [[ " ${CONFIG_KEYS//$'\n'/ } " != *" $key "* ]]; then
            warn "Unknown setting '$key' on line $lineno of $file (ignored)"
            continue
        fi
        case "$key" in
            BACKUP_DIR | DEFAULTS_FILE | LOG_FILE | MYSQL_BIN | MYSQLDUMP_BIN)
                value=$(expand_home "$value")
                ;;
        esac
        printf -v "$key" '%s' "$value"
    done <"$file"
}

find_config() {
    local script_dir
    if [[ -n "$CONFIG_FILE" ]]; then
        printf '%s\n' "$CONFIG_FILE"
        return 0
    fi
    if [[ -n "${MYSQL_BACKUP_CONFIG:-}" ]]; then
        printf '%s\n' "$MYSQL_BACKUP_CONFIG"
        return 0
    fi
    if [[ -f "$HOME/.config/mysql-backup-rotate/backup.conf" ]]; then
        printf '%s\n' "$HOME/.config/mysql-backup-rotate/backup.conf"
        return 0
    fi
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    if [[ -f "$script_dir/backup.conf" ]]; then
        printf '%s\n' "$script_dir/backup.conf"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Argument parsing and validation
# ---------------------------------------------------------------------------
need_arg() {
    if [[ $# -lt 2 || -z "$2" ]]; then
        printf '%s: option %s requires a value\n' "$PROG" "$1" >&2
        exit "$EXIT_USAGE"
    fi
}

set_mode() {
    if [[ "$MODE" != "backup" && "$MODE" != "$1" ]]; then
        printf '%s: --%s cannot be combined with --%s\n' "$PROG" "$1" "$MODE" >&2
        exit "$EXIT_USAGE"
    fi
    MODE=$1
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c | --config) need_arg "$@"; CONFIG_FILE=$2; shift 2 ;;
            --config=*) CONFIG_FILE=${1#*=}; shift ;;
            -f | --defaults-file) need_arg "$@"; CLI_DEFAULTS_FILE=$2; shift 2 ;;
            --defaults-file=*) CLI_DEFAULTS_FILE=${1#*=}; shift ;;
            -o | --dir) need_arg "$@"; CLI_DIR=$2; shift 2 ;;
            --dir=*) CLI_DIR=${1#*=}; shift ;;
            -d | --db) need_arg "$@"; CLI_DBS+=("$2"); shift 2 ;;
            --db=*) CLI_DBS+=("${1#*=}"); shift ;;
            -x | --exclude) need_arg "$@"; CLI_EXCLUDES+=("$2"); shift 2 ;;
            --exclude=*) CLI_EXCLUDES+=("${1#*=}"); shift ;;
            --keep-daily) need_arg "$@"; CLI_KEEP_DAILY=$2; shift 2 ;;
            --keep-weekly) need_arg "$@"; CLI_KEEP_WEEKLY=$2; shift 2 ;;
            --keep-monthly) need_arg "$@"; CLI_KEEP_MONTHLY=$2; shift 2 ;;
            --no-rotate) NO_ROTATE=1; shift ;;
            --rotate-only) set_mode rotate; shift ;;
            -l | --list) set_mode list; shift ;;
            --restore)
                set_mode restore
                if [[ $# -lt 3 || -z "$2" || -z "$3" ]]; then
                    printf '%s: --restore requires FILE and DATABASE\n' "$PROG" >&2
                    exit "$EXIT_USAGE"
                fi
                RESTORE_FILE=$2
                RESTORE_DB=$3
                shift 3
                ;;
            -y | --yes) ASSUME_YES=1; shift ;;
            -n | --dry-run) DRY_RUN=1; shift ;;
            -q | --quiet) QUIET=1; shift ;;
            -h | --help) usage; exit "$EXIT_OK" ;;
            -V | --version) printf '%s %s\n' "$PROG" "$VERSION"; exit "$EXIT_OK" ;;
            --) shift; CLI_DBS+=("$@"); break ;;
            -*)
                printf '%s: unknown option: %s\nTry --help.\n' "$PROG" "$1" >&2
                exit "$EXIT_USAGE"
                ;;
            *) CLI_DBS+=("$1"); shift ;;
        esac
    done
    if [[ "$MODE" == "restore" && ${#CLI_DBS[@]} -gt 0 ]]; then
        printf '%s: database names cannot be combined with --restore\n' "$PROG" >&2
        exit "$EXIT_USAGE"
    fi
}

apply_cli_overrides() {
    if [[ -n "$CLI_DIR" ]]; then BACKUP_DIR=$CLI_DIR; fi
    if [[ -n "$CLI_DEFAULTS_FILE" ]]; then DEFAULTS_FILE=$CLI_DEFAULTS_FILE; fi
    if [[ -n "$CLI_KEEP_DAILY" ]]; then KEEP_DAILY=$CLI_KEEP_DAILY; fi
    if [[ -n "$CLI_KEEP_WEEKLY" ]]; then KEEP_WEEKLY=$CLI_KEEP_WEEKLY; fi
    if [[ -n "$CLI_KEEP_MONTHLY" ]]; then KEEP_MONTHLY=$CLI_KEEP_MONTHLY; fi
    if [[ ${#CLI_DBS[@]} -gt 0 ]]; then DATABASES="${CLI_DBS[*]}"; fi
    if [[ ${#CLI_EXCLUDES[@]} -gt 0 ]]; then
        EXCLUDE_DATABASES="${EXCLUDE_DATABASES:+$EXCLUDE_DATABASES }${CLI_EXCLUDES[*]}"
    fi
}

invalid() {
    printf '%s: invalid setting: %s\n' "$PROG" "$*" >&2
    exit "$EXIT_USAGE"
}

validate_db_name() {
    local db=$1
    [[ -n "$db" ]] || return 1
    [[ "$db" != */* && "$db" != -* && "$db" != .* ]] || return 1
    return 0
}

validate_settings() {
    local n
    for n in KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
        [[ "${!n}" =~ ^[0-9]+$ ]] || invalid "$n must be a whole number (got '${!n}')"
    done
    ((10#$KEEP_DAILY >= 1)) || invalid "KEEP_DAILY must be at least 1 so the newest backup is always kept"
    KEEP_DAILY=$((10#$KEEP_DAILY))
    KEEP_WEEKLY=$((10#$KEEP_WEEKLY))
    KEEP_MONTHLY=$((10#$KEEP_MONTHLY))
    WEEKLY_DAY=$(normalize_weekday "$WEEKLY_DAY") || invalid "WEEKLY_DAY must be 1-7 (1=Monday, 7=Sunday) or a day name"
    if [[ ! "$MONTHLY_DAY" =~ ^[0-9]+$ ]] || ((10#$MONTHLY_DAY < 1 || 10#$MONTHLY_DAY > 28)); then
        invalid "MONTHLY_DAY must be between 1 and 28 (got '$MONTHLY_DAY')"
    fi
    MONTHLY_DAY=$((10#$MONTHLY_DAY))
    [[ "$GZIP_LEVEL" =~ ^[1-9]$ ]] || invalid "GZIP_LEVEL must be 1-9 (got '$GZIP_LEVEL')"
    for n in DUMP_ROUTINES DUMP_EVENTS; do
        case "${!n}" in auto | yes | no) ;; *) invalid "$n must be auto, yes or no" ;; esac
    done
    case "$VERIFY_DUMP" in yes | gzip | no) ;; *) invalid "VERIFY_DUMP must be yes, gzip or no" ;; esac
    # VERIFY_DUMP=yes looks for the "-- Dump completed" comment, which these
    # options remove: every dump would be rejected and thrown away.
    if [[ "$MODE" == "backup" && "$VERIFY_DUMP" == "yes" ]]; then
        local opt
        local -a opts=()
        read -r -a opts <<<"$EXTRA_DUMP_OPTS"
        for opt in ${opts[@]+"${opts[@]}"}; do
            case "$opt" in
                --skip-comments | --compact)
                    invalid "EXTRA_DUMP_OPTS has $opt, which removes the '-- Dump completed' footer that VERIFY_DUMP=yes checks; set VERIFY_DUMP=gzip"
                    ;;
            esac
        done
    fi
    case "$NOTIFY_ON" in failure | always) ;; *) invalid "NOTIFY_ON must be failure or always" ;; esac
    [[ -n "$BACKUP_DIR" ]] || invalid "BACKUP_DIR is empty"
    BACKUP_DIR=$(expand_home "$BACKUP_DIR")
    BACKUP_DIR=${BACKUP_DIR%/}
    [[ -n "$BACKUP_DIR" ]] || invalid "BACKUP_DIR must not be /"
    DEFAULTS_FILE=$(expand_home "$DEFAULTS_FILE")
    case "$BACKUP_DIR" in
        */public_html | */public_html/* | */www | */www/*)
            warn "BACKUP_DIR ($BACKUP_DIR) looks web-accessible. Keep backups outside public_html."
            ;;
    esac
    case "$LOG_FILE" in
        off | none) LOG_PATH="" ;;
        "") LOG_PATH="$BACKUP_DIR/$PROG.log" ;;
        *) LOG_PATH=$(expand_home "$LOG_FILE") ;;
    esac
    local db
    local -a names=()
    read -r -a names <<<"$DATABASES $EXCLUDE_DATABASES"
    for db in ${names[@]+"${names[@]}"}; do
        validate_db_name "$db" || invalid "unsafe database name '$db'"
    done
}

# ---------------------------------------------------------------------------
# Environment checks
# ---------------------------------------------------------------------------
check_defaults_file() {
    [[ -f "$DEFAULTS_FILE" ]] ||
        die "$EXIT_CONFIG" "MySQL option file not found: $DEFAULTS_FILE (see my.cnf.example)"
    [[ -r "$DEFAULTS_FILE" ]] ||
        die "$EXIT_CONFIG" "MySQL option file is not readable: $DEFAULTS_FILE"
    # Warn when group/other have any access (GNU stat first, then BSD stat).
    local perms
    perms=$(stat -c '%a' "$DEFAULTS_FILE" 2>/dev/null || stat -f '%Lp' "$DEFAULTS_FILE" 2>/dev/null || true)
    if [[ "$perms" =~ ^[0-7]{3,4}$ && "${perms: -2}" != "00" ]]; then
        warn "MySQL option file $DEFAULTS_FILE has permissions $perms; run: chmod 600 $DEFAULTS_FILE"
    fi
}

require_bin() {
    command -v "$1" >/dev/null 2>&1 || die "$EXIT_CONFIG" "Required program not found: $1"
}

# ---------------------------------------------------------------------------
# Locking. With flock(1) (util-linux) the kernel holds the lock and drops it
# when the process exits, so there are no stale locks and no PID checks.
# Without flock, or with MYSQL_BACKUP_ROTATE_LOCK=mkdir (for example on a
# network file system without flock support), an atomic mkdir lock is used
# and a stale lock is detected by its PID.
# ---------------------------------------------------------------------------
acquire_lock() {
    local method=${MYSQL_BACKUP_ROTATE_LOCK:-auto}
    case "$method" in
        auto) if command -v flock >/dev/null 2>&1; then method="flock"; else method="mkdir"; fi ;;
        flock) require_bin flock ;;
        mkdir) ;;
        *) die "$EXIT_USAGE" "MYSQL_BACKUP_ROTATE_LOCK must be auto, flock or mkdir" ;;
    esac
    if [[ "$method" == flock ]]; then
        acquire_flock
    else
        acquire_mkdir_lock
    fi
}

acquire_flock() {
    # The lock file stays in place: deleting it would let two runs lock two
    # different files.
    LOCK_FILE="$BACKUP_DIR/.$PROG.flock"
    if ! exec 9>>"$LOCK_FILE"; then
        die "$EXIT_CONFIG" "Cannot open lock file $LOCK_FILE"
    fi
    if ! flock -n 9; then
        exec 9>&-
        die "$EXIT_LOCKED" "Another run is in progress (lock $LOCK_FILE)"
    fi
    LOCK_KIND="flock"
    LOCK_HELD=1
}

acquire_mkdir_lock() {
    LOCK_KIND="mkdir"
    LOCK_DIR="$BACKUP_DIR/.$PROG.lock"
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" >"$LOCK_DIR/pid"
        LOCK_HELD=1
        return 0
    fi
    local pid=""
    pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [[ -z "$pid" ]]; then
        sleep 2
        pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    fi
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        die "$EXIT_LOCKED" "Another run is in progress (pid $pid, lock $LOCK_DIR)"
    fi
    warn "Removing stale lock $LOCK_DIR (pid ${pid:-unknown} is not running)"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || die "$EXIT_LOCKED" "Could not acquire lock $LOCK_DIR"
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    LOCK_HELD=1
}

release_lock() {
    [[ $LOCK_HELD -eq 1 ]] || return 0
    if [[ "$LOCK_KIND" == flock ]]; then
        flock -u 9 2>/dev/null || true
        exec 9>&-
    elif [[ -n "$LOCK_DIR" ]]; then
        rm -rf "$LOCK_DIR"
    fi
    LOCK_HELD=0
}

# make_tmp -> sets MADE_TMP (not a subshell, so cleanup can track the file)
make_tmp() {
    MADE_TMP=$(mktemp "${TMPDIR:-/tmp}/$PROG.XXXXXX")
    TMP_FILES+=("$MADE_TMP")
}

# ---------------------------------------------------------------------------
# Checksums
# ---------------------------------------------------------------------------
sha256_of() {
    local out
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$1")
    elif command -v shasum >/dev/null 2>&1; then
        out=$(shasum -a 256 "$1")
    elif command -v openssl >/dev/null 2>&1; then
        out=$(openssl dgst -sha256 -r "$1")
    else
        return 1
    fi
    printf '%s\n' "${out%% *}"
}

# verify_checksum FILE -> 0 ok, 1 mismatch, 2 no sidecar, 3 no tool
verify_checksum() {
    local file=$1 sidecar="$1.sha256" expected actual
    [[ -f "$sidecar" ]] || return 2
    expected=$(awk 'NR == 1 { print $1 }' "$sidecar")
    actual=$(sha256_of "$file") || return 3
    [[ "$expected" == "$actual" ]]
}

# ---------------------------------------------------------------------------
# Database discovery
# ---------------------------------------------------------------------------
list_all_databases() {
    local out db
    if ! out=$("$MYSQL_BIN" --defaults-extra-file="$DEFAULTS_FILE" -N -B -e 'SHOW DATABASES' 2>&1); then
        error "Could not list databases: $out"
        return 1
    fi
    while IFS= read -r db; do
        db=${db%$'\r'}
        [[ -n "$db" ]] || continue
        if [[ " $SYSTEM_SCHEMAS " == *" $db "* ]]; then continue; fi
        printf '%s\n' "$db"
    done <<<"$out"
}

resolve_databases() {
    local -a candidates=()
    local db
    if [[ "$DATABASES" == "all" ]]; then
        require_bin "$MYSQL_BIN"
        local listed
        listed=$(list_all_databases) || exit "$EXIT_CONFIG"
        while IFS= read -r db; do
            [[ -n "$db" ]] && candidates+=("$db")
        done <<<"$listed"
    else
        read -r -a candidates <<<"$DATABASES"
    fi
    for db in ${candidates[@]+"${candidates[@]}"}; do
        if [[ " $EXCLUDE_DATABASES " == *" $db "* ]]; then continue; fi
        if ! validate_db_name "$db"; then
            warn "Skipping database with unsafe name: '$db'"
            continue
        fi
        printf '%s\n' "$db"
    done
}

# ---------------------------------------------------------------------------
# Backup
# ---------------------------------------------------------------------------

# Matches mysqldump errors caused by missing EVENT / routine privileges.
is_privilege_error() { grep -Eiq 'access denied|privilege' "$1"; }
mentions_events() { grep -Eiq "show events|show create event|'event'|event privilege" "$1"; }
mentions_routines() { grep -Eiq 'show (create )?(procedure|function)|(procedure|function) status|show_routine|mysql\.proc|routine' "$1"; }

build_dump_args() {
    local routines=$1 events=$2
    DUMP_ARGS=("--defaults-extra-file=$DEFAULTS_FILE" --single-transaction --quick --triggers)
    if [[ "$routines" != "no" ]]; then DUMP_ARGS+=(--routines); fi
    if [[ "$events" != "no" ]]; then DUMP_ARGS+=(--events); fi
    local -a extra=()
    read -r -a extra <<<"$EXTRA_DUMP_OPTS"
    if [[ ${#extra[@]} -gt 0 ]]; then DUMP_ARGS+=("${extra[@]}"); fi
}

run_upload_hook() {
    local db=$1 file=$2 out
    [[ -n "$UPLOAD_CMD" ]] || return 0
    if [[ $DRY_RUN -eq 1 ]]; then
        plan "run upload hook for $db (BACKUP_FILE=$file)"
        return 0
    fi
    info "[$db] running upload hook"
    if out=$(env BACKUP_FILE="$file" BACKUP_CHECKSUM_FILE="$file.sha256" BACKUP_DB="$db" \
        BACKUP_DIR="$BACKUP_DIR" bash -c "$UPLOAD_CMD" 2>&1); then
        if [[ -n "$out" ]]; then info "[$db] upload hook: $out"; fi
        return 0
    else
        local rc=$?
        error "[$db] upload hook failed with exit code $rc${out:+: $out}"
        return 1
    fi
}

# backup_db DB -> 0 on success; sets LAST_BACKUP_BASE
backup_db() {
    local db=$1 dir="$BACKUP_DIR/$1" stamp base target tmp errfile
    stamp=$(date '+%Y-%m-%d_%H%M%S')
    base="${db}_${stamp}.sql.gz"
    target="$dir/$base"
    tmp="$target.partial"
    LAST_BACKUP_BASE=$base

    local routines=$DUMP_ROUTINES events=$DUMP_EVENTS
    if [[ $DRY_RUN -eq 1 ]]; then
        build_dump_args "$routines" "$events"
        plan "$MYSQLDUMP_BIN ${DUMP_ARGS[*]} $db | gzip -$GZIP_LEVEL > $target"
        if [[ "$routines" == "auto" || "$events" == "auto" ]]; then
            plan "(retry without --events/--routines if the account lacks those privileges)"
        fi
        if [[ "$VERIFY_DUMP" != "no" ]]; then plan "verify $base (VERIFY_DUMP=$VERIFY_DUMP)"; fi
        plan "write checksum $base.sha256"
        run_upload_hook "$db" "$target"
        return 0
    fi

    # NOTE: backup_db is called from an `if`, where bash disables errexit,
    # so every step that matters is checked explicitly.
    if ! mkdir -p "$dir"; then
        error "[$db] cannot create $dir"
        return 1
    fi
    rm -f "$dir"/*.partial
    make_tmp
    errfile=$MADE_TMP
    CURRENT_PARTIAL=$tmp
    info "[$db] dumping to $target"

    while :; do
        build_dump_args "$routines" "$events"
        : >"$errfile"
        if "$MYSQLDUMP_BIN" "${DUMP_ARGS[@]}" "$db" 2>"$errfile" | gzip -c "-$GZIP_LEVEL" >"$tmp"; then
            break
        fi
        if is_privilege_error "$errfile"; then
            if [[ "$events" == "auto" ]] && mentions_events "$errfile"; then
                warn "[$db] no privilege to dump events; retrying without --events"
                events="no"
                continue
            fi
            if [[ "$routines" == "auto" ]] && mentions_routines "$errfile"; then
                warn "[$db] no privilege to dump routines; retrying without --routines"
                routines="no"
                continue
            fi
        fi
        error "[$db] mysqldump/gzip failed: $(tr '\n' ' ' <"$errfile")"
        rm -f "$tmp"
        CURRENT_PARTIAL=""
        return 1
    done

    if [[ -s "$errfile" ]]; then
        warn "[$db] mysqldump: $(tr '\n' ' ' <"$errfile")"
    fi

    case "$VERIFY_DUMP" in
        yes)
            local last
            if ! last=$(gzip -dc "$tmp" | tail -n 1); then
                error "[$db] compressed dump is corrupt"
                rm -f "$tmp"; CURRENT_PARTIAL=""
                return 1
            fi
            if [[ "$last" != "-- Dump completed"* ]]; then
                error "[$db] dump looks incomplete (no '-- Dump completed' footer)"
                rm -f "$tmp"; CURRENT_PARTIAL=""
                return 1
            fi
            ;;
        gzip)
            if ! gzip -t "$tmp" 2>/dev/null; then
                error "[$db] compressed dump is corrupt"
                rm -f "$tmp"; CURRENT_PARTIAL=""
                return 1
            fi
            ;;
    esac

    if ! mv -f "$tmp" "$target"; then
        error "[$db] could not move $tmp into place"
        rm -f "$tmp"; CURRENT_PARTIAL=""
        return 1
    fi
    CURRENT_PARTIAL=""

    local hash
    if hash=$(sha256_of "$target"); then
        if ! printf '%s  %s\n' "$hash" "$base" >"$target.sha256"; then
            error "[$db] could not write $target.sha256"
            return 1
        fi
    else
        warn "[$db] no sha256sum/shasum/openssl found; checksum not written"
    fi

    local size
    size=$(wc -c <"$target" | tr -d ' ')
    info "[$db] ok: $base ($(human_size "$size"))"
    if [[ "$events" == "no" && "$DUMP_EVENTS" == "auto" ]]; then
        warn "[$db] backup does not include events"
    fi
    if [[ "$routines" == "no" && "$DUMP_ROUTINES" == "auto" ]]; then
        warn "[$db] backup does not include routines"
    fi

    if ! run_upload_hook "$db" "$target"; then
        UPLOAD_FAILED_DBS+=("$db")
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Rotation
# ---------------------------------------------------------------------------

# backup_names DIR DB -> basenames of backup files in DIR for DB
backup_names() {
    local dir=$1 db=$2 f name
    for f in "$dir/${db}_"*.sql.gz; do
        [[ -f "$f" ]] || continue
        name=${f##*/}
        if parse_stamp "$db" "$name"; then
            printf '%s\n' "$name"
        fi
    done
}

# is_selected DB -> 0 when DATABASES / EXCLUDE_DATABASES select DB for rotation
is_selected() {
    if [[ " $EXCLUDE_DATABASES " == *" $1 "* ]]; then return 1; fi
    [[ "$DATABASES" == "all" || " $DATABASES " == *" $1 "* ]]
}

# rotate_db DB [VIRTUAL_NAME]
# VIRTUAL_NAME lets a dry run include the backup it would have just created.
rotate_db() {
    local db=$1 virtual=${2:-} dir="$BACKUP_DIR/$1" name tiers deleted=0 kept=0
    local names
    names=$(backup_names "$dir" "$db")
    if [[ -n "$virtual" ]]; then
        names="${names:+$names$'\n'}$virtual"
    fi
    [[ -n "$names" ]] || return 0

    while IFS=$'\t' read -r name tiers; do
        if [[ "$tiers" != "-" ]]; then
            kept=$((kept + 1))
            continue
        fi
        if [[ $DRY_RUN -eq 1 ]]; then
            plan "delete $dir/$name"
        else
            rm -f -- "$dir/$name" "$dir/$name.sha256"
            info "[$db] rotated out $name"
        fi
        deleted=$((deleted + 1))
    done < <(printf '%s\n' "$names" | gfs_classify "$db" "$KEEP_DAILY" "$KEEP_WEEKLY" "$KEEP_MONTHLY" "$WEEKLY_DAY" "$MONTHLY_DAY")

    if [[ $DRY_RUN -eq 1 ]]; then
        plan "[$db] rotation keeps $kept, deletes $deleted"
    else
        info "[$db] rotation kept $kept, deleted $deleted"
    fi
}

backup_db_dirs() {
    local d
    [[ -d "$BACKUP_DIR" ]] || return 0
    for d in "$BACKUP_DIR"/*/; do
        [[ -d "$d" ]] || continue
        d=${d%/}
        printf '%s\n' "${d##*/}"
    done
}

# ---------------------------------------------------------------------------
# Modes
# ---------------------------------------------------------------------------
do_list() {
    local db name tiers size found=0
    printf 'Backups in %s (keep daily=%s weekly=%s monthly=%s)\n\n' \
        "$BACKUP_DIR" "$KEEP_DAILY" "$KEEP_WEEKLY" "$KEEP_MONTHLY"
    printf '%-24s %-48s %9s  %s\n' "DATABASE" "FILE" "SIZE" "RETENTION"
    while IFS= read -r db; do
        [[ -n "$db" ]] || continue
        while IFS=$'\t' read -r name tiers; do
            [[ -n "$name" ]] || continue
            found=1
            size=$(wc -c <"$BACKUP_DIR/$db/$name" | tr -d ' ')
            if ! is_selected "$db"; then
                tiers="(not rotated: database not selected)"
            elif [[ "$tiers" == "-" ]]; then
                tiers="(pruned on next rotation)"
            fi
            printf '%-24s %-48s %9s  %s\n' "$db" "$name" "$(human_size "$size")" "$tiers"
        done < <(backup_names "$BACKUP_DIR/$db" "$db" |
            gfs_classify "$db" "$KEEP_DAILY" "$KEEP_WEEKLY" "$KEEP_MONTHLY" "$WEEKLY_DAY" "$MONTHLY_DAY")
    done < <(backup_db_dirs)
    if [[ $found -eq 0 ]]; then
        printf '(no backups found)\n'
    fi
}

do_rotate_only() {
    local db any=0
    if [[ $DRY_RUN -eq 0 ]]; then
        mkdir -p "$BACKUP_DIR"
        acquire_lock
    fi
    while IFS= read -r db; do
        [[ -n "$db" ]] || continue
        if ! is_selected "$db"; then continue; fi
        any=1
        rotate_db "$db"
    done < <(backup_db_dirs)
    if [[ $any -eq 0 ]]; then
        info "Nothing to rotate in $BACKUP_DIR"
    fi
}

do_restore() {
    local file=$RESTORE_FILE db=$RESTORE_DB rc
    validate_db_name "$db" || die "$EXIT_USAGE" "Unsafe database name: '$db'"
    [[ -f "$file" ]] || die "$EXIT_RESTORE_FAILED" "Backup file not found: $file"
    check_defaults_file
    require_bin "$MYSQL_BIN"
    require_bin gzip

    if verify_checksum "$file"; then
        info "Checksum OK: ${file##*/}"
    else
        rc=$?
        case $rc in
            1) die "$EXIT_RESTORE_FAILED" "Checksum mismatch for $file; refusing to restore" ;;
            2) warn "No checksum file for $file; skipping checksum verification" ;;
            3) warn "No sha256 tool available; skipping checksum verification" ;;
        esac
    fi
    gzip -t "$file" 2>/dev/null || die "$EXIT_RESTORE_FAILED" "Not a valid gzip file: $file"

    if [[ $DRY_RUN -eq 1 ]]; then
        plan "gzip -dc $file | $MYSQL_BIN --defaults-extra-file=$DEFAULTS_FILE $db"
        return 0
    fi

    if [[ $ASSUME_YES -eq 0 ]]; then
        if [[ ! -t 0 ]]; then
            die "$EXIT_ABORTED" "Refusing to restore without confirmation; re-run with --yes"
        fi
        printf 'This replaces the tables in database "%s" with the contents of\n  %s\n' "$db" "$file" >&2
        printf 'Type the database name to continue: ' >&2
        local answer=""
        read -r answer || true
        if [[ "$answer" != "$db" ]]; then
            die "$EXIT_ABORTED" "Restore aborted"
        fi
    fi

    info "Restoring ${file##*/} into $db"
    local errfile
    make_tmp
    errfile=$MADE_TMP
    if gzip -dc "$file" | "$MYSQL_BIN" --defaults-extra-file="$DEFAULTS_FILE" "$db" 2>"$errfile"; then
        info "Restore of $db completed"
    else
        die "$EXIT_RESTORE_FAILED" "Restore failed: $(tr '\n' ' ' <"$errfile")"
    fi
}

do_backup() {
    check_defaults_file
    require_bin "$MYSQLDUMP_BIN"
    require_bin gzip

    if [[ $DRY_RUN -eq 0 ]]; then
        mkdir -p "$BACKUP_DIR"
        acquire_lock
        info "$PROG $VERSION starting (dir $BACKUP_DIR)"
    fi

    local -a dbs=()
    local db listed
    if ! listed=$(resolve_databases); then
        exit "$EXIT_CONFIG"
    fi
    while IFS= read -r db; do
        [[ -n "$db" ]] && dbs+=("$db")
    done <<<"$listed"
    if [[ ${#dbs[@]} -eq 0 ]]; then
        die "$EXIT_CONFIG" "No databases to back up (check DATABASES / EXCLUDE_DATABASES and the account's privileges)"
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        plan "databases: ${dbs[*]}"
    fi

    for db in "${dbs[@]}"; do
        if backup_db "$db"; then
            OK_COUNT=$((OK_COUNT + 1))
            if [[ $NO_ROTATE -eq 0 ]]; then
                if [[ $DRY_RUN -eq 1 ]]; then
                    rotate_db "$db" "$LAST_BACKUP_BASE"
                else
                    rotate_db "$db"
                fi
            fi
        else
            FAILED_DBS+=("$db")
            if [[ $NO_ROTATE -eq 0 ]]; then warn "[$db] skipping rotation because the backup failed"; fi
        fi
    done

    if [[ $DRY_RUN -eq 1 ]]; then
        return 0
    fi
    if [[ ${#FAILED_DBS[@]} -gt 0 ]]; then
        error "Finished: ${OK_COUNT} ok, ${#FAILED_DBS[@]} failed (${FAILED_DBS[*]})"
        exit "$EXIT_BACKUP_FAILED"
    fi
    if [[ ${#UPLOAD_FAILED_DBS[@]} -gt 0 ]]; then
        error "Finished: backups ok, upload hook failed for: ${UPLOAD_FAILED_DBS[*]}"
        exit "$EXIT_UPLOAD_FAILED"
    fi
    info "Finished: ${OK_COUNT} database(s) backed up"
}

# ---------------------------------------------------------------------------
# Notifications and cleanup
# ---------------------------------------------------------------------------
notify() {
    local rc=$1 status="failure" summary
    [[ -n "$NOTIFY_CMD" && $NOTIFIED -eq 0 && $DRY_RUN -eq 0 && "$MODE" == "backup" ]] || return 0
    if [[ $rc -eq 0 ]]; then
        [[ "$NOTIFY_ON" == "always" ]] || return 0
        status="success"
    fi
    NOTIFIED=1
    summary="$PROG on $(hostname 2>/dev/null || echo unknown): $status (exit $rc)"
    if [[ ${#FAILED_DBS[@]} -gt 0 ]]; then summary+="; failed: ${FAILED_DBS[*]}"; fi
    if [[ ${#UPLOAD_FAILED_DBS[@]} -gt 0 ]]; then summary+="; upload failed: ${UPLOAD_FAILED_DBS[*]}"; fi
    if ! printf '%s\n' "$summary" | env BACKUP_STATUS="$status" BACKUP_EXIT_CODE="$rc" \
        BACKUP_FAILED_DBS="${FAILED_DBS[*]:-}" BACKUP_SUMMARY="$summary" \
        BACKUP_LOG_FILE="$LOG_PATH" BACKUP_DIR="$BACKUP_DIR" \
        BACKUP_HOST="$(hostname 2>/dev/null || echo unknown)" \
        bash -c "$NOTIFY_CMD" >/dev/null 2>&1; then
        warn "Notification command failed"
    fi
}

on_exit() {
    local rc=$?
    trap - EXIT
    if [[ -n "$CURRENT_PARTIAL" ]]; then rm -f "$CURRENT_PARTIAL"; fi
    if [[ ${#TMP_FILES[@]} -gt 0 ]]; then rm -f "${TMP_FILES[@]}"; fi
    notify "$rc" || true
    release_lock
    exit "$rc"
}

on_err() {
    local rc=$? line=$1
    error "Unexpected error (exit $rc) on line $line"
    exit "$EXIT_ERROR"
}

main() {
    parse_args "$@"
    local cfg
    if cfg=$(find_config); then
        load_config "$cfg"
    fi
    apply_cli_overrides
    validate_settings
    umask 077
    trap on_exit EXIT
    trap 'on_err $LINENO' ERR
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -n "$LOG_PATH" && $DRY_RUN -eq 0 ]]; then
        mkdir -p "$(dirname "$LOG_PATH")" 2>/dev/null || true
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        plan "mode=$MODE dir=$BACKUP_DIR keep daily=$KEEP_DAILY weekly=$KEEP_WEEKLY monthly=$KEEP_MONTHLY (weekday $WEEKLY_DAY, day-of-month $MONTHLY_DAY)"
    fi

    case "$MODE" in
        backup) do_backup ;;
        rotate) do_rotate_only ;;
        list) do_list ;;
        restore) do_restore ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
