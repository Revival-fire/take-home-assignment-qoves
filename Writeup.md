# Qoves API — Deployment Writeup

## 1. Run It

**Repo layout**


```text
take-home-assignment-qoves/
│
├── README.md                          # Project documentation
├── Writeup.md                         # Engineering write-up / decisions
├── Evidence-that-it-works.md          # Proof-of-deployment evidence
│
├── app/                                # Application source code
│   ├── Dockerfile
│   ├── README.md
│   ├── main.py
│   └── requirements.txt
│
├── gitops/
│   ├── root-app.yaml                  # Argo CD "app of apps" root
│   │
│   ├── applications/                  # Argo CD Application manifests
│   │   ├── api-app.yaml
│   │   ├── monitoring-app.yaml
│   │   ├── namespace-app.yaml
│   │   └── postgres-app.yaml
│   │
│   ├── namespaces/
│   │   └── namespace.yaml
│   │
│   ├── api/                           # QOVES API workload
│   │   ├── deployment.yaml
│   │   ├── hpa.yaml                   # Horizontal Pod Autoscaler
│   │   ├── ingress.yaml
│   │   ├── networkpolicy.yaml
│   │   └── service.yaml
│   │
│   ├── postgres/                      # Database layer
│   │   ├── statefulset.yaml
│   │   ├── service.yaml
│   │   └── postgres-sealed-secret.yaml
│   │
│   └── monitoring/                    # Observability stack
│       ├── prometheus.yaml
│       ├── prometheus-config.yaml
│       ├── alert-rules.yaml
│       └── networkpolicy.yaml
│
└── images/                             # Screenshots / evidence
    ├── main_qoves.png
    ├── overview.png
    ├── Argocd-apps.png
    ├── main4.png
    ├── main5.png
    ├── main6.png
    ├── main7.png
    ├── main8.png
    ├── main9.png
    └── main10.png
```


**Start up from scratch**




Start up the cluster with a 2 node minkube cluster and calico container network interface as shown in the commads below

```bash
minikube start --nodes=2 --cni=calico
minikube addons enable ingress
minikube addons enable metrics-server






ArgoCD and Sealed Secrets are installed by hand because they *are* the
GitOps control plane — nothing before this point can be managed by Git,
because Git-managed deployment doesn't exist yet.

```
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl apply -f https://github.com/bitnami-labs/sealed-secrets/releases/latest/download/controller.yaml
```




Next, seal the DB credentials for this specific cluster (SealedSecrets
are encrypted per-controller, so this step can't be pre-baked into the
repo — see §2):

```bash
kubectl create namespace qoves-app
kubectl create secret generic postgres-secret --namespace=qoves-app \
  --from-literal=POSTGRES_USER=qoves \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 24)" \
  --from-literal=POSTGRES_DB=qoves \
  --from-literal=DATABASE_URL="postgresql://qoves:<same-password>@postgres.qoves-app.svc.cluster.local:5432/qoves" \
  --dry-run=client -o json \
| kubeseal --format=yaml --controller-name=sealed-secrets-controller --controller-namespace=kube-system \
> gitops/postgres/secret-sealed.yaml

git add gitops/postgres/secret-sealed.yaml && git commit -m "chore: seal postgres-secret" && git push
```

Then the entire application, one command, from here on out:

```bash
kubectl apply -f gitops/root-app.yaml
```

ArgoCD creates the four child Applications and syncs them in dependency
order via `sync-wave` annotations — namespace (`-2`) → postgres (`-1`) →
api (`0`) → monitoring (`1`) — so nothing races against a namespace or
secret that doesn't exist yet. 


**Making a change (the GitOps flow)**

Edit a manifest → commit → push. There is no second step.

```
developer edits gitops/api/deployment.yaml (e.g. replicas: 2 -> 4)
        |
   git commit && git push
        |
ArgoCD detects the diff against the live cluster (polls / webhook)
        |
automated sync (prune + selfHeal) applies it
        |
cluster now matches Git



```
`kubectl` against this cluster should only ever be used for read-only
inspection (`get`, `logs`, `describe`) or emergency intervention — any
manual write gets reverted by `selfHeal` within a few minutes unless
auto-sync is explicitly paused first.
---

## 2. Decisions

**CNI — Calico.** *Alternatives: default Minikube CNI, Cilium.* Kubernetes
`NetworkPolicy` objects declare intent but don't enforce anything — that
requires a CNI that implements enforcement, and Minikube's default one
doesn't, meaning every policy in this repo would silently be a no-op.
Calico enforces both ingress and egress policy and is mature and simple to
operate. Cilium was a real alternative — eBPF-based enforcement, richer L7
visibility via Hubble — but it's more operational surface than this scope
needs; Calico is the smaller thing that's still correct.

**Secrets — Bitnami Sealed Secrets.** *Alternatives: plain Secrets, SOPS,
External Secrets Operator.* Plain Kubernetes Secrets are base64, not
encrypted — unsafe to commit to a public repo. Sealed Secrets encrypts
with the in-cluster controller's public key, so only that controller's
private key can decrypt it, making the ciphertext safe to commit. The
tradeoff is real: it's cluster-specific (losing the controller's private
key permanently loses every sealed secret, and a secret sealed for one
cluster can't be reused on another), and it stores an encrypted artifact
in Git rather than fetching credentials dynamically. For a local
single-cluster setup it's the simplest secure GitOps-native option;
production would move to a real secret backend (Vault, AWS/Azure/GCP
Secrets Manager) fetched at runtime rather than stored anywhere in Git.

**Postgres — raw StatefulSet, not an operator.** *Alternatives: bare
Deployment, CloudNativePG, external managed database.* A Deployment has
no concept of stable identity or stable storage per replica — wrong
semantics for a database. A StatefulSet's `volumeClaimTemplates` gives
each pod a persistent, reattachable PVC and a stable name, which
demonstrates the actual primitives correctly for a single-instance local
deployment. It deliberately does *not* give replication, automated
failover, or backups — that's what an operator like CloudNativePG is for,
and it's the first thing I'd swap in the moment this needs to survive a
node failure unattended, or a managed database service if the team
doesn't want to own that lifecycle at all.

**Scaling signal — CPU utilization.** *Alternatives: RPS, latency
percentile, DB connection count, queue depth.* CPU-based HPA is natively
supported by `metrics-server` with zero extra components, and for this
small API it's an acceptable proxy. It's an imperfect one: the API's
critical path includes a network round-trip to Postgres, so it's
plausible for latency to degrade under load while CPU stays flat, because
the bottleneck is I/O wait, not compute. Production scaling would prefer
requests-per-second or a latency percentile via a custom metrics adapter
(Prometheus is already deployed here for exactly that reason) — those
track user-experienced demand more directly than CPU does.

---

## 3. What Minikube Did For Me

Minikube collapses a list of real infrastructure problems into a single
`minikube start`. On bare metal or self-managed infrastructure, each of
these becomes its own ongoing platform responsibility:

- **Control-plane bootstrap.** Minikube stands up the API server,
  scheduler, controller-manager, CoreDNS, and etcd in one shot. Bare metal
  means bootstrapping this yourself with `kubeadm`, Kubespray, or Rancher,
  then owning certificate rotation, control-plane HA, and version
  compatibility going forward.
- **CNI installation.** `--cni=calico` just works. On real infrastructure,
  installing the CNI is a manual step with real consequences if it's
  wrong — node-to-node routing, service IP allocation, and NetworkPolicy
  enforcement all depend on it being installed and configured correctly
  *before* anything else is scheduled.
- **Ingress load-balancing.** `minikube addons enable ingress` gives an
  NGINX ingress controller with a reachable IP for free. On bare metal
  there's no cloud load balancer to provision one automatically — that's
  MetalLB, or a hardware/F5 load balancer, configured and maintained as
  its own component.
- **Storage provisioning.** PVCs in this repo (via the StatefulSet's
  `volumeClaimTemplates`) are satisfied instantly by Minikube's default
  `standard` StorageClass and local provisioner. Bare metal needs a real
  CSI driver (Ceph, Longhorn, an array vendor's driver) and a decision
  about replication and failure domains for that storage layer.
- **etcd and its backup.** Minikube runs and manages etcd internally with
  no visible ceremony. In production, etcd is a stateful distributed
  system in its own right — cluster sizing, encryption at rest, and
  scheduled, *tested* snapshot/restore (`etcdctl snapshot save`) are all
  manual operational responsibilities, and etcd loss is total cluster-state
  loss if there's no working backup.

---

## 4. Production Gaps

- **High availability.** Single control-plane node, one Postgres replica,
  one Prometheus replica. Production needs a multi-node control plane,
  Postgres replication with automated failover (CloudNativePG or
  equivalent), and monitoring that survives losing any single node.
- **Backups.** Currently: PVC persistence only, no automation. Missing
  scheduled backups, offsite storage, and — the part that's usually
  actually missing even when backups "exist" — a tested restore
  procedure with a known RTO/RPO. Would add CloudNativePG's built-in WAL
  archiving + PITR, or `pgBackRest` to S3-compatible storage.
- **Real secret backend.** SealedSecrets stores encrypted material in
  Git and is tied to one cluster's private key with no recovery path if
  that key is lost. Production wants Vault, AWS/Azure/GCP Secrets
  Manager, or External Secrets Operator — secrets fetched dynamically at
  runtime, rotatable without a Git commit, recoverable independent of any
  one cluster.
- **Cluster upgrades.** No documented upgrade strategy. Production needs
  a defined order (control plane → workers), node draining, and
  compatibility validation in a lower environment before touching
  anything serving traffic.
- **Multi-cluster / multi-environment.** One Minikube cluster serves as
  dev, staging, and prod simultaneously today — there's no promotion
  path. Production wants separate clusters (or at minimum separate
  namespaces with equivalent isolation) per environment, managed via
  ArgoCD ApplicationSets or separate root Applications per environment
  branch/path, so a change reaches production only after proving itself
  elsewhere first.
- **Supply-chain hygiene.** The API image is referenced by mutable tag
  (`:1.0.0`), not digest — nothing guarantees what's actually running
  matches what was reviewed. Would pin by digest and resolve it in CI.
- **Verification in CI.** Nothing currently validates that a manifest
  change actually applies cleanly before it reaches `main` — this repo
  had exactly that failure mode (a port mismatch, an empty secret file, a
  CRD referenced with no operator to serve it) and none of it was visible
  without actually running `kubectl apply`. Production wants
  `kubeconform`/`kubeval` and ideally a `kind`-based smoke test gating
  every PR.

---

## 5. Runbook — Database Pod Failure

**Scenario:** `postgres-0` is unavailable; `GET /healthz` on the API is
returning 503.

**Detection.** Prometheus alert `QovesAPIHighHealthFailures` fires off the
API's own health-check failure rate — a good signal because it measures
what a user actually experiences, not just pod phase.

**Step 1 — confirm it's the database, not the API.**
```bash
kubectl get pods -n qoves-app
```
Expect something like `postgres-0   CrashLoopBackOff` while the API pods
themselves are `Running`.

**Step 2 — inspect logs for the actual cause.**
```bash
kubectl logs postgres-0 -n qoves-app
```
Looking specifically for: disk/permission errors, a bad config value, or
data corruption — these three point to different next steps.

**Step 3 — verify storage before anything else.**
```bash
kubectl get pvc -n qoves-app
```
Expect the PVC bound to `postgres-0` (`postgres-storage-postgres-0`) to
still show `Bound`. Because it's a per-replica PVC from
`volumeClaimTemplates`, the data survives the pod's death independent of
why the pod died — this check is what tells you whether you're looking at
a transient pod problem or a storage problem.

**Step 4 — if it's config, fix it through Git, not `kubectl edit`.**
```bash
# edit gitops/postgres/statefulset.yaml
git add . && git commit -m "fix: postgres configuration" && git push
```
ArgoCD reconciles automatically — this is the durable fix, because it
survives the *next* redeploy too, unlike a live patch that `selfHeal`
would revert anyway.

**Step 5 — if it's just a stuck/wedged pod, force recreation.**
```bash
kubectl delete pod postgres-0 -n qoves-app
```
The StatefulSet controller recreates `postgres-0` and reattaches the same
PVC — this is a safe manual action specifically because it doesn't fight
Git; it just nudges Kubernetes to re-converge on the desired state that's
already declared.

**Step 6 — validate recovery.**
```bash
kubectl get pods -n qoves-app
curl http://qoves.local/healthz
```
Expect `postgres-0 Running`, `1/1 Ready`, and `HTTP 200` from `/healthz`.

**Where this runbook stops.** Steps 4–5 recover from configuration
problems or a wedged pod — they do not recover from actual data loss or
corruption on the PVC itself, because there's no backup to restore from
yet (see §4). If the logs in Step 2 point to corruption rather than
config, the honest current answer is "there is no recovery path for
this," which is precisely the gap a real backup/restore story is meant to
close.
