#!/bin/bash
# Usage: entrypoint.sh login|game
# Applies overrides, renders container-specific settings and starts the server in the foreground.
set -euo pipefail

ROLE="${1:?usage: entrypoint.sh login|game}"
DIST=/opt/l2/dist
DIR="$DIST/$ROLE"
CFG="$DIR/config"

# Defaults from L2JLisvus' *_loop.sh; JAVA_OPTS comes later on the command line, so its -Xmx wins
case "$ROLE" in
	login) MAIN=net.sf.l2j.loginserver.L2LoginServer CONF=LoginServer.properties MEM="-Xms128m -Xmx256m" ;;
	game) MAIN=net.sf.l2j.gameserver.GameServer CONF=GameServer.properties MEM=-Xmx2048m ;;
	*) echo "Unknown role: $ROLE" >&2; exit 1 ;;
esac

# props_set <file> <key> <value> - replaces "Key = ..." / "Key=..." keeping the file layout
props_set() {
	local value="${3//\\/\\\\}"
	value="${value//&/\\&}"
	value="${value//|/\\|}"
	grep -q -E "^$2[[:space:]]*=" "$1" || { echo "entrypoint: $2 not found in $1" >&2; exit 1; }
	sed -i -E "s|^$2[[:space:]]*=.*$|$2 = $value|" "$1"
}

# 1. User overrides (overrides/lisvus/<role>/... mirrors dist/<role>/...)
if [ -d "/overrides/$ROLE" ]; then
	echo "Applying overrides from /overrides/$ROLE"
	cp -rf "/overrides/$ROLE/." "$DIR/"
fi

# 2. Database connection (values from .env always win)
props_set "$CFG/$CONF" URL "jdbc:mariadb://${DB_HOST:-db}/${MARIADB_DATABASE}?useSSL=false"
props_set "$CFG/$CONF" Login "$MARIADB_USER"
props_set "$CFG/$CONF" Password "$MARIADB_PASSWORD"

# 3. Networking between containers
if [ "$ROLE" = login ]; then
	# The game server registers itself on first start; the hex id is kept in the game-state volume
	props_set "$CFG/$CONF" AcceptNewGameServer True
else
	props_set "$CFG/$CONF" LoginHost "${LOGIN_HOST:-login}"
	# The login server sends clients InternalHostname or ExternalHostname depending on whether their IP is
	# private. Behind Docker's NAT every client looks private, and "*" would be the container's own
	# address, so both are the address clients use.
	props_set "$CFG/$CONF" ExternalHostname "${EXTERNAL_HOST:-127.0.0.1}"
	props_set "$CFG/$CONF" InternalHostname "${EXTERNAL_HOST:-127.0.0.1}"

	# The game server gets its hex id from the login server on first start (AcceptNewGameServer = True)
	# and saves it as config/hexid.txt; the symlink keeps it in the game-state volume. An overrides
	# hexid.txt is used as is.
	if [ -d /state ] && [ ! -f "/overrides/game/config/hexid.txt" ]; then
		ln -sf /state/hexid.txt "$CFG/hexid.txt"
	fi

	# Geodata is not in the repository: TryLoadUnspecifiedRegions = True loads every XX_YY.l2j file in
	# geodata/lisvus/, and regions without a file allow movement without obstacles.
	if ls "$DIR/data/geodata" 2> /dev/null | grep -q -E '^[0-9]+_[0-9]+\.l2j$'; then
		echo "Geodata: $(ls "$DIR/data/geodata" | grep -c -E '^[0-9]+_[0-9]+\.l2j$') region files"
	else
		echo "No geodata in geodata/lisvus/: moving without obstacles"
	fi
fi

# 4. Start in the foreground so logs go to "docker logs" and Docker handles restarts
mkdir -p "$DIR/log"
cd "$DIR"
# shellcheck disable=SC2086
exec java -Djava.util.logging.manager=net.sf.l2j.util.L2LogManager $MEM ${JAVA_OPTS:-} \
	-cp "libs/*:L2JLisvus.jar" "$MAIN"
