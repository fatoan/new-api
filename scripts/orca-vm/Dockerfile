ARG GO_VERSION=1.26.10
ARG BUN_VERSION=1.4.4
ARG NODE_VERSION=24.10.0
ARG CLAUDE_CODE_VERSION=latest
ARG DOCKER_HUB=docker.io

FROM ${DOCKER_HUB}/library/golang:${GO_VERSION}-bookworm AS go-toolchain
FROM ${DOCKER_HUB}/oven/bun:${BUN_VERSION} AS bun-toolchain
FROM ${DOCKER_HUB}/library/node:${NODE_VERSION}-bookworm-slim AS node-toolchain

FROM ${DOCKER_HUB}/library/debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive
ARG DEV_USER=dev
ARG DEV_UID=1000
ARG DEV_GID=1000
ARG CLAUDE_CODE_VERSION=latest

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        curl \
        git \
        gnupg \
        jq \
        less \
        libasan8 \
        locales \
        make \
        openssh-client \
        openssh-server \
        procps \
        ripgrep \
        sqlite3 \
        sudo \
        tzdata \
        unzip \
        wget \
        xz-utils \
    && rm -f /etc/ssh/ssh_host_* \
    && sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
    && locale-gen \
    && mkdir -p -m 0755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/* \
    && update-ca-certificates

# Install Go, Bun, and Node.js toolchains matching repository manifests
COPY --from=go-toolchain /usr/local/go /usr/local/go
RUN ln -sf /usr/local/go/bin/go /usr/local/bin/go \
    && ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt

COPY --from=bun-toolchain /usr/local/bin/bun /usr/local/bin/bun
RUN ln -sf /usr/local/bin/bun /usr/local/bin/bunx

COPY --from=node-toolchain /usr/local/bin/node /usr/local/bin/node
COPY --from=node-toolchain /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -sf /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

# Install Claude Code CLI globally so non-interactive SSH sessions find it on PATH
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force \
    && claude --version

# Create non-root developer account unlocked for public-key SSH (password auth disabled)
RUN groupadd --gid "${DEV_GID}" "${DEV_USER}" \
    && useradd --uid "${DEV_UID}" --gid "${DEV_GID}" --create-home --shell /bin/bash "${DEV_USER}" \
    && usermod -p '*' "${DEV_USER}" \
    && printf '%s ALL=(ALL) NOPASSWD:ALL\n' "${DEV_USER}" > "/etc/sudoers.d/${DEV_USER}" \
    && chmod 0440 "/etc/sudoers.d/${DEV_USER}"

# Configure hardened key-only SSH daemon; never bake SSH host private keys into images
RUN install -d -m 0755 /etc/ssh/sshd_config.d /run/sshd \
    && printf '%s\n' \
        'Port 22' \
        'HostKey /etc/ssh/ssh_host_ed25519_key' \
        'PermitRootLogin no' \
        'PasswordAuthentication no' \
        'KbdInteractiveAuthentication no' \
        'ChallengeResponseAuthentication no' \
        'PubkeyAuthentication yes' \
        'AuthorizedKeysFile .ssh/authorized_keys' \
        "AllowUsers ${DEV_USER}" \
        'UsePAM yes' \
        'X11Forwarding no' \
        'AllowTcpForwarding yes' \
        'ClientAliveInterval 60' \
        'ClientAliveCountMax 3' \
        'AcceptEnv LANG LC_*' \
        > /etc/ssh/sshd_config.d/99-orca-docker-ssh.conf \
    && rm -f /etc/ssh/ssh_host_* \
    && test -z "$(ls -A /etc/ssh/ssh_host_* 2>/dev/null || true)"

# Configure shared developer environment for both interactive and non-interactive SSH
ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    GOPATH=/home/dev/go \
    GOMODCACHE=/home/dev/go/pkg/mod \
    GOCACHE=/home/dev/.cache/go-build \
    BUN_INSTALL_CACHE_DIR=/home/dev/.bun/install/cache \
    PATH=/home/dev/.local/bin:/home/dev/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RUN printf '%s\n' \
        'LANG="en_US.UTF-8"' \
        'LC_ALL="en_US.UTF-8"' \
        'GOPATH="/home/dev/go"' \
        'GOMODCACHE="/home/dev/go/pkg/mod"' \
        'GOCACHE="/home/dev/.cache/go-build"' \
        'BUN_INSTALL_CACHE_DIR="/home/dev/.bun/install/cache"' \
        'PATH="/home/dev/.local/bin:/home/dev/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"' \
        > /etc/environment \
    && printf '%s\n' \
        'export LANG=en_US.UTF-8' \
        'export LC_ALL=en_US.UTF-8' \
        'export GOPATH=/home/dev/go' \
        'export GOMODCACHE=/home/dev/go/pkg/mod' \
        'export GOCACHE=/home/dev/.cache/go-build' \
        'export BUN_INSTALL_CACHE_DIR=/home/dev/.bun/install/cache' \
        'export PATH="/home/dev/.local/bin:/home/dev/go/bin:/usr/local/go/bin:$PATH"' \
        > /etc/profile.d/orca-dev-env.sh \
    && chmod 0644 /etc/profile.d/orca-dev-env.sh \
    && install -d -m 0755 -o "${DEV_USER}" -g "${DEV_USER}" \
        /workspace \
        "/home/${DEV_USER}/go/bin" \
        "/home/${DEV_USER}/go/pkg/mod" \
        "/home/${DEV_USER}/.cache/go-build" \
        "/home/${DEV_USER}/.bun/install/cache" \
        "/home/${DEV_USER}/.local/bin" \
    && chown -R "${DEV_USER}:${DEV_USER}" \
        "/home/${DEV_USER}/.local" "/home/${DEV_USER}/.cache" \
        "/home/${DEV_USER}/.bun" "/home/${DEV_USER}/go" \
    && install -d -m 0700 -o "${DEV_USER}" -g "${DEV_USER}" "/home/${DEV_USER}/.ssh"

COPY entrypoint.sh /usr/local/bin/orca-docker-ssh-entrypoint
RUN chmod 0755 /usr/local/bin/orca-docker-ssh-entrypoint

EXPOSE 22
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/orca-docker-ssh-entrypoint"]
