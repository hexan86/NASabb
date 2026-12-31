#!/bin/bash

# abb_notifications - backup failure alerts for Synology Active Backup for Business
# See README.md for installation and configuration.

if [ -z "$BASH_VERSION" ]; then
    echo "ERROR: this script must be run with bash"
    exit 1
fi

GENERAL_DAYS="${GENERAL_DAYS:-7}"
NO_BACKUP_DAYS="${NO_BACKUP_DAYS:-7}"
DATA_DIR="${DATA_DIR:-}"
DRY_RUN="${DRY_RUN:-0}"
SUMMARY_DAY="${SUMMARY_DAY:-1}"

STATUS_OK="2,5,8"
STATUS_FAIL="4"

VERSION="0.4-alpha-r2"

TAB=$'\t'
NOW="${NOW:-$(date +%s)}"

error() { echo "ERROR: $*"; exit 1; }
fmt_date() {
    date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M'
}
fmt_ts() { if [ "$1" -gt 0 ]; then fmt_date "$1"; else echo "never"; fi; }
days_since() { echo $(( (NOW - $1) / 86400 )); }
days_txt() { if [ "$1" -eq 1 ]; then echo "1 day"; else echo "$1 days"; fi; }
lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    printf '%s' "${s%"${s##*[![:space:]]}"}"
}
# Readable prefix plus checksum, so that different names never share a state file
state_base() {
    local k safe sum
    k=$(lowercase "$1")
    safe=$(printf '%s' "$k" | LC_ALL=C tr -c 'a-z0-9._-' '_')
    sum=$(printf '%s' "$k" | md5sum)
    echo "$STATE_DIR/dev_${safe:0:80}_${sum:0:12}"
}
write_state() { [ "$DRY_RUN" = "1" ] || printf '%s\n' "$2" > "$1"; }
delete_state() { [ "$DRY_RUN" = "1" ] || rm -f "$@"; }
write_file() {
    [ "$DRY_RUN" = "1" ] && return
    printf '%s' "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"
}
show() { [ "$DRY_RUN" = "1" ] && printf '%-8s %s\n' "$1" "$2"; return 0; }
should_notify() {
    local old_ref="" last_sent=0
    [ -f "$1" ] && read -r old_ref last_sent < "$1"
    case "$last_sent" in ''|*[!0-9]*) last_sent=0 ;; esac
    if [ "$old_ref" != "$2" ]; then echo "new"; return; fi
    if [ $(( NOW - last_sent )) -ge $(( $3 * 86400 - 1800 )) ]; then echo "reminder"; return; fi
    echo "no"
}

NOTIFICATIONS=""
add_notification() { NOTIFICATIONS="${NOTIFICATIONS}$1"$'\n'; }

echo "abb_notifications v$VERSION"
[ "$DRY_RUN" = "1" ] && echo "*** DRY RUN MODE: no files are written ***"
case "$GENERAL_DAYS" in ''|*[!0-9]*|0) error "GENERAL_DAYS must be a number of days greater than 0" ;; esac
case "$NO_BACKUP_DAYS" in ''|*[!0-9]*) error "NO_BACKUP_DAYS must be a number of days (0 = warning disabled)" ;; esac
case "$SUMMARY_DAY" in ''|*[!0-9]*) error "SUMMARY_DAY must be a day of the month from 1 to 28 (0 = disabled)" ;; esac
GENERAL_DAYS=$((10#$GENERAL_DAYS)); NO_BACKUP_DAYS=$((10#$NO_BACKUP_DAYS)); SUMMARY_DAY=$((10#$SUMMARY_DAY))
[ "$SUMMARY_DAY" -le 28 ] || error "SUMMARY_DAY must be a day of the month from 1 to 28 (0 = disabled)"

command -v sqlite3 >/dev/null 2>&1 || error "sqlite3 is not available on this NAS"
if [ -z "$ACTIVITY_DB" ]; then
    ACTIVITY_DB=$(ls -d /volume*/@ActiveBackup/activity.db 2>/dev/null | head -n 1)
fi
[ -f "$ACTIVITY_DB" ] || error "Active Backup for Business database not found (/volume*/@ActiveBackup/activity.db)"
[ -n "$DATA_DIR" ] || DATA_DIR="${ACTIVITY_DB%/@ActiveBackup/activity.db}/@abb_notifications"
GENERAL_FILE="$DATA_DIR/general_rule.txt"
SPECIFIC_FILE="$DATA_DIR/specific_rule.txt"
SUMMARY_FILE="$DATA_DIR/summary.txt"
STATE_DIR="$DATA_DIR/state"

if [ "$DRY_RUN" != "1" ]; then
    mkdir -p "$STATE_DIR" || error "cannot create $STATE_DIR"
    LOCK="$STATE_DIR/.running"
    if ! mkdir "$LOCK" 2>/dev/null; then
        PREV_PID=$(cat "$LOCK/pid" 2>/dev/null)
        # A lock older than one hour is stale (its PID may have been reused after a reboot)
        if [ -n "$PREV_PID" ] && kill -0 "$PREV_PID" 2>/dev/null && [ -z "$(find "$LOCK" -maxdepth 0 -mmin +60)" ]; then
            echo "Previous run still in progress (PID $PREV_PID): skipping this run."
            exit 0
        fi
        rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null
        mkdir "$LOCK" 2>/dev/null || error "cannot create the lock $LOCK"
    fi
    echo $$ > "$LOCK/pid"
    trap 'rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null' EXIT
fi

STATUS_DATA=$(sqlite3 -readonly -cmd ".timeout 10000" -separator "$TAB" "$ACTIVITY_DB" "
    WITH results AS (
        SELECT TRIM(REPLACE(REPLACE(REPLACE(device_name, CHAR(9), ' '), CHAR(10), ' '), CHAR(13), ' ')) AS dev,
               status, time_start AS ts
        FROM device_result_table
        WHERE device_name IS NOT NULL
    ),
    per_dev AS (
        SELECT dev,
               IFNULL(MAX(CASE WHEN status IN ($STATUS_OK) THEN ts END), 0) AS ok_ts,
               IFNULL(MIN(ts), 0) AS first_ts,
               IFNULL(MAX(ts), 0) AS last_ts
        FROM results WHERE dev <> '' GROUP BY dev COLLATE NOCASE
    )
    SELECT p.dev, p.ok_ts,
           IFNULL((SELECT MIN(e.ts) FROM results e WHERE e.dev = p.dev COLLATE NOCASE AND e.status IN ($STATUS_FAIL) AND e.ts > p.ok_ts), 0),
           (SELECT COUNT(*) FROM results e WHERE e.dev = p.dev COLLATE NOCASE AND e.status IN ($STATUS_FAIL) AND e.ts > p.ok_ts),
           p.first_ts, p.last_ts
    FROM per_dev p
    ORDER BY p.dev COLLATE NOCASE;") || error "failed to read the database ($ACTIVITY_DB)"

LOG=""; LOG_KEYS="|"
while IFS="$TAB" read -r dev ok fail n first last; do
    [ -z "$dev" ] && continue
    k=$(lowercase "$dev")
    case "$LOG_KEYS" in *"|$k|"*) continue ;; esac
    LOG_KEYS+="$k|"
    LOG+="$k$TAB$dev$TAB$ok$TAB$fail$TAB$n$TAB$first$TAB$last"$'\n'
done <<< "$STATUS_DATA"
find_log() { printf '%s' "$LOG" | K="$1" awk -F'\t' '($1 "") == (ENVIRON["K"] "") {print; exit}'; }
[ -n "$LOG" ] || echo "No devices in the ABB logs."

GENERAL=""; GENERAL_KEYS="|"
FIRST_RUN=0
GENERAL_CHANGED=0
if [ -f "$GENERAL_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        case "$line" in ''|\#*) continue ;; esac
        if [ "${line#*$TAB}" != "$line" ]; then
            added=$(trim "${line%%$TAB*}"); name=$(trim "${line#*$TAB}")
        else
            added="?"; name=$(trim "$line")
        fi
        [ -z "$name" ] && continue
        k=$(lowercase "$name")
        case "$GENERAL_KEYS" in *"|$k|"*) continue ;; esac
        GENERAL_KEYS+="$k|"
        GENERAL+="$k$TAB$added$TAB$name"$'\n'
    done < "$GENERAL_FILE"
else
    FIRST_RUN=1
    GENERAL_CHANGED=1
fi

TODAY=$(date -d "@$NOW" '+%Y-%m-%d' 2>/dev/null || date -r "$NOW" '+%Y-%m-%d')
while IFS="$TAB" read -r k dev _; do
    [ -z "$k" ] && continue
    case "$GENERAL_KEYS" in *"|$k|"*) continue ;; esac
    GENERAL_KEYS+="$k|"
    GENERAL+="$k$TAB$TODAY$TAB$dev"$'\n'
    GENERAL_CHANGED=1
    [ "$FIRST_RUN" = "1" ] || add_notification "[General] $dev: NEW device in the ABB logs, added to the general rule (every $(days_txt "$GENERAL_DAYS"))"
done <<< "$LOG"

if [ ! -f "$SPECIFIC_FILE" ] && [ "$DRY_RUN" != "1" ]; then
    cat > "$SPECIFIC_FILE" <<'EOF'
# SPECIFIC RULE - to be filled in by hand (starts empty)
#
# Operators list here the devices that need an interval different from
# that of the general rule. The specific rule takes precedence.
#
# One line per device:    DAYS  DEVICE NAME
#   NAME  as it appears in general_rule.txt (case insensitive,
#         quotes optional)
#   DAYS  how often (in days) to repeat the device notifications
#         (failed backup and no successful backup)
#   0     no notifications for that device. Only the operator decides
#         this (e.g. decommissioned device): the script never does.
#
# If a device is listed twice, the first line applies.
# Lines starting with # are ignored.
# Changes take effect from the next run of the script.
#
# Examples (remove the leading # to enable them):
# 1 Example iMac
# 3 OFFICE-PC-01
# 0 Test MacBook

EOF
fi

SPECIFIC=""
CONFIG_ERRORS=""
if [ -f "$SPECIFIC_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(trim "${line%$'\r'}")
        case "$line" in ''|\#*) continue ;; esac
        interval=${line%%[[:space:]]*}
        name=$(trim "${line#"$interval"}")
        name=${name#\"}; name=${name%\"}
        case "$interval" in ''|*[!0-9]*) CONFIG_ERRORS+="invalid line: $line"$'\n'; continue ;; esac
        [ -z "$name" ] && { CONFIG_ERRORS+="invalid line: $line"$'\n'; continue; }
        SPECIFIC+="$(lowercase "$name")$TAB$((10#$interval))$TAB$name"$'\n'
    done < "$SPECIFIC_FILE"
fi
find_specific() { printf '%s' "$SPECIFIC" | K="$1" awk -F'\t' '($1 "") == (ENVIRON["K"] "") {print $2; exit}'; }

CONFIG_STATE="$STATE_DIR/_specific_rule.errors"
if [ -n "$CONFIG_ERRORS" ]; then
    if [ "$(cat "$CONFIG_STATE" 2>/dev/null)" != "$(printf '%s' "$CONFIG_ERRORS")" ]; then
        add_notification "[Specific] specific_rule.txt contains invalid lines (ignored):"
        add_notification "$(printf '%s' "$CONFIG_ERRORS" | sed 's/^/    /')"
        write_state "$CONFIG_STATE" "$(printf '%s' "$CONFIG_ERRORS")"
    fi
else
    delete_state "$CONFIG_STATE"
fi

SUMMARY=""
summarize() { SUMMARY+="$1$TAB$2$TAB$3$TAB$4$TAB$5$TAB$6"$'\n'; }

check_device() {
    local rule="$1" interval="$2" dev="$3" ok_ts="$4" fail_ts="$5" n_fail="$6" first_ts="$7" last_ts="$8"
    local base every ok_txt last_txt elapsed ref outcome prefix
    base=$(state_base "$dev")
    delete_state "$base.missing"
    ok_txt=$(fmt_ts "$ok_ts"); [ "$ok_ts" -gt 0 ] && ok_txt="$ok_txt ($(days_txt "$(days_since "$ok_ts")") ago)"
    last_txt=$(fmt_ts "$last_ts")

    if [ "$interval" -eq 0 ]; then
        delete_state "$base.failed" "$base.stale"
        show "EXCLUDED" "[$rule] $dev - no notifications (operator's choice), last successful: $ok_txt"
        summarize "EXCLUDED" "$rule" "no notifications" "$ok_txt" "$last_txt" "$dev"
        return
    fi
    every="every $(days_txt "$interval")"

    if [ "$fail_ts" -gt 0 ]; then
        delete_state "$base.stale"
        elapsed=$(days_since "$fail_ts")
        case "$(should_notify "$base.failed" "$fail_ts" "$interval")" in
            new)
                add_notification "[$rule] $dev: backup FAILED (first failure on $(fmt_date "$fail_ts"), failed attempts: $n_fail, last successful: $ok_txt; next reminder in $(days_txt "$interval"))"
                write_state "$base.failed" "$fail_ts $NOW" ;;
            reminder)
                add_notification "[$rule] $dev: REMINDER backup failing for $(days_txt "$elapsed") (since $(fmt_date "$fail_ts"), failed attempts: $n_fail, last successful: $ok_txt)"
                write_state "$base.failed" "$fail_ts $NOW" ;;
        esac
        show "FAILED" "[$rule] $dev - failing for $(days_txt "$elapsed") (failed attempts: $n_fail), last successful: $ok_txt"
        summarize "FAILED for $elapsed d" "$rule" "$every" "$ok_txt" "$last_txt" "$dev"
        return
    fi
    delete_state "$base.failed"

    if [ "$ok_ts" -gt 0 ]; then ref="$ok_ts"; else ref="$first_ts"; fi
    if [ "$NO_BACKUP_DAYS" -gt 0 ] && [ "$ref" -gt 0 ]; then
        elapsed=$(days_since "$ref")
        if [ "$elapsed" -ge "$NO_BACKUP_DAYS" ]; then
            outcome=$(should_notify "$base.stale" "$ref" "$interval")
            if [ "$outcome" != "no" ]; then
                if [ "$outcome" = "new" ]; then prefix=""; else prefix="REMINDER "; fi
                if [ "$ok_ts" -gt 0 ]; then
                    add_notification "[$rule] $dev: ${prefix}NO SUCCESSFUL BACKUP for $(days_txt "$elapsed") (last successful: $(fmt_date "$ok_ts"), last recorded result: $last_txt)"
                else
                    add_notification "[$rule] $dev: ${prefix}NO SUCCESSFUL BACKUP since it appeared in the logs ($(days_txt "$elapsed"), first result: $(fmt_date "$first_ts"), last: $last_txt)"
                fi
                write_state "$base.stale" "$ref $NOW"
            fi
            show "STALE" "[$rule] $dev - no successful backup for $(days_txt "$elapsed"), last successful: $ok_txt"
            summarize "STALE for $elapsed d" "$rule" "$every" "$ok_txt" "$last_txt" "$dev"
            return
        fi
    fi
    delete_state "$base.stale"

    show "OK" "[$rule] $dev - last successful backup: $ok_txt"
    summarize "OK" "$rule" "$every" "$ok_txt" "$last_txt" "$dev"
}

while IFS="$TAB" read -r k added name; do
    [ -z "$k" ] && continue
    interval=$(find_specific "$k")
    if [ -n "$interval" ]; then rule="Specific"; else rule="General"; interval="$GENERAL_DAYS"; fi
    line=$(find_log "$k")
    if [ -n "$line" ]; then
        IFS="$TAB" read -r _ dev ok fail n first last <<< "$line"
        check_device "$rule" "$interval" "$dev" "$ok" "$fail" "$n" "$first" "$last"
    else
        base=$(state_base "$name")
        delete_state "$base.failed" "$base.stale"
        if [ "$interval" -eq 0 ]; then
            delete_state "$base.missing"
            show "EXCLUDED" "[$rule] $name - no notifications (operator's choice), no longer in the ABB logs"
            summarize "EXCLUDED" "$rule" "no notifications" "?" "?" "$name"
        else
            if [ ! -f "$base.missing" ]; then
                add_notification "[$rule] $name: NO LONGER APPEARS in the ABB logs (it stays in the general rule; to stop receiving notifications, list it with 0 in specific_rule.txt)"
                write_state "$base.missing" "$NOW"
            fi
            show "MISSING" "[$rule] $name - no longer in the ABB logs (in the general rule since $added)"
            summarize "MISSING" "$rule" "every $(days_txt "$interval")" "?" "?" "$name"
        fi
    fi
done <<< "$GENERAL"

while IFS="$TAB" read -r k interval name; do
    [ -z "$k" ] && continue
    case "$GENERAL_KEYS" in *"|$k|"*) continue ;; esac
    base=$(state_base "$name")
    if [ ! -f "$base.unknown" ]; then
        add_notification "[Specific] $name: device UNKNOWN to ABB (check the name in specific_rule.txt)"
        write_state "$base.unknown" "$NOW"
    fi
    show "???" "[Specific] $name - unknown to ABB"
done <<< "$SPECIFIC"
if [ "$DRY_RUN" != "1" ]; then
    for f in "$STATE_DIR"/*.unknown; do
        [ -e "$f" ] || continue
        present=0
        while IFS="$TAB" read -r k _ name; do
            [ -z "$k" ] && continue
            case "$GENERAL_KEYS" in *"|$k|"*) continue ;; esac
            [ "$(state_base "$name").unknown" = "$f" ] && present=1
        done <<< "$SPECIFIC"
        [ "$present" = "1" ] || rm -f "$f"
    done
fi

if [ "$GENERAL_CHANGED" = "1" ]; then
    CONTENT="# GENERAL RULE - list created and updated by the abb_notifications v$VERSION script
#
# Contains every device that has appeared in the Active Backup for Business logs,
# with the date on which the script first found it.
# Notifications every $(days_txt "$GENERAL_DAYS") (GENERAL_DAYS in the script).
# The script adds new devices and never removes any: a line removed by hand
# comes back on the next run if the device is still in the logs.
# To change the interval of a device or to exclude it, use
# specific_rule.txt.
#
# DATE${TAB}DEVICE
$(printf '%s' "$GENERAL" | awk -F'\t' 'NF {print $2 "\t" $3}')
"
    write_file "$GENERAL_FILE" "$CONTENT"
fi

CONTENT="# SUMMARY - status at the last run: $(fmt_date "$NOW")
# Database read: $ACTIVITY_DB
# File generated by abb_notifications v$VERSION, read only.
# STATUS: OK / FAILED for N d (failed backups) / STALE for N d (no successful
# backup) / EXCLUDED (interval 0 in specific_rule.txt) / MISSING (no longer
# in the ABB logs)
#
# STATUS${TAB}RULE${TAB}NOTIFICATIONS${TAB}LAST SUCCESSFUL${TAB}LAST RESULT${TAB}DEVICE
${SUMMARY}"
if [ "$DRY_RUN" = "1" ]; then
    echo; echo "---- summary.txt (not saved in dry run) ----"
    printf '%s' "$CONTENT"
    if [ "$GENERAL_CHANGED" = "1" ]; then
        echo; echo "---- general_rule.txt (not saved in dry run) ----"
        printf '%s' "$GENERAL" | awk -F'\t' 'NF {print $2 "\t" $3}'
    fi
else
    write_file "$SUMMARY_FILE" "$CONTENT"
fi

MONTHLY=0
if [ "$SUMMARY_DAY" -gt 0 ]; then
    MONTH=$(date -d "@$NOW" '+%Y-%m' 2>/dev/null || date -r "$NOW" '+%Y-%m')
    DAY=$(date -d "@$NOW" '+%d' 2>/dev/null || date -r "$NOW" '+%d')
    MONTH_STATE="$STATE_DIR/_monthly_summary"
    if [ "$FIRST_RUN" = "1" ]; then
        write_state "$MONTH_STATE" "$MONTH"
    elif [ "$((10#$DAY))" -ge "$SUMMARY_DAY" ] && [ "$(cat "$MONTH_STATE" 2>/dev/null)" != "$MONTH" ]; then
        MONTHLY=1
        write_state "$MONTH_STATE" "$MONTH"
    fi
fi

if [ -n "$NOTIFICATIONS" ]; then
    echo
    echo "============== BACKUP NOTIFICATIONS =============="
    printf '%s' "$NOTIFICATIONS"
    echo "=================================================="
fi
if [ "$MONTHLY" = "1" ]; then
    echo
    echo "======= MONTHLY SUMMARY - $(fmt_date "$NOW") ======="
    printf '%s' "$SUMMARY" | awk -F'\t' 'NF {n++; split($1,a," "); c[a[1]]++}
        END {printf "Devices: %d -", n; split("OK FAILED STALE EXCLUDED MISSING", o, " ")
             for (i = 1; i <= 5; i++) if (c[o[i]]) printf " %s %d", o[i], c[o[i]]; print ""}'
    printf '%s' "$SUMMARY" | awk -F'\t' 'NF {printf "%-19s %-9s %-17s %s - last successful: %s\n", $1, $2, $3, $6, $4}'
    echo "=================================================="
fi
if [ -n "$NOTIFICATIONS" ] || [ "$MONTHLY" = "1" ]; then
    echo "Status of all devices: $SUMMARY_FILE"
    exit 1
fi
[ "$DRY_RUN" = "1" ] && { echo; echo "No notifications to send."; exit 1; }
exit 0
