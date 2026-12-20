# L2JLisvus provider for l2server.sh (sourced, not executed); see servers/l2jmobius/provider.sh for the interface.
# L2JLisvus targets Chronicle 4: Scions of Destiny only, so there is a single chronicle.

PROVIDER_NAME=L2JLisvus
PROVIDER_SUBMODULE=lisvus
PROVIDER_DEFAULT_CHRONICLE=ScionsOfDestiny
PROVIDER_GM_LEVEL=100
PROVIDER_ACCESS_LEVELS=core/java/config/AccessLevels.properties
PROVIDER_GEODATA_FILES='^[0-9]+_[0-9]+\.l2j$'
PROVIDER_REGISTERED_LOG='Registered on login as Server'

provider_prepare() {
	[ "$1" = ScionsOfDestiny ] || die "L2JLisvus only runs Scions of Destiny (CHRONICLE=ScionsOfDestiny)"
	ensure_submodule "$PROVIDER_SUBMODULE"
}

provider_chronicles() { echo ScionsOfDestiny; }

provider_slug() { printf '%s' "${1,,}"; }

provider_legacy_volumes() { :; }

# Min/MaxProtocolRevision in GameServer.properties
provider_protocol() {
	local config="sources/lisvus/core/java/config/GameServer.properties" min max
	min="$(sed -n 's/^MinProtocolRevision *= *//p' "$config" 2>/dev/null | tr -d '\r')"
	max="$(sed -n 's/^MaxProtocolRevision *= *//p' "$config" 2>/dev/null | tr -d '\r')"
	[ -n "$min" ] && echo "$min-$max"
}
