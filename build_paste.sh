#!/bin/bash
# Builds the compressed version of abb_notifications to paste into the DSM Task Scheduler.
# Usage: bash build_paste.sh [INPUT] [OUTPUT]
#   INPUT   readable script   (default: abb_notifications.sh)
#   OUTPUT  compressed script (default: INPUT name with _paste.sh)
set -euo pipefail

LIMIT=8192
IN="${1:-abb_notifications.sh}"
OUT="${2:-${IN%.sh}_paste.sh}"

fail() { echo "ERROR: $*" >&2; exit 1; }

for cmd in gzip base64 bash; do command -v "$cmd" >/dev/null 2>&1 || fail "$cmd not found"; done
[ -f "$IN" ] || fail "input file not found: $IN"
[ "$IN" != "$OUT" ] && ! [ "$IN" -ef "$OUT" ] || fail "output must differ from input"
bash -n "$IN" || fail "syntax error in $IN"
[ "$(LC_ALL=C tr -d '\11\12\40-\176' < "$IN" | wc -c)" -eq 0 ] ||
    fail "$IN contains non-ASCII characters or Windows line endings"

BODY=$(cat "$IN")
SIZE=${#BODY}
PACKED=$(printf '%s' "$BODY" | gzip -9 -n | base64 | tr -d '\n')

value() { sed -n "s/^$1=\"\(.*\)\"\$/\1/p" "$IN" | head -n 1; }
# The header takes each default from the input script, so the two cannot drift apart
default() {
    local line
    line=$(value "$1")
    case "$line" in "\${$1:-"*"}") ;; *) fail "default for $1 not found in $IN" ;; esac
    line=${line#*:-}
    printf '%s' "${line%\}}"
}
VERSION=$(value VERSION)
[ -n "$VERSION" ] || fail "VERSION not found in $IN"
GENERAL=$(default GENERAL_DAYS)
NO_BACKUP=$(default NO_BACKUP_DAYS)
DATA=$(default DATA_DIR)
DRY=$(default DRY_RUN)
DAY=$(default SUMMARY_DAY)

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

cat > "$TMP" <<EOF
#!/bin/bash
# abb_notifications v$VERSION - see README.md
# User root, hourly, email only on abnormal termination.

# ---- CONFIGURATION ----
export GENERAL_DAYS=$GENERAL      # reminder every N days
export NO_BACKUP_DAYS=$NO_BACKUP    # "no successful backup for N days" (0 = off)
export DATA_DIR="$DATA"         # empty = <ABB volume>/@abb_notifications
export DRY_RUN=$DRY           # 1 = test run, writes nothing
export SUMMARY_DAY=$DAY       # summary day (1-28, 0 = off)

# ---- Compressed script: do not edit below this line ----
P='$PACKED'
S=\$(printf '%s' "\$P" | base64 -d 2>/dev/null | gzip -dc 2>/dev/null)
[ "\${#S}" = "$SIZE" ] || S=\$(printf '%s' "\$P" | openssl base64 -d -A 2>/dev/null | gzip -dc 2>/dev/null)
[ "\${#S}" = "$SIZE" ] || { echo "ERROR: compressed script unreadable or incomplete (need gzip and base64 or openssl; copy the whole file)"; exit 1; }
exec bash -c "\$S"
EOF

# Check the result: syntax, round trip and size limit
bash -n "$TMP" || fail "the generated script has a syntax error"
[ "$(sed -n "s/^P='\(.*\)'\$/\1/p" "$TMP" | base64 -d | gzip -dc)" = "$BODY" ] ||
    fail "the compressed content does not match $IN"
CHARS=$(($(wc -c < "$TMP")))
[ "$CHARS" -le "$LIMIT" ] || fail "result is $CHARS characters, over the limit of $LIMIT: shorten $IN"

cat "$TMP" > "$OUT"
echo "Created $OUT (v$VERSION): $CHARS of $LIMIT characters, $((LIMIT - CHARS)) to spare"
