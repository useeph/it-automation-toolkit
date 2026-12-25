#!/usr/bin/env bash
# container_test.sh - integration tests for the linux/ scripts.
#
# DESTRUCTIVE: creates users and groups. Only run inside a disposable container:
#   docker run --rm -v "$PWD:/toolkit:ro" ubuntu:24.04 bash /toolkit/linux/tests/container_test.sh
#   docker run --rm -v "$PWD:/toolkit:ro" rockylinux:9 bash /toolkit/linux/tests/container_test.sh

set -uo pipefail

if [[ ! -f /.dockerenv && "${ALLOW_DESTRUCTIVE_TESTS:-0}" != "1" ]]; then
    echo "Refusing to run outside a container (set ALLOW_DESTRUCTIVE_TESTS=1 to override)." >&2
    exit 3
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
WORK=$(mktemp -d)

ok()   { PASS=$((PASS + 1)); echo "ok   - $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL - $*"; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else fail "$desc"; fi; }

json_valid() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1"; }

# shellcheck disable=SC1091
echo "# environment: $(. /etc/os-release && echo "$PRETTY_NAME")"

# --------------------------------------------------------- onboard_user.sh ---
out=$(bash "$DIR/onboard_user.sh" --username dryrunner --groups devs --create-groups --dry-run 2>&1)
check "dry-run exits 0" test $? -eq 0
check "dry-run prints useradd" grep -q '\[dry-run\] useradd' <<<"$out"
check "dry-run does not create the user" bash -c '! id dryrunner >/dev/null 2>&1'
check "dry-run does not create the group" bash -c '! getent group devs >/dev/null'

bash "$DIR/onboard_user.sh" --username 'Bad User' --dry-run >/dev/null 2>&1
check "invalid username rejected (exit 1)" test $? -eq 1

bash "$DIR/onboard_user.sh" --username alice --groups nosuchgroup >/dev/null 2>&1
check "missing group without --create-groups fails" test $? -eq 1

bash "$DIR/onboard_user.sh" --username alice --full-name "Alice Example" --groups devs,support \
    --create-groups --share-root "$WORK/shares" --password-file "$WORK/creds.csv" 2>"$WORK/alice.log"
check "real onboarding exits 0" test $? -eq 0
check "user alice exists" bash -c "id alice >/dev/null"
check "alice in group devs" bash -c 'id -nG alice | grep -qw devs'
check "alice in group support" bash -c 'id -nG alice | grep -qw support'
check "alice home exists" test -d /home/alice
check "share folder owned by alice" bash -c "[[ \$(stat -c %U '$WORK/shares/alice') == alice ]]"
check "share folder mode 700" bash -c "[[ \$(stat -c %a '$WORK/shares/alice') == 700 ]]"
check "password file mode 600" bash -c "[[ \$(stat -c %a '$WORK/creds.csv') == 600 ]]"
check "password is 20 chars" bash -c "[[ \$(cut -d, -f2 '$WORK/creds.csv' | tr -d '\n' | wc -c) -eq 20 ]]"
check "password change forced at first login" bash -c "chage -l alice | grep -qi 'must be changed'"

bash "$DIR/onboard_user.sh" --username alice --share-root "$WORK/shares" >/dev/null 2>&1
check "existing user is skipped with exit 1" test $? -eq 1

cat > "$WORK/users.csv" <<'CSV'
username,full_name,groups
bob,Bob Builder,devs
carol,Carol Jones,devs;support
# comment lines are ignored
INVALID,Not Valid,devs
CSV
bash "$DIR/onboard_user.sh" --csv "$WORK/users.csv" --share-root "$WORK/shares" \
    --password-file "$WORK/creds.csv" >/dev/null 2>&1
check "CSV mode exits 1 because one row is invalid" test $? -eq 1
check "CSV created bob" bash -c "id bob >/dev/null"
check "CSV created carol in support" bash -c 'id -nG carol | grep -qw support'
check "credential file has 3 entries" bash -c "[[ \$(wc -l < '$WORK/creds.csv') -eq 3 ]]"

# ---------------------------------------------------- software_inventory.sh ---
bash "$DIR/software_inventory.sh" --format csv --output "$WORK/inv.csv" 2>/dev/null
check "inventory csv exits 0" test $? -eq 0
check "inventory csv header" bash -c "head -1 '$WORK/inv.csv' | grep -qx 'name,version,architecture,vendor,manager'"
check "inventory csv lists bash" grep -q '^bash,' "$WORK/inv.csv"
bash "$DIR/software_inventory.sh" --format json > "$WORK/inv.json"
check "inventory json is valid" json_valid "$WORK/inv.json"
check "inventory json lists bash" python3 -c "import json,sys; d=json.load(open('$WORK/inv.json')); sys.exit(0 if any(p['name']=='bash' for p in d['packages']) else 1)"
bash "$DIR/software_inventory.sh" --format xml >/dev/null 2>&1
check "invalid format exits 3" test $? -eq 3

# ---------------------------------------------------------- health_check.sh ---
bash "$DIR/health_check.sh" --no-updates > "$WORK/h1.json"
rc=$?
check "health json is valid" json_valid "$WORK/h1.json"
check "health exit code in 0..2" test "$rc" -le 2
check "health exit_code field matches exit status" python3 -c "import json,sys; sys.exit(0 if json.load(open('$WORK/h1.json'))['exit_code']==$rc else 1)"
check "health has a disk check" grep -q '"name":"disk:' "$WORK/h1.json"

bash "$DIR/health_check.sh" --no-updates --warn 0 --crit 1 >/dev/null
check "crit threshold 1% forces exit 2" test $? -eq 2

bash "$DIR/health_check.sh" --no-updates --warn 0 --crit 100 >/dev/null
rc=$?
check "warn threshold 0% forces exit >= 1" test "$rc" -ge 1

mkdir -p /var/run && touch /var/run/reboot-required
bash "$DIR/health_check.sh" --no-updates > "$WORK/h2.json"
check "reboot flag detected" grep -q '"reboot_required":true' "$WORK/h2.json"
rm -f /var/run/reboot-required

bash "$DIR/health_check.sh" --warn 95 --crit 90 >/dev/null 2>&1
check "warn >= crit is a usage error (exit 3)" test $? -eq 3

echo
echo "# passed: $PASS  failed: $FAIL"
rm -rf "$WORK"
[[ $FAIL -eq 0 ]]
