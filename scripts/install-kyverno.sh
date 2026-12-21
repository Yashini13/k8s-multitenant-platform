#!/usr/bin/env bash
# Install Kyverno (policy engine used for validating + mutating admission).
set -euo pipefail
helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo update
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace
kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s
echo "Kyverno ready. Next: make policies"
