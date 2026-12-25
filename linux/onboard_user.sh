#!/usr/bin/env bash
# onboard_user.sh - create a local Linux user with groups, home and share folders.
#
# Usage:
#   onboard_user.sh --username NAME [--full-name "First Last"] [--groups g1,g2]
#                   [--shell /bin/bash] [--share-root /srv/shares]
#                   [--create-groups] [--password-file FILE] [--dry-run]
#   onboard_user.sh --csv users.csv [same options]
#
# CSV columns (header required): username,full_name,groups
#   groups inside the CSV are separated by ';'
#
# What it does for each user:
#   1. validates the username (lowercase, starts with a letter, max 32 chars)
#   2. useradd -m with comment and shell, adds supplementary groups
#   3. generates a random 20-char password, sets it and forces change at first login
#   4. creates <share-root>/<user> owned by the user, mode 0700 (ACL style: owner only)
#   5. writes "user,password" to --password-file (mode 0600) or prints it once
#
# --dry-run prints every command instead of running it (no root required).
# Exit codes: 0 = success, 1 = one or more users failed, 3 = usage error

set -uo pipefail

USERNAME=""
FULL_NAME=""
GROUPS_CSV=""
USER_SHELL="/bin/bash"
SHARE_ROOT="/srv/shares"
CREATE_GROUPS=0
PASSWORD_FILE=""
DRY_RUN=0
CSV_FILE=""
FAILED=0

usage() {
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 3
}

log() { echo "[$(date +%H:%M:%S)] $*" >&2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --username) [[ $# -ge 2 ]] || die "--username needs a value"; USERNAME="$2"; shift 2 ;;
        --full-name) [[ $# -ge 2 ]] || die "--full-name needs a value"; FULL_NAME="$2"; shift 2 ;;
        --groups) [[ $# -ge 2 ]] || die "--groups needs a value"; GROUPS_CSV="$2"; shift 2 ;;
        --shell) [[ $# -ge 2 ]] || die "--shell needs a value"; USER_SHELL="$2"; shift 2 ;;
        --share-root) [[ $# -ge 2 ]] || die "--share-root needs a value"; SHARE_ROOT="$2"; shift 2 ;;
        --create-groups) CREATE_GROUPS=1; shift ;;
        --password-file) [[ $# -ge 2 ]] || die "--password-file needs a value"; PASSWORD_FILE="$2"; shift 2 ;;
        --csv) [[ $# -ge 2 ]] || die "--csv needs a value"; CSV_FILE="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

if [[ -z "$USERNAME" && -z "$CSV_FILE" ]]; then
    die "either --username or --csv is required"
fi
if [[ -n "$USERNAME" && -n "$CSV_FILE" ]]; then
    die "use --username or --csv, not both"
fi
if (( DRY_RUN == 0 )) && [[ "$(id -u)" -ne 0 ]]; then
    die "must run as root (or use --dry-run)"
fi

# run CMD... : execute, or just print it in dry-run mode
run() {
    if (( DRY_RUN == 1 )); then
        printf '[dry-run]'
        printf ' %q' "$@"
        printf '\n'
        return 0
    fi
    "$@"
}

valid_username() {
    [[ "$1" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]
}

# 20 chars from a mixed alphabet; retried until it has upper, lower, digit and symbol.
generate_password() {
    local pw
    while :; do
        pw=$(LC_ALL=C tr -dc 'A-Za-z0-9!#%+=?@^_-' </dev/urandom 2>/dev/null | head -c 20)
        if [[ ${#pw} -eq 20 && "$pw" =~ [A-Z] && "$pw" =~ [a-z] && "$pw" =~ [0-9] && "$pw" =~ [^A-Za-z0-9] ]]; then
            printf '%s' "$pw"
            return 0
        fi
    done
}

record_password() {
    local user="$1" pw="$2"
    if (( DRY_RUN == 1 )); then
        echo "[dry-run] would record initial password for ${user} (not generated in dry-run)"
        return
    fi
    if [[ -n "$PASSWORD_FILE" ]]; then
        if [[ ! -e "$PASSWORD_FILE" ]]; then
            (umask 077 && : > "$PASSWORD_FILE")
        fi
        chmod 600 "$PASSWORD_FILE"
        printf '%s,%s\n' "$user" "$pw" >> "$PASSWORD_FILE"
        log "initial password for ${user} written to ${PASSWORD_FILE}"
    else
        echo "INITIAL PASSWORD for ${user}: ${pw}  (must be changed at first login)"
    fi
}

onboard_one() {
    local user="$1" full_name="$2" groups="$3"
    local g pw share

    if ! valid_username "$user"; then
        log "SKIP '${user}': invalid username (lowercase letters, digits, _ or -, max 32, must start with a letter)"
        return 1
    fi
    if id "$user" >/dev/null 2>&1; then
        log "SKIP '${user}': user already exists"
        return 1
    fi

    local -a useradd_args=(-m -s "$USER_SHELL")
    [[ -n "$full_name" ]] && useradd_args+=(-c "$full_name")

    if [[ -n "$groups" ]]; then
        local -a group_list
        IFS=',;' read -r -a group_list <<<"$groups"
        local valid_groups=""
        for g in "${group_list[@]}"; do
            g="${g// /}"
            [[ -z "$g" ]] && continue
            if ! getent group "$g" >/dev/null 2>&1; then
                if (( CREATE_GROUPS == 1 )); then
                    log "group '${g}' does not exist - creating it"
                    run groupadd "$g" || { log "FAIL: groupadd ${g}"; return 1; }
                else
                    log "FAIL '${user}': group '${g}' does not exist (use --create-groups)"
                    return 1
                fi
            fi
            valid_groups+="${valid_groups:+,}${g}"
        done
        [[ -n "$valid_groups" ]] && useradd_args+=(-G "$valid_groups")
    fi

    log "creating user '${user}'"
    run useradd "${useradd_args[@]}" "$user" || { log "FAIL: useradd ${user}"; return 1; }

    if (( DRY_RUN == 1 )); then
        echo "[dry-run] would generate a 20-character random password and set it via chpasswd"
        run chage -d 0 "$user"
    else
        pw=$(generate_password)
        printf '%s:%s\n' "$user" "$pw" | chpasswd || { log "FAIL: chpasswd ${user}"; return 1; }
        chage -d 0 "$user" || log "WARN: could not force password change for ${user}"
    fi

    share="${SHARE_ROOT%/}/${user}"
    run mkdir -p "$share"
    run chown "${user}:${user}" "$share"
    run chmod 0700 "$share"
    if command -v setfacl >/dev/null 2>&1; then
        # default ACL so new files stay private to the owner
        run setfacl -d -m "u::rwx,g::---,o::---" "$share"
    fi

    record_password "$user" "${pw:-}"
    log "done: ${user} (home: $(getent passwd "$user" 2>/dev/null | cut -d: -f6 || echo "/home/${user}"), share: ${share})"
    return 0
}

if [[ -n "$CSV_FILE" ]]; then
    [[ -r "$CSV_FILE" ]] || die "cannot read $CSV_FILE"
    line_no=0
    while IFS=',' read -r c_user c_name c_groups || [[ -n "${c_user:-}" ]]; do
        line_no=$((line_no + 1))
        c_user="${c_user//$'\r'/}"
        c_name="${c_name//$'\r'/}"
        c_groups="${c_groups//$'\r'/}"
        if (( line_no == 1 )); then
            [[ "$c_user" == "username" ]] || die "CSV must start with header: username,full_name,groups"
            continue
        fi
        [[ -z "$c_user" || "$c_user" == \#* ]] && continue
        onboard_one "$c_user" "$c_name" "$c_groups" || FAILED=$((FAILED + 1))
    done < "$CSV_FILE"
else
    onboard_one "$USERNAME" "$FULL_NAME" "$GROUPS_CSV" || FAILED=$((FAILED + 1))
fi

if (( FAILED > 0 )); then
    log "${FAILED} user(s) failed"
    exit 1
fi
exit 0
