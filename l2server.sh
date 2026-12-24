#!/usr/bin/env bash
# Single entry point for L2 Server CLI.
# Usage: ./l2server.sh [command] [args]   (no command: status; run ./l2server.sh help for the list)
set -euo pipefail

cd "$(dirname "$0")"

# How the user calls this script (l2server.ps1 sets .\l2server.ps1), used in the commands it suggests
CLI="${L2_CLI:-./l2server.sh}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWarning:\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

env_get() { sed -n "s/^$1=//p" .env | tail -n 1 | tr -d '\r'; }
env_set() {
	if grep -q "^$1=" .env; then
		sed -i "s|^$1=.*|$1=$2|" .env
	else
		echo "$1=$2" >> .env
	fi
}

available_servers() { ls servers; }

# Compose merges servers/<SERVER>/compose.yml over the common docker-compose.yml.
# COMPOSE_FILE lives in .env, so plain "docker compose ..." commands work as well.
select_server_compose() {
	env_set COMPOSE_PATH_SEPARATOR :
	env_set COMPOSE_FILE "docker-compose.yml:servers/$1/compose.yml"
}

ensure_env() {
	if [ ! -f .env ]; then
		cp .env.example .env
		log "Created .env from .env.example (change the passwords before exposing the server)"
	fi
	# .env files from before the multi-server layout only had CHRONICLE (L2jMobius)
	if [ -z "$(env_get SERVER)" ]; then
		env_set SERVER l2jmobius
		log "Set SERVER=l2jmobius in .env"
	fi
	local server
	server="$(env_get SERVER)"
	[ -f "servers/$server/provider.sh" ] || die "Unknown SERVER '$server' in .env. List them with: $CLI server"
	[ "$(env_get COMPOSE_FILE)" = "docker-compose.yml:servers/$server/compose.yml" ] || select_server_compose "$server"
}

load_provider() {
	# shellcheck source=servers/l2jmobius/provider.sh
	source "servers/$(env_get SERVER)/provider.sh"
}

# One compose project per server and chronicle (e.g. l2server-acis-interlude), so containers, network and
# volumes never mix. Project names may only contain lowercase letters, digits, "_" and "-".
project_name() {
	printf 'l2server-%s-%s' "$(env_get SERVER)" "$(provider_slug "$(env_get CHRONICLE)")" \
		| tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '_'
}

sync_project() {
	local project
	project="$(project_name)"
	[ "$(env_get COMPOSE_PROJECT_NAME)" = "$project" ] || env_set COMPOSE_PROJECT_NAME "$project"
}

submodule_path() { git config -f .gitmodules "submodule.$1.path"; }

# core.longpaths: some datapack paths exceed the Windows 260 character limit
sub() {
	local name="$1"
	shift
	git -C "$(submodule_path "$name")" -c core.longpaths=true "$@"
}

# The submodule commit this repository records (what everybody cloning it builds)
recorded_commit() { git ls-tree HEAD "$1" | awk '{print $3}'; }

# Fetches one commit shallow and blob-less. Fetching a commit by id is not allowed by every host; the
# branch from .gitmodules is the fallback.
fetch_commit() {
	local name="$1" sha="$2" branch
	sub "$name" fetch -q --depth 1 --filter=blob:none origin "$sha" 2> /dev/null && return
	branch="$(git config -f .gitmodules "submodule.$name.branch" || echo master)"
	sub "$name" fetch -q --filter=blob:none --shallow-since=2000-01-01 origin "$branch"
}

# Moves an existing checkout to the recorded commit when that changed since the last sync (e.g. after
# git pull of an update). A checkout moved on purpose ($CLI update, own commits) is left alone; so is one
# with local changes. The last synced commit is kept in the submodule's git config (l2server.synced); a
# checkout from before that setting counts as moved on purpose unless this repository once recorded its commit.
sync_submodule() {
	local name="$1" path recorded current synced
	path="$(submodule_path "$name")"
	recorded="$(recorded_commit "$path")"
	current="$(sub "$name" rev-parse HEAD)"
	synced="$(sub "$name" config --get l2server.synced || true)"
	if [ "$current" = "$recorded" ]; then
		[ "$synced" = "$recorded" ] || sub "$name" config l2server.synced "$recorded"
		return
	fi
	if [ -z "$synced" ] && grep -q "$current" < <(git log --format= --raw --no-abbrev -- "$path"); then
		synced="$current"
	fi
	if [ "$current" != "$synced" ]; then
		warn "$path is at ${current:0:10}, this repository records ${recorded:0:10}" \
			"(keep it: git add $path; go back: git submodule update $path)"
		return
	fi
	if [ -n "$(sub "$name" status --porcelain --untracked-files=no)" ]; then
		warn "$path has local changes, so it stays at ${current:0:10} instead of the recorded ${recorded:0:10}"
		return
	fi
	log "Moving $path ${current:0:10} -> ${recorded:0:10}, the commit this repository records"
	fetch_commit "$name" "$recorded"
	sub "$name" checkout -q "$recorded"
	sub "$name" config l2server.synced "$recorded"
}

# Clones a submodule shallow and blob-less; with sparse directories given, only those are checked out
ensure_submodule() {
	local name="$1"
	shift
	local path
	path="$(submodule_path "$name")"
	[ -n "$path" ] || die "Submodule $name not found in .gitmodules"
	if [ -e "$path/.git" ]; then
		sync_submodule "$name"
		return
	fi

	if [ -d ".git/modules/$name" ]; then
		log "Restoring submodule working tree $path"
		git submodule update --init "$path"
		sync_submodule "$name"
		return
	fi

	local url sha
	url="$(git config -f .gitmodules "submodule.$name.url")"
	sha="$(recorded_commit "$path")"
	[ -n "$sha" ] || die "Submodule commit for $path not found in HEAD"

	log "Cloning $url${*:+ (sparse: $*)}, commit ${sha:0:10}"
	rm -rf "$path"
	git clone --filter=blob:none --no-checkout --depth 1 "$url" "$path"
	sub "$name" config core.longpaths true
	if [ $# -gt 0 ]; then
		sub "$name" sparse-checkout set --cone "$@"
	fi
	fetch_commit "$name" "$sha"
	sub "$name" checkout -q "$sha"
	sub "$name" config l2server.synced "$sha"
	git submodule init "$path"
	git submodule absorbgitdirs "$path"
}

prepare() {
	local chronicle
	chronicle="$(env_get CHRONICLE)"
	[ -n "$chronicle" ] || die "CHRONICLE is not set in .env"
	provider_prepare "$chronicle"
	local server
	server="$(env_get SERVER)"
	mkdir -p "data/logs/$server/login" "data/logs/$server/game" "overrides/$server" "geodata/$server"
}

# One line naming the configured server, shown before commands act on it
show_context() {
	log "$PROVIDER_NAME $(env_get CHRONICLE) (project $(env_get COMPOSE_PROJECT_NAME))"
}

# Compose projects of this CLI: containers labelled l2server (docker-compose.yml), plus the names used
# before the label: l2-<server>-<chronicle> and the single project l2jmobius. Pass -a for stopped ones too.
l2_projects() {
	docker ps "$@" --format '{{.Label "com.docker.compose.project"}}|{{.Label "l2server"}}' 2>/dev/null \
		| grep -E '^(l2-[^|]*|l2jmobius)\||\|true$' | cut -d'|' -f1 | sort -u || true
}

# Other l2 projects with running containers (e.g. the previous server before ./l2server.sh up)
running_other_projects() {
	l2_projects | grep -vx "$(env_get COMPOSE_PROJECT_NAME)" || true
}

# The SQL directories the database is created from (mounted under /l2-sql by servers/<SERVER>/compose.yml),
# one "<directory> <git tree id>" line each. The tree ids come from git, so no file has to be read; they
# change only when the SQL itself changes, not with every commit of a repository holding many chronicles.
sql_fingerprint() {
	local dir top prefix tree
	while read -r dir; do
		[ -d "$dir" ] || continue
		top="$(git -C "$dir" rev-parse --show-toplevel 2> /dev/null)" || continue
		prefix="$(git -C "$dir" rev-parse --show-prefix)"
		tree="$(git -C "$top" rev-parse "HEAD:${prefix%/}" 2> /dev/null)" || continue
		echo "$dir $tree"
	done < <(sed -n 's|^ *- \./\(sources/[^:]*\):/l2-sql.*|\1|p' "servers/$(env_get SERVER)/compose.yml" \
		| sed "s|\${CHRONICLE}|$(env_get CHRONICLE)|g")
}

# The fingerprint of the SQL the project's database was created from, written when it is created
sql_fingerprint_file() { echo "data/db-sql/$(env_get COMPOSE_PROJECT_NAME)"; }

save_sql_fingerprint() {
	mkdir -p data/db-sql
	sql_fingerprint > "$(sql_fingerprint_file)"
}

# Things that work differently than one might expect for this setup
show_notes() {
	local server count p file current
	server="$(env_get SERVER)"
	file="$(sql_fingerprint_file)"
	current="$(sql_fingerprint)"
	if [ -s "$file" ] && [ -n "$current" ] && [ "$current" != "$(cat "$file")" ]; then
		warn "the SQL schema changed since this database was created; if the game server logs SQL errors," \
			"back it up ($CLI backup) and recreate it ($CLI reset)"
	fi
	count="$(ls "geodata/$server" 2>/dev/null | grep -c -E "$PROVIDER_GEODATA_FILES" || true)"
	if [ "$count" = 0 ]; then
		warn "no geodata in geodata/$server/ - characters and monsters walk through walls, no pathfinding"
	else
		log "Geodata: $count region files in geodata/$server/"
	fi
	while read -r p; do
		[ -n "$p" ] && warn "project $p is running, not this one; $CLI up replaces it"
	done < <(running_other_projects)
}

# "db running (healthy), login running, game exited" for the services that exist, empty if none
services_state() {
	docker compose ps -a --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null \
		| awk '{ s[$1] = $1 " " $2 ($3 != "" ? " (" $3 ")" : "") }
			END { n = split("db login game", order, " "); for (i = 1; i <= n; i++) if (order[i] in s) out = out (out ? ", " : "") s[order[i]]; print out }'
}

status_row() { printf '  %-16s %s\n' "$1" "$2"; }
next_row() { printf '  %-38s %s\n' "$1" "$2"; }

cmd_status() {
	local chronicle server project state ready=false starting=false
	chronicle="$(env_get CHRONICLE)"
	server="$(env_get SERVER)"
	project="$(env_get COMPOSE_PROJECT_NAME)"

	state="$(services_state)"
	local game started
	game="$(docker compose ps --status running -q game 2>/dev/null || true)"
	if [ -n "$game" ]; then
		# Only the log since the container's last start: a restarted container keeps the earlier output
		started="$(docker inspect -f '{{.State.StartedAt}}' "$game")"
		if grep -q "$PROVIDER_REGISTERED_LOG" < <(docker compose logs --no-log-prefix --since "$started" game 2>/dev/null); then
			ready=true
			state="$state - registered on login, ready"
		else
			starting=true
			state="$state - not registered on login yet"
		fi
	fi

	printf '%s  %s   (project %s)\n\n' "$PROVIDER_NAME" "$chronicle" "$project"
	local protocol
	protocol="$(provider_protocol "$chronicle")"
	if [[ "$protocol" == *-* ]]; then
		status_row "Client protocol" "$protocol (the game client must use a revision in this range)"
	elif [[ "$protocol" == *[,\;]* ]]; then
		status_row "Client protocol" "$protocol (the game client must use one of these revisions)"
	else
		status_row "Client protocol" "${protocol:-unknown} (the game client must use this revision)"
	fi
	status_row Login "127.0.0.1:$(env_get LOGIN_PORT) (the address to set in the client)"
	status_row Game "$(env_get EXTERNAL_HOST):7777 (the login server sends clients here: EXTERNAL_HOST in .env)"
	status_row State "${state:-not running}"
	echo
	show_notes

	echo
	echo "Next:"
	if $ready; then
		next_row "connect a game client" "to 127.0.0.1:$(env_get LOGIN_PORT), see README \"Connecting a client\""
		next_row "$CLI logs game" "follow the game server log"
		next_row "$CLI down" "stop this server"
	elif $starting; then
		next_row "$CLI logs game" "follow the startup until \"$PROVIDER_REGISTERED_LOG\""
		next_row "$CLI down" "stop this server"
	else
		next_row "$CLI up" "start this server"
	fi
	local count other
	if [ -e "$(submodule_path "$PROVIDER_SUBMODULE")/.git" ]; then
		count="$(provider_chronicles 2>/dev/null | grep -c . || true)"
		if [ "$count" -gt 1 ]; then
			next_row "$CLI chronicle" "list the $count chronicles"
			next_row "$CLI chronicle <name>" "switch the chronicle"
		else
			next_row "$CLI chronicle" "list the chronicles ($count)"
		fi
	else
		next_row "$CLI chronicle" "download the source and list the chronicles"
	fi
	while read -r other; do
		next_row "$CLI $other [chronicle]" "switch to $(sed -n 's/^PROVIDER_NAME=//p' "servers/$other/provider.sh")"
	done < <(available_servers | grep -vx "$server")
}

stop_running() {
	if grep -q . < <(docker compose ps -q 2>/dev/null); then
		log "Stopping running $(env_get SERVER) $(env_get CHRONICLE)"
		docker compose --profile tools down
	fi
}

# Containers of other servers/chronicles hold the same host ports
remove_other_projects() {
	local current p
	current="$(env_get COMPOSE_PROJECT_NAME)"
	while read -r p; do
		[ -n "$p" ] && [ "$p" != "$current" ] || continue
		log "Removing containers of project $p (its data volumes are kept)"
		docker compose -p "$p" --profile tools down --remove-orphans
	done < <(l2_projects -a)
}

# Volumes of earlier layouts, newest first: the l2-<server>-<chronicle> projects (before the l2server-
# prefix), then the provider's own (provider_legacy_volumes)
legacy_volumes() {
	local old="l2-${1#l2server-}"
	echo "db-data ${old}_db-data"
	echo "game-state ${old}_game-state"
	provider_legacy_volumes "$(env_get CHRONICLE)"
}

# Copies data from the newest existing volume of an earlier layout into this project's volumes, once,
# before the project's volumes exist. The old volumes are left for the user to delete.
migrate_legacy_volumes() {
	local project key legacy found=" " pending=()
	project="$(env_get COMPOSE_PROJECT_NAME)"
	while read -r key legacy; do
		[ -n "$legacy" ] || continue
		[[ "$found" == *" $key "* ]] && continue
		docker volume inspect "$legacy" > /dev/null 2>&1 || continue
		found+="$key "
		docker volume inspect "${project}_$key" > /dev/null 2>&1 && continue
		pending+=("$key $legacy")
	done < <(legacy_volumes "$project")
	[ ${#pending[@]} -gt 0 ] || return 0

	docker compose build
	docker compose up --no-start
	local entry
	for entry in "${pending[@]}"; do
		read -r key legacy <<< "$entry"
		log "Copying volume $legacy to ${project}_$key (delete the old one when no longer needed)"
		docker run --rm -v "$legacy:/from:ro" -v "${project}_$key:/to" --entrypoint sh mariadb:11.8 -c 'cp -a /from/. /to/'
	done
}

cmd_up() {
	prepare
	remove_other_projects
	migrate_legacy_volumes
	# A database volume that does not exist yet (also not from migrate_legacy_volumes) is created from the
	# current SQL; its fingerprint tells later whether that SQL has changed
	local fresh=false
	docker volume inspect "$(env_get COMPOSE_PROJECT_NAME)_db-data" > /dev/null 2>&1 || fresh=true
	log "Building and starting"
	docker compose up -d --build "$@"
	$fresh && save_sql_fingerprint
	echo
	cmd_status
}

cmd_server() {
	local name="${1:-}" current s
	current="$(env_get SERVER)"
	if [ -z "$name" ]; then
		echo "Available servers (* current):"
		while read -r s; do
			if [ "$s" = "$current" ]; then echo "  * $s"; else echo "    $s"; fi
		done < <(available_servers)
		return
	fi
	[ -f "servers/$name/provider.sh" ] || die "Unknown server '$name'. List them with: $CLI server"
	local chronicle="${2:-}"
	if [ "$name" = "$current" ]; then
		[ -n "$chronicle" ] || { log "SERVER is already $name"; return; }
	else
		stop_running
		env_set SERVER "$name"
		select_server_compose "$name"
		load_provider
		env_set CHRONICLE "$PROVIDER_DEFAULT_CHRONICLE"
		sync_project
		[ -n "$chronicle" ] || { log "SERVER=$name, CHRONICLE=$PROVIDER_DEFAULT_CHRONICLE. Start it with: $CLI up"; return; }
	fi
	cmd_chronicle "$chronicle"
}

cmd_chronicle() {
	local name="${1:-}"
	if [ -z "$name" ]; then
		prepare
		local current c
		current="$(env_get CHRONICLE)"
		echo "Available chronicles of $(env_get SERVER) (* current):"
		while read -r c; do
			if [ "$c" = "$current" ]; then echo "  * $c"; else echo "    $c"; fi
		done < <(provider_chronicles)
		echo "Current: $current (client protocol $(provider_protocol "$current"))"
		return
	fi
	provider_prepare "$name"
	stop_running
	env_set CHRONICLE "$name"
	sync_project
	log "CHRONICLE=$name (client protocol $(provider_protocol "$name")). Start it with: $CLI up"
}

cmd_update() {
	prepare
	local name path branch before after moved=()
	# A server can consist of several repositories (provider_submodules), most have one
	local names
	if declare -F provider_submodules > /dev/null; then
		names="$(provider_submodules "$(env_get CHRONICLE)")"
	else
		names="$PROVIDER_SUBMODULE"
	fi
	for name in $names; do
		path="$(submodule_path "$name")"
		branch="$(git config -f .gitmodules "submodule.$name.branch" || echo master)"
		before="$(sub "$name" rev-parse HEAD)"
		log "Fetching latest upstream $branch of $path"
		sub "$name" fetch --depth 1 --filter=blob:none origin "$branch"
		sub "$name" checkout -q FETCH_HEAD
		after="$(sub "$name" rev-parse HEAD)"
		if [ "$before" = "$after" ]; then
			log "$path is up to date (${after:0:10})"
		else
			log "$path moved ${before:0:10} -> ${after:0:10}"
			moved+=("$path")
		fi
	done
	[ ${#moved[@]} -gt 0 ] || return 0
	log "Rebuild with: $CLI up"
	log "Record it with: git add ${moved[*]} && git commit -m \"Update $PROVIDER_NAME\""
}

# Runs SQL against the game database, prints tab-separated rows without headers
db_query() {
	docker compose exec -T db sh -c 'mariadb -N -B -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" "$MARIADB_DATABASE"' <<< "$1" | tr -d '\r'
}

# AccountManager cannot run in the container (it extends JFrame, which fails without a display even in
# console mode), so accounts come from AutoCreateAccounts and the access level is set directly in the database.
# The game reads it from characters.accesslevel, not from accounts.
cmd_gm() {
	if [ $# -eq 0 ]; then
		printf '%-20s %-20s %6s %s\n' ACCOUNT CHARACTER LEVEL ONLINE
		db_query "SELECT account_name, char_name, accesslevel, IF(online = 1, 'yes', 'no') FROM characters ORDER BY account_name, char_name;" \
			| awk -F'\t' '{ printf "%-20s %-20s %6s %s\n", $1, $2, $3, $4 }'
		return
	fi

	local login="$1" level="${2:-$PROVIDER_GM_LEVEL}"
	[[ "$login" =~ ^[A-Za-z0-9_-]+$ ]] \
		|| die "Usage: $CLI gm <login> [level]  (levels in $PROVIDER_ACCESS_LEVELS, default $PROVIDER_GM_LEVEL = Master)"
	[[ "$level" =~ ^-?[0-9]+$ ]] || die "Level must be a number"

	local online count
	online="$(db_query "SELECT COUNT(*) FROM characters WHERE account_name = '$login' AND online = 1;")"
	[ "$online" = 0 ] || die "A character of $login is online; log out first (the game saves the access level on logout)"

	count="$(db_query "UPDATE characters SET accesslevel = $level WHERE account_name = '$login';
		SELECT COUNT(*) FROM characters WHERE account_name = '$login';")"
	[ "$count" != 0 ] || die "No characters on account $login; log in with the client, create a character and run this again"
	log "Set access level $level on $count character(s) of $login"
}

# confirm <question>: asks on a terminal; elsewhere (scripts, CI) --yes is required
confirm() {
	$ASSUME_YES && return 0
	[ -t 0 ] || die "$1 Add --yes to confirm."
	local answer
	read -r -p "$1 [y/N] " answer
	[[ "$answer" =~ ^[yY] ]] || die "Cancelled"
}

backups_dir() { echo "data/backups/$(env_get COMPOSE_PROJECT_NAME)"; }

# Whether the archives of a backup directory are complete (mariadb-dump ends a finished dump with that line)
check_backup() {
	gzip -t "$1/database.sql.gz" 2> /dev/null || return 1
	gzip -dc "$1/database.sql.gz" | tail -n 1 | grep -q '^-- Dump completed' || return 1
	[ ! -f "$1/state.tar.gz" ] || tar -tzf "$1/state.tar.gz" > /dev/null 2>&1
}

# The project's database and game state (registration) into data/backups/<project>/<date-time>/, with
# the SQL fingerprint, so restore brings back the matching warning state as well.
# Written to <date-time>.partial and renamed once complete, so a failed backup never looks like a good one
cmd_backup() {
	local project dir tmp
	project="$(env_get COMPOSE_PROJECT_NAME)"
	docker volume inspect "${project}_db-data" > /dev/null 2>&1 || die "$project has no database yet; start it with: $CLI up"
	dir="$(backups_dir)/$(date +%Y%m%d-%H%M%S)"
	tmp="$dir.partial"
	docker compose up -d --wait db
	mkdir -p "$tmp"
	log "Backing up the database"
	# --single-transaction: a consistent dump while the servers keep running
	docker compose exec -T db bash -o pipefail -c 'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction \
		--databases "$MARIADB_DATABASE" | gzip' > "$tmp/database.sql.gz" \
		|| { rm -rf "$tmp"; die "The database dump failed, no backup was made"; }
	if docker volume inspect "${project}_game-state" > /dev/null 2>&1; then
		log "Backing up the game state"
		# MSYS_NO_PATHCONV: Git Bash would turn /state into a Windows path (no effect elsewhere)
		MSYS_NO_PATHCONV=1 docker run --rm -v "${project}_game-state:/state:ro" --entrypoint tar mariadb:11.8 -czf - -C /state . \
			> "$tmp/state.tar.gz" || { rm -rf "$tmp"; die "Saving the game state failed, no backup was made"; }
	fi
	check_backup "$tmp" || { rm -rf "$tmp"; die "The backup is incomplete, no backup was made"; }
	[ -f "$(sql_fingerprint_file)" ] && cp "$(sql_fingerprint_file)" "$tmp/sql-fingerprint"
	mv "$tmp" "$dir"
	log "Saved $dir ($(du -sh "$dir" | cut -f1)). Restore it with: $CLI restore $(basename "$dir")"
}

cmd_restore() {
	local project name="${1:-}" dir
	project="$(env_get COMPOSE_PROJECT_NAME)"
	if [ -z "$name" ]; then
		echo "Backups of $project (in $(backups_dir)/):"
		ls -1 "$(backups_dir)" 2> /dev/null | sed '/\.partial$/d; s/^/  /' | grep . || echo "  none; make one with: $CLI backup"
		echo "Restore one with: $CLI restore <name>"
		return
	fi
	dir="$(backups_dir)/$name"
	[ -f "$dir/database.sql.gz" ] || die "No backup $name of $project. List them with: $CLI restore"
	check_backup "$dir" || die "Backup $name is damaged or incomplete; nothing was changed"
	confirm "Replace the database and game state of $project with backup $name?"

	prepare
	remove_other_projects
	# Creates the volumes the compose way (also game-state for an older backup) without starting the servers
	docker compose up --no-start
	docker compose stop login game > /dev/null 2>&1 || true
	docker compose up -d --wait db
	log "Restoring the database"
	docker compose exec -T db sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS \`$MARIADB_DATABASE\`"'
	docker compose exec -T db bash -o pipefail -c 'gunzip | mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"' < "$dir/database.sql.gz" \
		|| die "Restoring the database failed, it is incomplete now; the login and game servers stay stopped"
	if [ -f "$dir/state.tar.gz" ]; then
		log "Restoring the game state"
		MSYS_NO_PATHCONV=1 docker run --rm -i -v "${project}_game-state:/state" --entrypoint sh mariadb:11.8 \
			-c 'find /state -mindepth 1 -delete && tar -xzf - -C /state' < "$dir/state.tar.gz"
	fi
	mkdir -p data/db-sql
	if [ -f "$dir/sql-fingerprint" ]; then cp "$dir/sql-fingerprint" "$(sql_fingerprint_file)"; else rm -f "$(sql_fingerprint_file)"; fi
	log "Starting"
	docker compose up -d
	echo
	cmd_status
}

# Recreates the project's database from the current SQL (e.g. after an update changed the schema)
cmd_reset() {
	local project
	project="$(env_get COMPOSE_PROJECT_NAME)"
	confirm "Delete the database (accounts, characters) and game state of $project and create them anew? Back up first with: $CLI backup."
	# Built before anything is deleted, so a failing build costs no data
	prepare
	docker compose build
	docker compose --profile tools down
	local key
	for key in db-data game-state; do
		if docker volume inspect "${project}_$key" > /dev/null 2>&1; then
			log "Removing volume ${project}_$key"
			docker volume rm "${project}_$key" > /dev/null
		fi
	done
	# Empty volumes, so that cmd_up does not copy the data of an earlier layout again (migrate_legacy_volumes)
	docker compose up --no-start
	save_sql_fingerprint
	cmd_up
}

# figlet -f smslant "L2 Server CLI"; only on a terminal, so redirected output stays plain
show_banner() {
	[ -t 1 ] || return 0
	cat <<'EOF'
   __   ___    ____                       _______   ____
  / /  |_  |  / __/__ _____  _____ ____  / ___/ /  /  _/
 / /__/ __/  _\ \/ -_) __/ |/ / -_) __/ / /__/ /___/ /
/____/____/ /___/\__/_/  |___/\__/_/    \___/____/___/

EOF
}

cmd_help() {
	show_banner
	cat <<EOF
Usage: $CLI [command]   (without a command: status)

  up [services]       Prepare source/.env, build and start
  down                Stop and remove containers (data volumes are kept)
  restart [service]   Restart services, e.g. after editing overrides/
  logs [service]      Follow logs (db, login, game)
  ps                  Show container status
  status              Show the configured server and chronicle, its state, warnings (e.g. no geodata)
                      and the next step (default)
  server [name [chronicle]]
                      List available servers or switch to one (e.g. l2jmobius), optionally with a chronicle
  <server> [chronicle]
                      Same as server <server> [chronicle], e.g. $CLI acis
  chronicle [name]    List the current server's chronicles or switch to one
  update              Move the server source to the latest upstream commit
  backup              Save the database and game state to data/backups/<project>/
  restore [name]      List the backups or restore one (replaces the current database)
  reset               Delete the database and game state and create them from the current SQL
                      (restore and reset ask first; --yes skips the question)
  gm                  List characters with their access levels
  gm <login> [level]  Set the access level of an account's characters (default: the server's Master level)
  tools               Start phpMyAdmin on http://localhost:\$PHPMYADMIN_PORT
EOF
}

command="${1:-status}"
[ $# -gt 0 ] && shift

# --yes answers the questions of restore and reset
ASSUME_YES=false
args=()
for arg in "$@"; do
	case "$arg" in
		-y | --yes) ASSUME_YES=true ;;
		*) args+=("$arg") ;;
	esac
done
set -- ${args[@]+"${args[@]}"}

case "$command" in
	help | -h | --help) cmd_help; exit ;;
esac

ensure_env
load_provider
sync_project

# Commands acting on the stack first say which server and chronicle that is
case "$command" in
	up | down | restart | logs | ps | update | gm | tools | backup | restore | reset) show_context ;;
esac

case "$command" in
	up) cmd_up "$@" ;;
	status) cmd_status ;;
	down) docker compose --profile tools down "$@" ;;
	restart) docker compose restart "$@" ;;
	logs) docker compose logs -f --tail=200 "$@" ;;
	ps) docker compose ps "$@" ;;
	server) cmd_server "$@" ;;
	chronicle) cmd_chronicle "$@" ;;
	update) cmd_update ;;
	gm) cmd_gm "$@" ;;
	backup) cmd_backup ;;
	restore) cmd_restore "$@" ;;
	reset) cmd_reset ;;
	tools) prepare && docker compose --profile tools up -d phpmyadmin ;;
	*)
		# ./l2server.sh <server> [chronicle] is a shortcut for ./l2server.sh server <server> [chronicle]
		if [ -f "servers/$command/provider.sh" ]; then
			cmd_server "$command" "$@"
		else
			cmd_help
			exit 1
		fi
		;;
esac
