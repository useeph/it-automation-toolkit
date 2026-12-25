#!/usr/bin/env bash
# capture_samples.sh - regenerate docs/samples/ from disposable Docker containers.
#
# Every sample in docs/samples is produced here, inside throwaway containers,
# never on the machine running Docker. Requires: docker (with compose).
#
# Usage: bash scripts/capture_samples.sh

set -uo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash on Windows: do not rewrite /container/paths

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/docs/samples"
mkdir -p "$OUT"

# Docker on Windows needs a native path for bind mounts
MOUNT="$ROOT"
if command -v cygpath >/dev/null 2>&1; then MOUNT="$(cygpath -w "$ROOT")"; fi

UBUNTU=ubuntu:24.04
ROCKY=rockylinux:9
PWSH=mcr.microsoft.com/powershell:7.5-ubuntu-24.04
PY=python:3.12-slim

run() { docker run --rm -v "$MOUNT:/toolkit:ro" "$@"; }
step() { echo ">> $*" >&2; }

step "shellcheck"
{
    echo "\$ shellcheck linux/*.sh linux/tests/*.sh scripts/*.sh examples/ssh-demo/*.sh"
    docker run --rm -v "$MOUNT:/mnt:ro" -w /mnt koalaman/shellcheck:v0.11.0 -x \
        linux/health_check.sh linux/software_inventory.sh linux/onboard_user.sh \
        linux/tests/container_test.sh scripts/capture_samples.sh \
        examples/ssh-demo/target-entrypoint.sh examples/ssh-demo/runner-entrypoint.sh \
        && echo "shellcheck: no findings (exit 0)"
} > "$OUT/shellcheck.txt" 2>&1

step "linux integration tests (ubuntu)"
run --hostname demo-ubuntu "$UBUNTU" bash -c \
    'apt-get update -qq >/dev/null && apt-get install -y -qq python3 >/dev/null 2>&1; bash /toolkit/linux/tests/container_test.sh' \
    > "$OUT/linux_tests_ubuntu.txt" 2>&1

step "linux integration tests (rocky)"
run --hostname demo-rocky "$ROCKY" bash /toolkit/linux/tests/container_test.sh \
    > "$OUT/linux_tests_rocky.txt" 2>&1

step "health_check.sh (ubuntu, real apt metadata)"
run --hostname demo-ubuntu "$UBUNTU" bash -c '
    apt-get update -qq >/dev/null && apt-get install -y -qq python3 >/dev/null 2>&1
    bash /toolkit/linux/health_check.sh --pretty; echo "# exit code: $?" >&2' \
    > "$OUT/linux_health_ubuntu.json" 2> "$OUT/linux_health_ubuntu.exitcode.txt"

step "health_check.sh (rocky, refreshed dnf metadata)"
run --hostname demo-rocky "$ROCKY" bash -c '
    bash /toolkit/linux/health_check.sh --refresh --pretty; echo "# exit code: $?" >&2' \
    > "$OUT/linux_health_rocky.json" 2> "$OUT/linux_health_rocky.exitcode.txt"

step "software_inventory.sh"
run --hostname demo-ubuntu "$UBUNTU" bash /toolkit/linux/software_inventory.sh --format csv \
    > "$OUT/linux_inventory_ubuntu.csv"
run --hostname demo-rocky "$ROCKY" bash /toolkit/linux/software_inventory.sh --format json \
    > "$OUT/linux_inventory_rocky.json"

step "onboard_user.sh"
run --hostname demo-ubuntu "$UBUNTU" bash -c '
    cd /toolkit
    echo "\$ linux/onboard_user.sh --username jdoe --full-name \"Jane Doe\" --groups devs,support --create-groups --dry-run"
    bash linux/onboard_user.sh --username jdoe --full-name "Jane Doe" --groups devs,support --create-groups --dry-run 2>&1
    echo "# exit code: $?"
    echo
    echo "\$ linux/onboard_user.sh --csv examples/new_users.csv --create-groups --password-file /root/creds.csv"
    bash linux/onboard_user.sh --csv examples/new_users.csv --create-groups --password-file /root/creds.csv 2>&1
    echo "# exit code: $?"
    echo
    echo "\$ id jdoe; id asmith; stat -c \"%A %U %n\" /srv/shares/*; stat -c \"%a %n\" /root/creds.csv"
    id jdoe; id asmith; stat -c "%A %U %n" /srv/shares/*; stat -c "%a %n" /root/creds.csv
    echo "\$ chage -l jdoe | head -2"
    chage -l jdoe | head -2
    echo "(the generated passwords stay in /root/creds.csv inside the container and are discarded with it)"
' > "$OUT/linux_onboard_ubuntu.txt" 2>&1

step "Pester + PSScriptAnalyzer (pwsh on Linux)"
# The $ below belongs to PowerShell, not bash.
# shellcheck disable=SC2016
run -e NO_COLOR=1 -w /toolkit "$PWSH" pwsh -NoProfile -Command \
    '$PSStyle.OutputRendering = "PlainText"; ./windows/tests/Invoke-Tests.ps1' \
    > "$OUT/pester_pwsh_linux.txt" 2>&1

step "pytest"
run -w /toolkit/python "$PY" bash -c '
    pip install -q --root-user-action=ignore --disable-pip-version-check -r requirements-dev.txt >/dev/null 2>&1
    cp -r /toolkit/python /tmp/py && cd /tmp/py
    python -m pytest -v -p no:cacheprovider --cov=healthcheck --cov-report=term tests' \
    > "$OUT/pytest.txt" 2>&1

step "healthcheck.py --local (inside a container)"
# No bind mount here: --local auto-discovers mounts, and a bind-mounted host folder would
# leak the Docker host's own disk usage into the sample. The script is piped in on stdin.
docker run --rm -i --hostname demo-python "$PY" bash -c '
    cat > /tmp/healthcheck.py
    python /tmp/healthcheck.py --local --quiet -o /tmp/r.json; echo "# exit code: $?" >&2; cat /tmp/r.json' \
    < "$ROOT/python/healthcheck.py" \
    > "$OUT/python_local_report.json" 2> "$OUT/python_local_report.log.txt"

step "healthcheck.py over SSH (docker compose demo)"
COMPOSE="$MOUNT/examples/ssh-demo/docker-compose.yml"
rm -rf "$ROOT/examples/ssh-demo/out"
docker compose -f "$COMPOSE" build >/dev/null 2>&1
# keep only the containers' own output (no build noise)
docker compose -f "$COMPOSE" up --abort-on-container-exit --exit-code-from runner 2>&1 \
    | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' \
    | grep -E '^(runner|ubuntu-target|rocky-target)-1' > "$OUT/ssh_demo_compose.log"
echo "# runner exit code: ${PIPESTATUS[0]}" >> "$OUT/ssh_demo_compose.log"
cp "$ROOT/examples/ssh-demo/out/report.json" "$OUT/python_ssh_demo_report.json"
docker compose -f "$COMPOSE" down -v >/dev/null 2>&1

step "n8n: import the workflow and test the Code node"
{
    echo "\$ n8n import:workflow --input=n8n/health_check_workflow.json"
    docker run --rm -v "$MOUNT:/toolkit:ro" --entrypoint sh n8nio/n8n:latest -c '
        echo "n8n $(n8n --version)"
        n8n import:workflow --input=/toolkit/n8n/health_check_workflow.json 2>&1 | grep -i "import"
        n8n export:workflow --all --output=/tmp/out.json >/dev/null 2>&1
        node -e "for (const w of require(\"/tmp/out.json\")) console.log(\"imported:\", w.name, \"-\", w.nodes.length, \"nodes\")"'
    echo
    echo "\$ node n8n/test_parse_node.js"
    docker run --rm -v "$MOUNT:/toolkit:ro" --entrypoint node n8nio/n8n:latest /toolkit/n8n/test_parse_node.js
} > "$OUT/n8n_validation.txt" 2>&1

echo "Samples written to $OUT" >&2
