#!/usr/bin/env bats
#
# Tests for mysql-backup-rotate.sh. No MySQL server is needed: the mysql and
# mysqldump binaries are replaced by stubs in tests/stubs.
#
# Run: npx bats tests/        (or: bats tests/)

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO/mysql-backup-rotate.sh"
    T="$BATS_TEST_TMPDIR"
    # Copy the stubs and mark them executable: a checkout made on Windows
    # may not carry the executable bit.
    STUBS="$T/stubs"
    mkdir -p "$STUBS"
    cp "$REPO/tests/stubs/"* "$STUBS/"
    chmod +x "$STUBS"/*
    export HOME="$T/home"
    mkdir -p "$HOME"
    unset MYSQL_BACKUP_CONFIG MYSQL_BACKUP_ROTATE_LOCK

    export STUB_LOG="$T/stub.log"
    export STUB_DATABASES="information_schema mysql performance_schema sys shop blog"
    : >"$STUB_LOG"

    printf '[client]\nuser=backup\npassword="s3cr3t-pa55"\n' >"$T/my.cnf"
    chmod 600 "$T/my.cnf"

    BACKUPS="$T/backups"
    write_config
}

# write_config [EXTRA LINES...]
write_config() {
    {
        echo "BACKUP_DIR=$BACKUPS"
        echo "DEFAULTS_FILE=$T/my.cnf"
        echo "MYSQL_BIN=$STUBS/mysql"
        echo "MYSQLDUMP_BIN=$STUBS/mysqldump"
        for line in "$@"; do echo "$line"; done
    } >"$T/backup.conf"
}

mbr() { bash "$SCRIPT" --config "$T/backup.conf" "$@"; }

# dates_back END_DATE N -> N dates (YYYY-MM-DD), END_DATE first, going back.
# Uses one GNU date process for all dates.
dates_back() {
    local end=$1 n=$2 i
    for ((i = 0; i < n; i++)); do echo "$end - $i day"; done | date -u -f - +%Y-%m-%d
}

# make_daily_files DB DAYS END_DATE -> one fake backup per day, ending END_DATE
make_daily_files() {
    local db=$1 days=$2 end=$3 d
    mkdir -p "$BACKUPS/$db"
    for d in $(dates_back "$end" "$days"); do
        echo "fake" >"$BACKUPS/$db/${db}_${d}_020001.sql.gz"
        echo "x  ${db}_${d}_020001.sql.gz" >"$BACKUPS/$db/${db}_${d}_020001.sql.gz.sha256"
    done
}

remaining_dates() {
    find "$BACKUPS/$1" -maxdepth 1 -name "${1}_????-??-??_??????.sql.gz" | sed -E 's/.*_([0-9-]{10})_[0-9]{6}\.sql\.gz$/\1/' | LC_ALL=C sort
}

# ---------------------------------------------------------------- CLI basics

@test "--help prints usage and exits 0" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]
    [[ "$output" == *"--restore FILE DATABASE"* ]]
}

@test "--version prints the version" {
    run bash "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [ "$output" = "mysql-backup-rotate 1.0.1" ]
}

@test "unknown option exits 2" {
    run bash "$SCRIPT" --nope
    [ "$status" -eq 2 ]
    [[ "$output" == *"unknown option: --nope"* ]]
}

@test "option without a value exits 2" {
    run bash "$SCRIPT" --dir
    [ "$status" -eq 2 ]
    [[ "$output" == *"requires a value"* ]]
}

@test "--restore needs FILE and DATABASE" {
    run bash "$SCRIPT" --restore only-one-arg
    [ "$status" -eq 2 ]
}

@test "--list and --rotate-only cannot be combined" {
    run mbr --list --rotate-only
    [ "$status" -eq 2 ]
}

@test "invalid settings are rejected with exit 2" {
    run mbr --keep-daily 0 --dry-run
    [ "$status" -eq 2 ]
    [[ "$output" == *"KEEP_DAILY must be at least 1"* ]]

    write_config "MONTHLY_DAY=31"
    run mbr --dry-run
    [ "$status" -eq 2 ]
    [[ "$output" == *"MONTHLY_DAY must be between 1 and 28"* ]]

    write_config "WEEKLY_DAY=someday"
    run mbr --dry-run
    [ "$status" -eq 2 ]
}

@test "VERIFY_DUMP=yes with --skip-comments or --compact is rejected before dumping" {
    write_config 'EXTRA_DUMP_OPTS="--no-tablespaces --skip-comments"'
    run mbr --db shop
    [ "$status" -eq 2 ]
    [[ "$output" == *"EXTRA_DUMP_OPTS has --skip-comments"* ]]
    [[ "$output" == *"set VERIFY_DUMP=gzip"* ]]
    [ ! -s "$STUB_LOG" ]

    write_config 'EXTRA_DUMP_OPTS="--compact"'
    run mbr --dry-run
    [ "$status" -eq 2 ]

    # Fine with VERIFY_DUMP=gzip, and --list or --rotate-only are not blocked.
    write_config 'EXTRA_DUMP_OPTS="--skip-comments"' "VERIFY_DUMP=gzip"
    run mbr --dry-run
    [ "$status" -eq 0 ]
    write_config 'EXTRA_DUMP_OPTS="--skip-comments"'
    run mbr --list
    [ "$status" -eq 0 ]
}

@test "config file is parsed, never executed" {
    write_config 'KEEP_DAILY=$(touch '"$T"'/pwned)3' 'UNKNOWN_KEY=1'
    run mbr --dry-run
    [ ! -e "$T/pwned" ]
    [[ "$output" == *"Unknown setting 'UNKNOWN_KEY'"* ]]
    [ "$status" -eq 2 ]
}

@test "config values: quotes and trailing comments are removed" {
    source "$SCRIPT"
    check() {
        parse_value "$1"
        [ "$REPLY" = "$2" ] || { echo "$1 gave '$REPLY', expected '$2'"; return 1; }
    }
    check '/srv/backups' '/srv/backups'
    check '/srv/backups # comment' '/srv/backups'
    check '/srv/backups    # comment' '/srv/backups'
    check '"/srv/my backups"' '/srv/my backups'
    check '"/srv/my backups" # comment' '/srv/my backups'
    check '"shop blog"  # was "shop"' 'shop blog'
    check "'a # b' # it's a comment" 'a # b'
    check '"mail -s "Backup" me@example.com"' 'mail -s "Backup" me@example.com'
    check "'echo '#1' x' # comment" "echo '#1' x"
    check 'a#b' 'a#b'
    check '""' ''
}

@test "a commented BACKUP_DIR points at the directory, not at a quoted name" {
    write_config "BACKUP_DIR=\"$BACKUPS\"   # daily backups"
    run mbr --dry-run --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"dir=$BACKUPS keep"* ]]
}

@test "missing MySQL option file exits 3" {
    write_config "DEFAULTS_FILE=$T/does-not-exist.cnf"
    run mbr
    [ "$status" -eq 3 ]
    [[ "$output" == *"option file not found"* ]]
}

# ----------------------------------------------------------- pure functions

@test "iso_weekday matches known calendar dates" {
    source "$SCRIPT"
    [ "$(iso_weekday 2026 12 16)" = 3 ]   # Wednesday
    [ "$(iso_weekday 2026 12 20)" = 7 ]   # Sunday
    [ "$(iso_weekday 2024 02 29)" = 4 ]   # Thursday, leap day
    [ "$(iso_weekday 2000 01 01)" = 6 ]   # Saturday
    [ "$(iso_weekday 2026 01 05)" = 1 ]   # Monday
}

@test "iso_weekday agrees with GNU date for 1,100 consecutive days" {
    source "$SCRIPT"
    local d u w mismatches=0
    while read -r d u; do
        iso_weekday "${d:0:4}" "${d:5:2}" "${d:8:2}" >"$T/w"
        read -r w <"$T/w"
        if [ "$w" != "$u" ]; then echo "mismatch on $d: $w vs $u"; mismatches=$((mismatches + 1)); fi
    done < <(for ((i = 0; i < 1100; i++)); do echo "2027-12-31 - $i day"; done | date -u -f - '+%Y-%m-%d %u')
    [ "$mismatches" -eq 0 ]
}

@test "backup_stamp accepts only this tool's file names" {
    source "$SCRIPT"
    [ "$(backup_stamp shop shop_2026-12-16_020001.sql.gz)" = "2026-12-16_020001" ]
    ! backup_stamp shop shop_2026-13-16_020001.sql.gz
    ! backup_stamp shop shop_2026-12-16_020001.sql
    ! backup_stamp shop shopx_2026-12-16_020001.sql.gz
    ! backup_stamp shop other_2026-12-16_020001.sql.gz
    ! backup_stamp shop shop_2026-12-16_020001.sql.gz.partial
}

@test "gfs_classify: 120 daily backups, keep 7 daily / 4 weekly / 6 monthly" {
    source "$SCRIPT"
    local names="" d
    for d in $(dates_back 2026-12-16 120); do
        names+="shop_${d}_020001.sql.gz"$'\n'
    done
    run gfs_classify shop 7 4 6 7 1 <<<"$names"
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 120 ]

    kept=$(printf '%s\n' "${lines[@]}" | awk -F'\t' '$2 != "-" { sub(/shop_/, "", $1); print substr($1, 1, 10) ":" $2 }')
    expected="2026-12-16:daily
2026-12-15:daily
2026-12-14:daily
2026-12-13:daily,weekly
2026-12-12:daily
2026-12-11:daily
2026-12-10:daily
2026-12-06:weekly
2026-12-01:monthly
2026-11-29:weekly
2026-11-22:weekly
2026-11-01:monthly
2026-10-01:monthly
2026-09-01:monthly"
    [ "$kept" = "$expected" ]
}

@test "gfs_classify keeps only the newest backup of a day" {
    source "$SCRIPT"
    run gfs_classify shop 2 0 0 7 1 <<'EOF'
shop_2026-12-16_020001.sql.gz
shop_2026-12-16_140000.sql.gz
shop_2026-12-15_020001.sql.gz
shop_2026-12-15_235959.sql.gz
shop_2026-12-14_020001.sql.gz
not-a-backup.txt
EOF
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "shop_2026-12-16_140000.sql.gz"$'\t'"daily" ]
    [ "${lines[1]}" = "shop_2026-12-16_020001.sql.gz"$'\t'"-" ]
    [ "${lines[2]}" = "shop_2026-12-15_235959.sql.gz"$'\t'"daily" ]
    [ "${lines[3]}" = "shop_2026-12-15_020001.sql.gz"$'\t'"-" ]
    [ "${lines[4]}" = "shop_2026-12-14_020001.sql.gz"$'\t'"-" ]
    [ "${#lines[@]}" -eq 5 ]
}

@test "gfs_classify is independent of input order" {
    source "$SCRIPT"
    local a b
    a=$(printf '%s\n' shop_2026-12-0{1..9}_010000.sql.gz | gfs_classify shop 3 1 1 7 1)
    b=$(printf '%s\n' shop_2026-12-0{1..9}_010000.sql.gz | sort -r | gfs_classify shop 3 1 1 7 1)
    [ "$a" = "$b" ]
}

@test "gfs_classify honours a custom weekly day (Monday) and month day (15)" {
    source "$SCRIPT"
    local names="" d
    for d in $(dates_back 2026-12-16 60); do
        names+="shop_${d}_020001.sql.gz"$'\n'
    done
    kept=$(gfs_classify shop 1 2 2 1 15 <<<"$names" | awk -F'\t' '$2 != "-" { print substr($1, 6, 10) ":" $2 }')
    expected="2026-12-16:daily
2026-12-15:monthly
2026-12-14:weekly
2026-12-07:weekly
2026-11-15:monthly"
    [ "$kept" = "$expected" ]
}

# ----------------------------------------------------------- rotation on disk

@test "--rotate-only deletes exactly the right files and their checksums" {
    make_daily_files shop 120 2026-12-16
    echo "keep me" >"$BACKUPS/shop/notes.txt"
    echo "keep me" >"$BACKUPS/shop/shop_manual-copy.sql.gz"

    run mbr --rotate-only
    [ "$status" -eq 0 ]

    [ "$(remaining_dates shop | tr '\n' ' ')" = "2026-09-01 2026-10-01 2026-11-01 2026-11-22 2026-11-29 2026-12-01 2026-12-06 2026-12-10 2026-12-11 2026-12-12 2026-12-13 2026-12-14 2026-12-15 2026-12-16 " ]
    [ "$(find "$BACKUPS/shop" -name '*.sha256' | wc -l)" -eq 14 ]
    [ -f "$BACKUPS/shop/notes.txt" ]
    [ -f "$BACKUPS/shop/shop_manual-copy.sql.gz" ]
    [ ! -e "$BACKUPS/.mysql-backup-rotate.lock" ]
}

@test "--rotate-only is idempotent" {
    make_daily_files shop 120 2026-12-16
    mbr --rotate-only -q
    before=$(remaining_dates shop)
    mbr --rotate-only -q
    [ "$(remaining_dates shop)" = "$before" ]
}

@test "--rotate-only --dry-run deletes nothing and prints the plan" {
    make_daily_files shop 40 2026-12-16
    run mbr --rotate-only --dry-run
    [ "$status" -eq 0 ]
    [ "$(find "$BACKUPS/shop" -name '*.sql.gz' | wc -l)" -eq 40 ]
    [[ "$output" == *"[dry-run] delete $BACKUPS/shop/shop_2026-12-09_020001.sql.gz"* ]]
    [[ "$output" != *"delete $BACKUPS/shop/shop_2026-12-10_020001.sql.gz"* ]]
    [[ "$output" == *"rotation keeps"* ]]
}

@test "--list shows retention tiers" {
    make_daily_files shop 10 2026-12-16
    run mbr --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"shop_2026-12-13_020001.sql.gz"*"daily,weekly"* ]]
    [[ "$output" == *"shop_2026-12-07_020001.sql.gz"*"(pruned on next rotation)"* ]]
}

@test "--rotate-only leaves excluded databases alone and --list says so" {
    write_config "EXCLUDE_DATABASES=archive"
    make_daily_files shop 10 2026-12-16
    make_daily_files blog 10 2026-12-16
    make_daily_files archive 10 2026-12-16

    run mbr --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"archive_2026-12-07_020001.sql.gz"*"(not rotated: database not selected)"* ]]
    [[ "$output" == *"shop_2026-12-07_020001.sql.gz"*"(pruned on next rotation)"* ]]

    run mbr --rotate-only --exclude blog
    [ "$status" -eq 0 ]
    [ "$(remaining_dates archive | wc -l)" -eq 10 ]
    [ "$(remaining_dates blog | wc -l)" -eq 10 ]
    [ "$(remaining_dates shop | wc -l)" -eq 7 ]
}

# ------------------------------------------------------- backups with stubs

@test "backs up all user databases, skips system schemas, writes checksums" {
    run mbr
    [ "$status" -eq 0 ]
    [ -d "$BACKUPS/shop" ]
    [ -d "$BACKUPS/blog" ]
    [ ! -d "$BACKUPS/mysql" ]
    [ ! -d "$BACKUPS/information_schema" ]
    [ ! -d "$BACKUPS/sys" ]

    f=$(find "$BACKUPS/shop" -name 'shop_*.sql.gz')
    [ -f "$f" ]
    [[ "$(basename "$f")" =~ ^shop_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}\.sql\.gz$ ]]
    gzip -t "$f"
    gzip -dc "$f" | grep -q "INSERT INTO"
    (cd "$BACKUPS/shop" && sha256sum -c "$(basename "$f").sha256")
    [ -f "$BACKUPS/mysql-backup-rotate.log" ]
    [ ! -e "$BACKUPS/.mysql-backup-rotate.lock" ]
    [ -z "$(find "$BACKUPS" -name '*.partial')" ]
}

@test "passes credentials only via --defaults-extra-file, first and without a password" {
    run mbr --db shop
    [ "$status" -eq 0 ]
    line=$(grep '^mysqldump ' "$STUB_LOG")
    [[ "$line" == "mysqldump --defaults-extra-file=$T/my.cnf --single-transaction --quick --triggers --routines --events --no-tablespaces shop" ]]
    ! grep -q 's3cr3t' "$STUB_LOG"
    ! grep -q 's3cr3t' "$BACKUPS/mysql-backup-rotate.log"
    [[ "$output" != *"s3cr3t"* ]]
}

@test "--db and positional names select databases; --exclude skips" {
    run mbr shop
    [ "$status" -eq 0 ]
    [ -d "$BACKUPS/shop" ]
    [ ! -d "$BACKUPS/blog" ]

    rm -rf "$BACKUPS"
    run mbr --exclude shop
    [ "$status" -eq 0 ]
    [ ! -d "$BACKUPS/shop" ]
    [ -d "$BACKUPS/blog" ]
}

@test "degrades gracefully when EVENT privilege is missing (DUMP_EVENTS=auto)" {
    export STUB_DENY_EVENTS=1
    run mbr --db shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"retrying without --events"* ]]
    [[ "$output" == *"backup does not include events"* ]]
    [ "$(grep -c '^mysqldump ' "$STUB_LOG")" -eq 2 ]
    tail -n 1 "$STUB_LOG" | grep -q -- '--routines'
    ! tail -n 1 "$STUB_LOG" | grep -q -- '--events'
}

@test "degrades for routines too, but not when DUMP_ROUTINES=yes" {
    export STUB_DENY_ROUTINES=1
    run mbr --db shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"retrying without --routines"* ]]

    write_config "DUMP_ROUTINES=yes"
    rm -rf "$BACKUPS"
    run mbr --db shop
    [ "$status" -eq 5 ]
}

@test "a failing database gives exit 5, others still succeed, notify hook runs" {
    export STUB_FAIL_DB=blog
    write_config "NOTIFY_CMD=cat > $T/notify.txt; echo \"\$BACKUP_STATUS \$BACKUP_EXIT_CODE \$BACKUP_FAILED_DBS\" >> $T/notify.txt"
    run mbr
    [ "$status" -eq 5 ]
    [ -n "$(find "$BACKUPS/shop" -name '*.sql.gz')" ]
    [ -z "$(find "$BACKUPS/blog" -name '*.sql.gz' 2>/dev/null)" ]
    grep -q "failure 5 blog" "$T/notify.txt"
    grep -q "failed: blog" "$T/notify.txt"
}

@test "incomplete dump (no footer) is rejected and not kept" {
    export STUB_NO_FOOTER=1
    run mbr --db shop
    [ "$status" -eq 5 ]
    [[ "$output" == *"dump looks incomplete"* ]]
    [ -z "$(find "$BACKUPS" -name '*.sql.gz*')" ]
}

@test "upload hook gets the file path; a failing hook gives exit 6" {
    write_config "UPLOAD_CMD=echo \"\$BACKUP_DB \$BACKUP_FILE\" >> $T/uploads.txt"
    run mbr --db shop --db blog
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$T/uploads.txt")" -eq 2 ]
    grep -Eq "^shop $BACKUPS/shop/shop_[0-9-]{10}_[0-9]{6}\.sql\.gz$" "$T/uploads.txt"

    write_config "UPLOAD_CMD=exit 3"
    run mbr --db shop
    [ "$status" -eq 6 ]
    [[ "$output" == *"upload hook failed"* ]]
}

# fake_flock EXIT_CODE -> a flock(1) stand-in on PATH that logs its
# arguments and exits with EXIT_CODE (1 = "already locked").
fake_flock() {
    mkdir -p "$T/flockbin"
    printf '#!/usr/bin/env bash\necho "flock $*" >>"$STUB_LOG"\nexit %s\n' "$1" >"$T/flockbin/flock"
    chmod +x "$T/flockbin/flock"
    export PATH="$T/flockbin:$PATH"
}

@test "with flock available the lock is a flock on a lock file" {
    fake_flock 0
    run mbr --db shop
    [ "$status" -eq 0 ]
    grep -q '^flock -n 9$' "$STUB_LOG"
    grep -q '^flock -u 9$' "$STUB_LOG"
    [ -f "$BACKUPS/.mysql-backup-rotate.flock" ]
    [ ! -e "$BACKUPS/.mysql-backup-rotate.lock" ]
}

@test "a flock held by another run makes a second run exit 4" {
    fake_flock 1
    run mbr --db shop
    [ "$status" -eq 4 ]
    [[ "$output" == *"Another run is in progress (lock $BACKUPS/.mysql-backup-rotate.flock)"* ]]
    [ -z "$(find "$BACKUPS" -name '*.sql.gz')" ]
}

@test "MYSQL_BACKUP_ROTATE_LOCK=mkdir uses the directory lock even with flock" {
    fake_flock 0
    MYSQL_BACKUP_ROTATE_LOCK=mkdir run mbr --db shop
    [ "$status" -eq 0 ]
    ! grep -q '^flock' "$STUB_LOG"
    [ ! -e "$BACKUPS/.mysql-backup-rotate.lock" ]
}

@test "an invalid MYSQL_BACKUP_ROTATE_LOCK exits 2" {
    MYSQL_BACKUP_ROTATE_LOCK=nfs run mbr --db shop
    [ "$status" -eq 2 ]
    [[ "$output" == *"MYSQL_BACKUP_ROTATE_LOCK must be auto, flock or mkdir"* ]]
}

@test "a live lock makes a second run exit 4" {
    export MYSQL_BACKUP_ROTATE_LOCK=mkdir
    mkdir -p "$BACKUPS/.mysql-backup-rotate.lock"
    echo "$$" >"$BACKUPS/.mysql-backup-rotate.lock/pid"
    run mbr --db shop
    [ "$status" -eq 4 ]
    [[ "$output" == *"Another run is in progress"* ]]
    [ -d "$BACKUPS/.mysql-backup-rotate.lock" ]
}

@test "a stale lock (dead pid) is removed" {
    export MYSQL_BACKUP_ROTATE_LOCK=mkdir
    mkdir -p "$BACKUPS/.mysql-backup-rotate.lock"
    echo "999999" >"$BACKUPS/.mysql-backup-rotate.lock/pid"
    run mbr --db shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"Removing stale lock"* ]]
}

@test "--dry-run writes nothing and shows the dump and rotation plan" {
    make_daily_files shop 9 2026-12-16
    run mbr --dry-run --db shop
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] $STUBS/mysqldump --defaults-extra-file=$T/my.cnf"* ]]
    [[ "$output" == *"[dry-run] write checksum"* ]]
    [[ "$output" == *"[dry-run] delete $BACKUPS/shop/shop_2026-12-08_020001.sql.gz"* ]]
    [ "$(find "$BACKUPS/shop" -name '*.sql.gz' | wc -l)" -eq 9 ]
    [ ! -e "$BACKUPS/mysql-backup-rotate.log" ]
    ! grep -q '^mysqldump ' "$STUB_LOG"
}

@test "-q prints nothing on success" {
    run mbr -q --db shop
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# ------------------------------------------------------------------ restore

@test "restore refuses without --yes when not interactive (exit 8)" {
    mbr -q --db shop
    f=$(find "$BACKUPS/shop" -name '*.sql.gz')
    run mbr --restore "$f" shop_copy </dev/null
    [ "$status" -eq 8 ]
    ! grep -q '^mysql .*shop_copy' "$STUB_LOG"
}

@test "restore with --yes verifies the checksum and pipes the SQL into mysql" {
    mbr -q --db shop
    f=$(find "$BACKUPS/shop" -name '*.sql.gz')
    export STUB_RESTORE_OUT="$T/restored.sql"
    run mbr --restore "$f" shop_copy --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Checksum OK"* ]]
    grep -q "INSERT INTO" "$T/restored.sql"
    grep -q "^mysql --defaults-extra-file=$T/my.cnf shop_copy$" "$STUB_LOG"
}

@test "restore refuses a file whose checksum does not match (exit 7)" {
    mbr -q --db shop
    f=$(find "$BACKUPS/shop" -name '*.sql.gz')
    echo "0000000000000000000000000000000000000000000000000000000000000000  $(basename "$f")" >"$f.sha256"
    run mbr --restore "$f" shop --yes
    [ "$status" -eq 7 ]
    [[ "$output" == *"Checksum mismatch"* ]]
}

@test "restore --dry-run shows the plan only" {
    mbr -q --db shop
    f=$(find "$BACKUPS/shop" -name '*.sql.gz')
    run mbr --restore "$f" shop --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] gzip -dc $f | $STUBS/mysql --defaults-extra-file=$T/my.cnf shop"* ]]
}
