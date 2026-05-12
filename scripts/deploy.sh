#!/usr/bin/env bash
# deploy.sh — Apply all Kubernetes manifests in dependency order.
#
# Usage: ./scripts/deploy.sh
#
# Prerequisites:
#   - kubectl is configured and pointing at your cluster
#   - Images have been built and pushed (run build-push.sh first)
#   - Replace YOUR_REGISTRY in app-deployment.yaml and proxy-deployment.yaml
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
K8S="${REPO_ROOT}/kubernetes"

echo "==> Creating namespace..."
kubectl apply -f "${K8S}/namespace.yaml"

echo "==> Deploying Redis..."
kubectl apply -f "${K8S}/redis-deployment.yaml"
kubectl apply -f "${K8S}/redis-service.yaml"

echo "==> Deploying app..."
kubectl apply -f "${K8S}/app-deployment.yaml"
kubectl apply -f "${K8S}/app-service.yaml"

echo "==> Applying proxy ConfigMaps (all algorithms)..."
kubectl apply -f "${K8S}/proxy-configmap-leaky-bucket.yaml"
kubectl apply -f "${K8S}/proxy-configmap-token-bucket.yaml"
kubectl apply -f "${K8S}/proxy-configmap-fixed-window.yaml"

echo "==> Deploying proxy (default: leaky-bucket)..."
kubectl apply -f "${K8S}/proxy-deployment.yaml"
kubectl apply -f "${K8S}/proxy-service.yaml"

echo ""
echo "==> Waiting for pods to be ready..."
kubectl rollout status deployment/redis -n rate-limit-demo
kubectl rollout status deployment/app   -n rate-limit-demo
kubectl rollout status deployment/proxy -n rate-limit-demo

echo ""
echo "All pods ready. Get your node IP:"
echo "  kubectl get nodes -o wide"
echo ""
echo "Access the proxy at:  http://<NODE_IP>:30080/"
echo "Check Redis counters: kubectl exec -n rate-limit-demo deploy/redis -- redis-cli keys '*'"
