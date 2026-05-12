#!/usr/bin/env bash
# build-push.sh — Build and push both Docker images to your registry.
#
# Usage: ./scripts/build-push.sh <registry>
# Example: ./scripts/build-push.sh docker.io/myuser
#
set -euo pipefail

REGISTRY="${1:-}"
if [[ -z "$REGISTRY" ]]; then
  echo "Usage: $0 <registry>"
  echo "Example: $0 docker.io/myuser"
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> Building rate-limit-app..."
docker build -t "${REGISTRY}/rate-limit-app:latest" "${REPO_ROOT}/app"
docker push "${REGISTRY}/rate-limit-app:latest"

echo "==> Building rate-limit-proxy (OpenResty)..."
docker build -t "${REGISTRY}/rate-limit-proxy:latest" "${REPO_ROOT}/proxy"
docker push "${REGISTRY}/rate-limit-proxy:latest"

echo ""
echo "Done. Update the 'image:' fields in kubernetes/ manifests to use:"
echo "  ${REGISTRY}/rate-limit-app:latest"
echo "  ${REGISTRY}/rate-limit-proxy:latest"
echo ""
echo "Or run sed to patch them automatically:"
echo "  sed -i 's|YOUR_REGISTRY|${REGISTRY}|g' kubernetes/app-deployment.yaml kubernetes/proxy-deployment.yaml"
