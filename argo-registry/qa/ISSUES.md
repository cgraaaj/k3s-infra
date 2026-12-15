# QA Argo CD: current issues and long-term fixes

Snapshot taken 2026-11-30 from the `dev` context (cluster API via VIP `10.19.94.251`).
Scope: the Applications in namespace `argocd-qa`. Status is what the cluster reported
at snapshot time; fixes marked *pending* are not yet applied to the cluster.

## Summary

| # | App | Symptom | Root cause (verified) | Status |
|---|-----|---------|-----------------------|--------|
| 1 | `loki` | Pod `loki-0` in CrashLoopBackOff (561 restarts) | `limits_config.volume_enabled` is not a valid key for Loki 2.6.1 | **Fixed and verified 2026-12-01.** Three stacked causes were found in order: (1) the invalid key (removed); (2) MinIO down from inode exhaustion (#15); (3) after MinIO recovered, ~950 MB of WAL took ~9 min to replay and the 45s liveness delay killed the pod mid-replay in a loop. Fixed with `livenessProbe.initialDelaySeconds: 900` (the chart has no `startupProbe`). `loki-0` is Ready, 0 flush errors, queries return fresh logs. Note: WAL recovery logged errors, so logs from the outage window may have gaps |
| 2 | `loki` | Secret handling | Plaintext S3 credentials were committed to git in `monitoring/loki-stack/values.yaml` (history; values redacted here) | **Fixed and verified**: scoped MinIO user `loki-svc` (policy `loki-rw`, `loki-bucket` only) created and verified; key stored in Secret `loki-s3`; `values.yaml` now reads it via env. Still to do: copy the key into Vault (`secret/loki/minio`), rotate the old credentials, and purge them from MinIO |
| 3 | `hashicorpvault`, `cert-manager` | OutOfSync / Failed, `SyncError` | Server-Side Diff uses an Argo CD schema that doesn't know `Deployment.spec.strategy` fields: `.spec.strategy.$retainKeys: field not declared in schema` (Argo CD v2.14.2; see argoproj/argo-cd#17358, #20458) | **Fixed** for `hashicorpvault` and `cert-manager`: `ServerSideApply` removed (client-side apply), verified live with no pod restarts. `prometheus` is fixed separately by upgrading Argo CD to v3.4.15 and using `ServerSideApply=true` without `Replace` (see #20, #21). The API server accepts these manifests as a server-side dry run, so the `$retainKeys` patch is generated inside Argo; the exact trigger was not isolated. The earlier `ServerSideDiff=false` idea was wrong and was removed |
| 4 | `hashicorpvault` | Auto-unseal job failing (Phase A and B) | Phase A: readiness probe had both `exec` and `httpGet`, blocking pod creation for 30 min. Phase B: unseal PUTs returned non-200 or empty responses; exact cause undetermined (original script discards HTTP status). **Fixed 2026-12-14**: probe bug was fixed live on 2026-12-01; CronJob hardened with HTTP status logging, retries, explicit parsing, and CPU limit increase. Unsealed path tested and working. Next: sealed-path test and monitoring alert (see Phase 5). |
| 5 | `prometheus` | OutOfSync, `SyncError` | Leftover `ClusterRole/Role/...-prometheus-admission` objects already exist from an earlier install; `Namespace/monitoring` and `Endpoints/prometheus-kube-scheduler` failed with `apiserver not ready` during the etcd outage | Open |
| 6 | `prometheus` | DaemonSet `node-exporter` Progressing (7 of 8) | Was attributed to `enigma` being NotReady. Re-checked 2026-12-15: `enigma` is Ready and the DaemonSet is 8/8 | **Resolved**; remaining gap is the 9100 scrape (see #23) |
| 7 | CRDs under `prometheus` | 10 `CustomResourceDefinition` objects OutOfSync | CRD drift (typically the chart's CRD annotations/size); not yet inspected | Open |
| 8 | `sealed-secrets` | `ComparisonError`, Deployment Degraded | Chart `1.16.1` fetch from `https://bitnami-labs.github.io/sealed-secrets` returns 404. The Application is **not defined in `argo-registry/qa`**, so it was created outside Git and uses the `default` project | Open |
| 9 | `stockx-svc` | `ComparisonError: authentication required` | Source `https://github.com/cgraaaj/stockx-svc-k8s.git` is private and Argo CD has no repository credential for it | Open |
| 10 | `traefik` (inside `bootstrap-qa`) | `bootstrap-qa` OutOfSync | Child Application `traefik` drifts from Git; related uncommitted change in `argo-registry/qa/manifests/infra/traefik.yaml` | Open |
| 11 | `enigma` (node) | Was reported NotReady | Re-checked 2026-12-15: all 3 control-plane nodes are Ready and etcd is healthy. `enigma` (10.100.100.4) allows 6443 and 10250 but filters 9100 and 22 from wraithking | **Node is up**; firewall gap tracked in #23 |
| 12 | `kube-vip-pudge` (static pod) | CrashLoopBackOff (2,700+ restarts) | Port 2112 already bound by `kube-vip-ds` DaemonSet; in-cluster config missing | Open (see `k3s-ha/README.md`) |
| 13 | Cluster-wide | High restart counts (e.g. `kube-state-metrics` 3,838, `csi-provisioner` 2,618, Longhorn `csi-*` 100+, `grafana` 50) | Control-plane flapping and node instability (see #11, #12) rather than individual app bugs | Open |
| 14 | `longhorn` | `Service/longhorn-conversion-webhook` OutOfSync; the Service has no endpoints | Selector `longhorn.io/conversion-webhook` matches no pods in this Longhorn version. Likely chart drift | Open (not yet inspected) |
| 15 | `minio` | Cluster down ~3 days (`/minio/health/cluster` 503), which broke Loki | Both 25Gi ext4 drives ran out of **inodes** (1.64M used, 100%) while `df -h` showed 12G free. Loki writes millions of tiny chunk objects and never deletes them | **Fixed**: both PVCs grown to 50Gi (inodes doubled to 3.28M, ~50% used), online, no restart, no data touched. Recurs without #16 |
| 16 | `loki` | Chunks are never deleted | Retention is set under `table_manager`, which does not delete chunks held in S3-style storage. Compactor retention (`compactor.retention_enabled`, `limits_config.retention_period`) is not configured. Also, the chart-default `compactor.shared_store` is `filesystem` while the index shipper writes to `s3`, so the compactor never saw the index | **Fixed in repo, pending push and verification**: `compactor.shared_store: s3`, `retention_enabled: true`, `retention_delete_delay: 2h`, `retention_delete_worker_count: 10` (default 150 is too heavy for the Pi MinIO), `limits_config.retention_period: 168h`. Config validated with Loki 2.6.1 `-verify-config`. First sweep deletes everything older than 7 days |
| 17 | `minio` | Root credentials committed in plaintext | `argo-registry/qa/manifests/infra/minio.yaml` holds `rootUser` / `rootPassword` as chart values (values not repeated here) | Open: move to a Secret and rotate |
| 18 | `minio` | StatefulSet volume template still says 25Gi | PVCs were expanded directly; `volumeClaimTemplates` is immutable. New replicas would get 25Gi | Open: recreate the StatefulSet with `--cascade=orphan` in a maintenance window |
| 19 | `minio` | Both replicas on one Longhorn node, 1 replica each | `export-minio-0/1` both live on `k3s-longhorn-02` with `numberOfReplicas: 1` | Open |
| 20 | `argocd-qa` | Argo CD was on v2.14.2 | Upgrade requested to resolve the sync failures | **Done 2026-12-01: v3.4.15** (Redis 8.2.3, HAProxy 3.0.8, Dex 2.45.0). All 23 apps identical before/after; UI reachable; `argocd-cm` customisations and `server.insecure` preserved. Runbook in `argocd/README.md`. Latest stable is v3.6.3; 3.5+ switches to Helm 4, so 3.4.x was chosen on purpose |
| 21 | `prometheus` | Sync failed on `Deployment/prometheus-operator` (`$retainKeys`) and the CRDs were OutOfSync | `Replace=true` plus client-side options; the 10 kube-prometheus-stack CRDs are too large for client-side apply | **Fixed and verified**: `ServerSideApply=true`, `Replace` removed. Sync has 0 failed and 0 OutOfSync resources; no monitoring pod restarted. Live spec was patched to match, and the Git change is in the same commit |
| 22 | `prometheus` | Health stays `Progressing`; a sync operation never finishes | Originally attributed to `enigma`. A sync also hangs when the Prometheus pod is unhealthy, because Argo waits on the Prometheus CR (seen 2026-12-15 during the OOM) | Open: if a sync deadlocks on an unhealthy pod, patch the CR or sync the CR resource alone |
| 23 | `prometheus` | Target `node-exporter` on `enigma` (10.100.100.4:9100) is down; P2.A ports will be too | `enigma` firewall or inter-LAN rule filters 9100. 10257, 10259, 10249 and 2381 are expected to be filtered too | Open: allow these TCP ports into `enigma` from the Prometheus node subnet |
| 24 | `prometheus` | Prometheus OOMKilled and crash-looping for ~90 min | 2Gi limit too low for WAL replay plus ~94 targets | **Fixed 2026-12-15**: requests 2Gi, limit 4Gi (commit d447db9) |

Also seen: `argocd-test` has its own `sealed-secrets` Deployment at `0/1`, and `argocd`
has two Applications (`guestbook`, `sa-cache-manager`) with no sync status.

## Monitoring Stack (Completed 2026-12-15)

**Full monitoring integration: persistent Prometheus (7d/10Gi), 19 scrape targets up, 33 dashboards, 2 alert groups, 3 Argo apps managing all configs in Git.**

| Metric | Value | Notes |
|--------|-------|-------|
| Prometheus retention | 7d | Configured; 6h history lost on first sync |
| Prometheus storage | 10Gi Bound on longhorn-retain | PVC provisioned via StatefulSet volumeClaimTemplate |
| Scrape targets up | 19 | All component targets healthy: minio(4), loki(1), promtail(6), longhorn(1), argocd(5), cert-manager(1), traefik(1) |
| Scrape targets intentionally disabled | 3 | kube-controller-manager, kube-scheduler, kube-proxy (k3s binds to 127.0.0.1; enable via /etc/rancher/k3s/config.yaml P2.A) |
| Scrape targets unreachable | 1 | node-exporter on enigma (10.100.100.4:9100); node is Ready, port filtered (#23) |
| Grafana dashboards | 33 ConfigMaps | 27 from kube-prometheus-stack + 6 custom (MinIO, Longhorn, ArgoCD, Traefik, cert-manager, Node Exporter Full) |
| Alert rule groups | 2 up, 0 errors | platform.storage (PVC inodes), platform.availability (MinIO down) |
| GitOps coverage | 100% | 3 Argo apps: monitoring-servicemonitors, monitoring-alerts, monitoring-dashboards (all Synced Healthy) |

Commits: 7c9f724 (unseal fix) → 966d260 (dashboards). Full runbook in `monitoring/MONITORING-PLAN.md`.

## Network Issues

- **Istio charts (Google Storage 403)**: the endpoint `istio-release.storage.googleapis.com/charts` returns HTTP 403 (access denied). The cluster cannot reach `istio-release.io` (DNS timeout). The cluster has restricted external access or no internet connectivity. This blocks `istio-base`, `istiod`, and `istio-ingressgateway` from pulling their charts. **Status:** blocked on network/firewall investigation and policy clarification.

## Immediate fixes

1. **Loki**: commit the `volume_enabled` removal and let Argo sync. Verify `loki-0` reaches Running.
   This removes the Loki crash and the `node-exporter` alert noise that depends on it.
2. **Loki credentials**: rotate the S3 credentials that were committed in `values.yaml` (see row 2)
   is in git history. Then choose one secret source (see long-term item L2). Do not commit the
   placeholder as the final value.
3. **sealed-secrets**: remove the orphan Application or move it into Git. Update the chart source
   to a reachable repository.
4. **prometheus**: delete the stale `*-prometheus-admission` RBAC objects, then let Argo recreate them.
   Re-sync once the API is stable.

## Long-term fixes

L1. **Every QA Application lives in Git.** `argo-registry/qa/manifests` is the source of truth. Any
    Application created by hand (e.g. `sealed-secrets`) gets exported into Git, or deleted. Add a
    periodic check that lists Applications in `argocd-qa` and fails if one has no manifest.

L2. **No credentials in Git.** Use one mechanism: either Sealed Secrets (already present, once #8 is
    fixed) or External Secrets with Vault. The `loki` S3 values move out of `values.yaml`. Secret
    references go in Git, values do not.

L3. **Pin charts to reachable, mirrored sources.** Use a chart repository we can reach reliably, or
    mirror the chart into the internal registry. Add a dry-run check to CI for every chart version
    bump. The `sealed-secrets` 404 is an example of what this prevents.

L4. **Private repos need credentials in Argo CD.** Add a repository credential for
    `cgraaaj/stockx-svc-k8s` (deploy key or token, sealed) and document it in the bootstrap steps.

L5. **Handle CRDs and drift explicitly.** Use `ServerSideApply` for CRD-heavy charts. Add
    `ignoreDifferences` only for fields that are known to be server-managed (for example
    CRD `status` and `caBundle`), and document why each is there.

L6. **Remove stale hook and leftover objects in a controlled way.** When a chart changes its hook
    names (as `prometheus-admission` did), delete the old objects in the same PR that changes the
    chart, and note the step in the PR description.

L7. **Control-plane HA.** The cluster currently has three etcd voters, one of which (`enigma`) is
    unreachable. Either restore `enigma` on a reachable network or replace it with a third
    control-plane node that stays on the node LAN. Until then, any further control-plane failure
    takes down every Application above. See `k3s-ha/README.md`.

L8. **Remove the duplicate kube-vip.** Either keep the `kube-vip-ds` DaemonSet and delete the
    `pudge` static pod, or the reverse. Record which one is authoritative in `k3s-ha/README.md`.

L9. **Alert on Application health.** Alert when an Application is not `Synced` and `Healthy` for
    more than 15 minutes, and when a pod restarts more than N times in an hour. This would have
    caught the Loki crash and the hashicorpvault drift.

L10. **Review this document.** Re-run the Application listing, update the table, and mark items
    closed. Each item should link to the PR that fixed it.

## Verification commands

```sh
kubectl --context dev -n argocd-qa get applications.argoproj.io \
  -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status'
kubectl --context dev -n loki get pods
kubectl --context dev --request-timeout=15s get --raw "/readyz?verbose" | grep etcd
```
