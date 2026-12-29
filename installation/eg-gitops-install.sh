#!/usr/bin/env bash
set -euo pipefail
# GitOps install of Envoy Gateway: Argo CD renders the Helm chart that is
# vendored into github.com/imnizam/envoy-gateway (charts/gateway-helm).
# Upgrades/config changes = commit to that repo, not kubectl/helm.
#
# Private repo? register it first:
#   argocd repo add https://github.com/imnizam/envoy-gateway.git --username imnizam --password <github-PAT>

# argocd repo add https://github.com/imnizam/envoy-gateway.git --username imnizam --password <PAT- Personel access token>

cat <<EOF | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: envoy-gateway-gitops
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/imnizam/envoy-gateway.git
    targetRevision: main
    path: installation/charts/gateway-helm
    helm:
      releaseName: envoy-gateway
      # Overrides on top of the chart's values.yaml. Kept here, not in the
      # vendored chart, so chart upgrades don't overwrite them.
      valuesObject:
        config:
          envoyGateway:
            provider:
              kubernetes:
                deploy:
                  # Run each Gateway's Envoy proxy (Deployment, Service, etc.)
                  # in the Gateway's own namespace, e.g. Gateway platform/eg ->
                  # proxy pods in 'platform'. The controller stays in
                  # envoy-gateway-system. Default is ControllerNamespace.
                  type: GatewayNamespace
  destination:
    namespace: envoy-gateway-system
    server: https://kubernetes.default.svc
  # Manual sync: no 'automated' block. Argo CD still detects drift and shows
  # OutOfSync, but only applies when you run 'argocd app sync' or click Sync.
  syncPolicy:
    syncOptions:
    - CreateNamespace=true
    - ServerSideApply=true
    # To switch back to automatic sync, uncomment:
    # automated:
    #   prune: true      # delete resources removed from Git
    #   selfHeal: true   # revert manual kubectl changes back to Git state
    # (or without editing: argocd app set envoy-gateway-gitops --sync-policy automated --auto-prune --self-heal)
EOF
