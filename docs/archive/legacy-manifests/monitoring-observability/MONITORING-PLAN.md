# Monitoring plan: every k3s resource in Prometheus + Grafana

Written 2026-12-01 for execution by a smaller model (Haiku 5.5). Follow it literally.
Anything marked **STOP** means: stop, report to the user, and wait. Do not improvise.

## 0. Rules for the executor

1. Do **one task at a time**, in order. Finish and verify a task before starting the next.
2. **Read before write.** Run the "Check" first. If the result differs from "Expected", STOP.
3. **Never push.** Commit locally, then tell the user to run `git push origin master`
   (this shell cannot reach GitHub). Argo reads from GitHub, so nothing is live until the user pushes.
4. **Stage only the files named in the task** (`git add <path> ...`). Never `git add -A` or `git add .`.
   The working tree holds the user's unrelated uncommitted edits. Run `git status -s` first and do **not**
   touch a file that already shows as modified unless the task says so.
5. **Never print or commit secrets.** Do not read Secrets, Vault, or `vault-root-token`. If a task needs one, STOP.
6. **Do not run** (these are the user's to run): `kubectl delete pvc|pv|node`, anything on etcd members,
   `systemctl restart k3s`, `kubectl apply` of Applications (Argo creates them), force-pushes.
7. Use `--dry-run=server` for every manifest before committing.
8. `git commit` can take about 2 minutes here. Run it in the background and wait for it. If you see
   `.git/index.lock`, check `pgrep -afl git`. Remove the lock only if no git process is running.
9. Keep `._*` (macOS AppleDouble) files out of commits. Use `COPYFILE_DISABLE=1` with `tar`.
10. After the user pushes: hard-refresh the Argo app, wait 2 to 3 minutes, then run the task's verify step.

### How to run commands

- Cluster commands run on **wraithking**: `ssh cgraaaj@10.19.94.72 'bash -s' <<'REMOTE' ... REMOTE`.
  Always use `bash -s` (the login shell is zsh and breaks `$VAR` command prefixes).
- Always pass `--context dev`. The Prometheus pod is `prometheus-prometheus-prometheus-0` (container `prometheus`).
- macOS has no `timeout`. Use `--request-timeout=40s` on kubectl and `-T 20` on wget.
- Helper to query Prometheus. Paste at the top of any verify script:

```bash
K="kubectl --context dev --request-timeout=40s"
P=prometheus-prometheus-prometheus-0
q(){ $K -n monitoring exec $P -c prometheus -- wget -qO- -T 20 \
  "http://localhost:9090/api/v1/query?query=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$1")" \
  | python3 -c 'import sys,json; r=json.load(sys.stdin)["data"]["result"]; print(len(r),"series",(r[0]["value"][1] if r else ""))'; }
```

- Helper: targets by job and health (the "target report"):

```bash
$K -n monitoring exec $P -c prometheus -- wget -qO- -T 25 'http://localhost:9090/api/v1/targets?state=active' | python3 -c '
import sys,json,collections
d=json.load(sys.stdin)["data"]["activeTargets"]; c=collections.defaultdict(lambda:[0,0]); down=[]
for t in d:
    j=t["labels"].get("job"); h=t["health"]; c[j][0 if h=="up" else 1]+=1
    if h!="up": down.append((j,t["labels"].get("instance"),(t.get("lastError") or "")[:80]))
print("total:",len(d))
for j,(u,x) in sorted(c.items()): print("%-40s up=%d down=%d"%(j,u,x))
print("--- down"); [print(" ",*x) for x in down]'
```

### Delivery loop (use for every task that changes Git)

edit file -> validate (command given in the task) -> `git add <named files>` -> commit (message given) ->
tell the user "please push" -> after push, hard refresh -> verify -> record result.
Hard refresh: `$K -n argocd-qa annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`.

End every commit message with the attribution line your session instructs (do not invent one).

---

## 1. Current state (verified 2026-12-01)

- Stack: `kube-prometheus-stack` 75.15.2 from the Argo app `argo-registry/qa/manifests/infra/prometheus.yaml`.
  **Its Helm values are inline in that file.** `monitoring/values.yaml` is a stale duplicate. Do not edit it.
- Prometheus: **6h retention, data on an `emptyDir`** (lost on every restart), no resource limits.
- Targets: 58 total. **Down:** `kube-controller-manager` (2), `kube-scheduler` (2), `kube-proxy` (2) because
  k3s binds them to localhost; `alert-router` (2) because it serves JSON on `/metrics`; node `10.100.100.4`
  (enigma, offline) for node-exporter and kubelet.
- **Not scraped at all:** MinIO, Longhorn, ArgoCD, cert-manager, Traefik, Vault, Authentik, etcd.
  Loki has a stub only (1 `loki_*` series).
- `kube-state-metrics` has about 3,900 restarts. Cause was the API being unreachable during the etcd outage
  (`unable to handle the request`). Not an app bug.
- The three custom `PrometheusRule`s (`server-down-alerts`, `vault-redis-rotation`, `wildcard-cert-sync`) exist in
  the cluster but **no Argo app manages them** (applied by hand).
- Grafana: sidecar loads any ConfigMap labelled `grafana_dashboard: "1"` from **all namespaces**. 27 default
  dashboards exist. Loki datasource is configured. UI: https://grafana.dev.cgraaaj.in (Authentik SSO).
- The metric `kubelet_volume_stats_inodes_used` / `kubelet_volume_stats_inodes` exists. It would have shown the
  MinIO inode exhaustion (1,638,400 of 1,638,400).
- AppProject `infrastructure` allows all kinds and namespaces. No change needed there.

## 2. Definition of done

1. Prometheus keeps 7 days on a persistent volume and survives a pod restart.
2. Every target in the target report is `up`, except nodes the user knows are offline (enigma).
3. MinIO, Loki, Longhorn, ArgoCD, cert-manager, Traefik are scraped and have a dashboard.
4. All custom `ServiceMonitor`, `PrometheusRule` and dashboards are deployed by Argo from Git (none by hand).
5. Alert rules exist for: PVC inodes, Argo apps unhealthy, MinIO/Loki down, certificates, Longhorn volumes.
6. One end-to-end test alert reached the user's notification channel (user-approved).
7. `ISSUES.md` and `monitoring/README.md` are updated.

---

## 3. Phase 0: prerequisites

### P0.1 Gate check

Check:
```bash
$K -n argocd-qa get applications.argoproj.io -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status' | grep -E "prometheus|loki|minio|cert-manager|bootstrap"
```
Expected: `loki`, `minio`, `cert-manager` are `Synced Healthy`. `prometheus` may be OutOfSync. `bootstrap-qa` may be OutOfSync.
If `loki`, `minio` or `cert-manager` is not Synced+Healthy: STOP.

### P0.2 Make the `prometheus` app sync cleanly

Check:
```bash
$K -n argocd-qa get application prometheus -o jsonpath='{.status.operationState.message}{"\n"}{range .status.operationState.syncResult.resources[?(@.status!="Synced")]}{.kind}/{.name} [{.status}] {.message}{"\n"}{end}'
```
Decision table:
- Messages say `apiserver not ready` -> stale. Hard refresh, then trigger a sync by patching
  `{"operation":{"sync":{}}}` onto the Application, wait 2 minutes, re-run the check.
- Messages say `... "prometheus-admission" already exists` -> run
  `$K get clusterrole,clusterrolebinding prometheus-admission 2>&1`. If both are `NotFound`, they are already gone: re-sync as above.
  If they exist: STOP and report (the user decides whether to delete them).
- 10 `CustomResourceDefinition` objects still OutOfSync after a clean sync -> **STOP and report.** Do not edit
  `syncOptions` (the app has both `ServerSideApply=true` and `Replace=true`; the user and planner decide).
Expected end state: `prometheus` is `Synced` and `Healthy` (CRD drift may remain; if so report it, do not fix it).

### P0.3 Persistent storage, 7d retention, resources for Prometheus

File: `argo-registry/qa/manifests/infra/prometheus.yaml`. In the inline values, under `prometheus.prometheusSpec`,
replace `retention: 6h` and add the lines below (keep the other keys):

```yaml
            retention: 7d
            retentionSize: 8GB
            resources:
              requests:
                cpu: 200m
                memory: 1Gi
              limits:
                memory: 2Gi
            storageSpec:
              volumeClaimTemplate:
                spec:
                  storageClassName: longhorn-retain
                  accessModes: ["ReadWriteOnce"]
                  resources:
                    requests:
                      storage: 10Gi
```
Before editing, run `$K -n monitoring top pod prometheus-prometheus-prometheus-0 --containers`. If memory is already above
1.5Gi, set the limit to 3Gi. Keep indentation identical to the surrounding lines (12 spaces).

Validate (extracts the inline values, renders the real chart with them, and checks the result):
```bash
python3 - <<'EOF'
import textwrap
t=open('argo-registry/qa/manifests/infra/prometheus.yaml').read()
block=t.split("values: |\n",1)[1].split("\n  destination:",1)[0]
open('/tmp/prom-values.yaml','w').write(textwrap.dedent(block))
print("extracted", len(block.splitlines()), "lines")
EOF
helm template prometheus kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version 75.15.2 -n monitoring -f /tmp/prom-values.yaml > /tmp/prom-rendered.yaml && echo "chart renders"
grep -cE 'retention: "?7d"?' /tmp/prom-rendered.yaml   # expect 1 or more (the chart renders it quoted)
grep -A6 "storage:" /tmp/prom-rendered.yaml | grep -E "longhorn-retain|10Gi"   # expect both lines
```
If `helm template` fails or the greps print nothing: STOP (indentation or key error).
Commit message: `feat(monitoring): persistent Prometheus storage and 7d retention`.
After push: Prometheus restarts once and **loses its 6h of history**. This is expected and acceptable.
Verify:
```bash
$K -n monitoring get pvc | grep prometheus          # Bound, 10Gi, longhorn-retain
$K -n monitoring get pod prometheus-prometheus-prometheus-0   # 2/2 Running
q 'count(up)'                                       # greater than 40 series within 5 minutes
```
Rollback: revert the commit; the operator goes back to `emptyDir`.
STOP if the PVC stays `Pending` for more than 5 minutes.

### P0.4 `kube-state-metrics` restart count

Check: record `$K -n monitoring get pod -l app.kubernetes.io/name=kube-state-metrics -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}'`.
Check again 30 minutes later. Expected: unchanged. If it grew, read `--previous` logs and report. Do not change anything.

---

## 4. Phase 1: GitOps structure (so nothing is applied by hand)

### P1.1 Create two Argo Applications now (the third comes in Phase 4)

An Argo app whose `path` does not exist fails. So create only `monitoring-servicemonitors` and `monitoring-alerts` here.
`monitoring-dashboards` is created in Phase 4, in the same commit as the first dashboard file.

Create `argo-registry/qa/manifests/infra/monitoring-servicemonitors.yaml` with exactly this content:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: monitoring-servicemonitors
  namespace: argocd-qa
  finalizers:
    - resources-finalizer.argocd.argoproj.io
  annotations:
    argocd.argoproj.io/sync-wave: "5"
spec:
  project: infrastructure
  source:
    repoURL: https://github.com/cgraaaj/k3s-infra.git
    targetRevision: master
    path: monitoring/servicemonitors
    directory:
      recurse: false
      include: '*.yaml'
  destination:
    server: https://kubernetes.default.svc
    namespace: monitoring
  syncPolicy:
    syncOptions:
      - CreateNamespace=false
      - ServerSideApply=true
    automated:
      prune: false
      selfHeal: true
    retry:
      limit: 3
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m
```
Create the alerts one the same way, changing only `name`, `path` and `include`:

| File | `name` | `path` | `include` |
| --- | --- | --- | --- |
| `monitoring-alerts.yaml` | `monitoring-alerts` | `monitoring/alerts` | `'{server-down-alert.yaml,vault-redis-rotation.yaml,wildcard-cert-sync.yaml,rules-*.yaml}'` |
| `monitoring-dashboards.yaml` (Phase 4 only) | `monitoring-dashboards` | `monitoring/dashboards` | `'*.yaml'` |

`monitoring/alerts/alert-templates.yaml` is a ConfigMap, **not** a rule. It must stay out of the include list.
`monitoring/servicemonitors/` does not exist yet: **commit `monitoring-servicemonitors.yaml` together with the first
ServiceMonitor from P3.1** (MinIO), so the path exists on the first sync.

Adoption check for the three existing hand-applied rules, before the first sync:
```bash
for r in server-down-alerts vault-redis-rotation wildcard-cert-sync; do
  $K -n monitoring get prometheusrule $r -o json | python3 -c 'import sys,json; d=json.load(sys.stdin)["spec"]; print("'$r'", sum(len(g["rules"]) for g in d["groups"]),"rules")'
done
```
Then compare the rule counts with the files in `monitoring/alerts/`. If any count differs: STOP and report.

Validate: `kubectl --context dev apply --dry-run=server -f <each new Application file>` (run on wraithking; copy the file with `ssh ... 'cat > /tmp/x.yaml'`).
Commit message: `feat(monitoring): Argo apps for servicemonitors, alerts and dashboards`.
Verify after push (wait 3 minutes): `$K -n argocd-qa get application monitoring-servicemonitors monitoring-alerts`.
**If an Application does not appear within 5 minutes: STOP.** `bootstrap-qa` has been OutOfSync and has failed to
propagate child changes before. Do not apply the Application by hand; report it.

---

## 5. Phase 2: control-plane components (k3s)

### P2.0 Gate

```bash
$K get nodes | grep control-plane
```
- If **all three** control-plane nodes (pudge, crystalmaiden, enigma) are `Ready` -> do **P2.A**.
- Otherwise (enigma NotReady) -> do **P2.B** only. As of 2026-12-15 all three are Ready, so do P2.A. Restarting k3s on one of two healthy
  etcd members would break quorum.

### P2.B Silence the known-unreachable control-plane targets (do this now)

In `argo-registry/qa/manifests/infra/prometheus.yaml` inline values, set:
```yaml
        kubeControllerManager:
          enabled: false
        kubeScheduler:
          enabled: false
        kubeProxy:
          enabled: false
```
(Replace the existing blocks, removing their `endpoints` lists.) Add a YAML comment:
`# Disabled until k3s exposes metrics on 0.0.0.0 (monitoring/MONITORING-PLAN.md P2.A).`
Commit message: `chore(monitoring): disable control-plane scrapes that cannot work yet`.
Verify after push: the target report no longer lists `kube-controller-manager`, `kube-scheduler`, `kube-proxy`.

### P2.A Expose k3s component metrics (**user-run on each control-plane node, one at a time**)

Do not execute this. Give the user this runbook and wait for confirmation after each node:

1. On a node, add to `/etc/rancher/k3s/config.yaml` (create if missing):
   ```yaml
   kube-controller-manager-arg: ["bind-address=0.0.0.0"]
   kube-scheduler-arg: ["bind-address=0.0.0.0"]
   kube-proxy-arg: ["metrics-bind-address=0.0.0.0"]
   etcd-expose-metrics: true
   ```
2. `sudo systemctl restart k3s`, then wait until `kubectl get nodes` shows that node `Ready` and
   `kubectl get --raw "/readyz?verbose" | grep etcd` shows `etcd ok`.
3. Only then do the next node. Never restart two nodes at once.

Then re-enable the three components in the values (restore the `endpoints` lists with all three node IPs
`10.19.94.151`, `10.19.94.152`, `10.100.100.4`) and enable etcd:
```yaml
        kubeEtcd:
          enabled: true
          endpoints: [10.19.94.151, 10.19.94.152, 10.100.100.4]
          service:
            port: 2381
            targetPort: 2381
          serviceMonitor:
            scheme: http
        defaultRules:
          rules:
            etcd: true
```
Verify: target report shows `kube-etcd` with 3 up and `q 'etcd_server_has_leader'` returns 3 series with value 1.

---

## 6. Phase 3: scrape every component

Create files under `monitoring/servicemonitors/`. All ServiceMonitors live in namespace `monitoring` and point at
the target namespace with `namespaceSelector`. Template:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: NAME
  namespace: monitoring
  labels:
    app.kubernetes.io/part-of: k3s-monitoring
    release: prometheus
spec:
  namespaceSelector:
    matchNames: [TARGET_NAMESPACE]
  selector:
    matchLabels:
      LABEL_KEY: LABEL_VALUE        # copy from `kubectl get svc <svc> --show-labels`
  endpoints:
    - port: PORT_NAME               # the NAME of the service port, not the number
      path: /metrics
      interval: 30s
      scrapeTimeout: 20s            # nodes are Raspberry Pis; keep it generous
```

**For each component do all four steps:** (1) Discover, (2) write the file, (3) validate with
`--dry-run=server`, (4) after push, verify the target is `up` and the key metric exists.
Discover command (replace the values):
```bash
$K -n NS get svc SVC --show-labels
$K -n NS get svc SVC -o jsonpath='{range .spec.ports[*]}{.name} {.port}{"\n"}{end}'
$K -n NS run curl-probe --rm -i --restart=Never --image=curlimages/curl -- curl -s -m 10 http://SVC.NS.svc:PORT/PATH | head -5
```
If the probe does not return Prometheus text format (lines like `# HELP`), STOP for that component and report.
The probe pod is deleted by `--rm`; if one is left over, delete only `curl-probe`.

| # | Component | Namespace / Service | Port / path | File | Key metric to verify |
|---|---|---|---|---|---|
| P3.1 | MinIO | `minio` / `minio` | port 9000. Two endpoints: `/minio/v2/metrics/cluster` and `/minio/v2/metrics/node`. `MINIO_PROMETHEUS_AUTH_TYPE=public` is already set, so no token. | `minio.yaml` | `count({__name__=~"minio_.*"}) > 0` |
| P3.2 | Loki | `loki` / `loki` | `http-metrics` (3100), `/metrics` | `loki.yaml` | `count({__name__=~"loki_.*"}) > 5` |
| P3.3 | Promtail | `loki` / discover | discover (port name usually `http-metrics`) | `promtail.yaml` | `count({__name__=~"promtail_.*"}) > 0` |
| P3.4 | Longhorn | `longhorn-system` / `longhorn-backend` | port `manager` (9500), `/metrics` | `longhorn.yaml` | `count(longhorn_volume_robustness) > 0` |
| P3.5 | ArgoCD | `argocd-qa` / services `argocd-metrics`, `argocd-server-metrics`, `argocd-repo-server`, `argocd-applicationset-controller`, `argocd-notifications-controller-metrics` | port named `metrics` on each | `argocd.yaml` | `count(argocd_app_info) > 20` |
| P3.6 | cert-manager | `cert-manager` / `cert-manager` | port `tcp-prometheus-servicemonitor` (9402) | `cert-manager.yaml` | `count(certmanager_certificate_expiration_timestamp_seconds) > 0` |
| P3.7 | Traefik | `traefik` pods | **PodMonitor**, not ServiceMonitor | `traefik.yaml` | `count({__name__=~"traefik_.*"}) > 0` |

General notes:
- Use the **port name** from the discover command in `endpoints[].port`. The numbers in the table are only for reference.
- Choose `selector.matchLabels` so that `kubectl -n NS get svc -l KEY=VALUE` returns **exactly one** Service. For Loki,
  `loki` and `loki-headless` may share labels; pick a label that only `loki` has, or scraping is doubled.
- Create the ServiceMonitor in the same commit as its Argo path already existing; verify one component per push.

Component notes:
- **Promtail (P3.3):** if no Service exposes a metrics port, skip it and report (do not create a Service).
- **ArgoCD (P3.5):** use one ServiceMonitor with
  `selector.matchExpressions: [{key: app.kubernetes.io/name, operator: In, values: [argocd-metrics, argocd-server-metrics, argocd-repo-server, argocd-applicationset-controller, argocd-notifications-controller-metrics]}]`.
  If any service lacks a port named `metrics`, split it into its own ServiceMonitor.
- **cert-manager (P3.6):** use this ServiceMonitor, not a chart change, to keep Argo changes small.
- **Traefik (P3.7):** do **not** edit `traefik/dev/values.yaml` (it holds the user's uncommitted edits). Discover the
  metrics port: `$K -n traefik get pod -o jsonpath='{.items[0].spec.containers[0].ports}'`. If a port named `metrics` exists
  (usually 9100), write a `PodMonitor` (`kind: PodMonitor`, `spec.podMetricsEndpoints: [{port: metrics, path: /metrics}]`,
  `selector.matchLabels` = the pod's `app.kubernetes.io/name` label). If no such port exists: STOP and report.
- **Not in scope (needs a user decision, do not attempt):** Vault (needs telemetry config or a token), Authentik, kube-vip,
  MetalLB, Redis/Postgres exporters.

### P3.8 Fix the `alert-router` target

The target report shows `alert-router` down with `received unsupported Content-Type "application/json"`.
Read `monitoring/alert-router/app.py` and its ServiceMonitor. If `/metrics` serves JSON, the cheapest correct fix is to
**remove the `alert-router` ServiceMonitor** from the cluster's source (find which file creates it with
`grep -rn "alert-router" monitoring/ argo-registry/`) and report. Do not rewrite the Python app. If you cannot find
where the ServiceMonitor comes from: STOP and report.

### Phase 3 verify (once, after all files are pushed and synced)

Run the target report. Expected: new jobs for MinIO, Loki, Promtail, Longhorn, ArgoCD (5 services), cert-manager, Traefik
all `down=0`; remaining down targets are only enigma (`10.100.100.4`). Anything else down: report it with the `lastError`.

---

## 7. Phase 4: Grafana dashboards

Already provided by kube-prometheus-stack: nodes, kubelet, API server, CoreDNS, PVC usage, namespace/pod/workload
resources, Prometheus, Alertmanager. **Do not duplicate these.** Add only the following, in
`monitoring/dashboards/` (one ConfigMap per file, namespace `monitoring`):

| File | grafana.com ID | Expected title contains |
|---|---|---|
| `minio.yaml` | 25202 (fallback 17317; **not** 13502, it returns 404) | `MinIO` |
| `longhorn.yaml` | 16888 | `Longhorn` |
| `argocd.yaml` | 14584 | `Argo` |
| `traefik.yaml` | 17346 | `Traefik` |
| `cert-manager.yaml` | 20842 | `cert-manager` |
| `node-exporter-full.yaml` | 1860 | `Node Exporter` |

Generate each file with this script (run on the Mac; replace `ID`, `NAME`, `TITLE_WORD`):
```bash
python3 - <<'EOF'
import json,urllib.request,sys
ID,NAME,WORD="ID","NAME","TITLE_WORD"
d=json.load(urllib.request.urlopen(f"https://grafana.com/api/dashboards/{ID}/revisions/latest/download"))
assert WORD.lower() in d["title"].lower(), "title mismatch: "+d["title"]
open(f"/tmp/{NAME}-dashboard.json","w").write(json.dumps(d))   # raw copy for the MinIO coverage check
raw=json.dumps(d,separators=(",",":"))
raw=raw.replace("${DS_PROMETHEUS}","prometheus").replace("${DS_PROM}","prometheus")
d=json.loads(raw); d["id"]=None; d["uid"]=d.get("uid") or NAME
body=json.dumps(d,indent=1)
indented="\n".join("    "+l for l in body.splitlines())
open(f"monitoring/dashboards/{NAME}.yaml","w").write(f"""apiVersion: v1
kind: ConfigMap
metadata:
  name: dashboard-{NAME}
  namespace: monitoring
  labels:
    grafana_dashboard: "1"
    app.kubernetes.io/part-of: k3s-monitoring
data:
  {NAME}.json: |-
{indented}
""")
print("wrote", NAME, d["title"], len(body)//1024, "KiB")
EOF
```
Rules: the title assertion must pass. If it fails: skip that dashboard and report (do not guess another ID).
Only the MinIO dashboard has a fallback ID (17317). This was checked on 2026-12-01: IDs 25202, 16888, 14584, 17346,
20842 and 1860 download and have the expected titles; 25202 uses `${DS_PROMETHEUS}`, 16888 and 17346 too, and 14584,
20842 and 1860 need no datasource replacement.

**MinIO coverage check** (run **after** P3.1 is scraped, before committing the MinIO dashboard). The dashboard is only
useful if its queries use metric names that our MinIO really emits:
```bash
python3 - <<'EOF'
import json,re,subprocess
d=json.load(open('/tmp/minio-dashboard.json'))   # save the downloaded JSON here first
names=set(); 
def walk(o):
    if isinstance(o,dict):
        for k,v in o.items():
            if k=="expr" and isinstance(v,str): names.update(re.findall(r"\b(minio_[a-z0-9_]+)",v))
            walk(v)
    elif isinstance(o,list):
        for v in o: walk(v)
walk(d)
print(len(names),"minio metrics in dashboard")
open('/tmp/minio-names.txt','w').write("\n".join(sorted(names)))
EOF
# then, on wraithking, for each name run: q "count($name)" and count how many return at least 1 series
```
Accept the dashboard only if **at least 70%** of its metric names return series. Otherwise try the fallback ID 17317; if that
also fails the 70% rule, skip the MinIO dashboard and report the two percentages.
Each ConfigMap must be under 900 KiB. Before writing, confirm the Prometheus datasource uid:
`$K -n monitoring get cm prometheus-grafana-datasource -o jsonpath='{.data}' | grep -o 'uid[^,]*'`. If the uid is not
`prometheus`, replace `prometheus` in the script's two `.replace(...)` calls with the real uid.
Validate each file: `--dry-run=server`. In the same commit as the **first** dashboard file, create
`argo-registry/qa/manifests/infra/monitoring-dashboards.yaml` (copy of `monitoring-servicemonitors.yaml` from P1.1,
changing only `name: monitoring-dashboards`, `path: monitoring/dashboards`, `include: '*.yaml'`).
Commit message: `feat(monitoring): add platform dashboards`.

Verify after push:
```bash
$K -n monitoring get cm -l grafana_dashboard=1 --no-headers | wc -l     # was 27, expect 33
$K -n monitoring logs deploy/grafana -c grafana-sc-dashboard --tail=30 | grep -E "dashboard-(minio|longhorn|argocd|traefik|cert-manager|node-exporter-full)"
```
Then ask the user to open Grafana and confirm each new dashboard shows data (the executor must not read the Grafana admin secret).

---

## 8. Phase 5: alerts

Before writing any rule, run its gate query with `q`. **Write a rule only if the gate returns at least 1 series.**
Create `monitoring/alerts/rules-platform.yaml`. First read `monitoring/alertmanager-router-config.yaml` and use the
**same label names and values** it routes on (for example `severity`). Template and rules:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: platform-alerts
  namespace: monitoring
  labels:
    app.kubernetes.io/part-of: k3s-monitoring
    release: prometheus
spec:
  groups:
    - name: platform.storage
      rules:
        - alert: PVCInodesFillingUp
          expr: kubelet_volume_stats_inodes_used / kubelet_volume_stats_inodes > 0.80
          for: 15m
          labels: {severity: warning}
          annotations:
            summary: "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} is over 80% of its inodes"
        - alert: PVCInodesCritical
          expr: kubelet_volume_stats_inodes_used / kubelet_volume_stats_inodes > 0.95
          for: 5m
          labels: {severity: critical}
          annotations:
            summary: "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} is over 95% of its inodes"
    - name: platform.gitops
      rules:
        - alert: ArgoAppNotHealthy
          expr: argocd_app_info{health_status!="Healthy"} == 1
          for: 15m
          labels: {severity: warning}
          annotations:
            summary: "Argo app {{ $labels.name }} is {{ $labels.health_status }}"
        - alert: ArgoAppOutOfSync
          expr: argocd_app_info{sync_status!="Synced"} == 1
          for: 30m
          labels: {severity: warning}
          annotations:
            summary: "Argo app {{ $labels.name }} is {{ $labels.sync_status }}"
    - name: platform.certs
      rules:
        - alert: CertificateExpiringSoon
          expr: (certmanager_certificate_expiration_timestamp_seconds - time()) < 14 * 24 * 3600
          for: 1h
          labels: {severity: warning}
          annotations:
            summary: "Certificate {{ $labels.namespace }}/{{ $labels.name }} expires in under 14 days"
        - alert: CertificateNotReady
          expr: certmanager_certificate_ready_status{condition="False"} == 1
          for: 15m
          labels: {severity: warning}
          annotations:
            summary: "Certificate {{ $labels.namespace }}/{{ $labels.name }} is not Ready"
    - name: platform.longhorn
      rules:
        - alert: LonghornVolumeDegraded
          expr: longhorn_volume_robustness >= 2
          for: 10m
          labels: {severity: warning}
          annotations:
            summary: "Longhorn volume {{ $labels.volume }} is degraded or faulted"
        - alert: LonghornDiskUsageHigh
          expr: longhorn_disk_usage_bytes / longhorn_disk_capacity_bytes > 0.80
          for: 15m
          labels: {severity: warning}
          annotations:
            summary: "Longhorn disk on {{ $labels.node }} is over 80% used"
```

Gate queries (`q '...'` must return at least 1 series): `kubelet_volume_stats_inodes_used` (already true),
`argocd_app_info`, `certmanager_certificate_expiration_timestamp_seconds`, `certmanager_certificate_ready_status`,
`longhorn_volume_robustness`, `longhorn_disk_usage_bytes`. Omit a whole group if its gate fails.

Add these availability rules **only after** reading the real `job` label from the target report for each (replace `JOB_*`):
```yaml
    - name: platform.availability
      rules:
        - alert: MinIOTargetDown
          expr: up{job="JOB_MINIO"} == 0
          for: 5m
          labels: {severity: critical}
          annotations: {summary: "MinIO metrics target {{ $labels.instance }} is down"}
        - alert: LokiTargetDown
          expr: up{job="JOB_LOKI"} == 0
          for: 5m
          labels: {severity: critical}
          annotations: {summary: "Loki target {{ $labels.instance }} is down"}
```
Do **not** add a rule for enigma being down; the default `TargetDown` and `KubeNodeNotReady` rules already cover it.

Validate before committing: `--dry-run=server`. After the push, confirm the rule groups loaded without errors:
```bash
$K -n monitoring exec $P -c prometheus -- wget -qO- -T 20 http://localhost:9090/api/v1/rules | python3 -c 'import sys,json; print([g["name"] for g in json.load(sys.stdin)["data"]["groups"] if g["name"].startswith("platform.")])'
```
Expected: lists the `platform.*` groups. Then run
`$K -n monitoring exec $P -c prometheus -- wget -qO- -T 20 http://localhost:9090/api/v1/rules | grep -c '"health":"err"'`
and expect `0`. If it is not 0: STOP and report the rule name and error.
Commit message: `feat(monitoring): platform alert rules (inodes, argo, certs, longhorn)`.

### P5.1 End-to-end notification test (**ask the user first; this sends a real notification**)

Ask: "May I send one test alert named PlanTest to Alertmanager? It will notify your configured receiver." Only on yes:
```bash
$K -n monitoring exec alertmanager-prometheus-alertmanager-0 -c alertmanager -- wget -qO- -T 10 --header='Content-Type: application/json' \
  --post-data='[{"labels":{"alertname":"PlanTest","severity":"warning"},"annotations":{"summary":"monitoring plan test"}}]' http://localhost:9093/api/v2/alerts
```
Ask the user to confirm it arrived. The test alert expires on its own in a few minutes. Record the result.

---

## 9. Phase 6: final verification matrix

Run all and fill in the result table in your report. Every row must pass or be listed as an exception.

| # | Check | Command | Expected |
|---|---|---|---|
| 1 | Storage persistent | `$K -n monitoring get pvc \| grep prometheus` | `Bound`, 10Gi |
| 2 | Retention | `$K -n monitoring get prometheus prometheus-prometheus -o jsonpath='{.spec.retention}'` | `7d` |
| 3 | Targets | target report | down only for enigma `10.100.100.4` (plus anything P2.A is still waiting on) |
| 4 | New jobs present | target report | MinIO, Loki, Promtail, Longhorn, ArgoCD, cert-manager, Traefik listed, all up |
| 5 | Argo owns the config | `$K -n argocd-qa get application monitoring-servicemonitors monitoring-alerts monitoring-dashboards` | all `Synced Healthy` |
| 6 | Dashboards | ConfigMap count (section 7) | 33 |
| 7 | Rules | rules API (section 8) | `platform.*` groups loaded, no errors |
| 8 | Pod restarts steady | restart count for `prometheus-prometheus-prometheus-0` and `kube-state-metrics` after 30 minutes | unchanged |
| 9 | Prometheus survives a restart | **ask the user first**. Note the time, delete only the pod `prometheus-prometheus-prometheus-0`, wait until `2/2 Running`, then run `q 'count_over_time(up{job="apiserver"}[1h])'` | more samples than could exist since the restart (history from before it is still there) |
| 10 | Inode metric visible | `q 'kubelet_volume_stats_inodes_used{persistentvolumeclaim=~"export-minio-.*"}'` | 2 series |
| 11 | Test alert | P5.1 | user confirms receipt |

## 10. Phase 7: documentation

1. `monitoring/README.md`: add rows for `servicemonitors/`, `dashboards/`, and this plan to the Layout table;
   state that the **inline values in the Argo app are the source of truth** and `values.yaml` is stale.
2. `argo-registry/qa/ISSUES.md`: add a row per fix (Prometheus persistence, control-plane scrapes, new targets,
   alerts) with its status and the commit hash. Keep secrets and credential values out of it.
3. Commit: `docs(monitoring): document new scrape targets, dashboards and alerts`.

## 11. Final report format (what the executor returns)

1. Tasks completed (IDs) and the commit hashes.
2. The Phase 6 table with real outputs.
3. Tasks skipped or blocked, each with the exact reason and the STOP condition that triggered.
4. What the user must do (pushes, P2.A runbook, test-alert approval, visual dashboard check).

## 12. Known risks

- **Do not restart k3s** on a control-plane node while enigma is down: etcd has 2 of 3 members and no spare.
- Dashboards are large ConfigMaps. Argo must use `ServerSideApply` for them (set in the app above), or the
  last-applied annotation exceeds its size limit.
- `bootstrap-qa` is OutOfSync and may not create new Applications. Report instead of working around it.
- Prometheus on Longhorn with 1 replica (`longhorn-retain` default) has no redundancy. This is accepted for now.
- The first scrape of MinIO and Longhorn adds load to Raspberry Pi nodes. Keep `interval: 30s` or higher.
