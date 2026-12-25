#!/usr/bin/env bash
# Install the demo public key for user "ops" and start sshd in the foreground.
set -euo pipefail
for _ in $(seq 1 60); do
    [[ -f /keys/id_ed25519.pub ]] && break
    sleep 1
done
install -d -m 700 -o ops -g ops /home/ops/.ssh
install -m 600 -o ops -g ops /keys/id_ed25519.pub /home/ops/.ssh/authorized_keys
ssh-keygen -A >/dev/null
exec /usr/sbin/sshd -D -e
