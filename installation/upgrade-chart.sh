#!/usr/bin/env bash
# Replace the vendored Envoy Gateway Helm chart (charts/gateway-helm) with another version.
# This only changes files in this repo; it does not touch any cluster.
#
# Usage:
#   ./upgrade-chart.sh v1.11.0      # the leading 'v' is optional
#
# After it finishes, roll the new chart out with the install method the cluster uses:
#   Argo CD : commit + push, then 'argocd app sync envoy-gateway-gitops'
#   Helm    : ./eg-helm-install.sh

set -euo pipefail

CHART_REPO="oci://docker.io/envoyproxy/gateway-helm"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART_DIR="${SCRIPT_DIR}/charts/gateway-helm"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[[ $# -eq 1 ]] || die "usage: $0 <envoy-gateway-version>   e.g. $0 v1.11.0"
VERSION="v${1#v}"
command -v helm >/dev/null || die "helm not found (brew install helm)"

CURRENT="$(awk '/^version:/{print $2}' "${CHART_DIR}/Chart.yaml" 2>/dev/null || echo none)"
echo "Current chart : ${CURRENT}"
echo "Target chart  : ${VERSION}"
[[ "${CURRENT}" != "${VERSION}" ]] || { echo "Already at ${VERSION}; nothing to do."; exit 0; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# --- 1. Download -------------------------------------------------------------
log "Pulling ${CHART_REPO}:${VERSION}"
helm pull "${CHART_REPO}" --version "${VERSION}" --untar --untardir "${TMP}" \
  || die "could not pull ${VERSION}; check the version at https://github.com/envoyproxy/gateway/releases"

PULLED="$(awk '/^version:/{print $2}' "${TMP}/gateway-helm/Chart.yaml")"
[[ "${PULLED}" == "${VERSION}" ]] || die "pulled chart reports version ${PULLED}, expected ${VERSION}"

# --- 2. Check it renders with our settings ----------------------------------
# Same override as eg-gitops-install.sh / eg-helm-install.sh.
log "Checking the new chart renders with deploy.type=GatewayNamespace"
helm template envoy-gateway "${TMP}/gateway-helm" --namespace envoy-gateway-system \
  --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace >/dev/null \
  || die "new chart does not render with our settings; chart left unchanged"

# --- 3. Replace --------------------------------------------------------------
log "Replacing ${CHART_DIR}"
rm -rf "${CHART_DIR}"
mkdir -p "$(dirname "${CHART_DIR}")"
mv "${TMP}/gateway-helm" "${CHART_DIR}"

if git -C "${SCRIPT_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Changed files:"
  git -C "${SCRIPT_DIR}" status --short -- "${CHART_DIR}" | head -20
fi

# --- 4. Next steps -----------------------------------------------------------
log "Chart updated: ${CURRENT} -> ${VERSION}"
cat <<EOF
Before rolling out, read the release notes for breaking changes:
  https://github.com/envoyproxy/gateway/releases/tag/${VERSION}

Roll out with the install method the cluster uses:
  Argo CD : git add charts/gateway-helm && git commit -m "Upgrade Envoy Gateway chart to ${VERSION}" && git push
            argocd app sync envoy-gateway-gitops
  Helm    : ./eg-helm-install.sh      (also applies the updated CRDs)
EOF
