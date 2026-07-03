# openshift-mcp

Deploy the **OpenShift MCP Server** on a licensed OpenShift cluster using the
**operator + GitOps** model, so Claude (or any MCP client) can inspect the cluster.

- **Operator:** [`mcp-lifecycle-operator`](https://github.com/kubernetes-sigs/mcp-lifecycle-operator)
  (`mcp.x-k8s.io/v1alpha1`, `MCPServer` CRD). This is Red Hat's strategic direction — the
  OpenShift AI MCP catalog drives the *same* `MCPServer` CRs, so this is future-proof: if you
  later enable RHOAI, the catalog adopts these resources with zero rework.
- **Image:** `registry.redhat.io/openshift-mcp-tech-preview/openshift-mcp-server-rhel9:0.3`
  (RH-supported, Tech Preview; pulled via the cluster pull secret).
- **GitOps:** Argo CD (OpenShift GitOps) syncs everything; **Renovate** bumps the image tag.

> Everything here is Tech/Dev Preview — no production SLA. No MCP operator is in
> OperatorHub/OLM yet, so OLM-style auto-upgrade isn't available; GitOps + Renovate is the
> closest equivalent. When an OLM bundle ships, swap `application-operator.yaml` for a
> `Subscription`.

## Layout
```
operator/install.yaml            # vendored mcp-lifecycle-operator v0.2.0 (CRD + controller)
workload/                        # namespace, SA, RBAC, config.toml ConfigMap, MCPServer, Route
argocd/application-operator.yaml # Argo App (sync-wave 0) -> operator/
argocd/application-mcpserver.yaml# Argo App (sync-wave 1) -> workload/
renovate.json5                   # auto-bump MCPServer image tag
```

## Install (GitOps)
1. Commit this directory to the repo your OpenShift GitOps watches.
2. Set `repoURL` (and `targetRevision`/`path` if you relocate it) in both `argocd/*.yaml`.
3. Set `ingress`/Route host expectations — the Route uses the cluster's default apps domain.
4. Apply the two Applications (or let an app-of-apps pick them up):
   ```sh
   oc apply -f argocd/application-operator.yaml
   oc apply -f argocd/application-mcpserver.yaml
   ```
   Wave 0 installs the operator + CRD; wave 1 deploys the MCPServer. Argo `selfHeal`
   converges even if ordering slips.

Manual (no GitOps) equivalent:
```sh
oc apply -f operator/install.yaml
oc apply -f workload/
```

## Auth model
Default is **OAuth token passthrough** (`require_oauth = true` in the config.toml ConfigMap):
the server validates the caller's bearer token and acts **as the caller**, so cluster reads
use *your* RBAC — an exposed Route is not an open cluster-read hole. The pod SA `mcp-viewer`
only needs `system:auth-delegator` (token validation), already wired in `rbac.yaml`.

Simpler fallback (**Mode B**): set `require_oauth = false` and uncomment the `view`
ClusterRoleBinding in `rbac.yaml` — the server then uses the SA's identity for all reads.
Less secure (anyone reaching the Route gets cluster-read); restrict the Route if you use it.

Either way `read_only = true` blocks writes, and `denied_resources` hides Secrets / RBAC /
OAuth tokens.

**Write access?** We run a **single instance**, read-only by default. When you need to apply
changes, open it to *guarded write* (`disable_destructive`, a dedicated write SA, namespaced
RBAC, and HITL confirmation rules) — see **[write-access.md](write-access.md)**. Don't use
your admin identity for writes; always a dedicated SA.

## Connect Claude Code
```sh
oc -n openshift-mcp-server get route openshift-mcp-server -o jsonpath='{.spec.host}'
claude mcp add --transport http \
  --header "Authorization: Bearer $(oc whoami -t)" \
  openshift https://<route-host>/mcp
```
(Mode B has no bearer requirement, but then protect the Route.)

### Read-only token (recommended over `oc whoami -t`)
`oc whoami -t` mints a token with **your admin rights** — `read_only=true` only gates the MCP
layer, the token itself can still write. For a genuinely read-only credential, use a dedicated
ServiceAccount bound to `view`. The helper script does it idempotently and writes the token to
`../secrets/ocp-mcp-token` (the path the compose mounts):
```sh
./create-reader-token.sh                 # defaults: NS=openshift-mcp-server SA=mcp-reader ROLE=view DURATION=720h
# non-expiring instead of 30-day: DURATION= ./create-reader-token.sh
```
With OAuth passthrough the server acts AS this SA, so cluster reads are capped at `view`.
Re-run to rotate. Token is never printed; verify read-only:
`oc auth can-i create pods --as=system:serviceaccount:openshift-mcp-server:mcp-reader` → no.

### From the podman-rhel-claude container (token from a file — preferred)
`OPENSHIFT_MCP_URL` and `OPENSHIFT_MCP_TOKEN_FILE` are in `docker-compose.yml`. Put the token
in `./secrets/ocp-mcp-token` (gitignored) and uncomment the matching volume mount, then:
```sh
claude mcp add --transport http \
  --header "Authorization: Bearer $(cat "$OPENSHIFT_MCP_TOKEN_FILE")" \
  openshift "$OPENSHIFT_MCP_URL"
```
The file mount keeps the secret out of the process env / `podman inspect`. (Inline
`OPENSHIFT_MCP_TOKEN` env still works as a fallback.) Override the URL per-host via a `.env`
file next to the compose:
```sh
OPENSHIFT_MCP_URL=https://ocp-mcp.ocp-mcp.apps.corp.net/mcp
```

## Upgrades
- **Manual (simplest):** run [`../update-versions.sh`](../update-versions.sh). Check mode
  prints current → latest; `--apply` then:
  - bumps the Dockerfile tool ARGs (kustomize/stern/rook-ceph),
  - **always re-vendors** `operator/install.yaml` from the canonical release (self-healing —
    restores a corrupted/edited file even at the same version),
  - bumps the **MCPServer image** in `workload/mcpserver.yaml`, resolved from the chart values
    on the highest `release-0.x` branch of `openshift/openshift-mcp-server` (catches version
    *and* namespace changes like beta → tech-preview).

  Review `git diff`, rebuild, re-deploy. Pin specifics with env: `OPERATOR_VERSION=v0.3.0`,
  `MCP_IMAGE=registry.redhat.io/...:0.3`, `STERN_VERSION=…`, etc.
- **Automated (optional):** `renovate.json5` lets Renovate watch the MCPServer image tag; Red
  Hat **Mintmaker** in-cluster can run the operator re-vendor.

## Verify
```sh
oc -n mcp-lifecycle-operator-system get deploy      # controller Ready
oc get crd mcpservers.mcp.x-k8s.io
oc -n openshift-mcp-server get mcpserver openshift-mcp-server -o yaml | yq '.status.conditions'
oc -n openshift-mcp-server get pod,svc,route
```
Then exercise a read-only tool from Claude (list projects), confirm a write tool is rejected
and Secrets aren't listable.
