#!/usr/bin/env bash
# Local registration (tg_master.sh register) must apply the same validation and
# upsert as a #REGISTER# message, and must not talk to Telegram.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASTER="$SCRIPT_DIR/../master/tg_master.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# Any network call from the local path is a failure.
mkdir -p "$TMP_ROOT/bin"
cat > "$TMP_ROOT/bin/curl" <<STUB
#!/bin/sh
echo "\$*" >> "$TMP_ROOT/curl_calls"
exit 1
STUB
chmod +x "$TMP_ROOT/bin/curl"

cat > "$TMP_ROOT/master.conf" <<CONFIG
MASTER_VERSION="4.4.0"
TG_TOKEN="test-token"
DB_FILE="$TMP_ROOT/sentinel.db"
MASTER_DIR="$TMP_ROOT"
CONFIG

# Schema as the master installer creates it (install/master_setup.sh).
sed -n '/^CREATE TABLE IF NOT EXISTS nodes (/,/^);/p' "$SCRIPT_DIR/../install/master_setup.sh" \
    | sqlite3 "$TMP_ROOT/sentinel.db"

run_master() {
    PATH="$TMP_ROOT/bin:$PATH" IP_SENTINEL_MASTER_CONF="$TMP_ROOT/master.conf" bash "$MASTER" "$@"
}
query() {
    sqlite3 "$TMP_ROOT/sentinel.db" "$1"
}
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# 1. Usage error without payload or chat id.
if run_master register >/dev/null 2>&1; then fail "missing arguments accepted"; fi
if run_master register '#REGISTER#|JP|n1|198.51.100.10|1243|n1|false' >/dev/null 2>&1; then
    fail "missing chat id accepted"
fi

# 2. A valid payload is stored.
run_master register '#REGISTER#|JP|ty9-ABCD|198.51.100.10|1243|ty9|false' 12345 >/dev/null \
    || fail "valid payload rejected"
[ "$(query "SELECT chat_id, node_name, agent_ip, agent_port, region, node_alias, enable_ota FROM nodes;")" \
    == "12345|ty9-ABCD|198.51.100.10|1243|JP|ty9|false" ] || fail "stored row mismatch"

# 3. Re-registering the same node updates it in place.
run_master register '#REGISTER#|JP|ty9-ABCD|198.51.100.20|1243|ty9|true' 12345 >/dev/null \
    || fail "update rejected"
[ "$(query "SELECT COUNT(*), agent_ip, enable_ota FROM nodes;")" == "1|198.51.100.20|true" ] \
    || fail "upsert did not update in place"

# 4. Private addresses are refused, also when hidden in a multi-address string.
if run_master register '#REGISTER#|JP|bad-1|10.0.0.1|1243|bad|false' 12345 >/dev/null; then
    fail "private address accepted"
fi
if run_master register '#REGISTER#|JP|bad-2|198.51.100.30_192.168.1.1|1243|bad|false' 12345 >/dev/null; then
    fail "private address in a multi-address string accepted"
fi
[ "$(query "SELECT COUNT(*) FROM nodes WHERE node_name LIKE 'bad-%';")" == "0" ] \
    || fail "rejected payload was stored"

# 5. Nothing went to Telegram.
[ ! -s "$TMP_ROOT/curl_calls" ] || fail "local registration called curl: $(cat "$TMP_ROOT/curl_calls")"

echo "master local registration tests passed!"
