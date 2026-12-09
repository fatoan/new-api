#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-ssh-common.sh
source "$SCRIPT_DIR/docker-ssh-common.sh"

require_cmds docker jq ssh ssh-keygen python3

payload=""
if [ ! -t 0 ]; then
  payload="$(cat)"
fi
[ -n "$payload" ] || payload="{}"

resource_id="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.resourceId // .resourceId // ""')"
instance_id="$(printf '%s' "$payload" | jq -r '.instanceId // .vmInstanceId // .recipeResult.userData.instanceId // ""')"
if [ -z "$instance_id" ]; then
  instance_id="${ORCA_VM_INSTANCE_ID:-}"
fi

old_port="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.port // .recipeResult.connection.target.port // ""')"
old_host_key_pub="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.hostKeyPub // ""')"
project_root="$(printf '%s' "$payload" | jq -r '.recipeResult.connection.projectRoot // ""')"
ssh_username="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.username // .recipeResult.connection.target.username // ""')"
identity_file="$(printf '%s' "$payload" | jq -r '.recipeResult.connection.target.identityFile // ""')"

if [ -n "$instance_id" ]; then
  [ -n "$resource_id" ] || resource_id="$(read_instance_record_field "$instance_id" '.resourceId')"
  [ -n "$old_port" ] || old_port="$(read_instance_record_field "$instance_id" '.port')"
  [ -n "$old_host_key_pub" ] || old_host_key_pub="$(read_instance_record_field "$instance_id" '.hostKeyPub')"
  [ -n "$project_root" ] || project_root="$(read_instance_record_field "$instance_id" '.projectRoot')"
  [ -n "$ssh_username" ] || ssh_username="$(read_instance_record_field "$instance_id" '.username')"
  [ -n "$identity_file" ] || identity_file="$(read_instance_record_field "$instance_id" '.identityFile')"
fi

[ -n "$project_root" ] || project_root="$(env_value ORCA_DOCKER_SSH_PROJECT_ROOT projectRoot "/workspace/new-api")"
[ -n "$ssh_username" ] || ssh_username="$(env_value ORCA_DOCKER_SSH_USERNAME username "dev")"
[ -n "$identity_file" ] || identity_file="$ORCA_VM_IDENTITY_FILE"

cid=""
if [ -n "$resource_id" ] && docker_container_exists "$resource_id"; then
  verify_managed_container "$resource_id" workspace
  cid="$(docker inspect --type container --format '{{.Id}}' "$resource_id")"
elif [ -n "$instance_id" ]; then
  cid="$(find_managed_container_by_instance "$instance_id")"
  if [ -n "$cid" ]; then
    verify_managed_container "$cid" workspace
  fi
fi

if [ -z "$cid" ]; then
  log_err "Managed workspace container not found for resume (resourceId='$resource_id', instanceId='$instance_id')."
  exit 1
fi

container_name="$(docker inspect --type container --format '{{.Name}}' "$cid" | sed 's|^/||')"
if [ -z "$instance_id" ]; then
  instance_id="$(docker inspect --type container --format '{{index .Config.Labels "orca.instance-id"}}' "$cid")"
fi

status="$(docker inspect --type container --format '{{.State.Status}}' "$cid")"
case "$status" in
  running)
    log_info "Workspace container '$container_name' is already running"
    ;;
  paused)
    log_info "Unpausing workspace container '$container_name'"
    docker unpause "$cid" >&2
    ;;
  exited|created)
    log_info "Starting workspace container '$container_name'"
    docker start "$cid" >&2
    ;;
  *)
    log_err "Unexpected container status '$status' for '$container_name'"
    exit 1
    ;;
esac

new_port="$(get_container_published_ssh_port "$cid")"
new_endpoint="[127.0.0.1]:${new_port}"

host_key_line="$(wait_and_read_trusted_host_key "$cid" 20)"
read -r host_key_type host_key_b64 <<< "$host_key_line"
host_key_fp="$(host_key_fingerprint "$host_key_type" "$host_key_b64")"
current_host_key_pub="${host_key_type} ${host_key_b64}"

if [ -n "$old_host_key_pub" ] && [ "$old_host_key_pub" != "$current_host_key_pub" ]; then
  log_err "Container '$container_name' SSH host key changed unexpectedly across suspend/resume; refusing to connect."
  exit 1
fi

if [ -n "$old_port" ] && [ "$old_port" != "$new_port" ] && [ -n "$old_host_key_pub" ]; then
  read -r old_key_type old_key_b64 <<< "$old_host_key_pub"
  if [ -n "$old_key_type" ] && [ -n "$old_key_b64" ]; then
    known_hosts_remove_if_matching "[127.0.0.1]:${old_port}" "$old_key_type" "$old_key_b64"
  fi
fi

known_hosts_upsert_endpoint "$new_endpoint" "$host_key_type" "$host_key_b64"
wait_for_ssh_ready "$new_port" "$ssh_username" "$identity_file" 20

# Re-inject Magpie config idempotently: the container filesystem survives
# suspend/resume, so this is normally a no-op; it heals containers created
# before a gateway key was available or after injection failure.
if ! magpie_inject_present "$new_port" "$ssh_username" "$identity_file"; then
  magpie_gateway_url="${ORCA_DOCKER_SSH_MAGPIE_GATEWAY_URL:-http://172.17.0.1:3425}"
  magpie_model="${ORCA_DOCKER_SSH_MAGPIE_MODEL-group/lead}"
  inject_rc=0
  inject_magpie_config_into_container "$new_port" "$ssh_username" "$identity_file" "$magpie_gateway_url" "$magpie_model" || inject_rc=$?
  if [ "$inject_rc" -eq 2 ]; then
    log_info "No Magpie gateway key available on host; skipping Claude config injection (Claude in container stays without model access)."
  elif [ "$inject_rc" -ne 0 ]; then
    log_err "Magpie config injection failed during resume."
    exit 1
  fi
fi

if [ -n "$instance_id" ]; then
  recipe_id="$(docker inspect --type container --format '{{index .Config.Labels "orca.recipe-id"}}' "$cid")"
  record_json="$(jq -n \
    --arg resourceId "$cid" \
    --arg containerName "$container_name" \
    --arg instanceId "$instance_id" \
    --arg recipeId "$recipe_id" \
    --arg projectRoot "$project_root" \
    --arg username "$ssh_username" \
    --arg identityFile "$identity_file" \
    --argjson port "$new_port" \
    --arg hostKeyType "$host_key_type" \
    --arg hostKeyPub "$current_host_key_pub" \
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
fi

emit_ssh_recipe_result \
  "$project_root" \
  "$container_name" \
  "$new_port" \
  "$ssh_username" \
  "$identity_file" \
  "$cid" \
  "$container_name" \
  "$instance_id" \
  "$host_key_type" \
  "$host_key_b64" \
  "$host_key_fp"
