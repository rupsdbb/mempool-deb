# SPDX-License-Identifier: GPL-3.0-or-later
# Shared by DEBIAN/preinst and the helpers in /usr/lib/mempool (copied into each at build
# time; preinst runs before the package's files are unpacked, so it cannot source a file).

MEMPOOL_CONF=/etc/mempool/mempool-config.json
MEMPOOL_BACKUPS=/var/backups/mempool

# The SQL client and dump tool of MariaDB (or MySQL).
sql_client() { command -v mariadb || command -v mysql; }
sql_dump() { command -v mariadb-dump || command -v mysqldump; }

# db_options <file>: a client option file with the database connection of mempool's own
# configuration (DATABASE section), so the scripts reach the same database as the backend,
# local or remote. Returns 1 if there is no configuration (or jq is missing).
db_options() {
    [ -f "$MEMPOOL_CONF" ] && command -v jq >/dev/null 2>&1 || return 1
    jq -r '
        def q: tostring | gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | "\"" + . + "\"";
        .DATABASE | "[client]",
        "user=" + (.USERNAME | q),
        "password=" + (.PASSWORD | q),
        (if (.SOCKET // "") != "" then "socket=" + (.SOCKET | q)
         else "host=" + (.HOST | q), "port=" + (.PORT | tostring) end)' \
        "$MEMPOOL_CONF" > "$1" 2>/dev/null || return 1
    chmod 0600 "$1"
}
db_name() { jq -r '.DATABASE.DATABASE // "mempool"' "$MEMPOOL_CONF"; }
db_enabled() { [ "$(jq -r '.DATABASE.ENABLED // true' "$MEMPOOL_CONF" 2>/dev/null)" != false ]; }

# db_query <options-file> <sql>: one value per line, no headers.
db_query() { "$(sql_client)" --defaults-extra-file="$1" -N -B -e "$2" "$(db_name)"; }
db_reachable() { "$(sql_client)" --defaults-extra-file="$1" -N -B -e 'SELECT 1' >/dev/null 2>&1; }

# db_schema <options-file>: mempool's schema version (its state table), 0 for a database
# mempool has not initialised yet (or that does not exist).
db_schema() {
    _v=$(db_query "$1" "SELECT number FROM state WHERE name = 'schema_version'" 2>/dev/null || true)
    case $_v in ''|*[!0-9]*) echo 0 ;; *) echo "$_v" ;; esac
}

# downgrade_refused <db-schema> <package-schema>: a database migrated by a newer mempool
# would be used by an older one that does not know its schema.
downgrade_refused() {
    [ "$1" -gt "$2" ] || return 1
    [ "${MEMPOOL_ALLOW_DOWNGRADE:-0}" = 1 ] && return 1
    echo "mempool: the database has schema version $1, newer than this package's $2." >&2
    echo "  Installing it would run an older mempool on a newer database. Restore the dump taken" >&2
    echo "  before the upgrade first (/usr/lib/mempool/restore-dump, see README.Debian), or" >&2
    echo "  set MEMPOOL_ALLOW_DOWNGRADE=1 to install anyway." >&2
    return 0
}

# preupgrade_keep: how many dumps to keep, from MEMPOOL_PREUPGRADE_KEEP (default 3). At least 1,
# so the dump just taken is never deleted: 0 would have meant "delete them all", and so would a
# word (shell arithmetic reads it as an unset variable); to take no dump, there is
# MEMPOOL_SKIP_PREUPGRADE_DUMP=1.
preupgrade_keep() {
    _k=${MEMPOOL_PREUPGRADE_KEEP:-3}
    case $_k in
        ''|*[!0-9]*)
            echo "mempool: MEMPOOL_PREUPGRADE_KEEP=$_k is not a number; keeping the newest 3 dumps" >&2
            echo 3; return 0 ;;
    esac
    _k=$(printf '%s' "$_k" | sed 's/^0*//')    # 010 is ten, not octal eight
    if [ -z "$_k" ] || [ "$_k" -lt 1 ]; then
        echo "mempool: MEMPOOL_PREUPGRADE_KEEP=0 would delete the dump just taken; keeping 1" >&2
        echo "  (to upgrade without a dump: MEMPOOL_SKIP_PREUPGRADE_DUMP=1)" >&2
        echo 1; return 0
    fi
    echo "$_k"
}

# dump_database <options-file> <from-schema> <to-schema>: dump the database into
# /var/backups/mempool and keep the newest preupgrade_keep dumps.
dump_database() {
    install -d -o root -g root -m 0700 "$MEMPOOL_BACKUPS"
    _file=$MEMPOOL_BACKUPS/mempool-schema$2-to-$3-$(date +%Y%m%d-%H%M%S).sql.gz
    echo "mempool: dumping the database (schema $2, upgrading to $3) to $_file"
    # sh has no pipefail: a pipeline's status is gzip's, which succeeds on whatever part of
    # the dump it got. The dump's own status goes to a file and is checked as well.
    rm -f "$_file.rc"
    if ! { { "$(sql_dump)" --defaults-extra-file="$1" --single-transaction --quick --no-tablespaces \
                "$(db_name)"; echo $? > "$_file.rc"; } | gzip -1 > "$_file.part"; } ||
        [ "$(cat "$_file.rc" 2>/dev/null)" != 0 ]; then
        rm -f "$_file.part" "$_file.rc"
        echo "mempool: the database dump failed (see above)." >&2
        echo "  Fix it, or set MEMPOOL_SKIP_PREUPGRADE_DUMP=1 to upgrade without a dump." >&2
        return 1
    fi
    rm -f "$_file.rc"
    mv "$_file.part" "$_file"
    _keep=$(preupgrade_keep)
    ls -1t "$MEMPOOL_BACKUPS"/mempool-schema*.sql.gz 2>/dev/null |
        tail -n +$((_keep + 1)) | while read -r _old; do rm -f "$_old"; done
}

# pre_upgrade_check <options-file> <package-schema>: refuse a downgrade, and dump the
# database when the new package will migrate it to a newer schema
# (MEMPOOL_SKIP_PREUPGRADE_DUMP=1: no dump).
pre_upgrade_check() {
    _schema=$(db_schema "$1")
    if downgrade_refused "$_schema" "$2"; then return 1; fi
    if [ "$_schema" -gt 0 ] && [ "$_schema" -lt "$2" ]; then
        if [ "${MEMPOOL_SKIP_PREUPGRADE_DUMP:-0}" = 1 ]; then
            echo "mempool: MEMPOOL_SKIP_PREUPGRADE_DUMP=1: no dump before migrating schema $_schema to $2" >&2
        else
            dump_database "$1" "$_schema" "$2" || return 1
        fi
    fi
    return 0
}
