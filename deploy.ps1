#!/usr/bin/env pwsh
<#
.SYNOPSIS
  deploy.ps1 — single-command bootstrap for the Qoves take-home stack (Windows/PowerShell).

.DESCRIPTION
  What it does, end to end:
    1. Create a 2-node Minikube cluster with Calico as the CNI
    2. Enable the ingress and metrics-server addons
    3. Install ArgoCD and the Sealed Secrets controller
    4. Generate the postgres-secret SealedSecret against THIS cluster's
       controller (this is the one thing GitOps alone can't do, because a
       SealedSecret is encrypted per-cluster and can't be pre-committed
       generically) and commit + push it back into this repo
    5. Apply gitops/root-app.yaml — from that point ArgoCD's app-of-apps
       takes over and reconciles everything else from Git
    6. Wait for every child Application to become Healthy/Synced
    7. Print how to reach the API

.NOTES
  Requirements: minikube, kubectl, git, and either kubeseal already on PATH
  or internet access to download it. Works in Windows PowerShell 5.1+ or
  PowerShell 7+ (pwsh), on Windows, macOS, or Linux.

.EXAMPLE
  ./deploy.ps1
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Namespace = "qoves-app"
$DbName    = "qoves"
$DbUser    = "qoves"

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Die {
    param([string]$Message)
    Write-Host ""
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Test-CommandExists {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function New-RandomPassword {
    param([int]$Length = 32)
    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    # Base64, then strip characters that are awkward in shells/YAML/URLs.
    $b64 = [Convert]::ToBase64String($bytes)
    $clean = ($b64 -replace '[^A-Za-z0-9]', '')
    return $clean.Substring(0, [Math]::Min($Length, $clean.Length))
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------
foreach ($cmd in @("minikube", "kubectl", "git")) {
    if (-not (Test-CommandExists $cmd)) {
        Die "$cmd is not installed or not on PATH."
    }
}

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $RepoRoot

# -----------------------------------------------------------------------------
# 1. Cluster
# -----------------------------------------------------------------------------
$profileRunning = $false
try {
    minikube status -p qoves *> $null
    if ($LASTEXITCODE -eq 0) { $profileRunning = $true }
} catch { $profileRunning = $false }

if ($profileRunning) {
    Write-Step "Minikube profile 'qoves' already running, reusing it"
} else {
    Write-Step "Starting 2-node Minikube cluster with Calico CNI"
    minikube start -p qoves --nodes=2 --cni=calico
    if ($LASTEXITCODE -ne 0) { Die "minikube start failed." }
}
kubectl config use-context qoves

Write-Step "Enabling ingress and metrics-server addons"
minikube -p qoves addons enable ingress
minikube -p qoves addons enable metrics-server

# -----------------------------------------------------------------------------
# 2. Platform controllers (installed by hand because they bootstrap the
#    GitOps control plane itself — everything after this is managed by Git)
# -----------------------------------------------------------------------------
Write-Step "Installing ArgoCD"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

Write-Step "Installing Sealed Secrets controller"
kubectl apply -f https://github.com/bitnami-labs/sealed-secrets/releases/latest/download/controller.yaml

Write-Step "Waiting for controllers to become ready"
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s
kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=180s

if (-not (Test-CommandExists "kubeseal")) {
    Write-Step "Installing kubeseal CLI"

    $releaseJson = Invoke-RestMethod -Uri "https://api.github.com/repos/bitnami-labs/sealed-secrets/releases/latest"
    $version = $releaseJson.tag_name.TrimStart("v")

    $osName = if ($IsWindows) { "windows" } elseif ($IsMacOS) { "darwin" } else { "linux" }
    $archRaw = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
    $arch = switch ($archRaw) {
        "X64"   { "amd64" }
        "Arm64" { "arm64" }
        default { "amd64" }
    }

    $ext = if ($IsWindows) { "zip" } else { "tar.gz" }
    $assetUrl = "https://github.com/bitnami-labs/sealed-secrets/releases/download/v$version/kubeseal-$version-$osName-$arch.$ext"
    $downloadPath = Join-Path ([System.IO.Path]::GetTempPath()) "kubeseal.$ext"

    Invoke-WebRequest -Uri $assetUrl -OutFile $downloadPath

    $extractDir = Join-Path ([System.IO.Path]::GetTempPath()) "kubeseal-extract"
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null

    if ($IsWindows) {
        Expand-Archive -Path $downloadPath -DestinationPath $extractDir -Force
        $binName = "kubeseal.exe"
    } else {
        tar -xzf $downloadPath -C $extractDir
        $binName = "kubeseal"
    }

    $destDir = if ($IsWindows) {
        Join-Path $env:USERPROFILE "bin"
    } else {
        Join-Path $HOME ".local/bin"
    }
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    Copy-Item -Path (Join-Path $extractDir $binName) -Destination $destDir -Force

    $env:PATH = "$destDir$([System.IO.Path]::PathSeparator)$env:PATH"

    if (-not (Test-CommandExists "kubeseal")) {
        Die "kubeseal was downloaded to $destDir but is not on PATH. Add $destDir to PATH and re-run."
    }
}

# -----------------------------------------------------------------------------
# 3. Namespace must exist before we can seal a secret into it
# -----------------------------------------------------------------------------
kubectl create namespace $Namespace --dry-run=client -o yaml | kubectl apply -f -

# -----------------------------------------------------------------------------
# 4. Generate postgres-secret, sealed for THIS cluster, and write it into Git
# -----------------------------------------------------------------------------
Write-Step "Generating postgres-secret and sealing it for this cluster"
$DbPassword  = New-RandomPassword -Length 32
$DatabaseUrl = "postgresql://${DbUser}:${DbPassword}@postgres.${Namespace}.svc.cluster.local:5432/${DbName}"

$secretJson = kubectl create secret generic postgres-secret `
    --namespace=$Namespace `
    --from-literal=POSTGRES_USER=$DbUser `
    --from-literal=POSTGRES_PASSWORD=$DbPassword `
    --from-literal=POSTGRES_DB=$DbName `
    --from-literal=DATABASE_URL=$DatabaseUrl `
    --dry-run=client -o json

$sealedYaml = $secretJson | kubeseal --format=yaml `
    --controller-name=sealed-secrets-controller `
    --controller-namespace=kube-system

$secretPath = Join-Path $RepoRoot "gitops/postgres/secret-sealed.yaml"
Set-Content -Path $secretPath -Value $sealedYaml -NoNewline

$gitStatus = git -C $RepoRoot status --porcelain "gitops/postgres/secret-sealed.yaml"
if ($gitStatus) {
    Write-Step "Committing the newly sealed secret to Git (ArgoCD can only sync what's in the repo)"
    git -C $RepoRoot add gitops/postgres/secret-sealed.yaml
    git -C $RepoRoot commit -m "chore: seal postgres-secret for this cluster"
    git -C $RepoRoot push origin HEAD
    if ($LASTEXITCODE -ne 0) {
        Die "Could not push. Push gitops/postgres/secret-sealed.yaml to your repo manually, then re-run this script."
    }
} else {
    Write-Step "Sealed secret unchanged, nothing to commit"
}

# -----------------------------------------------------------------------------
# 5. Hand off to GitOps — this is the one manual apply the write-up promises
# -----------------------------------------------------------------------------
Write-Step "Applying root Application (app-of-apps) — ArgoCD takes it from here"
kubectl apply -f gitops/root-app.yaml

# -----------------------------------------------------------------------------
# 6. Wait for reconciliation
# -----------------------------------------------------------------------------
Write-Step "Waiting for child Applications to sync (this can take a few minutes)"
foreach ($app in @("qoves-namespace", "postgres", "qoves-api", "monitoring")) {
    Write-Host "  waiting for Application/$app ..."
    kubectl -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced "application/$app" --timeout=300s 2>$null
}

kubectl -n $Namespace rollout status statefulset/postgres --timeout=300s 2>$null
kubectl -n $Namespace rollout status deploy/qoves-api --timeout=300s 2>$null

# -----------------------------------------------------------------------------
# 7. Summary
# -----------------------------------------------------------------------------
$MinikubeIp = (minikube -p qoves ip).Trim()

$ArgoPwBase64 = kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>$null
$ArgoPw = if ($ArgoPwBase64) {
    [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ArgoPwBase64))
} else {
    "<see argocd-initial-admin-secret>"
}

Write-Step "Done. Current status:"
kubectl -n argocd get applications
Write-Host ""
kubectl -n $Namespace get pods

Write-Host ""
Write-Host "------------------------------------------------------------------------------"
Write-Host "Add this to your hosts file to reach the API through the ingress:"
Write-Host "  (Windows: C:\Windows\System32\drivers\etc\hosts, run editor as Administrator)"
Write-Host "  $MinikubeIp  qoves.local"
Write-Host ""
Write-Host "Then:"
Write-Host "  curl http://qoves.local/healthz"
Write-Host ""
Write-Host "ArgoCD UI:"
Write-Host "  kubectl -n argocd port-forward svc/argocd-server 8080:443"
Write-Host "  https://localhost:8080   (user: admin, password: $ArgoPw)"
Write-Host "------------------------------------------------------------------------------"
