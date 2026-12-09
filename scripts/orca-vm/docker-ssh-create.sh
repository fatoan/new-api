#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-ssh-common.sh
source "$SCRIPT_DIR/docker-ssh-common.sh"

require_cmds docker jq ssh ssh-keygen git python3

requested_schema="${ORCA_RECIPE_RESULT_SCHEMA_VERSION:-1}"
if [ "$requested_schema" != "1" ]; then
  log_err "Unsupported ORCA_RECIPE_RESULT_SCHEMA_VERSION='$requested_schema'; this recipe emits schemaVersion 1 (Orca linked worktree over SSH)."
  exit 1
fi

workspace_image="$(env_value ORCA_DOCKER_SSH_IMAGE baseImage "")"

if [ -z "$workspace_image" ]; then
  log_err "No local Docker image configured in state ($ORCA_VM_STATE_FILE). Run ./scripts/orca-vm/docker-ssh-base-snapshot.sh first."
  exit 1
fi

verify_image_entrypoint "$workspace_image"

project_root="$(env_value ORCA_DOCKER_SSH_PROJECT_ROOT projectRoot "/workspace/new-api")"
ssh_username="$(env_value ORCA_DOCKER_SSH_USERNAME username "dev")"
allowed_git_host="$(env_value ORCA_DOCKER_SSH_GIT_AUTH_HOST allowedGitHost "github.com")"

repo_url="${ORCA_REPO_URL:-$(env_value ORCA_DOCKER_SSH_REPO_URL repoUrl "$(default_repo_url)")}"
repo_ref="${ORCA_REPO_REF:-$(env_value ORCA_DOCKER_SSH_REPO_REF repoRef "main")}"
validate_repo_url "$repo_url"

recipe_id="${ORCA_RECIPE_ID:-docker-ssh}"
instance_id="${ORCA_VM_INSTANCE_ID:-}"
if [ -z "$instance_id" ]; then
  instance_id="manual-$(python3 -c 'import uuid; print(uuid.uuid4().hex[:12], end="")')"
fi
container_name="$(build_container_name "$recipe_id" "$instance_id")"

ensure_ssh_keypair
pubkey="$(cat "${ORCA_VM_IDENTITY_FILE}.pub")"

cid=""
created_new_container="false"
recorded_endpoint=""
recorded_key_type=""
recorded_key_b64=""

cleanup_on_error() {
  local exit_code=$?
  if [ "$created_new_container" = "true" ] && [ -n "$cid" ]; then
    log_err "Create failed (exit $exit_code); cleaning up newly created container '$cid'."
    docker rm -f "$cid" >/dev/null 2>&1 || true
    if [ -n "$recorded_endpoint" ] && [ -n "$recorded_key_type" ] && [ -n "$recorded_key_b64" ]; then
      known_hosts_remove_if_matching "$recorded_endpoint" "$recorded_key_type" "$recorded_key_b64" || true
    fi
    delete_instance_record "$instance_id" || true
  fi
  exit "$exit_code"
}
trap cleanup_on_error EXIT

existing_cid="$(find_managed_container_by_instance "$instance_id")"
if [ -n "$existing_cid" ]; then
  verify_managed_container "$existing_cid" workspace
  cid="$existing_cid"
  container_name="$(docker inspect --type container --format '{{.Name}}' "$cid" | sed 's|^/||')"
  status="$(docker inspect --type container --format '{{.State.Status}}' "$cid")"
  log_info "Reusing existing managed container '$container_name' ($cid, status=$status) for instance '$instance_id'"
  if [ "$status" = "paused" ]; then
    docker unpause "$cid" >&2
  elif [ "$status" != "running" ]; then
    docker start "$cid" >&2
  fi
else
  if docker_container_exists "$container_name"; then
    log_err "Container name '$container_name' already exists and does not match instance '$instance_id'. Refusing to overwrite."
    exit 1
  fi

  log_info "Creating workspace container '$container_name' from '$workspace_image'"
  cid="$(docker run -d \
    --name "$container_name" \
    --label "orca.managed=true" \
    --label "orca.provider=${ORCA_VM_PROVIDER}" \
    --label "orca.repo=${ORCA_VM_REPO_NAME}" \
    --label "orca.role=workspace" \
    --label "orca.recipe-id=${recipe_id}" \
    --label "orca.instance-id=${instance_id}" \
    -p 127.0.0.1::22 \
    -e "ORCA_SSH_USERNAME=${ssh_username}" \
    -e "ORCA_SSH_PUBLIC_KEY=${pubkey}" \
    "$workspace_image")"
  created_new_container="true"
fi

port="$(get_container_published_ssh_port "$cid")"
endpoint="[127.0.0.1]:${port}"

host_key_line="$(wait_and_read_trusted_host_key "$cid" 20)"
read -r host_key_type host_key_b64 <<< "$host_key_line"
host_key_fp="$(host_key_fingerprint "$host_key_type" "$host_key_b64")"

log_info "Verified container host key via Docker exec ($endpoint $host_key_fp)"
known_hosts_upsert_endpoint "$endpoint" "$host_key_type" "$host_key_b64"
recorded_endpoint="$endpoint"
recorded_key_type="$host_key_type"
recorded_key_b64="$host_key_b64"

# Persist non-secret instance metadata before slow git sync so destroy without
# recipeResult (e.g. after a create timeout) can clean up both container and known_hosts.
record_json="$(jq -n \
  --arg resourceId "$cid" \
  --arg containerName "$container_name" \
  --arg instanceId "$instance_id" \
  --arg recipeId "$recipe_id" \
  --arg projectRoot "$project_root" \
  --arg username "$ssh_username" \
  --arg identityFile "$ORCA_VM_IDENTITY_FILE" \
  --argjson port "$port" \
  --arg hostKeyType "$host_key_type" \
  --arg hostKeyPub "${host_key_type} ${host_key_b64}" \
  --arg hostKeyFingerprint "$host_key_fp" \
  '{
    resourceId: $resourceId,
    containerName: $containerName,
    instanceId: $instanceId,
    recipeId: $recipeId,
    projectRoot: $projectRoot,
    username: $username,
    identityFile: $identityFile,
    port: $port,
    hostKeyType: $hostKeyType,
    hostKeyPub: $hostKeyPub,
    hostKeyFingerprint: $hostKeyFingerprint
  }')"
write_instance_record "$instance_id" "$record_json"

wait_for_ssh_ready "$port" "$ssh_username" "$ORCA_VM_IDENTITY_FILE" 20

log_info "Syncing repository '$repo_url' (ref '$repo_ref') inside '$container_name'"
run_git_sync_in_container "$cid" "$ssh_username" "$project_root" "$repo_url" "$repo_ref" "$allowed_git_host"

magpie_gateway_url="${ORCA_DOCKER_SSH_MAGPIE_GATEWAY_URL:-http://172.17.0.1:3425}"
magpie_model="${ORCA_DOCKER_SSH_MAGPIE_MODEL-group/lead}"
inject_rc=0
inject_magpie_config_into_container "$port" "$ssh_username" "$ORCA_VM_IDENTITY_FILE" "$magpie_gateway_url" "$magpie_model" || inject_rc=$?
if [ "$inject_rc" -eq 2 ]; then
  log_info "No Magpie gateway key available on host (env ORCA_DOCKER_SSH_MAGPIE_GATEWAY_KEY unset and no lan key in caller-keys.json); skipping Claude config injection. Claude Code inside the container will not have model access until a key is available and the container is recreated or resumed."
elif [ "$inject_rc" -ne 0 ]; then
  log_err "Magpie config injection failed."
  exit 1
fi

# Optional verification hook: runs inside the create window while the freshly
# injected container is guaranteed to exist (used by recipe doctor --provision
# end-to-end validation). Must be a pre-existing trusted absolute path; its
# failure does not fail create.
if [ -n "${ORCA_DOCKER_SSH_POST_CREATE_HOOK:-}" ]; then
  case "$ORCA_DOCKER_SSH_POST_CREATE_HOOK" in
    /*)
      if [ -x "$ORCA_DOCKER_SSH_POST_CREATE_HOOK" ]; then
        log_info "Running post-create verification hook"
        ORCA_VM_CONTAINER_ID="$cid" ORCA_VM_SSH_PORT="$port" ORCA_VM_SSH_USERNAME="$ssh_username" \
          ORCA_VM_IDENTITY_FILE="$ORCA_VM_IDENTITY_FILE" \
          "$ORCA_DOCKER_SSH_POST_CREATE_HOOK" >&2 || log_err "Post-create verification hook exited non-zero (see hook output)."
      else
        log_err "ORCA_DOCKER_SSH_POST_CREATE_HOOK is set but not executable; skipping."
      fi
      ;;
    *)
      log_err "ORCA_DOCKER_SSH_POST_CREATE_HOOK must be an absolute path; skipping."
      ;;
  esac
fi

trap - EXIT
created_new_container="false"

emit_ssh_recipe_result \
  "$project_root" \
  "$container_name" \
  "$port" \
  "$ssh_username" \
  "$ORCA_VM_IDENTITY_FILE" \
  "$cid" \
  "$container_name" \
  "$instance_id" \
  "$host_key_type" \
  "$host_key_b64" \
  "$host_key_fp"
