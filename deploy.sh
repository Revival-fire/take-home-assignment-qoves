#!/usr/bin/env bash
#
# deploy.sh — single-command bootstrap for the Qoves take-home stack.
#
# What it does, end to end:
#   1. Create a 2-node Minikube cluster with Calico as the CNI
#   2. Enable the ingress and metrics-server addons
#   3. Install ArgoCD and the Sealed Secrets controller
#   4. Generate the postgres-secret SealedSecret against THIS cluster's
#      controller (this is the one thing GitOps alone can't do, because a
#      SealedSecret is encrypted per-cluster and can't be pre-committed
#      generically) and commit + push it back into this repo
#   5. Apply gitops/root-app.yaml — from that point ArgoCD's app-of-apps
#      takes over and reconciles everything else from Git
#   6. Wait for every child Application to become Healthy/Synced
#   7. Print how to reach the API
#
# Usage:
#   ./deploy.sh
#
# Requirements: minikube, kubectl, git, openssl, and either an internet
# connection to fetch kubeseal, or kubeseal already on PATH.
#
set -euo pipefail

REPO_URL="https://github.com/Revival-fire/qoves-take-home-assignment.git"
NAMESPACE="qoves-app"
DB_NAME="qoves"
DB_USER="qoves"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$1" >&2; exit 1; }

command -v minikube >/dev/null || die "minikube is not installed. See: https://minikube.sigs.k8s.io/docs/start/"
command -v kubectl  >/dev/null || die "kubectl is not installed."
command -v git      >/dev/null || die "git is not installed."
command -v openssl  >/dev/null || die "openssl is not installed."

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# ---------------------------------------------------------------------------
# 1. Cluster
# ---------------------------------------------------------------------------
if minikube status -p qoves >/dev/null 2>&1; then
  log "Minikube profile 'qoves' already running, reusing it"
else
  log "Starting
kubectl apply -n argocd -f https://raw.githubuserc 2-node Minikube cluster with Calico CNI"
  minikube start -p qoves --nodes=2 --cni=calico
fi
kubectl config use-context qoves

log "Enabling ingress and metrics-server addons"
minikube -p qoves addons enable ingress
minikube -p qoves addons enable metrics-server

# ---------------------------------------------------------------------------
# 2. Platform controllers (these bootstrap the GitOps control plane itself,
#    so they're the only things applied by hand rather than through Git)
# ---------------------------------------------------------------------------
log "Installing ArgoCD"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -ontent.com/argoproj/argo-cd/stable/manifests/install.yaml

log "Installing Sealed Secrets controller"
kubectl apply -f https://github.com/bitnami-labs/sealed-secrets/releases/latest/download/controller.yaml

log "Waiting for controllers to become ready"
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s
kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=180s

if ! command -v kubeseal >/dev/null; then
  log "Installing kubeseal CLI"
  KUBESEAL_VERSION="$(curl -fsSL https://api.github.com/repos/bitnami-labs/sealed-secrets/releases/latest | grep '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/')"
  ARCH="$(uname -m)"; [ "$ARCH" = "x86_64" ] && ARCH="amd64"; [ "$ARCH" = "aarch64" ] && ARCH="arm64"
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
  curl -fsSLo /tmp/kubeseal.tar.gz \
    "https://github.com/bitnami-labs/sealed-secrets/releases/download/v${KUBESEAL_VERSION}/kubeseal-${KUBESEAL_VERSION}-${OS}-${ARCH}.tar.gz"
  tar -xzf /tmp/kubeseal.tar.gz -C /tmp kubeseal
  sudo mv /tmp/kubeseal /usr/local/bin/kubeseal 2>/dev/null || mv /tmp/kubeseal "$HOME/.local/bin/kubeseal"
fi

# ---------------------------------------------------------------------------
# 3. Namespace must exist before we can seal a secret into it
# ---------------------------------------------------------------------------
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

# ---------------------------------------------------------------------------
# 4. Generate postgres-secret, sealed for THIS cluster, and write it into Git
# ---------------------------------------------------------------------------
log "Generating postgres-secret and sealing it for this cluster"
DB_PASSWORD="$(openssl rand -base64 24 | tr -d '\n=/+' | cut -c1-32)"
DATABASE_URL="postgresql://${DB_USER}:${DB_PASSWORD}@postgres.${NAMESPACE}.svc.cluster.local:5432/${DB_NAME}"

kubectl create secret generic postgres-secret \
  --namespace="$NAMESPACE" \
  --from-literal=POSTGRES_USER="$DB_USER" \
  --from-literal=POSTGRES_PASSWORD="$DB_PASSWORD" \
  --from-literal=POSTGRES_DB="$DB_NAME" \
  --from-literal=DATABASE_URL="$DATABASE_URL" \
  --dry-run=client -o json \
| kubeseal --format=yaml \
    --controller-name=sealed-secrets-controller \
    --controller-namespace=kube-system \
> gitops/postgres/secret-sealed.yaml

if git -C "$REPO_ROOT" status --porcelain gitops/postgres/secret-sealed.yaml | grep -q .; then
  log "Committing the newly sealed secret to Git (ArgoCD can only sync what's in the repo)"
  git -C "$REPO_ROOT" add gitops/postgres/secret-sealed.yaml
  git -C "$REPO_ROOT" commit -m "chore: seal postgres-secret for this cluster"
  git -C "$REPO_ROOT" push origin HEAD || die "Could not push. Push gitops/postgres/secret-sealed.yaml to your repo manually, then re-run this script."
else
  log "Sealed secret unchanged, nothing to commit"
fi

# ---------------------------------------------------------------------------
# 5. Hand off to GitOps — this is the one manual apply the write-up promises
# ---------------------------------------------------------------------------
log "Applying root Application (app-of-apps) — ArgoCD takes it from here"
kubectl apply -f gitops/root-app.yaml

# ---------------------------------------------------------------------------
# 6. Wait for reconciliation
# ---------------------------------------------------------------------------
log "Waiting for child Applications to sync (this can take a few minutes)"
for app in qoves-namespace postgres qoves-api monitoring; do
  echo "  waiting for Application/$app ..."
  kubectl -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced application/"$app" --timeout=300s || true
done

kubectl -n "$NAMESPACE" rollout status statefulset/postgres --timeout=300s || true
kubectl -n "$NAMESPACE" rollout status deploy/qoves-api --timeout=300s || true

# ---------------------------------------------------------------------------
# 7. Summary
# ---------------------------------------------------------------------------
MINIKUBE_IP="$(minikube -p qoves ip)"
ARGOCD_PW="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"

log "Done. Current status:"
kubectl -n argocd get applications
echo
kubectl -n "$NAMESPACE" get pods

cat <<INFO

------------------------------------------------------------------------------
Add this to /etc/hosts to reach the API through the ingress:
  ${MINIKUBE_IP}  qoves.local

Then:
  curl http://qoves.local/healthz

ArgoCD UI:
  kubectl -n argocd port-forward svc/argocd-server 8080:443
  https://localhost:8080   (user: admin, password: ${ARGOCD_PW:-<see argocd-initial-admin-secret>})
------------------------------------------------------------------------------
INFO
