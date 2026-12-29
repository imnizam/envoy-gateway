# Envoy Gateway installation (GitOps with Argo CD)

Everything needed to stand up Envoy Gateway on a Kubernetes cluster lives in this folder.
Argo CD is installed first, and then Argo CD deploys Envoy Gateway from the Helm chart vendored in
[`installation/charts/gateway-helm`](charts/gateway-helm) (v1.10.1).

| File | Purpose |
|------|---------|
| `argocd-install.sh` | Installs Argo CD, waits for it to be ready, exposes the UI, and logs the `argocd` CLI in |
| `eg-gitops-app.sh` | Creates the `envoy-gateway-gitops` Argo CD Application that points at `installation/charts/gateway-helm` |
| `installation/charts/gateway-helm/` | Envoy Gateway Helm chart; Argo CD renders it from Git |

## Prerequisites

- `kubectl` pointed at the target cluster (`kubectl config current-context`)
- `argocd` CLI (`brew install argocd`)
- A GitHub personal access token with read access, but only if the repo is private

## Steps

```bash
cd installation

# 1. Install Argo CD (add GITHUB_PAT=... if the repo is private)
GITHUB_PAT=<token> ./argocd-install.sh

# 2. Create the Envoy Gateway Application
./eg-gitops-app.sh

# 3. Sync it. The sync policy is manual, so nothing is applied until you do this.
argocd app sync envoy-gateway-gitops
argocd app wait envoy-gateway-gitops --health --timeout 300

# 4. Verify
kubectl -n envoy-gateway-system get pods
kubectl get gatewayclass
```

The Argo CD UI is at https://localhost:8080 (user `admin`; the script prints the password).

### Options for `argocd-install.sh`

| Variable | Default | Meaning |
|----------|---------|---------|
| `ARGOCD_VERSION` | `v3.6.7` | Argo CD release |
| `ARGOCD_NAMESPACE` | `argocd` | Namespace for Argo CD |
| `ARGOCD_PORT` | `8080` | Local port for the port-forward |
| `ARGOCD_EXPOSE` | `portforward` | `loadbalancer` patches the `argocd-server` Service instead |
| `REPO_URL` | this repo | Git repo that Argo CD registers |
| `GITHUB_USER` / `GITHUB_PAT` | `imnizam` / empty | Credentials; the repo is registered only when `GITHUB_PAT` is set |

## Proxy placement

`eg-gitops-app.sh` sets `config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace` in the
Application's Helm values. The controller runs in `envoy-gateway-system`, and the Envoy proxy pods and Service for
each Gateway run in that Gateway's own namespace. For example, the proxy for Gateway `platform/eg` runs in `platform`.
The override is set in the Application, not in `installation/charts/gateway-helm/values.yaml`, so a chart upgrade doesn't overwrite it.

To apply a change to this setting on a running cluster, re-run `./eg-gitops-app.sh` (it updates the Application) and then
`argocd app sync envoy-gateway-gitops`. Envoy Gateway then recreates the proxies in the new namespace, which
changes the Gateway's load balancer address and causes a short outage.

## Day-2 operations

- **Upgrade or change config:** edit `installation/charts/gateway-helm` (values or a new chart version), commit,
  push, then run `argocd app sync envoy-gateway-gitops`. Don't use `kubectl` or `helm` against the cluster directly.
- **Auto-sync:** `argocd app set envoy-gateway-gitops --sync-policy automated --auto-prune --self-heal`
- **Reconnect to the UI after a reboot:** `kubectl -n argocd port-forward svc/argocd-server 8080:443`

## Uninstall

```bash
argocd app delete envoy-gateway-gitops --cascade   # removes Envoy Gateway
kubectl delete -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml
kubectl delete namespace argocd envoy-gateway-system
```
