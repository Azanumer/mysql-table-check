#!/usr/bin/env bash
#
# check-tables.sh — MySQL/MariaDB table integrity checker.
#
# Runs CHECK TABLE on every table in one or more databases and reports
# corruption, warnings and errors. Optionally repairs broken MyISAM tables
# (REPAIR TABLE) with --repair --yes.
#
# Usage:
#   check-tables.sh --database wordpress [--database shop] [--repair] [--yes]
#   check-tables.sh --all [--json] [--quiet] [--to admin@example.com]
#   check-tables.sh --database wordpress --exclude wp_options,wp_posts
#
# Credentials: ~/.my.cnf (preferred) or MYSQL_HOST/MYSQL_USER/MYSQL_PASSWORD
# environment variables. Exit codes: 0 = all OK, 1 = problems found,
# 2 = usage/connection error (Nagios-friendly).
#
set -u

PROG="$(basename "$0")"
VERSION="1.0.0"

DATABASES=()
ALL_DB=0
EXCLUDE=""
REPAIR=0
CONFIRM=0
JSON_OUT=0
QUIET=0
MAIL_TO=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
check-tables.sh — MySQL/MariaDB table integrity checker.

Usage:
  check-tables.sh --database wordpress [--database shop] [--repair] [--yes]
  check-tables.sh --all [--json] [--quiet] [--to admin@example.com]
  check-tables.sh --database wordpress --exclude wp_options,wp_posts

Credentials: ~/.my.cnf (preferred) or MYSQL_HOST/MYSQL_USER/MYSQL_PASSWORD
environment variables. Exit codes: 0 = all OK, 1 = problems found,
2 = usage/connection error (Nagios-friendly).
EOF
    cat <<'EOF'

Options:
  --database NAME   Database to check (repeatable).
  --all             Check every database except the system ones
                    (information_schema, performance_schema, mysql, sys).
  --exclude LIST    Comma-separated tables to skip (matched by name, any DB).
  --repair          Repair tables that fail the check (REPAIR TABLE).
  --yes             Required together with --repair; without it, repair
                    commands are only printed, never run.
  --json            Machine-readable JSON summary on stdout.
  --quiet           Print only the summary line (or JSON).
  --to EMAIL        Mail the report (mail or sendmail must exist).
  --help            Show this help and exit.

Exit codes: 0 all tables OK, 1 problems found, 2 usage/connection error.
EOF
    exit "${1:-0}"
}

log() {
    if [ "$QUIET" -eq 0 ]; then
        printf '%s\n' "$*"
    fi
}

json_escape() {
    # Escape a string for JSON (single-line input).
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --database)
            [ $# -ge 2 ] || { echo "ERROR: --database needs a value." >&2; usage 2; }
            DATABASES+=("$2"); shift 2 ;;
        --all)
            ALL_DB=1; shift ;;
        --exclude)
            [ $# -ge 2 ] || { echo "ERROR: --exclude needs a value." >&2; usage 2; }
            EXCLUDE="$2"; shift 2 ;;
        --repair)
            REPAIR=1; shift ;;
        --yes)
            CONFIRM=1; shift ;;
        --json)
            JSON_OUT=1; shift ;;
        --quiet)
            QUIET=1; shift ;;
        --to)
            [ $# -ge 2 ] || { echo "ERROR: --to needs a value." >&2; usage 2; }
            MAIL_TO="$2"; shift 2 ;;
        --help|-h)
            usage 0 ;;
        *)
            echo "ERROR: unknown option: $1" >&2; usage 2 ;;
    esac
done

if [ "$ALL_DB" -eq 0 ] && [ "${#DATABASES[@]}" -eq 0 ]; then
    echo "ERROR: give --database NAME (repeatable) or --all." >&2
    usage 2
fi

if [ "$REPAIR" -eq 1 ] && [ "$CONFIRM" -eq 0 ]; then
    echo "NOTE: --repair without --yes only prints the REPAIR TABLE statements; nothing is repaired." >&2
fi

# Identifier validation: database/table names must be plain identifiers.
valid_identifier() {
    case "$1" in
        *[!A-Za-z0-9_]*|'') return 1 ;;
        *) return 0 ;;
    esac
}

for db in "${DATABASES[@]}"; do
    if ! valid_identifier "$db"; then
        echo "ERROR: invalid database name: $db" >&2
        exit 2
    fi
done

# ---------------------------------------------------------------------------
# MySQL runner
# ---------------------------------------------------------------------------

mysql_cmd() {
    # Runs mysql with batch output (tab-separated, no headers).
    mysql --batch --skip-column-names --raw "$@"
}

# Connection pre-check: --all needs a server ping, --database needs the DB.
if ! mysql_cmd -e "SELECT 1;" >/dev/null 2>&1; then
    echo "ERROR: cannot connect to MySQL (check ~/.my.cnf or MYSQL_* env)." >&2
    exit 2
fi

# Resolve the database list.
DB_LIST=()
if [ "$ALL_DB" -eq 1 ]; then
    while IFS= read -r db; do
        DB_LIST+=("$db")
    done < <(mysql_cmd -e "SHOW DATABASES;" | grep -Ev '^(information_schema|performance_schema|mysql|sys)$')
else
    DB_LIST=("${DATABASES[@]}")
fi

if [ "${#DB_LIST[@]}" -eq 0 ]; then
    echo "ERROR: no databases to check." >&2
    exit 2
fi

# Build the exclude set (comma-separated table names).
is_excluded() {
    local table="$1"
    [ -z "$EXCLUDE" ] && return 1
    local old_ifs="$IFS"
    IFS=','
    for item in $EXCLUDE; do
        if [ "$item" = "$table" ]; then
            IFS="$old_ifs"
            return 0
        fi
    done
    IFS="$old_ifs"
    return 1
}

# ---------------------------------------------------------------------------
# Check loop
# ---------------------------------------------------------------------------

OK_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
REPAIR_COUNT=0
REPORT=""
JSON_ROWS=""

for db in "${DB_LIST[@]}"; do
    # List tables in this database.
    TABLES="$(mysql_cmd -e "SHOW TABLES FROM \`$db\`;" 2>/dev/null)"
    if [ -z "$TABLES" ]; then
        log "[$db] (no tables)"
        continue
    fi

    while IFS= read -r table; do
        [ -z "$table" ] && continue
        if is_excluded "$table"; then
            continue
        fi

        # CHECK TABLE output: Table | Op | Msg_type | Msg_text (tab-separated).
        # A table can return several rows (e.g. a warning row then an error
        # row), so scan all of them: any error wins, then any warning.
        # (awk runs the END block even after exit, so decide in END only.)
        CHECK_OUT="$(mysql_cmd -e "CHECK TABLE \`$db\`.\`$table\`;" 2>&1)"
        MSG_TYPE="$(printf '%s' "$CHECK_OUT" | awk -F'\t' '$3 == "error" {e = 1} $3 == "warning" {w = 1} END {if (e) print "error"; else if (w) print "warning"; else print "status"}')"
        MSG_TEXT="$(printf '%s' "$CHECK_OUT" | awk -F'\t' '$3 == "error" {t = $4; f = 1} $3 == "warning" && !f {t = $4; w = 1} $3 == "status" && !f && !w {t = $4} END {print t}')"

        case "$MSG_TYPE" in
            status)
                # "OK" is the only clean status; anything else is a problem.
                if [ "$MSG_TEXT" = "OK" ]; then
                    OK_COUNT=$((OK_COUNT + 1))
                    log "[$db.$table] OK"
                else
                    WARN_COUNT=$((WARN_COUNT + 1))
                    REPORT="${REPORT}[$db.$table] status: $MSG_TEXT
"
                    log "[$db.$table] STATUS: $MSG_TEXT"
                fi
                ;;
            warning)
                WARN_COUNT=$((WARN_COUNT + 1))
                REPORT="${REPORT}[$db.$table] WARNING: $MSG_TEXT
"
                log "[$db.$table] WARNING: $MSG_TEXT"
                ;;
            error)
                FAIL_COUNT=$((FAIL_COUNT + 1))
                REPORT="${REPORT}[$db.$table] ERROR: $MSG_TEXT
"
                log "[$db.$table] ERROR: $MSG_TEXT"
                if [ "$REPAIR" -eq 1 ]; then
                    REPAIR_COUNT=$((REPAIR_COUNT + 1))
                    if [ "$CONFIRM" -eq 1 ]; then
                        REPAIR_OUT="$(mysql_cmd -e "REPAIR TABLE \`$db\`.\`$table\`;" 2>&1 | awk -F'\t' 'END {print $3": "$4}')"
                        REPORT="${REPORT}[$db.$table] REPAIR: $REPAIR_OUT
"
                        log "[$db.$table] REPAIR: $REPAIR_OUT"
                    else
                        REPORT="${REPORT}[$db.$table] REPAIR (dry run): REPAIR TABLE \`$db\`.\`$table\`;
"
                        log "[$db.$table] REPAIR (dry run): REPAIR TABLE \`$db\`.\`$table\`;"
                    fi
                fi
                ;;
            *)
                WARN_COUNT=$((WARN_COUNT + 1))
                REPORT="${REPORT}[$db.$table] UNKNOWN ($MSG_TYPE): $MSG_TEXT
"
                log "[$db.$table] UNKNOWN ($MSG_TYPE): $MSG_TEXT"
                ;;
        esac

        if [ "$JSON_OUT" -eq 1 ]; then
            JSON_ROWS="${JSON_ROWS}{\"database\":\"$(json_escape "$db")\",\"table\":\"$(json_escape "$table")\",\"type\":\"$(json_escape "${MSG_TYPE:-unknown}")\",\"message\":\"$(json_escape "${MSG_TEXT:-}")\"},"
        fi
    done <<< "$TABLES"
done

TOTAL=$((OK_COUNT + WARN_COUNT + FAIL_COUNT))

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------

if [ "$FAIL_COUNT" -gt 0 ]; then
    SUMMARY="FAIL: $FAIL_COUNT failed, $WARN_COUNT warnings, $OK_COUNT OK ($TOTAL tables checked)"
    EXIT_CODE=1
elif [ "$WARN_COUNT" -gt 0 ]; then
    SUMMARY="WARN: $WARN_COUNT warnings, $OK_COUNT OK ($TOTAL tables checked)"
    EXIT_CODE=1
else
    SUMMARY="OK: all $TOTAL tables healthy"
    EXIT_CODE=0
fi

if [ "$JSON_OUT" -eq 1 ]; then
    JSON_ROWS="${JSON_ROWS%,}"
    printf '{"status":"%s","checked":%d,"ok":%d,"warnings":%d,"failed":%d,"repaired":%d,"tables":[%s]}\n' \
        "$([ "$EXIT_CODE" -eq 0 ] && echo ok || echo problems)" \
        "$TOTAL" "$OK_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$REPAIR_COUNT" "$JSON_ROWS"
else
    printf '%s\n' "$SUMMARY"
    if [ -n "$REPORT" ]; then
        printf '%s' "$REPORT"
    fi
fi

if [ -n "$MAIL_TO" ]; then
    {
        printf 'Subject: MySQL table check: %s\n\n' "$SUMMARY"
        printf '%s\n' "$SUMMARY"
        [ -n "$REPORT" ] && printf '%s' "$REPORT"
    } | if command -v mail >/dev/null 2>&1; then mail "$MAIL_TO"; else sendmail "$MAIL_TO"; fi || true
fi

exit "$EXIT_CODE"
