#!/usr/bin/env bats
#
# Integration tests against a real MySQL or MariaDB server: dump, rotate,
# restore. Skipped unless MBR_IT_HOST is set, so `bats tests/` without a
# server only runs the stub-based suite.
#
#   MBR_IT_HOST       server host (required, e.g. 127.0.0.1)
#   MBR_IT_PORT       port (default 3306)
#   MBR_IT_USER       account with CREATE/DROP rights (default root)
#   MBR_IT_PASSWORD   its password (default empty)
#   MBR_IT_DUMP_OPTS  EXTRA_DUMP_OPTS for this server (default --no-tablespaces;
#                     add --column-statistics=0 when a MySQL 8 mysqldump
#                     talks to MariaDB)
#
# Run: MBR_IT_HOST=127.0.0.1 MBR_IT_PASSWORD=secret bats tests/integration.bats

DB=mbr_it_shop

setup() {
    if [[ -z "${MBR_IT_HOST:-}" ]]; then
        skip "MBR_IT_HOST not set (no database server for integration tests)"
    fi
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO/mysql-backup-rotate.sh"
    T="$BATS_TEST_TMPDIR"
    export HOME="$T/home"
    mkdir -p "$HOME"
    unset MYSQL_BACKUP_CONFIG MYSQL_BACKUP_ROTATE_LOCK

    printf '[client]\nhost=%s\nport=%s\nuser=%s\npassword="%s"\n' \
        "$MBR_IT_HOST" "${MBR_IT_PORT:-3306}" "${MBR_IT_USER:-root}" "${MBR_IT_PASSWORD:-}" >"$T/my.cnf"
    chmod 600 "$T/my.cnf"

    BACKUPS="$T/backups"
    {
        echo "BACKUP_DIR=$BACKUPS"
        echo "DEFAULTS_FILE=$T/my.cnf"
        echo "DATABASES=all"
        echo "EXTRA_DUMP_OPTS=${MBR_IT_DUMP_OPTS:---no-tablespaces}"
        echo "KEEP_DAILY=3"
        echo "KEEP_WEEKLY=0"
        echo "KEEP_MONTHLY=0"
    } >"$T/backup.conf"

    sql "DROP DATABASE IF EXISTS $DB; CREATE DATABASE $DB CHARACTER SET utf8mb4;"
    sql_db <<'SQL'
CREATE TABLE customers (
  id INT NOT NULL AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(100) NOT NULL,
  email VARCHAR(190) NULL,
  note TEXT NULL,
  avatar BLOB NULL,
  balance DECIMAL(10,2) NOT NULL DEFAULT 0
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
INSERT INTO customers (name, email, note, avatar, balance) VALUES
  ('Ayesha Khan', 'ayesha@example.com', 'line one\nline two', UNHEX('00FF10'), 12.50),
  ('Zoë O''Brien', NULL, 'quote '' and backslash \\', NULL, 0),
  ('Ünïcødé ✓', 'u@example.com', NULL, UNHEX('DEADBEEF'), 99999.99);
CREATE TABLE orders (
  id INT NOT NULL AUTO_INCREMENT PRIMARY KEY,
  customer_id INT NOT NULL,
  total DECIMAL(10,2) NOT NULL,
  FOREIGN KEY (customer_id) REFERENCES customers (id)
) ENGINE=InnoDB;
INSERT INTO orders (customer_id, total) VALUES (1, 10.00), (1, 2.50), (3, 7.25);
CREATE VIEW customer_totals AS
  SELECT c.id, c.name, COALESCE(SUM(o.total), 0) AS total
  FROM customers c LEFT JOIN orders o ON o.customer_id = c.id GROUP BY c.id, c.name;
CREATE FUNCTION order_count(cid INT) RETURNS INT READS SQL DATA
  RETURN (SELECT COUNT(*) FROM orders WHERE customer_id = cid);
SQL
}

teardown() {
    if [[ -n "${MBR_IT_HOST:-}" ]]; then
        sql "DROP DATABASE IF EXISTS $DB;" || true
    fi
}

sql() { mysql --defaults-extra-file="$T/my.cnf" -N -B -e "$1"; }
sql_db() { mysql --defaults-extra-file="$T/my.cnf" -N -B "$DB" "$@"; }

mbr() { bash "$SCRIPT" --config "$T/backup.conf" "$@"; }

# fingerprint -> the data, view and routine as text, for before/after compare
fingerprint() {
    sql_db -e "SELECT id, name, IFNULL(email,'<null>'), IFNULL(note,'<null>'), IFNULL(HEX(avatar),'<null>'), balance FROM customers ORDER BY id;
               SELECT * FROM orders ORDER BY id;
               SELECT * FROM customer_totals ORDER BY id;
               SELECT order_count(1), order_count(2), order_count(3);"
}

backups() { find "$BACKUPS/$DB" -maxdepth 1 -name "${DB}_*.sql.gz" | LC_ALL=C sort; }

@test "real server: backup of DATABASES=all dumps the user database only, verified and checksummed" {
    run mbr
    [ "$status" -eq 0 ]
    [ "$(backups | wc -l)" -eq 1 ]
    for schema in mysql information_schema performance_schema sys; do
        [ ! -d "$BACKUPS/$schema" ]
    done
    f=$(backups)
    gzip -t "$f"
    gzip -dc "$f" | tail -n 1 | grep -q -- "-- Dump completed"
    gzip -dc "$f" | grep -q "CREATE TABLE \`customers\`"
    gzip -dc "$f" | grep -q "order_count"
    (cd "$BACKUPS/$DB" && sha256sum -c "$(basename "$f").sha256")
    # Credentials come from the option file, never the log
    ! grep -q "${MBR_IT_PASSWORD:-no-password-set}" "$BACKUPS/mysql-backup-rotate.log"
}

@test "real server: dump -> rotate -> restore round trip gives back the same data" {
    before=$(fingerprint)
    [ -n "$before" ]

    # Two runs on the same day: rotation keeps only the newest of that day.
    mbr -q
    sleep 1
    mbr -q
    [ "$(backups | wc -l)" -eq 1 ]
    newest=$(backups)

    # Copies of the real dump dated on the 9 days before today. With
    # KEEP_DAILY=3 (weekly/monthly off) rotation keeps today plus 2 days.
    today=$(date +%Y-%m-%d)
    for i in 1 2 3 4 5 6 7 8 9; do
        d=$(date -d "$today - $i day" +%Y-%m-%d)
        name="${DB}_${d}_020001.sql.gz"
        cp "$newest" "$BACKUPS/$DB/$name"
        (cd "$BACKUPS/$DB" && sha256sum "$name" >"$name.sha256")
    done
    run mbr --rotate-only
    [ "$status" -eq 0 ]
    [ "$(backups | wc -l)" -eq 3 ]
    [ "$(backups | tail -n 1)" = "$newest" ]
    [ -f "$BACKUPS/$DB/${DB}_$(date -d "$today - 1 day" +%Y-%m-%d)_020001.sql.gz" ]
    [ ! -f "$BACKUPS/$DB/${DB}_$(date -d "$today - 3 day" +%Y-%m-%d)_020001.sql.gz" ]
    [ "$(find "$BACKUPS/$DB" -name '*.sha256' | wc -l)" -eq 3 ]

    # Lose the data, then restore the newest backup into an empty database.
    sql "DROP DATABASE $DB; CREATE DATABASE $DB CHARACTER SET utf8mb4;"
    [ -z "$(sql_db -e 'SHOW TABLES')" ]
    run mbr --restore "$newest" "$DB" --yes
    [ "$status" -eq 0 ]
    [ "$(fingerprint)" = "$before" ]
}

@test "real server: a tampered backup is refused and the database is untouched" {
    mbr -q
    f=$(backups)
    before=$(fingerprint)
    # Same valid gzip, different content -> checksum mismatch
    gzip -dc "$f" | sed 's/Ayesha Khan/Mallory/' | gzip >"$f.new"
    mv "$f.new" "$f"
    run mbr --restore "$f" "$DB" --yes
    [ "$status" -eq 7 ]
    [ "$(fingerprint)" = "$before" ]
}
