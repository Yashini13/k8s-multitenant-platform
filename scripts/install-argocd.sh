#!/usr/bin/env bash
# Install Argo CD (pinned) and hand the cluster over to GitOps.
#   1. helm chart argo/argo-cd 10.20.12 (= Argo CD v3.6.6) with argocd/values.yaml
#   2. AppProjects (platform, team-a/b/c) so the root app's project exists
#   3. account passwords (random, kept in git-ignored users/argocd/)
#   4. root app-of-apps: Argo CD then syncs everything else from GitHub (main branch)
# Argo CD only sees what is PUSHED: git push before running this.
set -euo pipefail
cd "$(dirname "$0")/.."
CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.12}"

helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm repo update argo >/dev/null
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace \
  --version "$CHART_VERSION" -f argocd/values.yaml --wait --timeout 10m

kubectl -n argocd rollout status deploy/argocd-server deploy/argocd-repo-server deploy/argocd-applicationset-controller --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
kubectl wait --for=condition=Established crd/applications.argoproj.io crd/appprojects.argoproj.io --timeout=60s

kubectl apply -f argocd/projects/
./scripts/argocd-accounts.sh
kubectl apply -f argocd/root-app.yaml
echo "Argo CD installed. UI: make argocd-ui   password: make argocd-password"
