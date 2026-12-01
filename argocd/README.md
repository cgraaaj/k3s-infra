# ArgoCD (dev cluster)

Declarative source for the two ArgoCD installs that serve this cluster:

| Path                     | Purpose                                                             |
| ------------------------ | ------------------------------------------------------------------- |
| [qa/](qa/)               | Kustomize + IngressRoute for **`argocd-qa`** (primary active install; UI at `argocd.qa.cgraaaj.in`). |
| [prod/](prod/)           | Raw HA install + IngressRoute for the future prod ArgoCD.            |
| [argocd-cmd-params-cm.yaml](argocd-cmd-params-cm.yaml) | ConfigMap patch enabling `server.insecure: "true"` so Traefik can terminate TLS upstream. |
| [argocd-cm.yaml](argocd-cm.yaml) | ConfigMap patch with cluster-wide `resource.customizations.ignoreDifferences.*` so Kubernetes API-server defaults on Deployment / StatefulSet / DaemonSet resources (e.g. `progressDeadlineSeconds: 600`, `defaultMode: 420`, `terminationGracePeriodSeconds: 30`) don't show up as permanent drift in ArgoCD. Apply with `kubectl apply -f argocd-cm.yaml` and restart `argocd-application-controller-0`. |

## Operational notes

- Apply `argocd-cmd-params-cm.yaml` on top of a fresh install, then restart the
  `argocd-server` pod. This removes the bundled Redis config and forces the
  server into insecure (HTTP) mode so Traefik can terminate TLS.
- To retrieve the bootstrap admin password:

  ```bash
  kubectl -n argocd-qa get secret argocd-initial-admin-secret \
    -o jsonpath="{.data.password}" | base64 -d; echo
  ```

- Once logged in for the first time, change the admin password and remove
  `argocd-initial-admin-secret`.

## Upgrading `argocd-qa` (runbook, verified 2.14.2 -> 3.4.15 on 2026-12-01)

`qa/kustomization.yaml` pins the upstream HA `install.yaml`. `qa/out.yaml` is a stale pre-render of 2.14.2 and is **not used**.

1. Read the upstream upgrade guides for every minor between the old and new version.
2. Back up: Applications, AppProjects, ConfigMaps, CRDs, and the current app sync/health list.
3. Set `application.resourceTrackingMethod: label` and `controller.resource.health.persist: "true"` first
   (see `argocd-cm.yaml` and `argocd-cmd-params-cm.yaml`).
4. Render with `kubectl kustomize qa/` and **drop the ConfigMaps and Secrets you customised**
   (`argocd-cm`, `argocd-cmd-params-cm`, `argocd-rbac-cm`, `argocd-gpg-keys-cm`, `argocd-ssh-known-hosts-cm`,
   `argocd-tls-certs-cm`, `argocd-notifications-cm`, `argocd-secret`, `argocd-notifications-secret`).
   Upstream ships them empty, so applying them would wipe `server.insecure` and the ignoreDifferences rules.
   **Keep** `argocd-redis-ha-configmap` and `argocd-redis-ha-health-configmap`: they match the new Redis/HAProxy images.
5. `kubectl diff --server-side --force-conflicts -f rendered.yaml`, then
   `kubectl apply --server-side --force-conflicts -f rendered.yaml` (server-side apply is required from 3.3,
   the ApplicationSet CRD is too large for client-side apply).
6. Expect slow image pulls on the Raspberry Pi nodes (about 2 minutes per new image). The application controller
   is a single replica, so reconciliation pauses until it is Ready.
7. The HAProxy Deployment has 3 replicas with required pod anti-affinity and only 3 schedulable workers;
   `qa/kustomization.yaml` sets `maxUnavailable: 1` so the roll cannot deadlock.
8. Verify: all pods Ready on the new version, the UI answers, and every app matches the pre-upgrade list.
