# shellcheck shell=bash
# =========================================================================
# neo4j-admin configuration for the Neo4j Jobs (sourced, not executed)
# The Job runs the Neo4j image of the instance, without its init.sh: the
# configuration is rebuilt in /tmp so that neo4j-admin finds the stores of the
# neo4jdata volume, mounted at the same path as in viewer-neo4j-core.
# =========================================================================

NEO4J_DATA=/var/lib/neo4j/config/neo4j5_data
export NEO4J_ACCEPT_LICENSE_AGREEMENT=yes
export HEAP_SIZE=${HEAP_SIZE:-1g}
NEO4J_VERSION=$(neo4j-admin --version 2>/dev/null | tail -1)
[ -n "$NEO4J_VERSION" ] || fail "neo4j-admin not found in the image"

setup_neo4j_conf() {
    local src=/var/lib/neo4j/config/configuration/neo4j.conf
    [ -f "$src" ] || src=/var/lib/neo4j/conf/neo4j.conf
    [ -f "$src" ] || fail "neo4j.conf not found in the image"
    [ -d "$NEO4J_DATA/databases" ] || fail "no Neo4j store in $NEO4J_DATA (wrong volume?)"
    export NEO4J_CONF=/tmp/neo4j-conf
    mkdir -p "$NEO4J_CONF" /tmp/neo4j-logs
    grep -vE '^[[:space:]]*(server\.directories\.(data|logs)|server\.config\.strict_validation\.enabled|server\.memory\.pagecache\.size)=' "$src" > "$NEO4J_CONF/neo4j.conf"
    {
        echo ""
        echo "server.directories.data=$NEO4J_DATA"
        echo "server.directories.logs=/tmp/neo4j-logs"
        # Plugin settings (apoc...) are unknown to neo4j-admin without the plugins
        echo "server.config.strict_validation.enabled=false"
        # Page cache (off-heap) set explicitly: unset, Neo4j sizes it from the RAM of the
        # node, not from the memory limit of the Job, and a large store read sequentially
        # by dump or load could fill it until the Job is OOM-killed. A large cache brings
        # nothing to these sequential reads and writes.
        echo "server.memory.pagecache.size=${PAGECACHE_SIZE:-512m}"
    } >> "$NEO4J_CONF/neo4j.conf"
    if [ -f /var/lib/neo4j/conf/neo4j-admin.conf ]; then
        cp /var/lib/neo4j/conf/neo4j-admin.conf "$NEO4J_CONF/"
    fi
    log "neo4j-admin $NEO4J_VERSION, store: $NEO4J_DATA"
}

# server_id_uuid <file>: UUID stored in a Neo4j server_id file (1 version byte + 16 bytes)
server_id_uuid() {
    od -An -tx1 -j1 "$1" | tr -d ' \n' | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12}).*/\1-\2-\3-\4-\5/'
}

# Databases present in the store (one directory per database)
list_store_databases() {
    find "$NEO4J_DATA/databases" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
}
