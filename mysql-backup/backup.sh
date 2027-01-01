#!/bin/bash

#
# MySQL Database Backup Script
# This script automates the backup of MySQL databases on devil servers.
#

# Fail a pipeline when any command in it fails (e.g. mysqldump piped to gzip)
set -o pipefail
# Backups contain private data, so make them readable only by the owner
umask 077
# Cron may use a short PATH without the directory of jq, mysql and mysqldump
export PATH="$PATH:/usr/local/bin"

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Set the backup directory (can be changed as needed)
BACKUP_DIR="$HOME/backups-mysql"
# Number of daily backups to keep for each database (can be changed as needed, at least 1)
BACKUPS_TO_KEEP=1
BACKUP_DATE=$(date +%Y-%m-%d)

# Create backup directory if it doesn't exist
if [ ! -d "$BACKUP_DIR" ]; then
    mkdir -p "$BACKUP_DIR"
    echo "Created backup directory: $BACKUP_DIR"
fi

# Read MySQL username from .my.cnf in the script directory
if [ -f "$SCRIPT_DIR/.my.cnf" ]; then
    MYSQL_USER=$(grep -i '^user' "$SCRIPT_DIR/.my.cnf" | head -n1 | awk -F= '{gsub(/[ \t"\047]/, "", $2); print $2}')
else
    echo "Error: $SCRIPT_DIR/.my.cnf not found."
    exit 1
fi

# Enumerate all databases using devil2.sock (custom server socket)
echo "Enumerating all databases using devil2.sock..."
DB_LIST_JSON=$(echo "['--json', 'mysql', 'list']" | nc -U /var/run/devil2.sock)
DB_NAMES=$(echo "$DB_LIST_JSON" | jq -r '[.databases[].Db] | unique[]')

# Revoke backup privileges from the backup user for each database
revoke_privileges() {
    for DB in $DB_NAMES; do
        echo "Revoking privileges for $MYSQL_USER on $DB..."
        PRIV_JSON=$(echo "['--json', 'mysql', 'privileges', '$MYSQL_USER', '$DB', '-ALL']" | nc -U /var/run/devil2.sock)
        echo "Privilege response for $DB: $PRIV_JSON"
    done
}

# Delete the oldest backups of a database, and keep the newest ones
# It counts files instead of checking their age, so the last good backups stay when new ones fail
delete_old_backups() {
    # Zero would delete also the backup that was just created
    if ! [[ $BACKUPS_TO_KEEP =~ ^[1-9][0-9]*$ ]]; then
        echo "    - Warning: BACKUPS_TO_KEEP must be a number greater than 0, old backups are NOT deleted."
        FAILED=1
        return
    fi

    # The names contain the date, so they are sorted from the oldest to the newest
    local backups=() file
    for file in "$BACKUP_DIR/$1".[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].sql.gz; do
        backups+=("$file")
    done
    local excess=$((${#backups[@]} - BACKUPS_TO_KEEP))
    local i

    for ((i = 0; i < excess; i++)); do
        # A file with a later date (e.g. the clock was wrong) must not push out the new backup
        if [ "${backups[i]}" = "$BACKUP_FILE" ]; then
            continue
        fi
        echo "    - Deleting old backup: ${backups[i]}"
        rm -f "${backups[i]}"
    done

    # Older versions of this script kept a single backup without a date
    if [ $excess -ge 0 ]; then
        rm -f "$BACKUP_DIR/$1.sql.gz"
    fi
}

# Always revoke the privileges, even if the script fails or is interrupted
trap revoke_privileges EXIT
trap 'exit 1' HUP INT TERM

# Grant backup privileges to the backup user for each database
for DB in $DB_NAMES; do
    echo "Setting privileges for $MYSQL_USER on $DB..."
    PRIV_JSON=$(echo "['--json', 'mysql', 'privileges', '$MYSQL_USER', '$DB', '+SELECT', '+SHOW_VIEW', '+LOCK_TABLES']" | nc -U /var/run/devil2.sock)
    echo "Privilege response for $DB: $PRIV_JSON"
    # Request these one by one, so a rejected name does not affect the other privileges.
    # EXECUTE is only needed to see that stored routines exist.
    for PRIV in TRIGGER EVENT EXECUTE; do
        PRIV_JSON=$(echo "['--json', 'mysql', 'privileges', '$MYSQL_USER', '$DB', '+$PRIV']" | nc -U /var/run/devil2.sock)
        echo "Privilege response for $DB ($PRIV): $PRIV_JSON"
    done
done

# Run a query as the backup user and print the result without headers
run_query() {
    mysql --defaults-file="$SCRIPT_DIR/.my.cnf" -N -B -e "$1"
}

# Check if the backup user really has a privilege on a database
# LIKE is used because MySQL stores database names in grants as patterns (e.g. m1234\_app)
has_privilege() {
    [ "$(run_query "SELECT COUNT(*) > 0 FROM information_schema.SCHEMA_PRIVILEGES WHERE PRIVILEGE_TYPE = '$2' AND '$1' LIKE TABLE_SCHEMA;")" = "1" ]
}

# Fetch user databases using credentials from .my.cnf
echo "Fetching database list using credentials from $SCRIPT_DIR/.my.cnf..."
DATABASES=$(run_query "SHOW DATABASES;" | grep -Ev '^(information_schema|performance_schema|mysql|sys)$')

# Exit if no user databases are found
if [ -z "$DATABASES" ]; then
    echo "Error: Could not retrieve a list of databases or no user databases were found. Check your $SCRIPT_DIR/.my.cnf file."
    exit 1
fi

# Backup and compress each user database
echo "Starting database backup..."
FAILED=0
for DB_NAME in $DATABASES; do
    BACKUP_FILE="$BACKUP_DIR/$DB_NAME.$BACKUP_DATE.sql.gz"
    # Without the date, so that a file left by an interrupted run is overwritten by the next one
    TEMP_FILE="$BACKUP_DIR/$DB_NAME.sql.gz.tmp"
    echo "  > Backing up and compressing database: $DB_NAME"
    DUMP_OPTIONS=(--no-tablespaces --triggers)

    # MySQL hides triggers without an error when the TRIGGER privilege is missing
    if ! has_privilege "$DB_NAME" TRIGGER; then
        echo "    - Warning: No TRIGGER privilege on $DB_NAME, its triggers are NOT in the backup."
        FAILED=1
    fi

    # mysqldump --events fails when the EVENT privilege is missing
    if has_privilege "$DB_NAME" EVENT; then
        DUMP_OPTIONS+=(--events)
    else
        echo "    - Warning: No EVENT privilege on $DB_NAME, its events are NOT in the backup."
        FAILED=1
    fi

    # MySQL shows the code of a routine only to its definer or to users with global privileges,
    # and mysqldump --routines fails when it finds a routine without readable code
    if ! has_privilege "$DB_NAME" EXECUTE; then
        echo "    - Warning: No EXECUTE privilege on $DB_NAME, cannot check if it has stored routines."
        DUMP_OPTIONS+=(--routines)
        FAILED=1
    elif ! HIDDEN_ROUTINES=$(run_query "SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '$DB_NAME' AND ROUTINE_DEFINITION IS NULL;"); then
        echo "    - Warning: Could not list stored routines of $DB_NAME, they are NOT in the backup."
        FAILED=1
    elif [ -n "$HIDDEN_ROUTINES" ]; then
        echo "    - Warning: $MYSQL_USER cannot read these stored routines of $DB_NAME, so NO routines are in the backup:" $HIDDEN_ROUTINES
        FAILED=1
    else
        DUMP_OPTIONS+=(--routines)
    fi

    # Use mysqldump to export, then gzip to compress
    # Write to a temporary file, so a failed dump does not overwrite the previous backup
    if mysqldump --defaults-file="$SCRIPT_DIR/.my.cnf" --databases "$DB_NAME" "${DUMP_OPTIONS[@]}" | gzip >"$TEMP_FILE" &&
        mv -f "$TEMP_FILE" "$BACKUP_FILE"; then
        echo "    - Success: Compressed backup for $DB_NAME saved to $BACKUP_FILE"
        delete_old_backups "$DB_NAME"
    else
        echo "    - Failed: Could not back up database $DB_NAME."
        rm -f "$TEMP_FILE"
        FAILED=1
    fi
done

exit $FAILED
