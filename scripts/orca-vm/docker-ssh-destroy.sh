#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-ssh-common.sh
source "$SCRIPT_DIR/docker-ssh-common.sh"

require_cmds docker jq ssh-keygen python3

payload=""
if [ ! -t 0 ]; then
  payload="$(cat)"
fi
[ -n "$payload" ] || payload="{}"

resource_id="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.resourceId // .resourceId // ""')"
instance_id="$(printf '%s' "$payload" | jq -r '.instanceId // .vmInstanceId // .recipeResult.userData.instanceId // ""')"
recipe_id="$(printf '%s' "$payload" | jq -r '.recipeId // .recipeResult.userData.recipeId // ""')"
port="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.port // .recipeResult.connection.target.port // ""')"
host_key_pub="$(printf '%s' "$payload" | jq -r '.recipeResult.userData.hostKeyPub // ""')"

if [ -z "$instance_id" ]; then
  instance_id="${ORCA_VM_INSTANCE_ID:-}"
fi
if [ -z "$recipe_id" ]; then
  recipe_id="${ORCA_RECIPE_ID:-docker-ssh}"
fi

if [ -n "$instance_id" ]; then
  [ -n "$resource_id" ] || resource_id="$(read_instance_record_field "$instance_id" '.resourceId')"
  [ -n "$port" ] || port="$(read_instance_record_field "$instance_id" '.port')"
  [ -n "$host_key_pub" ] || host_key_pub="$(read_instance_record_field "$instance_id" '.hostKeyPub')"
fi

if [ -z "$resource_id" ] && [ -z "$instance_id" ]; then
  log_err "Destroy payload is missing both resourceId and instanceId; cannot identify target container."
  exit 1
fi

cid=""
if [ -n "$resource_id" ] && docker_container_exists "$resource_id"; then
  verify_managed_container "$resource_id" workspace
  cid="$(docker inspect --type container --format '{{.Id}}' "$resource_id")"
elif [ -n "$instance_id" ]; then
  cid="$(find_managed_container_by_instance "$instance_id")"
  if [ -n "$cid" ]; then
    verify_managed_container "$cid" workspace
  else
    candidate_name="$(build_container_name "$recipe_id" "$instance_id")"
    if docker_container_exists "$candidate_name"; then
      verify_managed_container "$candidate_name" workspace
      candidate_instance="$(docker inspect --type container --format '{{index .Config.Labels "orca.instance-id"}}' "$candidate_name")"
      if [ "$candidate_instance" = "$instance_id" ]; then
        cid="$(docker inspect --type container --format '{{.Id}}' "$candidate_name")"
      fi
    fi
  fi
fi

removed="false"
if [ -n "$cid" ]; then
  if [ -z "$instance_id" ]; then
    instance_id="$(docker inspect --type container --format '{{index .Config.Labels "orca.instance-id"}}' "$cid")"
  fi
  if [ -z "$port" ]; then
    port="$(docker inspect --type container --format '{{with index .NetworkSettings.Ports "22/tcp"}}{{(index . 0).HostPort}}{{end}}' "$cid" 2>/dev/null || true)"
  fi
  if [ -z "$host_key_pub" ]; then
    status="$(docker inspect --type container --format '{{.State.Status}}' "$cid" 2>/dev/null || echo "")"
    if [ "$status" = "running" ]; then
      raw_key="$(docker exec "$cid" cat /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null || true)"
      if [ -n "$raw_key" ]; then
        read -r kt kb _ <<< "$raw_key"
        if [ -n "$kt" ] && [ -n "$kb" ]; then
          host_key_pub="${kt} ${kb}"
        fi
      fi
    fi
  fi

  log_info "Removing managed workspace container '$cid'"
  docker rm -f "$cid" >&2
  removed="true"
else
  log_info "No existing managed container found for destroy (resourceId='$resource_id', instanceId='$instance_id'); completing idempotently."
fi

if [ -n "$port" ] && [ -n "$host_key_pub" ]; then
  read -r key_type key_b64 <<< "$host_key_pub"
  if [ -n "$key_type" ] && [ -n "$key_b64" ]; then
    known_hosts_remove_if_matching "[127.0.0.1]:${port}" "$key_type" "$key_b64"
  fi
fi

if [ -n "$instance_id" ]; then
  delete_instance_record "$instance_id"
fi

jq -n \
  --arg status "$([ "$removed" = "true" ] && echo "destroyed" || echo "already_absent")" \
  --arg resourceId "${cid:-$resource_id}" \
  --arg instanceId "$instance_id" \
  --argjson removed "$removed" \
  '{ status: $status, resourceId: $resourceId, instanceId: $instanceId, removed: $removed }'
