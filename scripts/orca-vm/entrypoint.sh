#!/usr/bin/env bash
set -euo pipefail

DEV_USER="${ORCA_SSH_USERNAME:-dev}"
DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
if [ -z "$DEV_HOME" ] || [ ! -d "$DEV_HOME" ]; then
  echo "orca-docker-ssh-entrypoint: user '$DEV_USER' home directory not found" >&2
  exit 1
fi

install -d -m 0755 /run/sshd
install -d -m 0700 -o "$DEV_USER" -g "$DEV_USER" "$DEV_HOME/.ssh"

if [ -n "${ORCA_SSH_PUBLIC_KEY:-}" ]; then
  # NOTE: grep with a newline-only pattern matches every input line (the
  # newline is a pattern-list separator in GNU grep), so use bash patterns.
  if [[ "$ORCA_SSH_PUBLIC_KEY" == *$'\n'* || "$ORCA_SSH_PUBLIC_KEY" == *$'\r'* ]]; then
    echo "orca-docker-ssh-entrypoint: ORCA_SSH_PUBLIC_KEY must be a single line" >&2
    exit 1
  fi
  auth_keys="$DEV_HOME/.ssh/authorized_keys"
  touch "$auth_keys"
  if ! grep -qxF "$ORCA_SSH_PUBLIC_KEY" "$auth_keys"; then
    printf '%s\n' "$ORCA_SSH_PUBLIC_KEY" >> "$auth_keys"
  fi
  chown "$DEV_USER:$DEV_USER" "$auth_keys"
  chmod 0600 "$auth_keys"
fi

# The recipe pins and cleans up a single host key. Keep it across restarts.
host_key=/etc/ssh/ssh_host_ed25519_key
if [ ! -f "$host_key" ]; then
  ssh-keygen -q -t ed25519 -N '' -f "$host_key" >&2
elif [ ! -s "$host_key.pub" ]; then
  ssh-keygen -y -f "$host_key" > "$host_key.pub"
fi

/usr/sbin/sshd -t >&2
exec /usr/sbin/sshd -D -e "$@"
