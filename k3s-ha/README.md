# K3s HA control plane (dev)

Describes the embedded-etcd control plane for the dev K3s cluster: the nodes,
the floating API VIP, how etcd quorum works here, and how to reach the cluster.

## Control-plane nodes

| Node          | Address          | Network        | Role                                  | Status (2026-11-30)    |
| ------------- | ---------------- | -------------- | ------------------------------------- | ---------------------- |
| `pudge`       | `10.19.94.151`   | node LAN       | `control-plane,etcd,master`           | Ready, etcd voter      |
| `crystalmaiden` | `10.19.94.152` | node LAN       | `control-plane,etcd,master`           | Ready, etcd voter      |
| `enigma`      | `10.100.100.4`   | `10.100.100.x` | `control-plane,etcd,master,remote`    | **NotReady**, etcd voter (unreachable) |

There are **three etcd voters**, not two. `enigma` sits on a separate
`10.100.100.x` network and is not reachable from the node LAN or from
wraithking (`10.19.94.72`). Its kubelet stopped reporting on 2026-11-29.

## Quorum

etcd needs a majority of voters to make progress.

- 3 voters, all healthy: tolerates 1 failure.
- 3 voters, `enigma` down (current state): quorum is 2 of 3. The cluster works,
  but **any further failure loses quorum** and the API stops responding to
  reads and writes.
- 2 voters (if `enigma` were removed): quorum is 2 of 2. Also tolerates **zero**
  failures. Removing `enigma` does not improve safety; it just makes the cluster
  harder to recover to three voters later.

So `enigma` is optional for running workloads, but it is required to keep the
control plane fault-tolerant. Bring it back onto a working network, or replace
it with a third control-plane node that stays online.

## API VIP (kube-vip)

- VIP: `10.19.94.251`, port `6443`. Added to the k3s `tls-san` list and used by
  the `dev-cluster` kubeconfig entry.
- `kube-vip/kube-vip.yaml` in this folder is the static pod manifest for
  each control-plane node on the node LAN (`vip_interface: eth0`).
- **Known issue:** `kube-vip-pudge` (static pod) crash-loops because
  port `2112` is already bound by the `kube-vip-ds` DaemonSet on the same host,
  and its in-cluster config is missing. The DaemonSet is the working VIP
  instance. The static pod on `pudge` should be removed once someone with sudo
  on pudge confirms the DaemonSet covers the VIP.
- The VIP can only follow nodes on the node LAN. `enigma` cannot hold it.

## Accessing the cluster

- From wraithking (`10.19.94.72`), `kubectl --context dev` uses the VIP. The
  `dev-user` credentials are the admin client cert that was previously in
  `~/.kube/config.dev`.
- `~/.kube/config.dev` points directly at `pudge` (`10.19.94.151:6443`) and is
  the fallback if the VIP is unavailable.
- The admin client cert for `dev-user` expired on **2026-11-14** and was
  replaced from `config.dev` on 2026-11-30. Check its expiry when `kubectl`
  reports "must be logged in". Renewal is a manual step.
- SSH to control-plane nodes from wraithking uses `~/.ssh/id_rsa_wk` as user
  `cgraaaj`. `sudo` on the nodes requires a password.

## Recovery checklist

1. `kubectl --context dev get nodes` and check etcd voters
   (`kubectl get node <n> -o jsonpath='{.status.conditions}'`, look for `EtcdIsVoter`).
2. `kubectl --request-timeout=15s get --raw "/readyz?verbose" | grep etcd`
   should report `etcd ok`.
3. If one voter is down, fix that node first. Do not remove a voter without a
   plan to add a replacement.
4. Only run destructive etcd operations (member removal, `--cluster-reset`)
   with explicit sign-off.
