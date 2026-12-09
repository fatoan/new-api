#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-ssh-common.sh
source "$SCRIPT_DIR/docker-ssh-common.sh"

require_cmds docker jq git python3

base_name="$(env_value ORCA_DOCKER_SSH_BASE_NAME baseName "orca-new-api")"
toolchain_image="$(env_value ORCA_DOCKER_SSH_TOOLCHAIN_IMAGE toolchainImage "${base_name}-toolchain:local")"
base_image="$(env_value ORCA_DOCKER_SSH_BASE_IMAGE baseImage "${base_name}-base:local")"
repo_url="$(env_value ORCA_DOCKER_SSH_REPO_URL repoUrl "$(default_repo_url)")"
repo_ref="$(env_value ORCA_DOCKER_SSH_REPO_REF repoRef "main")"
project_root="$(env_value ORCA_DOCKER_SSH_PROJECT_ROOT projectRoot "/workspace/new-api")"
ssh_username="$(env_value ORCA_DOCKER_SSH_USERNAME username "dev")"
allowed_git_host="$(env_value ORCA_DOCKER_SSH_GIT_AUTH_HOST allowedGitHost "github.com")"

validate_repo_url "$repo_url"

log_info "Building local toolchain image '$toolchain_image' from $ORCA_VM_SCRIPT_DIR/Dockerfile"
docker build \
  --build-arg "DOCKER_HUB=${ORCA_DOCKER_SSH_BUILD_REGISTRY:-docker.io}" \
  --file "$ORCA_VM_SCRIPT_DIR/Dockerfile" \
  --tag "$toolchain_image" \
  "$ORCA_VM_SCRIPT_DIR" >&2

verify_image_entrypoint "$toolchain_image"

build_container_name="$(sanitize_name "${base_name}-build-$$")"
build_cid=""

cleanup_build_container() {
  if [ -n "$build_cid" ] && verify_managed_container "$build_cid" base-build; then
    docker rm -f "$build_cid" >&2 || log_err "Failed to clean up base-build container '$build_cid'."
  fi
}
trap cleanup_build_container EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log_info "Starting temporary build container '$build_container_name' (sshd disabled, no secrets in container env)"
build_cid="$(docker create \
  --name "$build_container_name" \
  --label "orca.managed=true" \
  --label "orca.provider=${ORCA_VM_PROVIDER}" \
  --label "orca.repo=${ORCA_VM_REPO_NAME}" \
  --label "orca.role=base-build" \
  --entrypoint /bin/sleep \
  "$toolchain_image" infinity)"
verify_managed_container "$build_cid" base-build
docker start "$build_cid" >&2

log_info "Cloning/syncing repository '$repo_url' (ref '$repo_ref') into '$project_root'"
run_git_sync_in_container "$build_cid" "$ssh_username" "$project_root" "$repo_url" "$repo_ref" "$allowed_git_host"

log_info "Pre-warming Go module caches and frontend dependencies inside build container"
docker exec -u "$ssh_username" "$build_cid" bash -lc '
  set -euo pipefail
  project_root="$1"
  cd "$project_root"

  GOWORK=off go mod download >&2
  (cd relaykit && GOWORK=off go mod download) >&2
  (cd tokenkit && GOWORK=off go mod download) >&2
  (cd pluginkit && GOWORK=off go mod download) >&2

  if [ ! -f web/dist/index.html ]; then
    mkdir -p web/dist
    printf "%s\n" "<!doctype html><html><head><title>dev</title></head><body>use frontend dev server</body></html>" > web/dist/index.html
  fi

  (
    cd web
    if ! timeout --kill-after=10s 7m bun install --frozen-lockfile --network-concurrency=16; then
      printf "%s\n" "Bun install failed; retrying against the same cache with lower network concurrency." >&2
      timeout --kill-after=10s 7m bun install --frozen-lockfile --prefer-offline --network-concurrency=4
    fi
  ) >&2

  go version >&2
  bun --version >&2
  node --version >&2
  npm --version >&2
  claude --version >&2
  gh --version >&2
  git --version >&2
  make --version | head -n 1 >&2
  jq --version >&2
  sqlite3 --version >&2
  du -sh "$(go env GOMODCACHE)" "$BUN_INSTALL_CACHE_DIR" web/node_modules >&2
' -- "$project_root"

log_info "Sanitizing build container before local commit (ensuring no SSH host keys or credentials)"
docker exec -u root "$build_cid" bash -lc '
  set -euo pipefail
  ssh_user="$1"
  user_home="$(getent passwd "$ssh_user" | cut -d: -f6)"
  rm -f /etc/ssh/ssh_host_*
  rm -f /tmp/orca-git-askpass.*
  rm -f "$user_home/.ssh/authorized_keys"
  rm -rf "$user_home/.claude" "$user_home/.config/orca" "$user_home/.config/gh"
  if ls -A /etc/ssh/ssh_host_* >/dev/null 2>&1; then
    echo "SSH host keys still present in base container" >&2
    exit 1
  fi
' -- "$ssh_username"

verify_container_env_clean "$build_cid" false

log_info "Stopping build container and committing local base image '$base_image'"
docker stop "$build_cid" >&2
docker commit \
  --change "ENTRYPOINT [\"${ORCA_VM_ENTRYPOINT}\"]" \
  --change 'CMD []' \
  --change "WORKDIR ${project_root}" \
  "$build_cid" "$base_image" >&2

verify_image_entrypoint "$base_image"
base_image_id="$(docker image inspect "$base_image" --format '{{.Id}}')"

docker rm -f "$build_cid" >&2
build_cid=""
trap - EXIT

patch_json="$(jq -n \
  --arg provider "$ORCA_VM_PROVIDER" \
  --arg baseName "$base_name" \
  --arg toolchainImage "$toolchain_image" \
  --arg baseImage "$base_image" \
  --arg baseImageId "$base_image_id" \
  --arg projectRoot "$project_root" \
  --arg repoUrl "$repo_url" \
  --arg repoRef "$repo_ref" \
  --arg username "$ssh_username" \
  --arg allowedGitHost "$allowed_git_host" \
  '{
    provider: $provider,
    baseName: $baseName,
    toolchainImage: $toolchainImage,
    baseImage: $baseImage,
    baseImageId: $baseImageId,
    authImage: "",
    authImageId: "",
    authSourceSnapshotId: "",
    snapshotId: "",
    authenticated: false,
    authContainerName: null,
    authContainerId: null,
    projectRoot: $projectRoot,
    repoUrl: $repoUrl,
    repoRef: $repoRef,
    username: $username,
    allowedGitHost: $allowedGitHost
  }')"

state_merge "$patch_json"
log_info "Base image '$base_image' ($base_image_id) ready. Claude Code model access is injected at container runtime by create/resume when a Magpie gateway key is available on the host; no auth image stage is needed."
cat "$ORCA_VM_STATE_FILE"
