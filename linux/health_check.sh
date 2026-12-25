#!/usr/bin/env bash
# health_check.sh - Linux host health check with JSON output.
#
# Checks:
#   * disk usage per local filesystem against warn/crit thresholds (df)
#   * pending package updates (apt or dnf/yum), security updates counted separately
#   * reboot-required flag (/var/run/reboot-required or needs-restarting -r)
#
# Exit codes:
#   0 = all checks OK
#   1 = at least one WARNING
#   2 = at least one CRITICAL
#   3 = script/usage error
#
# Usage: health_check.sh [--warn PCT] [--crit PCT] [--updates-warn N]
#                        [--security-crit] [--no-updates] [--refresh]
#                        [--output FILE] [--pretty]

set -uo pipefail

SCRIPT_VERSION="1.0.0"
WARN_PCT=80
CRIT_PCT=90
UPDATES_WARN=1
SECURITY_CRIT=0
CHECK_UPDATES=1
REFRESH=0
OUTPUT=""
PRETTY=0

usage() {
    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 3
}

is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --warn) [[ $# -ge 2 ]] || die "--warn needs a value"; WARN_PCT="$2"; shift 2 ;;
        --crit) [[ $# -ge 2 ]] || die "--crit needs a value"; CRIT_PCT="$2"; shift 2 ;;
        --updates-warn) [[ $# -ge 2 ]] || die "--updates-warn needs a value"; UPDATES_WARN="$2"; shift 2 ;;
        --security-crit) SECURITY_CRIT=1; shift ;;
        --no-updates) CHECK_UPDATES=0; shift ;;
        --refresh) REFRESH=1; shift ;;
        --output) [[ $# -ge 2 ]] || die "--output needs a value"; OUTPUT="$2"; shift 2 ;;
        --pretty) PRETTY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --version) echo "$SCRIPT_VERSION"; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

is_int "$WARN_PCT" || die "--warn must be an integer"
is_int "$CRIT_PCT" || die "--crit must be an integer"
is_int "$UPDATES_WARN" || die "--updates-warn must be an integer"
(( WARN_PCT < CRIT_PCT )) || die "--warn ($WARN_PCT) must be lower than --crit ($CRIT_PCT)"
(( CRIT_PCT <= 100 )) || die "--crit must be <= 100"

# ---------------------------------------------------------------- helpers ---

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

CHECKS=()
WORST=0   # 0 ok, 1 warn, 2 crit

severity_rank() {
    case "$1" in
        ok) echo 0 ;;
        unknown) echo 0 ;;
        warning) echo 1 ;;
        critical) echo 2 ;;
        *) echo 0 ;;
    esac
}

# add_check NAME STATUS MESSAGE EXTRA_JSON_FIELDS
add_check() {
    local name="$1" status="$2" message="$3" extra="${4:-}"
    local rank
    rank=$(severity_rank "$status")
    (( rank > WORST )) && WORST=$rank
    local obj
    obj=$(printf '{"name":"%s","status":"%s","message":"%s"' \
        "$(json_escape "$name")" "$status" "$(json_escape "$message")")
    [[ -n "$extra" ]] && obj+=",$extra"
    obj+="}"
    CHECKS+=("$obj")
}

# ------------------------------------------------------------------ disks ---

check_disks() {
    local fs blocks _used avail pct mount status
    local found=0
    # -P: POSIX output (one line per fs), -l: local only, -k: 1K blocks
    while read -r fs blocks _used avail pct mount; do
        [[ "$fs" == "Filesystem" ]] && continue
        pct="${pct%\%}"
        is_int "$pct" || continue
        # skip bind-mounted files (e.g. /etc/hosts inside containers)
        [[ -d "$mount" ]] || continue
        found=1
        if (( pct >= CRIT_PCT )); then
            status="critical"
        elif (( pct >= WARN_PCT )); then
            status="warning"
        else
            status="ok"
        fi
        add_check "disk:${mount}" "$status" \
            "${mount} is ${pct}% used (warn ${WARN_PCT}%, crit ${CRIT_PCT}%)" \
            "$(printf '"mount":"%s","filesystem":"%s","used_pct":%d,"size_kb":%d,"avail_kb":%d' \
                "$(json_escape "$mount")" "$(json_escape "$fs")" "$pct" "$blocks" "$avail")"
    done < <(df -P -l -k -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null; \
             df -P -k / 2>/dev/null | tail -n +2 | grep '^overlay ' || true)
    if (( found == 0 )); then
        add_check "disk" "unknown" "no local filesystems reported by df"
    fi
}

# ---------------------------------------------------------------- updates ---

PKG_MANAGER="none"

detect_pkg_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MANAGER="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MANAGER="yum"
    fi
}

check_updates() {
    local total=0 security=0 status="ok" msg out rc
    case "$PKG_MANAGER" in
        apt)
            if (( REFRESH == 1 )); then
                apt-get update -qq >/dev/null 2>&1 || true
            fi
            # Simulated upgrade: no root needed, nothing is changed.
            out=$(LC_ALL=C apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null) || {
                add_check "updates" "unknown" "apt-get simulation failed" '"manager":"apt"'
                return
            }
            total=$(grep -c '^Inst ' <<<"$out" || true)
            security=$(grep '^Inst ' <<<"$out" | grep -ci 'securi' || true)
            ;;
        dnf|yum)
            local refresh_flag="-C"
            (( REFRESH == 1 )) && refresh_flag="--refresh"
            out=$(LC_ALL=C "$PKG_MANAGER" -q "$refresh_flag" check-update 2>/dev/null)
            rc=$?
            if (( rc == 1 )); then
                add_check "updates" "unknown" "$PKG_MANAGER check-update failed (metadata cache empty? try --refresh)" \
                    "\"manager\":\"$PKG_MANAGER\""
                return
            fi
            # rc 100 = updates available; count package lines (name.arch version repo)
            total=$(grep -cE '^[[:alnum:]_.+-]+\.[[:alnum:]_]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+' <<<"$out" || true)
            # same listing restricted to packages that fix a security advisory (cache already fresh)
            out=$(LC_ALL=C "$PKG_MANAGER" -q -C check-update --security 2>/dev/null || true)
            security=$(grep -cE '^[[:alnum:]_.+-]+\.[[:alnum:]_]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+' <<<"$out" || true)
            ;;
        *)
            add_check "updates" "unknown" "no supported package manager (apt/dnf/yum) found" '"manager":"none"'
            return
            ;;
    esac
    total=${total:-0}
    security=${security:-0}
    if (( SECURITY_CRIT == 1 && security > 0 )); then
        status="critical"
    elif (( UPDATES_WARN > 0 && total >= UPDATES_WARN )); then
        status="warning"
    fi
    msg="${total} pending update(s), ${security} security"
    add_check "updates" "$status" "$msg" \
        "$(printf '"manager":"%s","pending":%d,"security":%d' "$PKG_MANAGER" "$total" "$security")"
}

# ----------------------------------------------------------------- reboot ---

check_reboot() {
    local required="false" source="none" status="ok" msg="no reboot required"
    if [[ -f /var/run/reboot-required ]]; then
        required="true"
        source="/var/run/reboot-required"
    elif [[ "$PKG_MANAGER" == "apt" ]]; then
        # Debian/Ubuntu: update-notifier/unattended-upgrades create the flag when needed
        source="/var/run/reboot-required (absent)"
    elif command -v needs-restarting >/dev/null 2>&1; then
        if ! needs-restarting -r >/dev/null 2>&1; then
            # needs-restarting -r exits 1 when a reboot is needed
            required="true"
        fi
        source="needs-restarting"
    else
        add_check "reboot" "unknown" "cannot determine reboot state (no flag file, needs-restarting not installed)" \
            '"reboot_required":null'
        return
    fi
    if [[ "$required" == "true" ]]; then
        status="warning"
        msg="reboot required (source: ${source})"
    fi
    add_check "reboot" "$status" "$msg" \
        "$(printf '"reboot_required":%s,"source":"%s"' "$required" "$(json_escape "$source")")"
}

# ------------------------------------------------------------------- main ---

detect_pkg_manager
check_disks
if (( CHECK_UPDATES == 1 )); then
    check_updates
fi
check_reboot

case "$WORST" in
    0) OVERALL="ok" ;;
    1) OVERALL="warning" ;;
    *) OVERALL="critical" ;;
esac

HOST=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo unknown)
OS_NAME="unknown"
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    OS_NAME=$(. /etc/os-release && echo "${PRETTY_NAME:-${NAME:-unknown}}")
fi
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)

joined=""
for c in "${CHECKS[@]}"; do
    if [[ -z "$joined" ]]; then joined="$c"; else joined+=",$c"; fi
done

JSON=$(printf '{"tool":"health_check.sh","version":"%s","host":"%s","os":"%s","timestamp":"%s","status":"%s","exit_code":%d,"thresholds":{"warn_pct":%d,"crit_pct":%d},"checks":[%s]}' \
    "$SCRIPT_VERSION" "$(json_escape "$HOST")" "$(json_escape "$OS_NAME")" "$NOW" "$OVERALL" "$WORST" \
    "$WARN_PCT" "$CRIT_PCT" "$joined")

if (( PRETTY == 1 )) && command -v python3 >/dev/null 2>&1; then
    JSON=$(python3 -m json.tool <<<"$JSON")
fi

if [[ -n "$OUTPUT" ]]; then
    printf '%s\n' "$JSON" > "$OUTPUT" || die "cannot write $OUTPUT"
fi
printf '%s\n' "$JSON"

exit "$WORST"
