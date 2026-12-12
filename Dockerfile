# syntax=docker/dockerfile:1

# Default only silences the InvalidDefaultArgInFrom lint; CI always passes
# the real pin from versions.env (single source of truth).
ARG CODE_SERVER_VERSION=4.135.0
FROM ghcr.io/coder/code-server:${CODE_SERVER_VERSION}

ARG OPENCODE_VERSION

USER root

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        vim \
        python3 \
        python3-pip \
        python3-venv \
        python-is-python3 \
        build-essential \
        python3-dev \
        tzdata \
        unzip \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/pip3 /usr/local/bin/pip

# Node.js 22 LTS (official build - apt's nodejs is too old for @actual-app/cli).
# Includes npm; build-essential/python3-dev above satisfy node-gyp native builds.
ARG NODE_VERSION=22.23.3
RUN ARCH="$(uname -m | sed 's/x86_64/x64/; s/aarch64/arm64/')" \
    && curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${ARCH}.tar.gz" \
       | tar -xz -C /usr/local --strip-components=1 \
    && node --version && npm --version

# Bake in opencode plugins and CLI tools (available offline at runtime).
# NODE_PATH lets Node/Bun resolve globally-installed packages by name.
RUN npm install -g --no-audit --no-fund \
        @dietrichgebert/ponytail@4.10.3 \
        @actual-app/cli@26.10.0 \
        @anthropic-ai/claude-code@2.1.325 \
    && npm cache clean --force
ENV NODE_PATH="/usr/local/lib/node_modules:/usr/lib/node_modules"
# Claude Code is pinned and root-owned, so the runtime user can't self-update.
# Disable the background updater instead of failing on every launch.
ENV DISABLE_AUTOUPDATER=1

# Install the pinned opencode release (kept at a fixed path so the wrapper
# below can invoke the real binary). opencode 2.x uses the v2 installer.
RUN HOME=/usr/local/share/opencode-install \
    curl -fsSL https://opencode.ai/v2/install | HOME=/usr/local/share/opencode-install bash -s -- --version "${OPENCODE_VERSION}" \
    && mkdir -p /usr/local/lib/opencode \
    && cp /usr/local/share/opencode-install/.opencode/bin/opencode /usr/local/lib/opencode/opencode \
    && chmod +x /usr/local/lib/opencode/opencode \
    && /usr/local/lib/opencode/opencode --version | grep -q "${OPENCODE_VERSION}"

# opencode wrapper: when OPENCODE_WEB is enabled, `opencode` in the terminal
# attaches to the container's opencode web server so TUI and web interface
# share sessions and state; otherwise it behaves like the real binary.
COPY scripts/opencode-wrapper.sh /usr/local/bin/opencode
RUN chmod +x /usr/local/bin/opencode

# OSC 52 clipboard fix: makes terminal clipboard writes (opencode drag-select
# copy, tmux, etc.) reach the real browser clipboard in code-server's web
# client. See patches/osc52-web.sh. The build fails if the upstream bundle no
# longer matches the pattern, so updates cannot silently regress.
COPY patches/osc52-web.sh /tmp/osc52-web.sh
RUN BUNDLE="$(grep -rlF '"selection":"clipboard"' /usr/lib/code-server/lib/vscode/out/ 2>/dev/null | head -1)" \
    && [ -n "$BUNDLE" ] \
    && bash /tmp/osc52-web.sh "$BUNDLE" \
    && rm /tmp/osc52-web.sh

# Startup hooks (run after fixuid, before code-server, as the runtime user).
# The base image's default ENTRYPOINTD location is under $HOME, which is
# shadowed by the mounted volume, so it is moved to /usr/local/share/entrypoint.d.
COPY scripts/entrypointd/ /usr/local/share/entrypoint.d/
RUN chmod +x /usr/local/share/entrypoint.d/*
ENV ENTRYPOINTD=/usr/local/share/entrypoint.d

# Ponytail skills (lazy-senior-dev mode for opencode), kept outside the volume;
# the 15-ponytail-skills hook symlinks them into ~/.config/opencode/skills.
COPY ponytail/skills/ /usr/local/share/opencode/skills/
ENV EDITOR=nano
ENV VISUAL=nano

# Wrapper entrypoint: enables PUID/PGID as plain environment variables.
# Must start as root so the wrapper can remap the built-in "coder" user and
# fix home-mount ownership; it then drops privileges via setpriv before the
# stock entrypoint runs. (The base image sets User=1000, which would skip the
# remap entirely and break write access to the mounted home.)
COPY scripts/entrypoint-wrapper.sh /usr/local/bin/entrypoint-wrapper.sh
RUN chmod +x /usr/local/bin/entrypoint-wrapper.sh
ENTRYPOINT ["/usr/local/bin/entrypoint-wrapper.sh"]

# Clipboard wrappers: xclip/xsel in the image route clipboard writes to
# code-server's --stdin-to-clipboard channel so TUI apps (opencode) copy into
# the real browser clipboard. Installed before any system copy of the tools.
COPY scripts/clipboard-wrappers/ /usr/local/bin/
RUN chmod +x /usr/local/bin/xclip /usr/local/bin/xsel

USER root
