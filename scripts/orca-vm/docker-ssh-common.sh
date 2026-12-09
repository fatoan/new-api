#!/usr/bin/env bash
# Shared helpers for Orca local Docker + SSH per-workspace lifecycle scripts.
# Sourced by docker-ssh-*.sh; never prints progress to stdout.

set -euo pipefail

ORCA_VM_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORCA_VM_REPO_ROOT="$(cd "$ORCA_VM_SCRIPT_DIR/../.." && pwd)"
ORCA_VM_LOCAL_DIR="${ORCA_DOCKER_SSH_LOCAL_DIR:-$ORCA_VM_SCRIPT_DIR/.local}"
ORCA_VM_INSTANCES_DIR="$ORCA_VM_LOCAL_DIR/instances"
ORCA_VM_STATE_FILE="${ORCA_DOCKER_SSH_STATE_FILE:-$ORCA_VM_SCRIPT_DIR/docker-ssh-state.json}"
ORCA_VM_IDENTITY_FILE="${ORCA_DOCKER_SSH_KEY_FILE:-$ORCA_VM_LOCAL_DIR/id_ed25519}"
ORCA_VM_KNOWN_HOSTS="${ORCA_DOCKER_SSH_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}"
ORCA_VM_KNOWN_HOSTS_LOCK="${ORCA_DOCKER_SSH_KNOWN_HOSTS_LOCK:-${TMPDIR:-/tmp}/orca-docker-ssh-known-hosts-$(id -u).lock}"

ORCA_VM_PROVIDER="docker-ssh"
ORCA_VM_REPO_NAME="new-api"
ORCA_VM_ENTRYPOINT="/usr/local/bin/orca-docker-ssh-entrypoint"

# Magpie gateway runtime injection (never baked into images). The gateway key
# only ever exists inside the running container's writable layer at these
# paths; containers are never committed after injection. The path overrides
# exist for tests; production uses the fixed container paths.
ORCA_VM_MAGPIE_KEY_PATH="${ORCA_DOCKER_SSH_MAGPIE_KEY_PATH:-/home/dev/.config/orca/magpie-gateway-key}"
ORCA_VM_MAGPIE_KEY_HELPER="${ORCA_DOCKER_SSH_MAGPIE_KEY_HELPER:-/home/dev/.local/bin/orca-magpie-key-helper}"
ORCA_VM_MAGPIE_CALLER_KEYS="${ORCA_DOCKER_SSH_MAGPIE_CALLER_KEYS:-$HOME/.config/magpie/caller-keys.json}"

log_info() {
  printf '[orca-docker-ssh] %s\n' "$*" >&2
}

log_err() {
  printf '[orca-docker-ssh] ERROR: %s\n' "$*" >&2
}

require_cmds() {
  local missing=()
  local cmd
  for cmd in "$@"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    log_err "Missing required host command(s): ${missing[*]}"
    return 1
  fi
}

json_value() {
  local key="$1"
  if [ ! -f "$ORCA_VM_STATE_FILE" ]; then
    return 0
  fi
  jq -er --arg k "$key" 'if (.[$k] // null) == null then "" else (.[$k] | tostring) end' "$ORCA_VM_STATE_FILE" 2>/dev/null || true
}

env_value() {
  local env_name="$1"
  local state_key="$2"
  local fallback="${3:-}"
  local val="${!env_name:-}"
  if [ -n "$val" ]; then
    printf '%s' "$val"
    return 0
  fi
  val="$(json_value "$state_key")"
  if [ -n "$val" ]; then
    printf '%s' "$val"
    return 0
  fi
  printf '%s' "$fallback"
}

state_merge() {
  local patch_json="$1"
  local state_dir tmp_file
  state_dir="$(dirname "$ORCA_VM_STATE_FILE")"
  mkdir -p "$state_dir"
  tmp_file="$(mktemp "$state_dir/.docker-ssh-state.XXXXXX")"
  chmod 0600 "$tmp_file"
  if [ -f "$ORCA_VM_STATE_FILE" ]; then
    jq --argjson patch "$patch_json" '. * $patch' "$ORCA_VM_STATE_FILE" > "$tmp_file"
  else
    jq -n --argjson patch "$patch_json" '$patch' > "$tmp_file"
  fi
  mv -f "$tmp_file" "$ORCA_VM_STATE_FILE"
}

default_repo_url() {
  local url=""
  url="$(git -C "$ORCA_VM_REPO_ROOT" remote get-url origin 2>/dev/null || true)"
  if [ -n "$url" ]; then
    printf '%s' "$url"
  else
    printf '%s' "https://github.com/fatoan/new-api.git"
  fi
}

sanitize_name() {
  local raw="$1"
  printf '%s' "$raw" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//'
}

short_sha256() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest()[:8], end="")' "$1"
}

full_sha256() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest(), end="")' "$1"
}

build_container_name() {
  local recipe_id="$1"
  local instance_id="$2"
  local clean_recipe clean_instance suffix prefix max_instance_len
  clean_recipe="$(sanitize_name "$recipe_id")"
  [ -n "$clean_recipe" ] || clean_recipe="docker-ssh"
  clean_instance="$(sanitize_name "$instance_id")"
  suffix="$(short_sha256 "$instance_id")"
  prefix="orca-${clean_recipe}-"
  max_instance_len=$((63 - ${#prefix} - 9))
  if [ "$max_instance_len" -lt 4 ]; then
    prefix="orca-"
    max_instance_len=$((63 - ${#prefix} - 9))
  fi
  if [ -z "$clean_instance" ]; then
    printf '%s%s' "$prefix" "$suffix"
    return 0
  fi
  if [ "${#clean_instance}" -gt "$max_instance_len" ]; then
    clean_instance="${clean_instance:0:$max_instance_len}"
    clean_instance="${clean_instance%-}"
  fi
  printf '%s%s-%s' "$prefix" "$clean_instance" "$suffix"
}

instance_record_path() {
  local instance_id="$1"
  printf '%s/%s.json' "$ORCA_VM_INSTANCES_DIR" "$(full_sha256 "$instance_id")"
}

write_instance_record() {
  local instance_id="$1"
  local record_json="$2"
  local path tmp_file
  install -d -m 0700 "$ORCA_VM_LOCAL_DIR" "$ORCA_VM_INSTANCES_DIR"
  path="$(instance_record_path "$instance_id")"
  tmp_file="$(mktemp "$ORCA_VM_INSTANCES_DIR/.record.XXXXXX")"
  chmod 0600 "$tmp_file"
  printf '%s\n' "$record_json" > "$tmp_file"
  mv -f "$tmp_file" "$path"
}

read_instance_record_field() {
  local instance_id="$1"
  local jq_expr="$2"
  local path
  path="$(instance_record_path "$instance_id")"
  if [ ! -f "$path" ]; then
    return 0
  fi
  jq -er "$jq_expr // empty" "$path" 2>/dev/null || true
}

delete_instance_record() {
  local instance_id="$1"
  if [ -z "$instance_id" ]; then
    return 0
  fi
  rm -f "$(instance_record_path "$instance_id")"
}

docker_container_exists() {
  local ref="$1"
  [ -n "$ref" ] && docker inspect --type container "$ref" >/dev/null 2>&1
}

verify_managed_container() {
  local ref="$1"
  local expected_role="${2:-}"
  local labels_json managed provider repo role

  if ! labels_json="$(docker inspect --type container --format '{{json .Config.Labels}}' "$ref" 2>/dev/null)"; then
    log_err "Container '$ref' does not exist."
    return 1
  fi

  managed="$(printf '%s' "$labels_json" | jq -r '.["orca.managed"] // ""')"
  provider="$(printf '%s' "$labels_json" | jq -r '.["orca.provider"] // ""')"
  repo="$(printf '%s' "$labels_json" | jq -r '.["orca.repo"] // ""')"
  role="$(printf '%s' "$labels_json" | jq -r '.["orca.role"] // ""')"

  if [ "$managed" != "true" ] || [ "$provider" != "$ORCA_VM_PROVIDER" ] || [ "$repo" != "$ORCA_VM_REPO_NAME" ]; then
    log_err "Refusing to operate on container '$ref': missing required Orca docker-ssh ownership labels."
    return 1
  fi
  if [ -n "$expected_role" ] && [ "$role" != "$expected_role" ]; then
    log_err "Refusing to operate on container '$ref': expected role '$expected_role', found '$role'."
    return 1
  fi
}

find_managed_container_by_instance() {
  local instance_id="$1"
  [ -n "$instance_id" ] || return 0
  docker ps -aq --no-trunc \
    --filter "label=orca.managed=true" \
    --filter "label=orca.provider=${ORCA_VM_PROVIDER}" \
    --filter "label=orca.repo=${ORCA_VM_REPO_NAME}" \
    --filter "label=orca.role=workspace" \
    --filter "label=orca.instance-id=${instance_id}" \
    | head -n 1
}

verify_image_entrypoint() {
  local image_ref="$1"
  local ep
  if ! ep="$(docker image inspect "$image_ref" --format '{{json .Config.Entrypoint}}' 2>/dev/null)"; then
    log_err "Docker image '$image_ref' not found locally."
    return 1
  fi
  local expected
  expected="$(jq -cn --arg p "$ORCA_VM_ENTRYPOINT" '[$p]')"
  if [ "$ep" != "$expected" ]; then
    log_err "Docker image '$image_ref' has unexpected Entrypoint: $ep (expected $expected)."
    return 1
  fi
}

verify_container_env_clean() {
  local ref="$1"
  local allow_pubkey="${2:-false}"
  local env_json key
  env_json="$(docker inspect --type container --format '{{json .Config.Env}}' "$ref")"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    key="${entry%%=*}"
    case "$key" in
      GH_TOKEN|GITHUB_TOKEN|ANTHROPIC_API_KEY)
        log_err "Container '$ref' has forbidden secret environment variable '$key' in Config.Env."
        return 1
        ;;
      ORCA_SSH_PUBLIC_KEY)
        if [ "$allow_pubkey" != "true" ]; then
          log_err "Container '$ref' unexpectedly has ORCA_SSH_PUBLIC_KEY in Config.Env."
          return 1
        fi
        ;;
    esac
  done < <(printf '%s' "$env_json" | jq -r '.[]? // empty')
}

get_container_published_ssh_port() {
  local cid="$1"
  local mapping port
  mapping="$(docker port "$cid" 22/tcp 2>/dev/null | grep -E '^127\.0\.0\.1:[0-9]+$' | head -n 1 || true)"
  if [ -z "$mapping" ]; then
    log_err "Could not determine published 127.0.0.1 SSH port for container '$cid'."
    return 1
  fi
  port="${mapping#127.0.0.1:}"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    log_err "Invalid published SSH port '$port' for container '$cid'."
    return 1
  fi
  printf '%s' "$port"
}

ensure_ssh_keypair() {
  local pub_file="${ORCA_VM_IDENTITY_FILE}.pub"
  install -d -m 0700 "$ORCA_VM_LOCAL_DIR"
  if [ -f "$ORCA_VM_IDENTITY_FILE" ] && [ -f "$pub_file" ]; then
    chmod 0600 "$ORCA_VM_IDENTITY_FILE"
    chmod 0644 "$pub_file"
    return 0
  fi
  if [ -f "$ORCA_VM_IDENTITY_FILE" ] && [ ! -f "$pub_file" ]; then
    chmod 0600 "$ORCA_VM_IDENTITY_FILE"
    ssh-keygen -y -f "$ORCA_VM_IDENTITY_FILE" > "$pub_file"
    chmod 0644 "$pub_file"
    return 0
  fi
  log_info "Generating repo-local SSH keypair at $ORCA_VM_IDENTITY_FILE"
  ssh-keygen -q -t ed25519 -N "" -C "orca-docker-ssh-new-api" -f "$ORCA_VM_IDENTITY_FILE"
  chmod 0600 "$ORCA_VM_IDENTITY_FILE"
  chmod 0644 "$pub_file"
}

host_key_fingerprint() {
  local key_type="$1"
  local key_b64="$2"
  printf '%s %s\n' "$key_type" "$key_b64" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}'
}

wait_and_read_trusted_host_key() {
  local cid="$1"
  local timeout_secs="${2:-20}"
  local deadline=$((SECONDS + timeout_secs))
  local raw key_type key_b64 fp status

  verify_managed_container "$cid" workspace

  while [ "$SECONDS" -lt "$deadline" ]; do
    status="$(docker inspect --type container --format '{{.State.Status}}' "$cid" 2>/dev/null || echo "missing")"
    if [ "$status" != "running" ]; then
      log_err "Container '$cid' is not running (status: $status). Container logs:"
      docker logs "$cid" >&2 || true
      return 1
    fi

    raw="$(docker exec "$cid" cat /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null || true)"
    if [ -n "$raw" ]; then
      read -r key_type key_b64 _ <<< "$raw"
      if [ "$key_type" = "ssh-ed25519" ] && [[ "$key_b64" =~ ^[A-Za-z0-9+/=]+$ ]]; then
        fp="$(host_key_fingerprint "$key_type" "$key_b64" || true)"
        if [[ "$fp" == SHA256:* ]]; then
          printf '%s %s' "$key_type" "$key_b64"
          return 0
        fi
      fi
    fi
    sleep 0.25
  done

  log_err "Timed out waiting for trusted SSH host public key inside container '$cid'. Container logs:"
  docker logs "$cid" >&2 || true
  return 1
}

known_hosts_upsert_endpoint() {
  local endpoint="$1"
  local key_type="$2"
  local key_b64="$3"
  local kh_file="$ORCA_VM_KNOWN_HOSTS"
  local kh_dir lock_fd

  kh_dir="$(dirname "$kh_file")"
  install -d -m 0700 "$kh_dir"

  exec {lock_fd}>"$ORCA_VM_KNOWN_HOSTS_LOCK"
  flock -x "$lock_fd"

  local status=0
  python3 - "$kh_file" "$endpoint" "$key_type" "$key_b64" <<'PY' || status=$?
import os
import shutil
import stat
import subprocess
import sys
import tempfile

kh_path, endpoint, key_type, key_b64 = sys.argv[1:5]
real_path = os.path.realpath(kh_path) if os.path.exists(kh_path) else kh_path
kh_dir = os.path.dirname(real_path)
os.makedirs(kh_dir, mode=0o700, exist_ok=True)

if not os.path.exists(real_path):
    fd = os.open(real_path, os.O_CREAT | os.O_WRONLY, 0o600)
    os.close(fd)

existing_mode = stat.S_IMODE(os.stat(real_path).st_mode)

proc = subprocess.run(
    ["ssh-keygen", "-F", endpoint, "-f", real_path],
    capture_output=True,
    text=True,
    check=False,
)
matched_keys = []
for line in proc.stdout.splitlines():
    if not line or line.startswith("#"):
        continue
    parts = line.split()
    if len(parts) >= 3:
        matched_keys.append((parts[1], parts[2]))

if matched_keys == [(key_type, key_b64)]:
    sys.exit(0)

if matched_keys:
    sys.stderr.write(
        f"[orca-docker-ssh] Replacing stale known_hosts entry for verified endpoint {endpoint}\n"
    )

fd, tmp_path = tempfile.mkstemp(prefix=".known_hosts.orca.", dir=kh_dir)
os.close(fd)
try:
    shutil.copyfile(real_path, tmp_path)
    os.chmod(tmp_path, existing_mode)

    if matched_keys:
        subprocess.run(
            ["ssh-keygen", "-R", endpoint, "-f", tmp_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        old_backup = tmp_path + ".old"
        if os.path.exists(old_backup):
            os.unlink(old_backup)

    with open(tmp_path, "rb+") as fh:
        fh.seek(0, os.SEEK_END)
        size = fh.tell()
        if size > 0:
            fh.seek(size - 1)
            if fh.read(1) != b"\n":
                fh.write(b"\n")
        fh.write(f"{endpoint} {key_type} {key_b64}\n".encode("utf-8"))
        fh.flush()
        os.fsync(fh.fileno())

    os.chmod(tmp_path, existing_mode)
    os.replace(tmp_path, real_path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
    old_backup = tmp_path + ".old"
    if os.path.exists(old_backup):
        os.unlink(old_backup)
PY

  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return "$status"
}

known_hosts_remove_if_matching() {
  local endpoint="$1"
  local expected_key_type="$2"
  local expected_key_b64="$3"
  local kh_file="$ORCA_VM_KNOWN_HOSTS"
  local lock_fd

  if [ ! -f "$kh_file" ]; then
    return 0
  fi

  exec {lock_fd}>"$ORCA_VM_KNOWN_HOSTS_LOCK"
  flock -x "$lock_fd"

  local status=0
  python3 - "$kh_file" "$endpoint" "$expected_key_type" "$expected_key_b64" <<'PY' || status=$?
import os
import re
import stat
import subprocess
import sys
import tempfile

kh_path, endpoint, expected_type, expected_b64 = sys.argv[1:5]
real_path = os.path.realpath(kh_path)
if not os.path.exists(real_path):
    sys.exit(0)

existing_mode = stat.S_IMODE(os.stat(real_path).st_mode)

proc = subprocess.run(
    ["ssh-keygen", "-F", endpoint, "-f", real_path],
    capture_output=True,
    text=True,
    check=False,
)
if proc.returncode != 0 or not proc.stdout.strip():
    sys.exit(0)

line_re = re.compile(r"^#\s+Host\s+.+\s+found:\s+line\s+(\d+)\b")
matching_lines = set()
saw_non_matching = False
pending_line_no = None

for out_line in proc.stdout.splitlines():
    m = line_re.match(out_line)
    if m:
        pending_line_no = int(m.group(1))
        continue
    if out_line.startswith("#") or not out_line.strip():
        continue
    parts = out_line.split()
    if pending_line_no is not None and len(parts) >= 3:
        if parts[1] == expected_type and parts[2] == expected_b64:
            matching_lines.add(pending_line_no)
        else:
            saw_non_matching = True
    pending_line_no = None

if not matching_lines:
    if saw_non_matching:
        sys.stderr.write(
            f"[orca-docker-ssh] Preserving known_hosts entry for {endpoint}: key no longer matches destroyed container.\n"
        )
    sys.exit(0)

with open(real_path, "r", encoding="utf-8", errors="surrogateescape") as fh:
    original_lines = fh.readlines()

new_lines = []
for idx, raw_line in enumerate(original_lines, start=1):
    if idx not in matching_lines:
        new_lines.append(raw_line)
        continue
    stripped = raw_line.rstrip("\r\n")
    line_ending = raw_line[len(stripped):]
    parts = stripped.split(None, 2)
    if len(parts) >= 3 and "," in parts[0] and not parts[0].startswith("|"):
        remaining_hosts = [h for h in parts[0].split(",") if h != endpoint]
        if remaining_hosts:
            new_lines.append(f"{','.join(remaining_hosts)} {parts[1]} {parts[2]}{line_ending}")

kh_dir = os.path.dirname(real_path)
fd, tmp_path = tempfile.mkstemp(prefix=".known_hosts.orca.", dir=kh_dir)
os.close(fd)
try:
    with open(tmp_path, "w", encoding="utf-8", errors="surrogateescape") as fh:
        fh.writelines(new_lines)
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp_path, existing_mode)
    os.replace(tmp_path, real_path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
PY

  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return "$status"
}

wait_for_ssh_ready() {
  local port="$1"
  local username="$2"
  local identity_file="$3"
  local timeout_secs="${4:-20}"
  local deadline=$((SECONDS + timeout_secs))
  local last_err=""

  while [ "$SECONDS" -lt "$deadline" ]; do
    if last_err="$(ssh \
      -i "$identity_file" \
      -p "$port" \
      -o IdentitiesOnly=yes \
      -o BatchMode=yes \
      -o StrictHostKeyChecking=yes \
      -o UserKnownHostsFile="$ORCA_VM_KNOWN_HOSTS" \
      -o ConnectTimeout=5 \
      "${username}@127.0.0.1" true 2>&1)"; then
      return 0
    fi
    sleep 0.4
  done

  log_err "SSH readiness check failed for ${username}@127.0.0.1:${port}: $last_err"
  return 1
}

validate_repo_url() {
  local url="$1"
  if [ -z "$url" ]; then
    log_err "Repository URL is empty."
    return 1
  fi
  if [[ "$url" == *$'\r'* || "$url" == *$'\n'* ]]; then
    log_err "Repository URL must not contain newlines."
    return 1
  fi
  if python3 - "$url" <<'PY'
import sys
from urllib.parse import urlparse

u = urlparse(sys.argv[1])
if u.username is not None or u.password is not None or u.query or u.fragment:
    sys.exit(1)
if u.scheme not in ("https", "http", "ssh", "git") and not sys.argv[1].startswith("git@"):
    sys.exit(1)
PY
  then
    return 0
  fi
  log_err "Refusing repository URL containing embedded credentials or unsupported scheme."
  return 1
}

repo_url_allows_git_token() {
  local url="$1"
  local allowed_host="$2"
  python3 - "$url" "$allowed_host" <<'PY'
import sys
from urllib.parse import urlparse

url, allowed = sys.argv[1], sys.argv[2].strip().lower()
u = urlparse(url)
# The existing GitHub credential source is authorized for this repository.
if allowed != "github.com" or u.scheme != "https" or u.netloc.lower() != allowed:
    sys.exit(1)
if u.query or u.fragment or u.path.lower().removesuffix(".git") != "/fatoan/new-api":
    sys.exit(1)
PY
}

resolve_git_token() {
  if [ -n "${GH_TOKEN:-}" ]; then
    printf '%s' "$GH_TOKEN"
    return 0
  fi
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    printf '%s' "$GITHUB_TOKEN"
    return 0
  fi
  if command -v gh >/dev/null 2>&1; then
    gh auth token --hostname github.com 2>/dev/null || true
  fi
}

# Resolve the Magpie gateway key without ever printing it: prefer the explicit
# environment variable, otherwise read the `lan:true` entry named "Magpie" from
# the host magpie caller-keys file. The value is only ever passed through
# process memory and stdin pipes — never command lines, logs, state files or
# the repository.
resolve_magpie_gateway_key() {
  if [ -n "${ORCA_DOCKER_SSH_MAGPIE_GATEWAY_KEY:-}" ]; then
    printf '%s' "$ORCA_DOCKER_SSH_MAGPIE_GATEWAY_KEY"
    return 0
  fi
  if [ -f "$ORCA_VM_MAGPIE_CALLER_KEYS" ]; then
    jq -er '[.[]? | select(.name == "Magpie" and .lan == true) | .secret] | first // empty' \
      "$ORCA_VM_MAGPIE_CALLER_KEYS" 2>/dev/null || true
  fi
}

# Run the host magpie agent-config generator (documented as print-only;
# nothing is written on the host) and validate the JSON shape. Output goes to
# stdout. Never pass key material on this command line: --key-env only names
# the variable the generated files reference.
generate_magpie_agent_config() {
  local gateway_url="$1"
  local model="${2:-}"
  local magpie_bin="${ORCA_DOCKER_SSH_MAGPIE_BIN:-magpie}"
  local out rc

  if ! command -v "$magpie_bin" >/dev/null 2>&1; then
    if [ -z "${ORCA_DOCKER_SSH_MAGPIE_BIN:-}" ] && [ -x "$HOME/.local/bin/magpie" ]; then
      magpie_bin="$HOME/.local/bin/magpie"
    else
      log_err "magpie CLI not found on host; cannot generate container Claude config."
      return 1
    fi
  fi
  if [[ "$gateway_url" == *$'\r'* || "$gateway_url" == *$'\n'* ]] || ! python3 - "$gateway_url" <<'PY'
import sys
from urllib.parse import urlparse

u = urlparse(sys.argv[1])
if u.scheme not in ("http", "https") or not u.hostname:
    sys.exit(1)
if u.username is not None or u.password is not None or u.query or u.fragment:
    sys.exit(1)
PY
  then
    log_err "Invalid Magpie gateway URL (must be http(s)://host[:port] without credentials/query/fragment)."
    return 1
  fi

  local args=(agent config claude --gateway "$gateway_url" --key-env ORCA_DOCKER_SSH_MAGPIE_GATEWAY_KEY --json)
  if [ -n "$model" ]; then
    if [[ "$model" == *$'\r'* || "$model" == *$'\n'* || "$model" == -* ]]; then
      log_err "Invalid Magpie model value."
      return 1
    fi
    args+=(--model "$model")
  fi

  set +e
  out="$("$magpie_bin" "${args[@]}" 2>/dev/null)"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
    log_err "magpie agent config generation failed (exit $rc). Is the host magpie running with providers configured?"
    return 1
  fi
  if ! printf '%s' "$out" | jq -e '
    .agent == "claude"
    and (.files | type == "array" and length >= 1)
    and all(.files[];
      (.path | type == "string")
      and (.path | test("^[A-Za-z0-9._/-]+$"))
      and (.path | startswith("/") | not)
      and (.path | contains("..") | not)
      and (.content | type == "string")
      and ((.mode // "0644") | test("^0[0-7]{3}$")))
  ' >/dev/null 2>&1; then
    log_err "magpie agent config output failed structural validation."
    return 1
  fi
  printf '%s' "$out"
}

ssh_into_container() {
  local port="$1"
  local username="$2"
  local identity_file="$3"
  shift 3
  ssh \
    -i "$identity_file" \
    -p "$port" \
    -o IdentitiesOnly=yes \
    -o BatchMode=yes \
    -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$ORCA_VM_KNOWN_HOSTS" \
    -o ConnectTimeout=5 \
    "${username}@127.0.0.1" "$@"
}

# Write the generated non-secret config files into the container and rewrite
# apiKeyHelper to the on-container helper script, then deliver the key itself
# over ssh stdin (never a command-line argument). Returns 1 when injection was
# attempted but failed; returns 2 when there is nothing to inject (skip).
inject_magpie_config_into_container() {
  local port="$1"
  local username="$2"
  local identity_file="$3"
  local gateway_url="${4:-http://172.17.0.1:3425}"
  local model="${5:-}"

  local key=""
  key="$(resolve_magpie_gateway_key)"
  if [ -z "$key" ]; then
    return 2
  fi

  local config_json
  if ! config_json="$(generate_magpie_agent_config "$gateway_url" "$model")"; then
    return 1
  fi

  local file_count idx path content mode settings_rewritten
  file_count="$(printf '%s' "$config_json" | jq '.files | length')"
  for ((idx = 0; idx < file_count; idx++)); do
    path="$(printf '%s' "$config_json" | jq -r ".files[$idx].path")"
    mode="$(printf '%s' "$config_json" | jq -r ".files[$idx].mode // \"0644\"")"
    content="$(printf '%s' "$config_json" | jq -r ".files[$idx].content")"
    if [ "$path" = ".claude/settings.json" ]; then
      if ! settings_rewritten="$(printf '%s' "$content" | jq --arg helper "$ORCA_VM_MAGPIE_KEY_HELPER" '.apiKeyHelper = $helper' 2>/dev/null)"; then
        log_err "Failed to rewrite apiKeyHelper in generated settings.json."
        return 1
      fi
      content="$settings_rewritten"
    fi
    if ! printf '%s' "$content" | ssh_into_container "$port" "$username" "$identity_file" \
      "mkdir -p -- \"\$HOME/$(dirname "$path")\" && cat > \"\$HOME/$path\" && chmod $mode \"\$HOME/$path\""; then
      log_err "Failed to write '$path' into container over SSH."
      return 1
    fi
  done

  if ! ssh_into_container "$port" "$username" "$identity_file" \
    "mkdir -p -- \"\$(dirname \"$ORCA_VM_MAGPIE_KEY_PATH\")\" \"\$(dirname \"$ORCA_VM_MAGPIE_KEY_HELPER\")\" && printf '%s\n' '#!/bin/sh' 'exec cat \"$ORCA_VM_MAGPIE_KEY_PATH\"' > \"$ORCA_VM_MAGPIE_KEY_HELPER\" && chmod 0700 \"$ORCA_VM_MAGPIE_KEY_HELPER\""; then
    log_err "Failed to install Magpie key helper script inside container."
    return 1
  fi

  # The key travels only through this ssh stdin pipe into a 0600 file.
  if ! printf '%s' "$key" | ssh_into_container "$port" "$username" "$identity_file" \
    "umask 077 && cat > \"$ORCA_VM_MAGPIE_KEY_PATH\" && chmod 0600 \"$ORCA_VM_MAGPIE_KEY_PATH\""; then
    log_err "Failed to deliver Magpie gateway key into container."
    return 1
  fi

  log_info "Injected Magpie Claude config into container (gateway $gateway_url; key delivered to runtime only)."
  return 0
}

# Idempotency probe: true when a previous injection is still present. Never
# reads or prints key material; checks existence, permissions and executability
# only.
magpie_inject_present() {
  local port="$1"
  local username="$2"
  local identity_file="$3"
  ssh_into_container "$port" "$username" "$identity_file" \
    "test -f \"$ORCA_VM_MAGPIE_KEY_PATH\" && test -x \"$ORCA_VM_MAGPIE_KEY_HELPER\" && test \"\$(stat -c '%a' \"$ORCA_VM_MAGPIE_KEY_PATH\")\" = 600 && test -f \"\$HOME/.claude/settings.json\"" \
    >/dev/null 2>&1
}

run_git_sync_in_container() {
  local cid="$1"
  local username="$2"
  local project_root="$3"
  local repo_url="$4"
  local repo_ref="$5"
  local allowed_git_host="$6"
  local gh_token=""
  local use_token="false"

  validate_repo_url "$repo_url"
  if [[ -z "$repo_ref" || "$repo_ref" == -* || "$repo_ref" == *$'\r'* || "$repo_ref" == *$'\n'* ]]; then
    log_err "Invalid repository ref."
    return 1
  fi

  if repo_url_allows_git_token "$repo_url" "$allowed_git_host" &&
    ! docker exec -u "$username" -e GIT_TERMINAL_PROMPT=0 -e GIT_ASKPASS=/bin/false \
      -e GIT_CONFIG_GLOBAL=/dev/null -e GIT_CONFIG_NOSYSTEM=1 "$cid" \
      git -c http.followRedirects=false ls-remote -- "$repo_url" HEAD >/dev/null 2>&1; then
    gh_token="$(resolve_git_token)"
    if [ -n "$gh_token" ]; then
      use_token="true"
    fi
  fi

  local remote_script
  read -r -d '' remote_script <<'EOF' || true
set -euo pipefail

project_root="$1"
repo_url="$2"
repo_ref="$3"

export GIT_TERMINAL_PROMPT=0
askpass=""
cleanup() {
  if [ -n "$askpass" ]; then
    rm -f "$askpass"
  fi
}
trap cleanup EXIT

git_extra_args=(-c credential.useHttpPath=true -c credential.helper=)

if [ -n "${GH_TOKEN:-}" ]; then
  askpass="$(mktemp /tmp/orca-git-askpass.XXXXXX)"
  chmod 0700 "$askpass"
  cat > "$askpass" <<'ASKPASS_EOF'
#!/usr/bin/env bash
set -euo pipefail
prompt="${1:-}"
expected="${ORCA_EXPECTED_REPO_URL:-}"

normalize_url() {
  local u="$1"
  u="${u#https://}"
  local authority="${u%%/*}"
  local path=""
  if [[ "$u" == */* ]]; then
    path="/${u#*/}"
  fi
  authority="${authority#*@}"
  path="${path%.git}"
  path="${path%/}"
  printf '%s%s' "$authority" "$path" | tr '[:upper:]' '[:lower:]'
}

target=""
if [[ "$prompt" =~ \'([^\']+)\' ]]; then
  target="${BASH_REMATCH[1]}"
fi

if [ -z "$target" ] || [ -z "$expected" ]; then
  exit 1
fi
if [[ "$target" != https://* ]]; then
  exit 1
fi
if [ "$(normalize_url "$target")" != "$(normalize_url "$expected")" ]; then
  exit 1
fi

case "$prompt" in
  Username*|username*)
    printf '%s\n' "x-access-token"
    ;;
  Password*|password*)
    printf '%s\n' "${GH_TOKEN}"
    ;;
  *)
    exit 1
    ;;
esac
ASKPASS_EOF
  export GIT_ASKPASS="$askpass"
  export ORCA_EXPECTED_REPO_URL="$repo_url"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  git_extra_args+=(-c http.followRedirects=false)
fi

mkdir -p "$(dirname "$project_root")"

if [ ! -d "$project_root/.git" ]; then
  git "${git_extra_args[@]}" clone --origin origin "$repo_url" "$project_root" >&2
fi

cd "$project_root"
current_origin="$(git remote get-url origin 2>/dev/null || true)"
if [ "$current_origin" != "$repo_url" ]; then
  if [ -n "$current_origin" ]; then
    git remote set-url origin "$repo_url"
  else
    git remote add origin "$repo_url"
  fi
fi

if [[ "$repo_ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
  git "${git_extra_args[@]}" fetch origin "$repo_ref" >&2 || git "${git_extra_args[@]}" fetch origin >&2
  git checkout --detach "$repo_ref" >&2
else
  local_branch="${repo_ref#refs/heads/}"
  git "${git_extra_args[@]}" fetch origin "$repo_ref" >&2
  git checkout -B "$local_branch" FETCH_HEAD >&2
fi

if [ ! -f "$project_root/web/dist/index.html" ]; then
  mkdir -p "$project_root/web/dist"
  printf '%s\n' '<!doctype html><html><head><title>dev</title></head><body>use frontend dev server</body></html>' > "$project_root/web/dist/index.html"
fi
EOF

  if [ "$use_token" = "true" ]; then
    GH_TOKEN="$gh_token" docker exec -u "$username" -e GH_TOKEN "$cid" \
      bash -lc "$remote_script" -- "$project_root" "$repo_url" "$repo_ref"
  else
    docker exec -u "$username" "$cid" \
      bash -lc "$remote_script" -- "$project_root" "$repo_url" "$repo_ref"
  fi
}

emit_ssh_recipe_result() {
  local project_root="$1"
  local label="$2"
  local port="$3"
  local username="$4"
  local identity_file="$5"
  local container_id="$6"
  local container_name="$7"
  local instance_id="$8"
  local host_key_type="$9"
  local host_key_b64="${10}"
  local host_key_fp="${11}"

  jq -n \
    --arg projectRoot "$project_root" \
    --arg label "$label" \
    --argjson port "$port" \
    --arg username "$username" \
    --arg identityFile "$identity_file" \
    --arg provider "$ORCA_VM_PROVIDER" \
    --arg resourceId "$container_id" \
    --arg containerName "$container_name" \
    --arg instanceId "$instance_id" \
    --arg hostKeyType "$host_key_type" \
    --arg hostKeyPub "${host_key_type} ${host_key_b64}" \
    --arg hostKeyFingerprint "$host_key_fp" \
    '{
      schemaVersion: 1,
      connection: {
        type: "ssh",
        projectRoot: $projectRoot,
        target: {
          label: $label,
          host: "127.0.0.1",
          port: $port,
          username: $username,
          identityFile: $identityFile,
          identitiesOnly: true
        }
      },
      userData: {
        provider: $provider,
        resourceId: $resourceId,
        containerName: $containerName,
        instanceId: $instanceId,
        host: "127.0.0.1",
        port: $port,
        username: $username,
        hostKeyType: $hostKeyType,
        hostKeyPub: $hostKeyPub,
        hostKeyFingerprint: $hostKeyFingerprint
      }
    }'
}
