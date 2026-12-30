# Runbook: Grafana “No data” / Prometheus CrashLoop

Last updated: 2026-12-17 (incident recovery on juggernaut).

Grafana empty panels almost always mean **Prometheus is not Ready** (or the API VIP/etcd is down). Fix the control plane first, then Prometheus.

**Source of truth for Helm values:**  
[`argo-registry/qa/manifests/infra/prometheus.yaml`](../argo-registry/qa/manifests/infra/prometheus.yaml)  
(`monitoring/values.yaml` is stale — do not edit it for live changes.)  
Argo app `prometheus` has `automated.selfHeal: true` — **live `kubectl patch` on the Prometheus CR will be reverted**.

---

## 1. Quick triage

```bash
# Control plane / VIP (Grafana “no data” often starts here)
ping -c1 10.19.94.151   # pudge
ping -c1 10.19.94.152   # crystalmaiden
ping -c1 10.19.94.251   # kube-vip
kubectl --request-timeout=10s get --raw=/readyz

kubectl -n monitoring get pod -l app.kubernetes.io/name=prometheus -o wide
kubectl -n monitoring get endpoints prometheus-prometheus prometheus-operated
kubectl -n monitoring logs prometheus-prometheus-prometheus-0 -c prometheus --tail=50
```

| Symptom | Likely cause |
| -------- | ------------ |
| VIP/API down, pudge/CM unreachable | etcd quorum loss (need ≥2 of pudge, CM, enigma) |
| Pod `1/2`, endpoints empty, startup probe 503 | WAL replay too slow / corrupted TSDB |
| `exitCode 137` / `OOMKilled` | Memory limit too low for scrape+rules on 8GB Pi |
| `lock DB directory: resource temporarily unavailable` | Orphan Prometheus process after force-delete |
| `Multi-Attach` / volume attaching forever | RWO still attached to NotReady node (Longhorn) |

---

## 2. Control plane / VIP first

If **pudge** and **crystalmaiden** are both dark, Grafana cannot get fresh metrics even if the Grafana pod still returns HTTP 302.

1. Restore power/network on both local CPs until they ping and `:6443` answers.
2. Confirm VIP `10.19.94.251` and `kubectl get --raw=/readyz` → `ok`.
3. Only then touch Prometheus.

Link lights on the router ≠ L3 up. ARP `FAILED` for `.151`/`.152` means the Pi is not hosting that IP yet (hung boot, wrong IP, VLAN).

---

## 3. Prometheus stuck on WAL / corrupted TSDB

Signs:

- Logs: `Replaying WAL`, `out of sequence m-mapped chunk`, startup probe 503 for many minutes.
- Default startup window (~15m) kills the container mid-replay → CrashLoop.

### 3a. Extend startup (must be in GitOps)

In `prometheus.yaml` → `prometheus.prometheusSpec`:

```yaml
maximumStartupDurationSeconds: 3600
```

Sync Argo app `prometheus`, then recreate the pod so the StatefulSet picks up the new probe.

### 3b. Orphan process holding `/prometheus/lock`

After `--force` delete, a Prometheus process can keep running on the node:

```bash
ssh cgraaaj@<node-ip> 'ps -C prometheus -o pid,pcpu,pmem,cmd'
# owner is often uid 1000 — kill without sudo if it is your user
kill -9 <pid>
```

Then delete the pod again so it restarts cleanly.

### 3c. Wipe TSDB (loses local history; restores Ready in seconds)

Only when WAL replay cannot finish or data is corrupted:

```bash
# Scale down (fight selfHeal: re-patch replicas:0 until wipe pod finishes)
kubectl -n monitoring patch prometheus prometheus-prometheus --type=merge -p '{"spec":{"replicas":0}}'
kubectl -n monitoring delete pod prometheus-prometheus-prometheus-0 --force --grace-period=0

# Wipe PVC (pin to the node that can attach the volume, usually juggernaut)
kubectl -n monitoring apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: prom-tsdb-wipe
  namespace: monitoring
spec:
  restartPolicy: Never
  nodeName: juggernaut   # change if volume lives elsewhere
  containers:
  - name: wipe
    image: busybox:1.36
    command: ["sh","-c","du -sh /data; find /data -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +; ls -la /data; echo WIPE_DONE"]
    volumeMounts:
    - name: db
      mountPath: /data
  volumes:
  - name: db
    persistentVolumeClaim:
      claimName: prometheus-prometheus-prometheus-db-prometheus-prometheus-prometheus-0
EOF

kubectl -n monitoring logs -f prom-tsdb-wipe
kubectl -n monitoring delete pod prom-tsdb-wipe

# Restore replicas via Argo sync (or patch replicas:1 knowing selfHeal expects 1)
```

Do **not** start Prometheus while the wipe pod still holds the RWO volume.

---

## 4. OOMKilled on 8GB Pi workers

**Observed (2026-12-17):** Ready briefly, then `OOMKilled` (~4–5Gi). Raising the limit to **6Gi** starved **juggernaut** (node `NotReady`, SSH timeout).

### Current Pi-safe profile (in Argo `prometheus.yaml`)

| Setting | Value | Why |
| -------- | ----- | --- |
| `resources.limits.memory` | `4500Mi` | Headroom for the node OS/kubelet |
| `retention` / `retentionSize` | `1d` / `2GB` | Smaller head + WAL |
| `scrapeInterval` / `evaluationInterval` | `2m` | Lower ingest + rule load |
| `enforcedSampleLimit` | `25000` | Cap per-target samples |
| `kubelet.serviceMonitor.cAdvisor` | `false` | Biggest cardinality bomb |
| `kubelet.serviceMonitor.probes` | `false` | Same |
| `kubeApiServer` / `coreDns` scrapes | `false` | Optional extra relief |
| Heavy defaultRules (histograms/SLOs, scheduler, proxy) | `false` | Rule eval memory |

After changing values: apply the Application manifest, Argo sync `prometheus`, recreate the Prometheus pod, watch:

```bash
kubectl -n monitoring top pod prometheus-prometheus-prometheus-0
# Steady ~3–4Gi under 4500Mi is expected with the lean profile
```

---

## 5. Multi-Attach / volume stuck on NotReady node

RWO Longhorn volume remains on the old node → new pod (`mirana`, etc.) stays `Init` / `FailedAttachVolume`.

```bash
kubectl get volumeattachment | grep pvc-28be2d30   # Prom DB PV
kubectl -n longhorn-system get volumes.longhorn.io pvc-28be2d30-44ec-4a04-9a3a-fbfb4b2eea84 \
  -o jsonpath='state={.status.state} node={.status.currentNodeID}{"\n"}'
kubectl -n longhorn-system get volumeattachment.longhorn.io pvc-28be2d30-44ec-4a04-9a3a-fbfb4b2eea84 -o yaml
```

Recovery pattern used successfully:

1. Scale Prometheus to `replicas: 0` and force-delete the pod.
2. Remove stale tickets from Longhorn `VolumeAttachment` (old node ID).
3. If the K8s `VolumeAttachment` is stuck, remove finalizers and delete it.
4. Wait until Longhorn reports `state=detached`.
5. Bring the worker back (`Ready`) or schedule Prom on a node that can attach.
6. Scale/sync back to `replicas: 1`.

Prefer recovering the original node when possible — avoids Multi-Attach races.

---

## 6. Verify Grafana has data again

```bash
kubectl -n monitoring get pod prometheus-prometheus-prometheus-0   # expect 2/2
kubectl -n monitoring get endpoints prometheus-prometheus          # expect pod IP:9090
kubectl -n monitoring exec prometheus-prometheus-prometheus-0 -c prometheus -- \
  wget -qO- 'http://127.0.0.1:9090/api/v1/query?query=up' | head -c 400
```

UI: https://grafana.cgraaaj.in (or `grafana.dev.cgraaaj.in`) — reload dashboards; expect series within 1–2 scrape intervals.

---

## 7. Enterprise / lasting fixes (do not skip forever)

1. **etcd:** Do not depend on two flaky Pis + remote enigma voter. Add a third **local** CP or demote enigma from etcd.
2. **Prometheus placement:** Full kube-prometheus scrape set does not fit reliably on an 8GB Pi. Move Prometheus to a ≥16GB node/VM, or remote_write to Mimir/Thanos/Grafana Cloud.
3. **Storage:** Single Longhorn replica RWO on a Pi is fragile; use multi-replica volume + backup, or object-storage backend.
4. **GitOps:** Always change `argo-registry/qa/manifests/infra/prometheus.yaml` and sync — never rely on one-off CR patches with selfHeal on.
5. **Commit** the Pi-safe profile in git after validation so the next Argo sync does not restore an OOM config.
