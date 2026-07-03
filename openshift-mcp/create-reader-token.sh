#!/usr/bin/env bash
# Create (or reuse) a dedicated read-only ServiceAccount for the OpenShift MCP server and
# write its bearer token to a file for the podman-rhel-claude container to mount.
#
# The SA is bound to the built-in `view` ClusterRole, so the token is genuinely read-only —
# unlike `oc whoami -t`, which carries your admin rights.
#
# Usage:   ./create-reader-token.sh
# Tunables (env):  NS  SA  ROLE  DURATION  OUT
#   NS=openshift-mcp-server  SA=mcp-reader  ROLE=view  DURATION=720h
#   OUT=<repo>/secrets/ocp-mcp-token   (matches the docker-compose mount)
set -euo pipefail

NS="${NS:-openshift-mcp-server}"
SA="${SA:-mcp-reader}"
ROLE="${ROLE:-view}"           # read-only; use cluster-admin-curated roles for narrower scope
DURATION="${DURATION:-720h}"   # 30 days; rotate by re-running. Empty => non-expiring SA secret.

# Default output: <repo>/secrets/ocp-mcp-token (script lives in <repo>/openshift-mcp/).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$(dirname "$SCRIPT_DIR")/secrets/ocp-mcp-token}"

command -v oc >/dev/null || { echo "oc not found in PATH" >&2; exit 1; }
oc whoami >/dev/null 2>&1 || { echo "not logged in — run 'oc login' first" >&2; exit 1; }
oc get ns "$NS" >/dev/null 2>&1 || { echo "namespace '$NS' missing — deploy openshift-mcp/ first" >&2; exit 1; }

echo "==> ServiceAccount $NS/$SA"
oc -n "$NS" get sa "$SA" >/dev/null 2>&1 || oc -n "$NS" create sa "$SA"

echo "==> grant read-only ClusterRole '$ROLE' to $SA (idempotent)"
oc adm policy add-cluster-role-to-user "$ROLE" -z "$SA" -n "$NS" >/dev/null

# Needed by the MCP `metrics` toolset to query the in-cluster Thanos Querier (ceph_*/ODF).
echo "==> grant cluster-monitoring-view to $SA (for the metrics toolset)"
oc adm policy add-cluster-role-to-user cluster-monitoring-view -z "$SA" -n "$NS" >/dev/null

mkdir -p "$(dirname "$OUT")"
chmod 700 "$(dirname "$OUT")"

echo "==> minting token -> $OUT"
if [ -n "$DURATION" ]; then
  oc -n "$NS" create token "$SA" --duration="$DURATION" > "$OUT"
else
  # Non-expiring: create a long-lived SA token Secret and extract it.
  cat <<EOF | oc apply -f - >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: ${SA}-token
  namespace: ${NS}
  annotations:
    kubernetes.io/service-account.name: ${SA}
type: kubernetes.io/service-account-token
EOF
  for _ in $(seq 1 10); do
    oc -n "$NS" get secret "${SA}-token" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d > "$OUT" && [ -s "$OUT" ] && break
    sleep 1
  done
fi
chmod 600 "$OUT"

[ -s "$OUT" ] || { echo "token file is empty — check oc version (>=4.11 for 'create token')" >&2; exit 1; }
echo "==> done. $(wc -c < "$OUT") bytes written (token NOT printed)."
echo "    Verify read-only:  oc auth can-i create pods --as=system:serviceaccount:${NS}:${SA}   # -> no"
echo "    Mount it: uncomment the ./secrets/ocp-mcp-token volume in docker-compose.yml"
