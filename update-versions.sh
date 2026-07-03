#!/usr/bin/env bash
# Manual version updater (a tiny stand-in for Renovate). Checks the latest upstream versions
# and, with --apply, bumps the pinned tool ARGs in the Dockerfile and re-vendors the
# mcp-lifecycle-operator install.yaml. Review `git diff` afterwards; it does not commit.
#
# Usage:
#   ./update-versions.sh                 # check only (prints current -> latest)
#   ./update-versions.sh --apply         # write the changes
#   OPERATOR_VERSION=v0.3.0 STERN_VERSION=1.33.0 ./update-versions.sh --apply   # pin specific
#
# Env overrides (skip the lookup): KUSTOMIZE_VERSION, STERN_VERSION, ROOK_CEPH_VERSION,
# OPERATOR_VERSION, MCP_IMAGE (full image ref).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

APPLY=0; [ "${1:-}" = "--apply" ] && APPLY=1
DOCKERFILE="Dockerfile"
INSTALL="openshift-mcp/operator/install.yaml"
MCPSERVER="openshift-mcp/workload/mcpserver.yaml"
OP_REPO="kubernetes-sigs/mcp-lifecycle-operator"

for c in curl jq sed grep; do command -v "$c" >/dev/null || { echo "missing: $c" >&2; exit 1; }; done

# Latest GitHub release tag (follows the /releases/latest redirect; no API token needed).
gh_latest() { curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" | sed 's#.*/tag/##'; }

echo "Resolving latest versions ..."
STERN_NEW="${STERN_VERSION:-$(gh_latest stern/stern)}";            STERN_NEW="${STERN_NEW#v}"
ROOK_NEW="${ROOK_CEPH_VERSION:-$(gh_latest rook/kubectl-rook-ceph)}"; ROOK_NEW="${ROOK_NEW#v}"
# kustomize tags are `kustomize/vX.Y.Z` (the repo ships several products) — filter for it.
KUST_NEW="${KUSTOMIZE_VERSION:-$(curl -fsSL "https://api.github.com/repos/kubernetes-sigs/kustomize/releases?per_page=30" \
            | jq -r '[.[].tag_name|select(startswith("kustomize/"))][0]')}"
KUST_NEW="${KUST_NEW#kustomize/v}"; KUST_NEW="${KUST_NEW#v}"
OP_NEW="${OPERATOR_VERSION:-$(gh_latest "$OP_REPO")}"   # keep the leading v (used in the URL)

# MCPServer image — resolved from the chart values on the highest release-0.x branch of
# openshift/openshift-mcp-server (authoritative; catches version AND namespace changes, e.g.
# beta -> tech-preview). Override the whole ref with MCP_IMAGE=… to skip the lookup.
if [ -n "${MCP_IMAGE:-}" ]; then
  MCP_NEW="$MCP_IMAGE"
else
  MCP_BR="$(curl -fsSL 'https://api.github.com/repos/openshift/openshift-mcp-server/branches?per_page=100' \
              | jq -r '.[].name | select(startswith("release-0."))' | sed 's/release-//' | sort -V | tail -1)"
  MCP_VALS="$(curl -fsSL "https://raw.githubusercontent.com/openshift/openshift-mcp-server/release-${MCP_BR}/charts/openshift-mcp-server/values.yaml")"
  _img() { printf '%s\n' "$MCP_VALS" | sed -n '/^image:/,/^[^[:space:]#]/p' | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | tr -d '"' | head -1; }
  MCP_NEW="$(_img registry)/$(_img repository):$(_img version)"
fi

# Current pinned values.
cur_arg() { sed -n "s/^ARG $1=//p" "$DOCKERFILE"; }
STERN_CUR="$(cur_arg STERN_VERSION)"; KUST_CUR="$(cur_arg KUSTOMIZE_VERSION)"; ROOK_CUR="$(cur_arg ROOK_CEPH_VERSION)"
OP_CUR="$(sed -n 's#.*mcp-lifecycle-operator:\(v[0-9.][0-9.]*\).*#\1#p' "$INSTALL" | head -1)"
MCP_CUR="$(sed -n 's#^[[:space:]]*ref:[[:space:]]*##p' "$MCPSERVER" | head -1)"

row() { printf '  %-22s %-12s -> %-12s %s\n' "$1" "$2" "$3" "$([ "$2" = "$3" ] && echo '(up to date)' || echo 'UPDATE')"; }
echo; echo "Component                Current      Latest"
row "Dockerfile kustomize"  "$KUST_CUR"  "$KUST_NEW"
row "Dockerfile stern"      "$STERN_CUR" "$STERN_NEW"
row "Dockerfile rook-ceph"  "$ROOK_CUR"  "$ROOK_NEW"
row "operator install.yaml" "$OP_CUR"    "$OP_NEW"
echo
echo "  MCPServer image  $([ "$MCP_CUR" = "$MCP_NEW" ] && echo '(up to date)' || echo 'UPDATE')"
echo "    current: $MCP_CUR"
echo "    latest:  $MCP_NEW${MCP_BR:+   (release-$MCP_BR)}"

if [ "$APPLY" -eq 0 ]; then
  echo; echo "Check only. Re-run with --apply to write the changes above."
  exit 0
fi

echo; echo "Applying ..."
sed -i "s/^ARG KUSTOMIZE_VERSION=.*/ARG KUSTOMIZE_VERSION=${KUST_NEW}/" "$DOCKERFILE"
sed -i "s/^ARG STERN_VERSION=.*/ARG STERN_VERSION=${STERN_NEW}/"        "$DOCKERFILE"
sed -i "s/^ARG ROOK_CEPH_VERSION=.*/ARG ROOK_CEPH_VERSION=${ROOK_NEW}/" "$DOCKERFILE"
echo "  Dockerfile ARGs updated."

if [ "$MCP_CUR" != "$MCP_NEW" ]; then
  sed -i "s#^\([[:space:]]*ref:[[:space:]]*\).*#\1${MCP_NEW}#" "$MCPSERVER"
  echo "  MCPServer image -> ${MCP_NEW}"
else
  echo "  MCPServer image already ${MCP_NEW}."
fi

# Always re-vendor install.yaml from the canonical release — self-healing, so a locally
# edited/corrupted file is restored even when the version string still matches.
echo "  re-vendoring operator install.yaml @ ${OP_NEW} (always, canonical) ..."
tmp="$(mktemp)"
curl -fsSL "https://github.com/${OP_REPO}/releases/download/${OP_NEW}/install.yaml" -o "$tmp"
grep -q 'kind: CustomResourceDefinition' "$tmp" || { echo "  downloaded install.yaml looks wrong — aborting" >&2; rm -f "$tmp"; exit 1; }
if cmp -s "$tmp" "$INSTALL"; then
  echo "  $INSTALL already canonical — no change."
  rm -f "$tmp"
else
  mv "$tmp" "$INSTALL"
  echo "  $INSTALL refreshed."
fi

echo; echo "Done. Review with: git diff -- Dockerfile $INSTALL $MCPSERVER"
echo "Then rebuild (make build-no-cache) and re-deploy the operator app."
