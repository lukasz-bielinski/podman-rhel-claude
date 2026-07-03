# SRE runbook — OpenShift / ODF / Ceph (read-only)

How to use this Claude + MCP workbench for day-to-day SRE on OpenShift, including OpenShift
Data Foundation (ODF) / Ceph. Everything here is read-only by default (see main README;
`read_only=true` + a `view`/`cluster-monitoring-view` SA token).

## What covers what

| Need | Surface | Notes |
|---|---|---|
| Workloads, events, logs, generic CRs | MCP **`core`** toolset | Pods, Deployments, Events; reads any CR incl. ODF's `StorageCluster`, `CephCluster`, `CephBlockPool`, `StorageClass`, PVC/PV |
| Metrics & alerts | MCP **`metrics`** toolset | PromQL (instant + range) via the cluster Thanos Querier + Alertmanager; `ceph_*` series and ODF alerts. Needs `cluster-monitoring-view` on the SA |
| Pipelines | MCP **`tekton`** toolset + `tkn` CLI | PipelineRuns/TaskRuns |
| Service mesh | MCP **`ossm`** toolset | OpenShift Service Mesh |
| ODF management / health | Red Hat **`odf`** CLI | `odf get health`, `odf get recovery-profile`, … — baked from the build-context tarball |
| Deep Ceph (`ceph status`, `osd tree`, …) | `kubectl-rook-ceph` CLI | runs Ceph commands through the rook-ceph/ODF operator pod |
| Releases / manifests | `helm`, `kustomize`, `yq` CLIs | |
| Multi-pod log tail | `stern` CLI | |

## ODF / Ceph health — quick paths

**Via MCP (ask Claude):**
- "List StorageCluster and CephCluster status in `openshift-storage`" → `core` toolset reads
  the CRs (`.status.phase`, `.status.ceph.health`).
- "Query `ceph_health_status` and any firing ODF alerts" → `metrics` toolset (PromQL +
  Alertmanager). Useful series: `ceph_health_status`, `ceph_osd_up`, `ceph_cluster_total_used_bytes`,
  `ceph_pool_stored`, `ceph_pg_active`.

**ODF CLI (Red Hat `odf`)** — entitled binary, no public download. Baked into the image: drop
`odf-cli-linux-amd64.tar.gz` into the build context (gitignored) and the Dockerfile installs
`odf` (skips if absent).
```sh
odf get health                  # read-only
odf get recovery-profile
```

**Deep dive (CLI, when you need real Ceph):**
```sh
kubectl rook-ceph -n openshift-storage ceph status      # full ceph -s
kubectl rook-ceph -n openshift-storage ceph osd status
kubectl rook-ceph -n openshift-storage ceph df
```
(`oc rook-ceph …` also works — installed as a kubectl/oc plugin. Read-only commands only;
the managed Claude policy prompts before running `kubectl-rook_ceph`.)

## Must-gather
For offline/triage bundles, collect with `oc` and read with standard tools:
```sh
oc adm must-gather --image=registry.redhat.io/odf4/odf-must-gather-rhel9   # ODF must-gather
oc adm must-gather                                                          # cluster must-gather
```
Inspect the resulting tree with `yq`/`jq`/`rg`. (The lightweight offline reader `omc` is not
bundled — add it back to the Dockerfile if you want `oc`-like querying of a must-gather dir.)

## Day-to-day
- `stern -n <ns> <selector>` — live multi-pod logs.
- `tkn pr logs -f` — pipeline run logs.
- Ask Claude for read-only triage ("which pods are CrashLooping in `openshift-storage` and
  what do their events say"); it uses the MCP `core` toolset.
