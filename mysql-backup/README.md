# MySQL Backup Script

Script that automates the backup of MySQL databases on devil servers ([MyDevil.net](https://www.mydevil.net/), [Small.pl](https://www.small.pl/), [hostUNO.com](https://www.hostuno.com/), [Ct8.pl](https://www.ct8.pl/) and [Serv00.com](https://www.serv00.com/)). It is designed to be run on devil servers, because it use devil2.sock interface!

## Features
- Creates a backup directory if it does not exist
- Reads MySQL credentials from `.my.cnf` in the script directory
- Enumerates all databases using devil2.sock
- Grants backup privileges to the backup user
- Fetches user databases
- Backs up and compresses each database, including triggers and events, into `.sql.gz` files
- Keeps the newest backup of each database, or more daily backups if you change `BACKUPS_TO_KEEP`
- Warns and exits with status 1 when triggers, events or stored routines cannot be backed up
- Revokes backup privileges after backup (that's why the best idea is to create a dedicated backup user for example mXXXX_backups)

## Installation
1. Global Helpers Setup

    Before proceeding, please follow the instructions in the [Getting Started](../README.md#getting-started) section of the main [README.md](../README.md) to install helpers.

2. Create a MySQL backup user
    ```sh
    # Generate a random password any copy it
    openssl rand -base64 20 | tr -dc 'a-zA-Z0-9'

    # Create a backups MySQL user, you can use generate password
    devil mysql user add backups
    ```

3. Prepare `.my.cnf` file
    ```sh
    # Copy example file
    cp ~/.helpers/mysql-backup/.my.cnf-example ~/.helpers/mysql-backup/.my.cnf

    # The file contains a password, so make it readable only by you
    chmod 600 ~/.helpers/mysql-backup/.my.cnf

    # Edit file and fill all fields with your server data
    nano ~/.helpers/mysql-backup/.my.cnf
    ```

4. Add script to crontab
    ```sh
    (crontab -l 2>/dev/null; echo "15 0 * * * $HOME/.helpers/mysql-backup/backup.sh # MySQL Backup (devil-imps/helpers)") | crontab -
    ```

Backups will be saved in `~/backups-mysql/` as compressed files with the date in the name, for example `mXXXX_database.2027-01-31.sql.gz`. Running the script again on the same day replaces the backup from that day.

Only the newest backup of each database is kept by default. To keep more daily backups, for example 7, edit `BACKUPS_TO_KEEP` in `backup.sh` (at least 1). Old backups are deleted only after a new one succeeds, and backups of databases that no longer exist are never deleted.

## Restoring a backup
Every backup contains the name of its database, so a normal import **overwrites the live database**. Restore into a test database first, and replace the live one only when you need to.

Copy the backup to another place before you start, because the next successful run of the script can delete it:
```sh
cp ~/backups-mysql/mXXXX_database.2027-01-31.sql.gz ~/restore.sql.gz
```

### Into a test database
1. Create a test database with its own user. This user has no access to the live database, so a mistake cannot change it.
    ```sh
    devil mysql db add restore restore
    ```

2. Import the backup. `sed` removes the name of the live database and the owner of triggers, events, views and routines, which the test user is not allowed to set.
    ```sh
    gunzip -c ~/restore.sql.gz |
        LC_ALL=C sed -E -e '/^CREATE DATABASE /d' -e '/^USE `/d' -e '/^(CREATE|\/\*!)/s/DEFINER=`[^`]*`@`[^`]*`//' |
        mysql -h mysqlX.mydevil.net -u mXXXX_restore -p mXXXX_restore
    ```

3. Check the data, then delete the test database and its user:
    ```sh
    devil mysql db del mXXXX_restore
    devil mysql user del mXXXX_restore
    ```

### Into the live database
**This replaces all tables that are in the backup, and changes made after the backup are lost.** Stop the website first, and use the login of the database owner, not the backup user:
```sh
gunzip -c ~/restore.sql.gz | mysql -h mysqlX.mydevil.net -u mXXXX_owner -p
```
Tables created after the backup are not removed.

When you do not need the copy of the backup anymore, delete it:
```sh
rm ~/restore.sql.gz
```

## Example .my.cnf
```
[client]
host = mysqlX.mydevil.net
user = mXXXX_backups
password = STRONG_PASSWORD_HERE
```

## Troubleshooting
- If you see errors about missing `.my.cnf`, ensure it is present in the script directory.
- If no databases are found, check your credentials and privileges.
- If you see `No TRIGGER/EVENT/EXECUTE privilege`, devil did not grant that privilege. Check the `Privilege response` lines above the warning.
- If you see `cannot read these stored routines`, the routines belong to another MySQL user. MySQL shows their code only to that user, so export them with the owner's login:
    ```sh
    mysqldump -h mysqlX.mydevil.net -u OWNER -p --no-tablespaces --no-data --no-create-info --skip-triggers --routines DATABASE > routines.sql
    ```
