# Wildcard TLS certificate propagation

cert-manager issues the `*.cgraaaj.in` (and `*.dev.cgraaaj.in`) wildcard
certificates **once**, into the `cert-manager` namespace. Many workloads
terminate TLS with that cert from their **own** namespace, so the secret
has to be copied into each consuming namespace and kept current on every
renewal.

## Components

| File | Purpose |
|------|---------|
| `install.sh` | Installs the mittwald kubernetes-replicator (helm). |
| `wildcard-cert-sync-cronjob.yaml` | **Primary** propagation: a self-verifying CronJob (every 6h). |
| `sync-wildcard-secrets.sh` | Manual one-shot propagation (break-glass / new namespace). |
| `../monitoring/alerts/wildcard-cert-sync.yaml` | Alerts on propagation drift / expiry. |

The list of target namespaces is read from the source secret's
`replicator.v1/replicate-to` annotation, so there is a single source of
truth shared by all three mechanisms.

## The May-2026 mediaradar TLS outage (root cause)

`mediaradar.cgraaaj.in` started returning `certificate has expired`.

- cert-manager renewed the wildcard on time (source secret valid).
- But **every per-namespace copy was stale** (expired 2026-05-28),
  including the one Traefik serves as its default certificate. Traefik
  serves that copy for `mediaradar.cgraaaj.in` via SNI because mediaradar
  has no Ingress of its own.
- Why the copies were stale:
  1. The mittwald replicator's **push** (`replicate-to`) was not working —
     its informers died during an apiserver blip and never recovered, and
     it would not overwrite the manually-created (kubectl-applied) copies.
  2. The only working propagation was the manual `sync-wildcard-secrets.sh`,
     which nobody ran after the renewal.
- Why nobody noticed: monitoring only watched the cert-manager
  `Certificate` object (the source), which was healthy. Nothing watched the
  **copies** that are actually served.

## Fix / current design

`wildcard-cert-sync` CronJob (namespace `kubernetes-replicator`):

1. Confirms the source `Certificate` is `Ready` (cert-manager renews ~30d
   before expiry, so Ready ⇒ not near expiry).
2. Idempotently applies the current cert/key into every target namespace.
3. Byte-compares each copy against the source; **fails the Job** on any
   drift or if the source is not Ready.

Job failures surface as `kube_job_failed` and are alerted by the companion
`PrometheusRule` — this catches stale copies ~10+ days before they would
cause an outage, instead of "until a user complains".

## Runbook

```sh
# Inspect last run
kubectl logs -n kubernetes-replicator -l app.kubernetes.io/name=wildcard-cert-sync --tail=100

# Force a run now
kubectl create job --from=cronjob/wildcard-cert-sync wildcard-cert-sync-manual -n kubernetes-replicator

# What is actually being served (replace SNI/host as needed)
echo | openssl s_client -connect 10.19.94.181:443 -servername mediaradar.cgraaaj.in 2>/dev/null \
  | openssl x509 -noout -subject -dates

# Source of truth
kubectl get certificate -n cert-manager wildcard-cgraaaj-in
```

## Recommended follow-ups (not yet done)

- **Remove the mittwald replicator dependency** for these wildcard secrets.
  It is currently redundant with (and less reliable than) the CronJob. If it
  is not replicating anything else, uninstall it to avoid two competing
  mechanisms. Until then the `replicate-to` annotation is still used only as
  the source-of-truth target list.
- **Eliminate replication entirely (cleanest):** issue a dedicated
  `Certificate` per consuming namespace via cert-manager (DNS-01), so each
  namespace owns and auto-renews its own secret. mediaradar already has a
  dedicated `mediaradar-cgraaaj-in-tls`; the gap is that Traefik serves the
  wildcard as its *default* cert rather than a per-host cert.
- **Probe the public endpoint** (blackbox-exporter) so the alert is based on
  what clients actually receive end-to-end, not just in-cluster secrets.
