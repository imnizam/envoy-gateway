# Envoy Gateway installation

Everything needed to stand up Envoy Gateway on a Kubernetes cluster lives in this folder.
Both install methods use the Helm chart vendored in
[`installation/charts/gateway-helm`](charts/gateway-helm), with the same settings.
To see the vendored version, run `grep '^version:' charts/gateway-helm/Chart.yaml`.

| Method | When to use it | Scripts |
|--------|----------------|---------|
| **A. GitOps with Argo CD** (recommended) | Shared or long-lived clusters: Git is the source of truth, and Argo CD shows drift | `argocd-install.sh` → `eg-gitops-install.sh` |
| **B. Helm** | Quick labs, or clusters where you don't want Argo CD | `eg-helm-install.sh` |

Use one method per cluster. Don't install with Helm on a cluster where Argo CD manages Envoy Gateway.

| File | Purpose |
|------|---------|
| `argocd-install.sh` | Installs Argo CD, waits for it to be ready, exposes the UI, and logs the `argocd` CLI in |
| `eg-gitops-install.sh` | Creates the `envoy-gateway-gitops` Argo CD Application that points at `installation/charts/gateway-helm` |
| `eg-helm-install.sh` | Installs or upgrades Envoy Gateway directly with `helm upgrade --install` |
| `upgrade-chart.sh` | Replaces the vendored chart with another Envoy Gateway version (changes only the repo, not the cluster) |
| `installation/charts/gateway-helm/` | Envoy Gateway Helm chart |

## Prerequisites

- `kubectl` pointed at the target cluster (`kubectl config current-context`)
- Method A: the `argocd` CLI (`brew install argocd`), plus a GitHub personal access token with read access if the repo is private
- Method B: `helm` 3 (`brew install helm`)

## Method A: GitOps with Argo CD

```bash
cd installation

# 1. Install Argo CD (add GITHUB_PAT=... if the repo is private)
GITHUB_PAT=<token> ./argocd-install.sh

# 2. Create the Envoy Gateway Application
./eg-gitops-install.sh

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

### Day-2 operations (Argo CD)

- **Upgrade:** see [Upgrading Envoy Gateway](#upgrading-envoy-gateway).
- **Change config:** edit `installation/charts/gateway-helm`, commit,
  push, then run `argocd app sync envoy-gateway-gitops`. Don't use `kubectl` or `helm` against the cluster directly.
- **Auto-sync:** `argocd app set envoy-gateway-gitops --sync-policy automated --auto-prune --self-heal`
- **Reconnect to the UI after a reboot:** `kubectl -n argocd port-forward svc/argocd-server 8080:443`

### Uninstall (Argo CD)

```bash
argocd app delete envoy-gateway-gitops --cascade   # removes Envoy Gateway
kubectl delete -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml
kubectl delete namespace argocd envoy-gateway-system
```

## Method B: Helm

```bash
cd installation

# 1. Install Envoy Gateway (re-run it to upgrade)
./eg-helm-install.sh

# 2. Verify
kubectl -n envoy-gateway-system get pods
helm -n envoy-gateway-system status envoy-gateway
```

The script runs the following command, so you can also run it yourself:

```bash
helm upgrade --install envoy-gateway installation/charts/gateway-helm \
  --namespace envoy-gateway-system --create-namespace \
  --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
  --wait --timeout 5m
```

### Options for `eg-helm-install.sh`

| Variable | Default | Meaning |
|----------|---------|---------|
| `EG_NAMESPACE` | `envoy-gateway-system` | Namespace for the Envoy Gateway controller |
| `EG_RELEASE` | `envoy-gateway` | Helm release name |

### Day-2 operations (Helm)

- **Upgrade:** see [Upgrading Envoy Gateway](#upgrading-envoy-gateway).
- **Change config:** edit `installation/charts/gateway-helm`, then re-run `./eg-helm-install.sh`.
- **See what is deployed:** `helm -n envoy-gateway-system get values envoy-gateway` and `helm -n envoy-gateway-system history envoy-gateway`
- **Roll back:** `helm -n envoy-gateway-system rollback envoy-gateway <revision>`

### Uninstall (Helm)

```bash
helm uninstall envoy-gateway -n envoy-gateway-system
kubectl delete namespace envoy-gateway-system
```

`helm uninstall` leaves the CRDs in place. Delete them separately only when no Gateway API resources are left on the cluster.

## Upgrading Envoy Gateway

`upgrade-chart.sh` takes only the target version. It pulls that chart from `oci://docker.io/envoyproxy/gateway-helm`,
checks that it renders with this repo's settings, and replaces `charts/gateway-helm`. It doesn't touch any cluster.

```bash
cd installation

# 1. Read the release notes for breaking changes: https://github.com/envoyproxy/gateway/releases
# 2. Swap the vendored chart (the leading 'v' is optional)
./upgrade-chart.sh v1.11.0

# 3a. Argo CD: commit, push and sync
git add charts/gateway-helm
git commit -m "Upgrade Envoy Gateway chart to v1.11.0"
git push
argocd app sync envoy-gateway-gitops

# 3b. Helm: re-run the install script
./eg-helm-install.sh
```

**CRDs:** Helm installs the CRDs in `charts/gateway-helm/charts/crds/crds/` on first install but never upgrades them.
`eg-helm-install.sh` therefore applies them with `kubectl apply --server-side` on every run.
Argo CD applies CRDs on every sync, so the GitOps method needs no extra step.

If the new chart doesn't render with this repo's settings, the script stops and leaves the current chart unchanged.
To roll back, run `./upgrade-chart.sh <previous-version>` or `git checkout -- charts/gateway-helm`.

## Proxy placement

Both methods set `config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace`:
`eg-gitops-install.sh` sets it in the Application's Helm values, and `eg-helm-install.sh` passes it with `--set`.
The controller runs in `envoy-gateway-system`, and the Envoy proxy pods and Service for
each Gateway run in that Gateway's own namespace. For example, the proxy for Gateway `platform/eg` runs in `platform`.
The setting isn't in `installation/charts/gateway-helm/values.yaml`, so a chart upgrade doesn't overwrite it.
If you change it, change it in both scripts.

To apply a change to this setting on a running cluster:
- **Argo CD:** re-run `./eg-gitops-install.sh` (it updates the Application), then `argocd app sync envoy-gateway-gitops`
- **Helm:** re-run `./eg-helm-install.sh`

Envoy Gateway then recreates the proxies in the new namespace, which
changes the Gateway's load balancer address and causes a short outage.

## Next step

Run the [quickstart](../scenarios/00-quickstart/README.md) to deploy a shared Gateway and a sample backend.
