# Enabling write access (guarded) — single instance

We run **one** MCPServer instance. By default it's strict read-only (`read_only = true`).
This doc describes how to open it to **guarded write** when you actually need to apply
changes, keeping the blast radius small. Four layers stack: MCP config → dedicated SA →
namespaced RBAC → human confirmation.

> Principle: the MCP server is an **LLM agent that can act**. Every layer below assumes the
> model may be wrong or prompt-injected, and bounds what a write can touch.

## 1. Instance config — `disable_destructive = true`

In the config.toml (the `openshift-mcp-config` ConfigMap), switch off strict read-only but
keep destructive tools disabled:

```toml
read_only = false           # allow non-destructive writes (create); exposes write tools
disable_destructive = true  # still block tools annotated destructiveHint=true (delete, update/replace)
```

Semantics (from the server docs):
- `read_only = true` → only `readOnlyHint=true` tools exist. **Blocks all writes.**
- `disable_destructive = true` → hides `destructiveHint=true` tools (delete, update). **Has
  no effect while `read_only = true`** — so to use it you must set `read_only = false`.

Net result of `read_only=false` + `disable_destructive=true`: **create + read allowed,
delete/update blocked at the MCP layer.** That's the safe middle for "I need to apply
manifests, not tear things down."

Keep the existing `denied_resources` (Secrets, RBAC, OAuth tokens) — they still apply.

## 2. Always a dedicated ServiceAccount — never your identity

Earlier note corrected: even for write, **do not** pass your own (`oc whoami -t`) token. Use
a dedicated SA. With `require_oauth = true` the server acts **as the token's identity**, so
a dedicated SA token caps the server at exactly that SA's RBAC. Why dedicated over your
identity:
- **Bounded** — the SA's RBAC is the hard ceiling; your admin token has no ceiling.
- **Auditable** — cluster audit logs show `system:serviceaccount:…:mcp-writer`, a distinct
  actor, not "you" (so MCP actions aren't indistinguishable from your kubectl).
- **Revocable independently** — delete/rotate the SA token without touching your account.

```sh
oc create sa mcp-writer -n openshift-mcp-server
# mint its token into the mounted secret file (same path the reader uses):
oc create token mcp-writer -n openshift-mcp-server --duration=8h > secrets/ocp-mcp-token
```
Use a **short** duration for the write SA (e.g. 8h — a work session) and re-mint when needed.
Swap back to the read-only `mcp-reader` token (see main README) when you're done writing.

## 3. Scope RBAC to the namespace you're working in *right now*

Grant write **per-namespace with a RoleBinding** (namespaced), never a cluster-wide `edit`/
`admin`. Add it to the namespace you're touching this session, remove it after:

```sh
NS=my-app-dev                                            # the namespace you're working in now
oc adm policy add-role-to-user edit -z mcp-writer -n "$NS"     # namespaced RoleBinding
# ... do the work ...
oc adm policy remove-role-from-user edit -z mcp-writer -n "$NS"  # revoke when done
```
The SA can then write only in `$NS`; everywhere else it stays read-only (or nothing). Moving
to another namespace = one `add-role` there. This keeps the write surface to a single project
at a time, even though the MCP instance is shared.

## 4. Human-in-the-loop (HITL) — `confirmation_rules`

The server can require **confirmation before an action runs**, via MCP *elicitation* (the
client pops an approval prompt). Two rule levels:
- **Tool-level** — match a tool name or `destructive = true`; fires once before the tool runs.
- **Kube-level** — match an API `verb`/`kind`/`group`/`version`/`name`/`namespace`; fires per
  matching API call.

Crucial safety setting — **fail closed**:
```toml
# If the client can't show an elicitation prompt, BLOCK instead of silently proceeding.
confirmation_fallback = "deny"   # default is "allow" (unsafe) — override it.

# Confirm every destructive op (defense in depth even with disable_destructive on).
[[confirmation_rules]]
destructive = true
message = "Destructive operation on the cluster."

# Confirm any write (create/update) in production namespaces.
[[confirmation_rules]]
verb = "create"
namespace = "prod"
message = "Writing to a production namespace."

# Confirm reads of Secrets (belt-and-suspenders alongside denied_resources).
[[confirmation_rules]]
verb = "get"
kind = "Secret"
message = "Accessing a Secret."
```
How it plays out in Claude Code: a matching action pauses and asks you to approve before it
executes. If the client doesn't support elicitation, `confirmation_fallback = "deny"` means
the action is refused (you'll see a denial) rather than run unattended — verify your client
supports elicitation if writes get blocked unexpectedly.

## One-instance model — what gates what

| Layer | Gate |
|---|---|
| MCP config | `read_only`/`disable_destructive` decide which **tools exist** |
| SA token (presented as bearer) | the **identity** the server acts as → RBAC ceiling |
| Namespaced RoleBinding | **where** that identity may write |
| `confirmation_rules` | **per-action human approval** |

Because identity comes from the **token**, the same single instance is read-only when you
present the `mcp-reader` token and guarded-write when you present the `mcp-writer` token — no
second deployment needed. Day-to-day: reader token + `read_only=true`. Only flip the config
and swap tokens for a deliberate write session.

## Verify
```sh
# writer SA can write only in the bound namespace:
oc auth can-i create deploy --as=system:serviceaccount:openshift-mcp-server:mcp-writer -n my-app-dev   # yes
oc auth can-i create deploy --as=system:serviceaccount:openshift-mcp-server:mcp-writer -n other        # no
oc auth can-i delete deploy --as=system:serviceaccount:openshift-mcp-server:mcp-writer -n my-app-dev   # yes at RBAC,
#   but the delete TOOL is hidden by disable_destructive, so the model can't call it anyway.
```
