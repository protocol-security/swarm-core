FROM debian:trixie-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    ca-certificates \
    clang \
    make \
    jq \
    sudo \
    unzip \
    openssh-client \
    && rm -rf /var/lib/apt/lists/*
COPY lib/evidence-reader.c /tmp/evidence-reader.c
RUN clang -std=c11 -O2 -Wall -Wextra -Werror \
    /tmp/evidence-reader.c -o /usr/local/bin/swarm-evidence-reader \
    && rm /tmp/evidence-reader.c


# Claude Code refuses --dangerously-skip-permissions as root.
RUN useradd -m -s /bin/bash agent \
    && echo "agent ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/agent
USER agent

# Language toolchains are installed by SWARM_SETUP, not here.

# Comma-separated list of drivers whose CLIs should be installed.
# swarm derives this from the config and passes it as --build-arg.
ARG SWARM_AGENTS=claude-code
LABEL swarm-core.drivers="${SWARM_AGENTS}"

# --- Claude Code CLI (default) ---
ARG CLAUDE_CODE_VERSION=
RUN if echo ",$SWARM_AGENTS," | grep -q ",claude-code,"; then \
        curl -fsSL https://claude.ai/install.sh -o /tmp/claude-install.sh \
        && bash /tmp/claude-install.sh ${CLAUDE_CODE_VERSION:+$CLAUDE_CODE_VERSION} \
        && rm /tmp/claude-install.sh; \
    fi
ENV PATH="/home/agent/.local/bin:${PATH}"

# --- Antigravity CLI ---
RUN if echo ",$SWARM_AGENTS," | grep -q ",antigravity-cli,"; then \
        curl -fsSL https://antigravity.google/cli/install.sh \
            -o /tmp/agy-install.sh \
        && bash /tmp/agy-install.sh \
        && rm /tmp/agy-install.sh; \
    fi

# --- Node.js (shared by Codex CLI and Pi) ---
USER root
RUN if echo ",$SWARM_AGENTS," | grep -qE ",(codex-cli|pi),"; then \
        curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
        && apt-get install -y --no-install-recommends nodejs \
        && rm -rf /var/lib/apt/lists/*; \
    fi

# --- Codex CLI ---
ARG CODEX_CLI_VERSION=
RUN if echo ",$SWARM_AGENTS," | grep -q ",codex-cli,"; then \
        npm install -g "@openai/codex${CODEX_CLI_VERSION:+@$CODEX_CLI_VERSION}" \
        && mkdir -p /home/agent/.codex \
        && chown agent:agent /home/agent/.codex; \
    fi

# --- Pi ---
ARG PI_VERSION=
RUN if echo ",$SWARM_AGENTS," | grep -q ",pi,"; then \
        apt-get update \
        && apt-get install -y --no-install-recommends fd-find ripgrep \
        && ln -s /usr/bin/fdfind /usr/local/bin/fd \
        && rm -rf /var/lib/apt/lists/* \
        && npm install -g --ignore-scripts \
            "@earendil-works/pi-coding-agent${PI_VERSION:+@$PI_VERSION}"; \
    fi
USER agent

# Trust mounted bare repos and allow file:// transport for submodules.
RUN git config --global --add safe.directory '*' \
    && git config --global protocol.file.allow always

COPY --chmod=755 lib/harness.sh /harness.sh
COPY --chmod=755 lib/interactive.sh /interactive.sh
COPY --chmod=755 lib/signing.sh /signing.sh
COPY --chmod=755 lib/submodules.sh /submodules.sh
COPY --chmod=755 lib/activity-filter.sh /activity-filter.sh
COPY --chmod=755 lib/probe.sh /probe.sh
COPY --chmod=755 lib/target-checkout.sh /usr/local/bin/swarm-target-checkout
COPY --chmod=644 lib/agent-system-prompt /agent-system-prompt
COPY --chmod=644 VERSION /swarm-version
COPY --chmod=755 lib/drivers/ /drivers/

WORKDIR /workspace

ENTRYPOINT ["/harness.sh"]
