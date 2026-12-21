#!/usr/bin/env bash
# Install Kyverno (policy engine used for validating + mutating admission).
# Pinned to chart 3.9.2 (Kyverno v1.19.2): v1.20+ no longer accepts legacy kyverno.io/v1 ClusterPolicy.
# Migrating to the CEL-based policies.kyverno.io types is a later improvement.
# If you already installed a newer chart: helm uninstall kyverno -n kyverno
set -euo pipefail
helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo update
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace --version "${KYVERNO_CHART_VERSION:-3.9.2}"
kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s
echo "Kyverno ready. Next: make policies"
