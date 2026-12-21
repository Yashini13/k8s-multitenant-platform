#!/usr/bin/env bash
# Start a local minikube cluster with Calico so NetworkPolicies are enforced.
set -euo pipefail

PROFILE="${PROFILE:-mt-platform}"

minikube start -p "$PROFILE" \
  --driver=docker \
  --nodes=2 \
  --cpus=2 --memory=4096 \
  --cni=calico \
  --container-runtime=containerd

kubectl config use-context "$PROFILE"
kubectl get nodes -o wide
echo "Cluster '$PROFILE' ready. Wait for calico pods: kubectl -n kube-system get pods -l k8s-app=calico-node"
