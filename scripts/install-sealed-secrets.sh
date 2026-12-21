#!/usr/bin/env bash
# Install the Sealed Secrets controller and the kubeseal CLI hint.
# Sealed secrets let you commit encrypted secrets to Git; only the in-cluster controller can decrypt.
set -euo pipefail
helm repo add sealed-secrets https://bitnami-labs.github.io/sealed-secrets
helm repo update
helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets \
  -n kube-system --set fullnameOverride=sealed-secrets-controller
kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=120s
echo "Install kubeseal: https://github.com/bitnami-labs/sealed-secrets/releases"
echo "Example:"
echo "  kubectl create secret generic db-creds -n team-a-backend --from-literal=password=s3cr3t --dry-run=client -o yaml \\"
echo "    | kubeseal --format yaml > secrets/team-a-db-creds.sealed.yaml"
