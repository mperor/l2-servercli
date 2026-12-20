#!/bin/bash
# Executed by the MariaDB image on first start (empty data volume only).
# Imports every L2JLisvus SQL script into one database, like tools/database_installer.sh does with
# "install custom tables" answered yes (the custom tables are empty and off by default in Custom.properties).
set -eo pipefail

for f in /l2-sql/*.sql /l2-sql/custom/*.sql; do
	[ -e "$f" ] || continue
	echo "initdb: importing $f"
	mariadb --protocol=socket -uroot -p"$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE" < "$f"
done
