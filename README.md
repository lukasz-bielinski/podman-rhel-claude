# podman-rhel-claude

Proxy-aware **podman** build of the Claude Code dev image on a **Red Hat (UBI9)** base.
This is the corporate-network variant of the root `Dockerfile` /
`docker-compose.yml`:

- **Red Hat base** — `registry.access.redhat.com/ubi9/ubi` by default; switch to a
  subscription image (`registry.redhat.io/rhel9/rhel`, …) via `build.env`. Packages are
  installed with `dnf` (EPEL added for `ripgrep`); admin group is `wheel`.
- **SRE / dev toolchain** — `oc`, `kubectl`, `argocd` plus `helm`, `kustomize`, `yq`, `tkn`
  (OpenShift Pipelines), `stern` (log tail), and `kubectl-rook-ceph` (Ceph/ODF). Red Hat's
  ODF CLI (`odf`) is baked from an entitled tarball you drop in the build context
  (`odf-cli-linux-amd64.tar.gz`, gitignored).
- **Secure model** — an opt-in managed Claude policy (`managed-settings.json`: denies
  secret-path reads, prompts on destructive cluster ops, blocks repo MCP auto-load). The
  Dockerfile COPY is commented out for now; enable by uncommenting. See [secure-model.md](secure-model.md).
- **Proxy-aware Dockerfile** — every build-time fetch (curl, dnf, npm, git, the
  bun/uv/claude install scripts) honors `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY`. The proxy
  is **build-time only** — cleared before `CMD`, so the runtime image carries no proxy.
- **Chrome + Playwright are disabled** — kept commented in the Dockerfile; uncomment that
  block to re-enable headless browsing.
- **`openshift-mcp/`** — operator + GitOps deploy (mcp-lifecycle-operator + `MCPServer` CR,
  Argo CD, Renovate auto-bump) of the OpenShift MCP Server so this Claude image can inspect
  an OpenShift cluster over MCP. SRE toolsets (`metrics`, `tekton`, `ossm`) enabled; see
  [openshift-mcp/README.md](openshift-mcp/README.md) and the SRE/ODF/Ceph runbook
  [openshift-mcp/sre-odf-ceph.md](openshift-mcp/sre-odf-ceph.md).

## Configure

Copy the env file template and edit it — the Makefile loads `build.env` automatically:

```sh
cp build.env.example build.env
$EDITOR build.env
```

`build.env` holds:
- **`REGISTRY_AUTH_FILE`** — path to the podman `auth.json` with your registry.redhat.io
  credentials. Create it once with `podman login registry.redhat.io` (writes the default
  `${XDG_RUNTIME_DIR}/containers/auth.json`), or point at a dedicated secrets file.
- **`BASE_IMAGE`** — the Red Hat base to build from.
- **proxy** (`HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY`) and **`UID`/`GID`**.

## Build

```sh
make build            # uses layer cache
make build-no-cache   # full rebuild from scratch
```

The Makefile exports `REGISTRY_AUTH_FILE` (so podman can pull the subscription base) and
the proxy vars (podman auto-forwards them into the build via `--http-proxy`, on by
default). Override per-invocation if needed: `make build BASE_IMAGE=registry.redhat.io/rhel9/rhel:latest`.

## Verify

```sh
podman run --rm claude-code:latest claude --version
podman run --rm claude-code:latest oc version --client

# proxy must NOT be baked into the runtime image (should print nothing):
podman run --rm claude-code:latest env | grep -i proxy
```

## Run

```sh
podman run -it --rm -v "$PWD:/workspace" -w /workspace claude-code:latest zsh
podman run -it --rm -v "$PWD:/workspace" -w /workspace claude-code:latest claude
```

### claude-mem (memory plugin)
The `claude-mem` CLI is pre-baked into the image (offline-ready). Its hooks/data live in the
bind-mounted `~/.claude` / `~/.claude-mem`, which persist on the host — so run the one-time
setup **once** inside the container and it survives `--rm` and image rebuilds:
```sh
claude-mem install
```
Updates are automatic via the plugin marketplace (needs runtime egress to GitHub — set
`HTTPS_PROXY` in the compose env on a locked-down network); `claude-mem repair` fixes a
version mismatch after an image rebuild.

## Does `docker-compose.yml` work with podman?

Yes, via `podman compose run --rm claude-code` — but two host-specific caveats are
already handled in the file:

1. **SELinux** (RHEL/Fedora host, enforcing): bind mounts carry a `:z` relabel suffix,
   otherwise the container hits `EACCES`. Harmless when SELinux is permissive/disabled.
   `:z` on `.:/workspace` relabels the whole tree — drop that one suffix if undesirable.
2. **Rootless podman**: `userns_mode: keep-id` maps the in-container `claude` user
   (uid 1000) to your host uid so it can write the bind-mounted `./.claude*` dirs. Under
   rootful podman keep-id is a no-op — remove it if you run as root.

## Network: split proxy (internet via proxy, OCP direct)

On a VM where internet needs an HTTPS proxy but the OpenShift cluster is reached directly:
Claude Code needs the proxy (to hit `api.anthropic.com`), but `oc` and the MCP connection to
the cluster must **bypass** it (the API server + MCP Route live on the internal apps domain,
unreachable through an internet proxy). Handled with `NO_PROXY` — Claude Code honors it for
**all** outbound traffic, including MCP.

Set these at **runtime** (a `.env` next to the compose, or shell env — the image cleared the
*build-time* proxy, so runtime is separate):
```sh
HTTPS_PROXY=http://proxy.corp.example:8080
HTTP_PROXY=$HTTPS_PROXY
# Bypass the proxy for OCP. Simplest broad option: the whole internal DNS suffix (covers
# api + *.apps + any internal host) plus the LAN CIDRs.
NO_PROXY=localhost,127.0.0.1,.corp.net,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16
# If the OCP ingress/API uses an internal CA (not publicly trusted), trust it too:
NODE_EXTRA_CA_CERTS=/run/secrets/ocp-ca.crt   # + uncomment the ocp-ca.crt volume mount
```
Result: Claude → Anthropic goes through the proxy; `oc` → API and Claude → MCP Route go
direct. `NO_PROXY` accepts comma/space-separated domain suffixes (leading dot), IPs, and
CIDRs.

**Whole local network?** Yes — but mind the difference:
- **DNS suffix** (e.g. `.corp.net`) bypasses proxy for every internal **hostname** under it
  (api, `*.apps`, …). This is what actually covers the Route/API, since they're reached by
  name. One entry does the job if all internal hosts share a suffix.
- **CIDR** (e.g. `10.0.0.0/8`, your LAN subnet) bypasses **IP-addressed** traffic — but it
  does **not** match a *hostname* connection (clients test NO_PROXY against the URL host, not
  a resolved IP). So CIDR alone won't bypass `ocp-mcp.…apps.corp.net`; keep the DNS suffix.

Use both together for full coverage. Avoid `NO_PROXY=*` — it also bypasses Anthropic, so
Claude loses its proxy and can't reach `api.anthropic.com`.

For most cases `make build` + `podman run` is simpler than compose.
