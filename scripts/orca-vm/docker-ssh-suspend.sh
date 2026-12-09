#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-ssh-common.sh
source "$SCRIPT_DIR/docker-ssh-common.sh"

require_cmds docker jq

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
if [ -z "$resource_id" ] && [ -n "$instance_id" ]; then
  resource_id="$(read_instance_record_field "$instance_id" '.resourceId')"
fi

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
  log_err "Managed workspace container not found for suspend (resourceId='$resource_id', instanceId='$instance_id')."
  exit 1
fi

status="$(docker inspect --type container --format '{{.State.Status}}' "$cid")"
case "$status" in
  running)
    log_info "Stopping workspace container '$cid' (host key preserved on container layer)"
    docker stop "$cid" >&2
    ;;
  paused)
    log_info "Unpausing and stopping workspace container '$cid'"
    docker unpause "$cid" >&2
    docker stop "$cid" >&2
    ;;
  exited|created)
    log_info "Workspace container '$cid' is already stopped (status=$status)"
    ;;
  *)
    log_err "Unexpected container status '$status' for '$cid'"
    exit 1
    ;;
esac

jq -n \
  --arg status "suspended" \
  --arg resourceId "$cid" \
  --arg instanceId "$instance_id" \
  '{ status: $status, resourceId: $resourceId, instanceId: $instanceId }'
