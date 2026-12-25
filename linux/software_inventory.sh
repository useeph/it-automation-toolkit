#!/usr/bin/env bash
# software_inventory.sh - list installed packages (dpkg or rpm) as CSV or JSON.
#
# Usage: software_inventory.sh [--format csv|json] [--output FILE] [--manager dpkg|rpm]
#
# Columns: name, version, architecture, vendor, manager
# Exit codes: 0 = success, 3 = usage error / no supported package manager

set -euo pipefail

FORMAT="csv"
OUTPUT=""
MANAGER=""

usage() {
    sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 3
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --format) [[ $# -ge 2 ]] || die "--format needs a value"; FORMAT="$2"; shift 2 ;;
        --output) [[ $# -ge 2 ]] || die "--output needs a value"; OUTPUT="$2"; shift 2 ;;
        --manager) [[ $# -ge 2 ]] || die "--manager needs a value"; MANAGER="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

case "$FORMAT" in csv|json) ;; *) die "--format must be csv or json" ;; esac

if [[ -z "$MANAGER" ]]; then
    if command -v dpkg-query >/dev/null 2>&1; then
        MANAGER="dpkg"
    elif command -v rpm >/dev/null 2>&1; then
        MANAGER="rpm"
    else
        die "no supported package manager found (need dpkg-query or rpm)"
    fi
fi

# Emit tab-separated rows: name, version, arch, vendor
list_packages() {
    case "$MANAGER" in
        dpkg)
            dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Version}\t${Architecture}\t${Maintainer}\n' \
                | awk -F'\t' '$1 == "installed" { print $2 "\t" $3 "\t" $4 "\t" $5 }'
            ;;
        rpm)
            # gpg-pubkey pseudo packages are keys, not software
            rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\t%{VENDOR}\n' \
                | awk -F'\t' '$1 != "gpg-pubkey"'
            ;;
        *) die "unsupported manager: $MANAGER" ;;
    esac | LC_ALL=C sort -t $'\t' -k1,1
}

csv_field() {
    local s="$1"
    if [[ "$s" == *[\",]* || "$s" == *$'\n'* ]]; then
        s="\"${s//\"/\"\"}\""
    fi
    printf '%s' "$s"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

render() {
    local name version arch vendor first=1
    if [[ "$FORMAT" == "csv" ]]; then
        echo "name,version,architecture,vendor,manager"
        while IFS=$'\t' read -r name version arch vendor; do
            [[ "$vendor" == "(none)" ]] && vendor=""
            printf '%s,%s,%s,%s,%s\n' "$(csv_field "$name")" "$(csv_field "$version")" \
                "$(csv_field "$arch")" "$(csv_field "$vendor")" "$MANAGER"
        done
    else
        local host now
        host=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo unknown)
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        printf '{"host":"%s","timestamp":"%s","manager":"%s","packages":[' \
            "$(json_escape "$host")" "$now" "$MANAGER"
        while IFS=$'\t' read -r name version arch vendor; do
            [[ "$vendor" == "(none)" ]] && vendor=""
            (( first == 1 )) || printf ','
            first=0
            printf '\n  {"name":"%s","version":"%s","architecture":"%s","vendor":"%s"}' \
                "$(json_escape "$name")" "$(json_escape "$version")" \
                "$(json_escape "$arch")" "$(json_escape "$vendor")"
        done
        printf '\n]}\n'
    fi
}

if [[ -n "$OUTPUT" ]]; then
    list_packages | render > "$OUTPUT"
    echo "Wrote $(grep -c . "$OUTPUT") lines to $OUTPUT" >&2
else
    list_packages | render
fi
