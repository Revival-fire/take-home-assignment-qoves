# Qoves Take-Home — Deployment

A small Flask API + PostgreSQL, deployed to Kubernetes via ArgoCD using the
app-of-apps GitOps pattern. See [`Writeup.md`](./Writeup.md) for the full
architecture writeup, ADRs, and failure runbook.

## Repository layout

```text
app/                   Flask API source + Dockerfile
gitops/
  root-app.yaml        The one manifest you apply by hand
  applications/        "App of apps" — one Application per component
  namespaces/           -> creates the qoves-app namespace
  postgres/              -> StatefulSet + Service + sealed DB credentials
  api/                    -> Deployment + Service + Ingress + HPA + NetworkPolicy
  monitoring/             -> Prometheus + alert rules + NetworkPolicy
deploy.sh             One-command bootstrap (see below)
```

## Option A — one command

```bash
./deploy.sh
```

This creates the Minikube cluster, installs ArgoCD and Sealed Secrets,
generates and commits a `postgres-secret` sealed for your cluster, applies
`gitops/root-app.yaml`, and waits until everything is healthy. Requires
`minikube`, `kubectl`, `git`, and `openssl`; push access to this repo (the
sealed secret has to be committed so ArgoCD can pick it up).

## Option B — step by step

**1. Create the cluster**

```bash
minikube start --nodes=2 --cni=calico
minikube addons enable ingress
minikube addons enable metrics-server
```

**2. Install the platform controllers** (installed by hand because they
bootstrap the GitOps control plane itself — everything after this point is
managed by Git)

```bash
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

kubectl apply -f https://github.com/bitnami-labs/sealed-secrets/releases/latest/download/controller.yaml
```

**3. Generate the database secret for your cluster**

SealedSecrets are encrypted with the *specific* controller's public key, so
this step can't be skipped or pre-baked — it has to run against your live
cluster:

```bash
kubectl create namespace qoves-app

kubectl create secret generic postgres-secret \
  --namespace=qoves-app \
  --from-literal=POSTGRES_USER=qoves \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 24)" \
  --from-literal=POSTGRES_DB=qoves \
  --from-literal=DATABASE_URL="postgresql://qoves:<same-password>@postgres.qoves-app.svc.cluster.local:5432/qoves" \
  --dry-run=client -o json \
| kubeseal --format=yaml \
    --controller-name=sealed-secrets-controller \
    --controller-namespace=kube-system \
> gitops/postgres/secret-sealed.yaml

git add gitops/postgres/secret-sealed.yaml
git commit -m "chore: seal postgres-secret"
git push
```

**4. Deploy everything through GitOps**

```bash
kubectl apply -f gitops/root-app.yaml
```

ArgoCD creates the child Applications (namespace → postgres → api →
monitoring, in that order via sync-wave annotations) and reconciles them
from Git. No further `kubectl apply` is needed.

**5. Verify**

```bash
kubectl -n argocd get applications
kubectl -n qoves-app get pods

echo "$(minikube ip)  qoves.local" | sudo tee -a /etc/hosts
curl http://qoves.local/healthz
```

## Making a change

Edit a manifest, commit, push. ArgoCD's `selfHeal`/`automated` sync policy
picks up the diff and reconciles the cluster — no manual `kubectl apply`.

```bash
git add . && git commit -m "scale API deployment" && git push
```
