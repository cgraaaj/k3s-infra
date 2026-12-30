# Monitoring (k3s — producers + Prometheus Agent only)

Since 2026-12-30 the **single source of truth is the observability VM 202
(10.19.94.76)**, stack defined in `homelab/compose/hosts/observability/`.
The k3s cluster no longer stores metrics and does not run Grafana or
Alertmanager.

## How it works

```
k3s nodes / pods / kube-state-metrics     VM 202 (10.19.94.76)
        │  scrape (PrometheusAgent)                │
        └──────────── remote_write ──────────────► Prometheus (30d, 35GB)
                                                     │ rules (k3s.yml, homelab.yml, vault-availability.yml)
                                                     ├─► Alertmanager → Discord (#server-status)
                                                     └─► Grafana  https://grafana.cgraaaj.in
```

- In-cluster: `prometheus` Argo app (`argo-registry/qa/manifests/infra/prometheus.yaml`)
  runs `kube-prometheus-stack` with `agentMode: true` → a `PrometheusAgent`
  that scrapes all `ServiceMonitor`/`PodMonitor` objects and remote-writes
  `cluster="k3s-dev"` to `http://10.19.94.76:9090/api/v1/write` (60s scrape).
- VM 202 evaluates all alert rules and routes them to Discord.
- Grafana: **https://grafana.cgraaaj.in** (only URL; `grafana.dev` is retired).
  Prometheus datasource UID is `prometheus`; k3s dashboards were migrated to the
  VM provisioning dir.
- Kiali points at the VM: `http://10.19.94.76:9090` and `http://10.19.94.76:3000`.

## Layout

| Path | Purpose |
| --- | --- |
| [`docs/archive/legacy-manifests/monitoring-observability/`](../docs/archive/legacy-manifests/monitoring-observability/) | Archived: alert-router, old Grafana ingress/PVC/values, k3s dashboards, k3s rule manifests, MONITORING-PLAN, runbook |
| [`istio-servicemonitors/`](istio-servicemonitors/) | `ServiceMonitor`/`PodMonitor` CRs for Istio scraping (still scraped by the agent) |
| [`loki-stack/`](loki-stack/) | Loki Helm values + PVC — **stays in k3s for now** (Phase 4 moves it to VM) |
| [`servicemonitors/`](servicemonitors/) | `ServiceMonitor`/`PodMonitor` CRs for ArgoCD, cert-manager, Longhorn, MinIO, Traefik, Loki, Promtail |
| [`kiali-ingress.yaml`](kiali-ingress.yaml) | Traefik `IngressRoute` for Kiali (`kiali.dev.cgraaaj.in`) |

Retired material (alert-router, old Grafana ingress/PVC/values, k3s
dashboard/alert Argo apps) is archived under
[`docs/archive/legacy-manifests/monitoring-observability/`](../docs/archive/legacy-manifests/monitoring-observability/).

## Access

- Grafana UI: https://grafana.cgraaaj.in (Authentik SSO).
- Prometheus UI (VM): `http://10.19.94.76:9090` (LAN only; the agent is not
  reachable by port-forward — use the VM).
- Alertmanager (VM): `http://10.19.94.76:9093` (LAN only).
- Agent targets: `kubectl -n monitoring exec prom-agent-prometheus-prometheus-0 -c prometheus -- wget -qO- http://localhost:9090/api/v1/targets`.

## Notes

- `prometheus/values.yaml` is stale and unmanaged — live values are inline in
  [`argo-registry/qa/manifests/infra/prometheus.yaml`](../argo-registry/qa/manifests/infra/prometheus.yaml).
  The `prometheus` Application must be re-applied with `kubectl apply -f` after
  editing it (Argo does not auto-read Application manifests from git).
- `automated.prune: true` on the `prometheus` app removes old chart resources
  (e.g. the former Prometheus/Alertmanager/Grafana) on sync.
- Loki + Promtail remain in k3s; moving Loki to the VM is a later phase.
