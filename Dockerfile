# Claude Code — native install from Anthropic's official script
# Docs: https://docs.anthropic.com/en/docs/claude-code
#
# Channel `latest` — newest release at build time (alternative: `stable`,
# lags ~2 weeks behind due to Anthropic's soak-testing before promotion).
# Auto-updater disabled (DISABLE_AUTOUPDATER) — version is bumped via image rebuild.
#
# podman variant on a Red Hat base (UBI9 by default). Build goes through the
# corporate proxy (HTTPS_PROXY); pulling the base from registry.redhat.io needs an
# auth file (REGISTRY_AUTH_FILE) — both are configured in build.env (see README).
# Build:   make build   (or: make build-no-cache)
# Version: podman run --rm claude-code claude --version
# Zsh:     podman run -it --rm -v "$PWD:/workspace" -w /workspace claude-code zsh
# Claude:  podman run -it --rm -v "$PWD:/workspace" -w /workspace claude-code claude

# Red Hat base image. UBI9 (registry.access.redhat.com) needs no auth; override with
# BASE_IMAGE=registry.redhat.io/rhel9/rhel (or .../ubi9/ubi) to pull via your
# subscription + REGISTRY_AUTH_FILE.
ARG BASE_IMAGE=registry.access.redhat.com/ubi9/ubi:latest
FROM ${BASE_IMAGE}

ARG UID=1000
ARG GID=1000

# Build-time proxy (corporate network). Passed via `--build-arg`, or
# auto-forwarded by podman (--http-proxy=true, the default).
# Promoted to ENV so EVERY RUN (curl, dnf, npm, git, the bun/uv/claude install
# scripts) honors the proxy. Cleared at the end of the file (before CMD) so the
# runtime image carries NO proxy (the home-lab has none and the address would be
# unreachable).
ARG HTTP_PROXY
ARG HTTPS_PROXY
ARG NO_PROXY
ARG http_proxy
ARG https_proxy
ARG no_proxy
ENV HTTP_PROXY=${HTTP_PROXY} HTTPS_PROXY=${HTTPS_PROXY} NO_PROXY=${NO_PROXY} \
    http_proxy=${http_proxy} https_proxy=${https_proxy} no_proxy=${no_proxy}

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=Europe/Zurich

# EPEL for packages absent from BaseOS/AppStream (ripgrep).
# curl is omitted — UBI ships curl-minimal, which provides /usr/bin/curl (adding
# `curl` would conflict). zsh/jq come from AppStream. Node.js is NOT taken from the UBI
# module stream (defaults to the EOL nodejs:18 with npm 8) — installed from nodejs.org below.
RUN dnf -y install dnf-plugins-core \
    && dnf -y install https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm \
    && dnf -y install --setopt=install_weak_deps=False --setopt=tsflags=nodocs \
        ca-certificates \
        git \
        jq \
        python3 \
        python3-pip \
        openssh-clients \
        ripgrep \
        sudo \
        tzdata \
        unzip \
        zsh \
    && dnf clean all \
    && rm -rf /var/cache/dnf

# Node.js — latest LTS straight from nodejs.org (the UBI module stream lags; its default is
# the EOL nodejs:18 + npm 8). Resolving the newest LTS at build time means every rebuild gets
# the current patched release (fewer CVEs) and a recent bundled npm. Even-major LTS only — not
# the short-lived "Current" line. .tar.gz avoids needing xz; strip-1 lands bin/ in /usr/local.
RUN ARCH="$(uname -m)"; case "$ARCH" in x86_64) NARCH=x64;; aarch64) NARCH=arm64;; *) echo "unsupported arch $ARCH" >&2; exit 1;; esac \
    && ver="$(curl -fsSL https://nodejs.org/dist/index.json | jq -r '[.[] | select(.lts != false)][0].version')" \
    && curl -fsSL "https://nodejs.org/dist/${ver}/node-${ver}-linux-${NARCH}.tar.gz" -o /tmp/node.tar.gz \
    && tar --no-same-owner --strip-components=1 \
           --exclude='*/CHANGELOG.md' --exclude='*/LICENSE' --exclude='*/README.md' \
           -xzf /tmp/node.tar.gz -C /usr/local \
    && rm -f /tmp/node.tar.gz \
    && node --version && npm --version

# Pin container clock to TZ (set above). tzdata + localtime symlink so date/logs use Europe/Zurich, not UTC.
RUN ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime \
    && echo "${TZ}" > /etc/timezone

# claude-mem runtime: Bun (HTTP API/worker) and uv (Python provider).
# These self-install when missing, but we bake them in to avoid re-installing
# on every container start.
RUN curl -fsSL https://bun.sh/install | BUN_INSTALL=/usr/local bash \
    && bun --version
RUN curl -LsSf https://astral.sh/uv/install.sh | UV_INSTALL_DIR=/usr/local/bin sh \
    && uv --version

# claude-mem CLI — pre-baked into the image (global npm under /usr/local, NOT the
# bind-mounted ~/.npm-global) so the one-time `claude-mem install` runs OFFLINE at runtime
# (the runtime image has no proxy). Plugin hooks/data still live in the mounted ~/.claude /
# ~/.claude-mem and persist on the host; run `claude-mem install` once. See README.
RUN npm install -g --prefix /usr/local claude-mem \
    && command -v claude-mem

# kubectl (binary from dl.k8s.io). RHEL has no dpkg, so map `uname -m` to the Go arch.
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && curl -fsSL "https://dl.k8s.io/release/$(curl -fsSL https://dl.k8s.io/release/stable.txt)/bin/linux/${ARCH}/kubectl" -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl

# argocd CLI (same arch mapping)
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && curl -fsSL "https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-${ARCH}" -o /usr/local/bin/argocd \
    && chmod +x /usr/local/bin/argocd

# oc — OpenShift CLI (from the official Red Hat mirror). The amd64 tarball is the
# unsuffixed one; aarch64 uses the `-arm64` suffix. Tarball also ships kubectl, but we
# already have it above, so we extract only `oc`.
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) OC_ARCH="";; aarch64) OC_ARCH="-arm64";; *) echo "unsupported arch ${ARCH} for oc" >&2; exit 1;; esac \
    && curl -fsSL "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux${OC_ARCH}.tar.gz" -o /tmp/oc.tar.gz \
    && tar --no-same-owner -xzf /tmp/oc.tar.gz -C /usr/local/bin oc \
    && rm -f /tmp/oc.tar.gz \
    && oc version --client

# --- SRE / dev / ODF-Ceph tooling --------------------------------------------------
# Versions pinned only for assets whose GitHub filename is version-suffixed (bump here;
# Renovate can track them). yq uses a stable `latest/download` URL; helm/tkn come from the
# Red Hat client mirror (same host as oc above). Tarballs are extracted with find+install so
# the layout (flat vs nested) doesn't matter.
ARG KUSTOMIZE_VERSION=5.8.1
ARG STERN_VERSION=1.34.0
ARG ROOK_CEPH_VERSION=0.9.6

# yq (mikefarah) — YAML/JSON wrangling
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && curl -fsSL "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_${ARCH}" -o /usr/local/bin/yq \
    && chmod +x /usr/local/bin/yq && yq --version

# helm + tkn (OpenShift Pipelines CLI) — Red Hat client mirror
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && for t in helm/latest/helm-linux-${ARCH}.tar.gz:helm pipeline/latest/tkn-linux-${ARCH}.tar.gz:tkn; do \
         url="${t%%:*}"; bin="${t##*:}"; mkdir -p /tmp/x \
         && curl -fsSL "https://mirror.openshift.com/pub/openshift-v4/clients/${url}" -o /tmp/x/a.tgz \
         && tar --no-same-owner -xzf /tmp/x/a.tgz -C /tmp/x \
         && find /tmp/x -type f \( -name "${bin}" -o -name "${bin}-linux-${ARCH}" \) -exec install -m0755 {} "/usr/local/bin/${bin}" \; \
         && rm -rf /tmp/x; \
       done \
    && helm version && tkn version

# kustomize (kubernetes-sigs; tag is `kustomize/vX`, URL-encoded path)
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && curl -fsSL "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/kustomize_v${KUSTOMIZE_VERSION}_linux_${ARCH}.tar.gz" -o /tmp/k.tgz \
    && tar --no-same-owner -xzf /tmp/k.tgz -C /usr/local/bin kustomize && rm -f /tmp/k.tgz \
    && kustomize version

# stern (multi-pod log tail)
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && mkdir -p /tmp/x \
    && curl -fsSL "https://github.com/stern/stern/releases/download/v${STERN_VERSION}/stern_${STERN_VERSION}_linux_${ARCH}.tar.gz" -o /tmp/x/a.tgz \
    && tar --no-same-owner -xzf /tmp/x/a.tgz -C /tmp/x \
    && find /tmp/x -type f -name stern -exec install -m0755 {} /usr/local/bin/stern \; \
    && rm -rf /tmp/x && stern --version

# kubectl-rook-ceph (run `ceph`/`rados` against ODF via the rook-ceph operator).
# Installed under the kubectl-plugin name (underscore) so `kubectl rook-ceph …`/`oc rook-ceph …`
# works, plus a dashed symlink for direct calls.
RUN ARCH="$(uname -m)"; case "${ARCH}" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac \
    && mkdir -p /tmp/x \
    && curl -fsSL "https://github.com/rook/kubectl-rook-ceph/releases/download/v${ROOK_CEPH_VERSION}/kubectl-rook-ceph_v${ROOK_CEPH_VERSION}_linux_${ARCH}.tar.gz" -o /tmp/x/a.tgz \
    && tar --no-same-owner -xzf /tmp/x/a.tgz -C /tmp/x \
    && find /tmp/x -type f -name 'kubectl-rook-ceph' -exec install -m0755 {} /usr/local/bin/kubectl-rook_ceph \; \
    && ln -sf kubectl-rook_ceph /usr/local/bin/kubectl-rook-ceph \
    && rm -rf /tmp/x && test -x /usr/local/bin/kubectl-rook_ceph

# Red Hat ODF CLI from a tarball you drop into the build context
# (odf-cli-linux-amd64.tar.gz — entitled binary, gitignored so it never reaches GitHub).
# Optional: the README sentinel keeps the COPY from failing when the tarball is absent, and
# the RUN then skips cleanly (image just won't have `odf`).
COPY README.md odf-cli-linux-amd64.tar.g[z] /tmp/odf/
RUN if [ -f /tmp/odf/odf-cli-linux-amd64.tar.gz ]; then \
      tar --no-same-owner -xzf /tmp/odf/odf-cli-linux-amd64.tar.gz -C /tmp/odf \
      && find /tmp/odf -type f \( -name odf -o -name 'odf-*' \) ! -name '*.tar.gz' -exec install -m0755 {} /usr/local/bin/odf \; \
      && ln -sf odf /usr/local/bin/oc-odf && ln -sf odf /usr/local/bin/kubectl-odf \
      && test -x /usr/local/bin/odf && echo "odf CLI baked from build context"; \
    else echo "no odf-cli tarball in build context — skipping odf CLI"; fi \
    && rm -rf /tmp/odf

# --- Google Chrome + Playwright: DISABLED (kept for reference) ---------------------
# Uncomment to re-enable headless browsing / page scraping. On a Red Hat base the
# Chrome deps (nss, alsa-lib, liberation-fonts, …) come from AppStream/EPEL via dnf;
# `--with-deps` for Playwright is then unnecessary because Chrome already pulls the .so
# libraries. Chrome is x86_64-only — on aarch64 use Chromium from Playwright instead.
# Running headless as non-root: chrome --headless --no-sandbox --disable-dev-shm-usage
#
# RUN ARCH="$(uname -m)" \
#     && if [ "${ARCH}" != "x86_64" ]; then \
#          echo "Google Chrome is x86_64-only; this image builds on ${ARCH}. Use Chromium (e.g. playwright)." >&2; \
#          exit 1; \
#        fi \
#     && curl -fsSL -o /tmp/google-chrome.rpm https://dl.google.com/linux/direct/google-chrome-stable_current_x86_64.rpm \
#     && dnf -y install --setopt=tsflags=nodocs /tmp/google-chrome.rpm \
#     && rm -f /tmp/google-chrome.rpm \
#     && dnf clean all \
#     && rm -rf /var/cache/dnf \
#     && google-chrome-stable --version
#
# Entry point for tools that look up the binary (puppeteer/playwright honor CHROME_BIN).
# ENV CHROME_BIN=/usr/bin/google-chrome-stable
#
# Playwright (automation/scraping API). Installed into /usr/local — user `claude`'s
# global npm (~/.npm-global) is bind-mounted from the host and would shadow the image
# layer. Playwright browsers land in a fixed /ms-playwright (PLAYWRIGHT_BROWSERS_PATH),
# because the runtime user would otherwise look in ~/.cache, which is not persisted.
# NODE_PATH points at the global module dir so `require('playwright')` works from any script.
# ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
#     NODE_PATH=/usr/local/lib/node_modules
# RUN npm install -g --prefix /usr/local playwright \
#     && playwright install chromium \
#     && chmod -R a+rX /ms-playwright
# --- end Chrome + Playwright -------------------------------------------------------

# Before install: the launcher lands in ~/.local/bin — so `claude install` does not warn about a missing PATH.
ENV PATH="/root/.local/bin:${PATH}"

# Auto-updater OFF: in a container an update would not survive a restart and fails
# on every start (install_failed). Version is controlled by image rebuilds (latest channel).
ENV DISABLE_AUTOUPDATER=1

# Fetches install.sh from claude.ai; the script downloads the manifest and binary from
# the Anthropic GCS bucket. Channel: latest | stable | e.g. 2.1.101
# The build runs as root, so the binary lands in /root/.local/bin/ — we copy it to
# /usr/local/bin/ because the runtime user is `claude`, whose /home/claude/.local
# is a bind mount from the host (docker-compose) that shadows the image layer.
RUN curl -fsSL https://claude.ai/install.sh | bash -s latest \
    && cp /root/.local/bin/claude /usr/local/bin/claude

# Managed (enforced) Claude Code policy — OPT-IN, disabled for now. When enabled, this file
# lands at the managed-settings path, the top of Claude Code's settings hierarchy (managed >
# CLI > project > user), so it can't be overridden from inside the container. To enforce it,
# uncomment the COPY below and rebuild. Rationale + the policy itself: see secure-model.md.
# COPY managed-settings.json /etc/claude-code/managed-settings.json

# Create user `claude` with the UID/GID passed via build args. UBI has no conflicting
# uid-1000 user (unlike Ubuntu), so no userdel is needed. RHEL's admin group is `wheel`.
RUN if ! getent group "${GID}" >/dev/null; then groupadd -g "${GID}" claude; fi \
    && useradd -m -u "${UID}" -g "${GID}" -s /usr/bin/zsh claude \
    && usermod -aG wheel claude \
    && printf 'claude ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-claude \
    && chmod 0440 /etc/sudoers.d/90-claude

# Launcher expected at ~/.local/bin/claude (claude doctor warns otherwise). Symlink to the
# image binary; under docker-compose the bind mount shadows this, so the same symlink is
# kept in the mounted dir on the host (./.claude/local/bin/claude).
RUN mkdir -p /home/claude/.local/bin \
    && ln -s /usr/local/bin/claude /home/claude/.local/bin/claude \
    && chown -R claude:"${GID}" /home/claude/.local

ENV PATH="/home/claude/.local/bin:/home/claude/.npm-global/bin:${PATH}"
USER claude
# Oh My Zsh (no shell prompt); plugins: git, colored man, archives, history, sudo, dir jumps,
# suggestions (zsh-users), syntax highlighting — the last one must be at the end of the list.
ENV ZSH=/home/claude/.oh-my-zsh \
    RUNZSH=no \
    CHSH=no
RUN npm config set prefix /home/claude/.npm-global
RUN sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended \
    && git clone --depth=1 https://github.com/zsh-users/zsh-autosuggestions \
        /home/claude/.oh-my-zsh/custom/plugins/zsh-autosuggestions \
    && git clone --depth=1 https://github.com/zsh-users/zsh-syntax-highlighting \
        /home/claude/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting \
    && sed -i 's/^plugins=(.*)$/plugins=(git ssh-agent colored-man-pages extract history-substring-search sudo z zsh-autosuggestions zsh-syntax-highlighting)/' /home/claude/.zshrc \
    && echo 'zstyle :omz:plugins:ssh-agent identities claude-id_ed25519' >> /home/claude/.zshrc \
    && echo 'zstyle :omz:plugins:ssh-agent ssh-add-args -q' >> /home/claude/.zshrc

ENV SHELL=/usr/bin/zsh

# Drop build-time proxy from the runtime image — the corporate proxy is unreachable at runtime.
# Must come AFTER the last network-fetching step (npm/git clone above) and before CMD.
ENV HTTP_PROXY= HTTPS_PROXY= NO_PROXY= http_proxy= https_proxy= no_proxy=

WORKDIR /workspace

# By default only verification; shell: `podman run -it … zsh`; Claude: `… claude`
CMD ["claude", "--version"]

# claude --model claude-opus-4-8 --effort xhigh
