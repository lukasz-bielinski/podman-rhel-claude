# Secure model

How this image runs Claude Code safely. Defense in depth: the container is the outer
sandbox, an enforced Claude policy is the inner guard, and the OpenShift MCP access is
read-only by default.

## Layers

| Layer | Control |
|---|---|
| **Container** | Rootless podman, non-root `claude` user, `userns keep-id`; build-time proxy cleared from the runtime image; auto-updater off (version via rebuild). |
| **Secrets** | MCP bearer token mounted as a **read-only file** (`/run/secrets/ocp-mcp-token`), not baked in / not in env. `.env` and `secrets/` are gitignored. |
| **Claude policy** | `managed-settings.json` template — **opt-in** (the Dockerfile COPY is commented out for now) — see below. |
| **MCP / cluster** | Server runs `read_only=true`; identity is a dedicated read-only SA token (not your admin token); `denied_resources` hides Secrets/RBAC/OAuth tokens. See `openshift-mcp/`. |

## Managed Claude policy — `managed-settings.json` (opt-in)

> **Status: not enforced by default.** The policy lives in the repo as `managed-settings.json`
> but the Dockerfile `COPY` to `/etc/claude-code/managed-settings.json` is **commented out**.
> To enforce it, uncomment that line and rebuild.

**Why the managed path?** Claude Code resolves settings in a hierarchy —
**managed (enforced) > CLI flags > project (`.claude/`) > user (`~/.claude/`)**. A file at
`/etc/claude-code/managed-settings.json` sits at the top: it takes precedence over user and
project settings and **cannot be overridden or removed from inside the container**. That's why
it's baked into the image at the managed path rather than dropped in `~/.claude` — if it lived
in home, the user could edit it and the policy would be meaningless.

Balanced posture (when enabled):

- **`permissions.deny` (Read)** — secret paths: `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.azure`,
  `~/.kube`, `/run/secrets/**` (the MCP token), `~/.git-credentials`, `~/.config/gh`,
  `~/.npmrc`. The model can't slurp these via the Read tool.
- **`permissions.deny` (Edit)** — `~/.bashrc`, `~/.zshrc`, `~/.profile` (anti-backdoor).
- **`permissions.ask`** — destructive cluster ops prompt first: `oc/kubectl delete`,
  `oc adm`, `helm uninstall/delete`, `argocd app delete`, `rm -rf`, `kubectl-rook_ceph`.
- **`enableAllProjectMcpServers: false`** — a cloned repo's `.mcp.json` is **not**
  auto-loaded, so a hostile repo can't inject an MCP server.

### Notes & sharp edges
- Deny on `Read(/run/secrets/**)` stops the *Read tool*; the connect step reads the token via
  Bash `cat` (a separate gate). Tighten by also gating Bash if you want the token never read.
- `Read(~/.kube/**)` is denied for the model, but `oc`/`kubectl` in Bash still work (they read
  the file directly, not through the Read tool).
- To relax/tighten, edit `managed-settings.json` and rebuild. Don't move it to `~/.claude` —
  that would make it user-overridable, defeating the point.

## What this is NOT
- Not a substitute for cluster RBAC — the SA token's permissions are the real ceiling
  (`openshift-mcp/write-access.md`).
- Compose `no-new-privileges` / `cap_drop: ALL` are **not** enabled because the container
  ships passwordless `sudo` (for `dnf`/install-deps). If you drop sudo, enable both.
