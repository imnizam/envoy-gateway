#!/usr/bin/env bash
# Install (or upgrade) Envoy Gateway directly with Helm, without Argo CD.
# Uses the same vendored chart and the same settings as eg-gitops-install.sh.
#
# Use one install method per cluster: either this script or Argo CD, not both.
#
# Usage:
#   ./eg-helm-install.sh
#
# Overridable settings (environment variables):
#   EG_NAMESPACE   namespace for the Envoy Gateway controller (default envoy-gateway-system)
#   EG_RELEASE     Helm release name                         (default envoy-gateway)
#
# Safe to re-run: 'helm upgrade --install' installs the first time and upgrades after that.

set -euo pipefail

EG_NAMESPACE="${EG_NAMESPACE:-envoy-gateway-system}"
EG_RELEASE="${EG_RELEASE:-envoy-gateway}"
CHART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/charts/gateway-helm"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# --- 1. Prerequisites -------------------------------------------------------
log "Checking prerequisites"
command -v kubectl >/dev/null || die "kubectl not found"
command -v helm >/dev/null || die "helm not found (brew install helm)"
[[ -f "${CHART_DIR}/Chart.yaml" ]] || die "chart not found at ${CHART_DIR}"
kubectl cluster-info >/dev/null 2>&1 || die "cannot reach the cluster; check your kubeconfig"

if kubectl get application.argoproj.io -A 2>/dev/null | grep -q envoy-gateway; then
  die "an Argo CD Application for Envoy Gateway already exists; manage it through Argo CD instead"
fi

CONTEXT="$(kubectl config current-context)"
CHART_VERSION="$(awk '/^version:/{print $2}' "${CHART_DIR}/Chart.yaml")"
echo "Cluster context : ${CONTEXT}"
echo "Chart           : ${CHART_DIR} (${CHART_VERSION})"
echo "Release         : ${EG_RELEASE} in ${EG_NAMESPACE}"
if [[ -t 0 ]]; then
  read -r -p "Install Envoy Gateway into '${CONTEXT}'? [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || die "aborted"
fi

# --- 2. CRDs ------------------------------------------------------------------
# Helm installs CRDs from a chart's crds/ directory only on first install and
# never upgrades them, so apply them explicitly (server-side: they are large).
log "Applying Gateway API and Envoy Gateway CRDs"
kubectl apply --server-side --force-conflicts -R -f "${CHART_DIR}/charts/crds/crds"

# --- 3. Install / upgrade ---------------------------------------------------
log "Installing Envoy Gateway ${CHART_VERSION}"
# deploy.type=GatewayNamespace: each Gateway's Envoy proxy runs in the Gateway's
# own namespace (e.g. Gateway platform/eg -> proxy pods in 'platform').

helm upgrade --install "${EG_RELEASE}" "${CHART_DIR}" \
  --namespace "${EG_NAMESPACE}" --create-namespace \
  --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
  --wait --timeout 5m

# --- 4. Verify ----------------------------------------------------------------
log "Waiting for the controller to be available"
kubectl -n "${EG_NAMESPACE}" wait deployment/envoy-gateway --for=condition=Available --timeout=300s
kubectl -n "${EG_NAMESPACE}" get pods

log "Envoy Gateway is ready"
cat <<EOF
Next step - run the quickstart from the repo root:
  ./scenarios/00-quickstart/certs.sh
  kubectl apply -k scenarios/00-quickstart
  kubectl apply -f scenarios/00-quickstart/backend.yaml

Upgrade or change config : edit charts/gateway-helm, then re-run this script
Uninstall                : helm uninstall ${EG_RELEASE} -n ${EG_NAMESPACE}
EOF
