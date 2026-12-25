#!/usr/bin/env bash
# Generate a throwaway key pair, wait for the targets, pin their host keys, run healthcheck.py.
set -uo pipefail
if [[ ! -f /keys/id_ed25519 ]]; then
    ssh-keygen -q -t ed25519 -N '' -C healthcheck-demo -f /keys/id_ed25519
fi
mkdir -p ~/.ssh
for host in ubuntu-target rocky-target; do
    for _ in $(seq 1 60); do
        if ssh-keyscan -T 2 "$host" 2>/dev/null >> ~/.ssh/known_hosts && grep -q "^$host " ~/.ssh/known_hosts; then
            break
        fi
        sleep 1
    done
done
exec python /app/healthcheck.py "$@"
