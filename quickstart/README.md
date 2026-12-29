# Quickstart: shared Gateway with routes from other namespaces

A minimal test: send a request to Envoy Gateway and get a reply from a sample backend.
The platform team and the application team each own their own namespace. Use it as the base for later use cases.

## Namespace layout

| Namespace | Owner | Contents | Manifest |
|-----------|-------|----------|----------|
| `envoy-gateway-system` | Platform | Envoy Gateway controller (installed by Argo CD) | [`../installation`](../installation/README.md) |
| `platform` | Platform | Shared Gateway `eg` and its Envoy proxy pods and Service (GatewayClass `eg` is cluster-scoped) | [`platform.yaml`](platform.yaml) |
| `backend` | Application | `backend` echo server and its HTTPRoute | [`backend.yaml`](backend.yaml) |

```
client ──► Envoy proxy ──► Gateway platform/eg ──► HTTPRoute backend/backend ──► Service backend/backend:3000
           (platform)              listener http:80     host www.example.com, path /
```

### How the namespaces are connected

- **Attaching the route to the Gateway.** The Gateway's `http` listener accepts routes only from namespaces
  labelled `shared-gateway-access: "true"` (`allowedRoutes.namespaces.from: Selector`).
  The `backend` namespace has that label, and its HTTPRoute names the Gateway with
  `parentRefs: {name: eg, namespace: platform}`.
  A route in a namespace without the label is not attached to the Gateway.
- **The route and its backend.** The HTTPRoute and the Service are both in `backend`, so no ReferenceGrant is needed.
  You need a ReferenceGrant in the target namespace only when a route points at a Service in a *different* namespace.

## Prerequisites

Envoy Gateway must be installed and healthy. See [`../installation`](../installation/README.md).

```bash
kubectl -n envoy-gateway-system get pods
```

## 1. Deploy

Run these from the repo root.

```bash
# Platform team: namespace, GatewayClass and the shared Gateway (once per cluster)
kubectl apply -f quickstart/platform.yaml

# Application team: namespace, backend and HTTPRoute
kubectl apply -f quickstart/backend.yaml
```

## 2. Check that the resources are ready

```bash
kubectl get gatewayclass eg                    # ACCEPTED should be True
kubectl -n platform get gateway eg             # PROGRAMMED should be True; ADDRESS is filled once a load balancer is assigned
kubectl -n backend get httproute backend
kubectl -n backend get pods -l app=backend
```

Check that the route is attached to the Gateway. Both conditions should be `True`:

```bash
kubectl -n backend get httproute backend \
  -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
# Accepted=True (Accepted)
# ResolvedRefs=True (ResolvedRefs)
```

The Gateway should report 1 attached route:

```bash
kubectl -n platform get gateway eg -o jsonpath='{.status.listeners[0].attachedRoutes}{"\n"}'
```

Envoy Gateway runs in `GatewayNamespace` mode (set in [`eg-gitops-app.sh`](../installation/eg-gitops-app.sh)), so the Envoy proxy for this Gateway runs in the Gateway's own namespace, `platform`:

```bash
kubectl -n platform get pods,svc \
  -l gateway.envoyproxy.io/owning-gateway-namespace=platform,gateway.envoyproxy.io/owning-gateway-name=eg
```

## 3. Send a test request

The HTTPRoute matches only the host `www.example.com`, so set the `Host` header on every request.

### Option A: through the load balancer

Use this on a cloud cluster, or on a local cluster that has a load balancer implementation such as MetalLB.

```bash
export GATEWAY_HOST=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
curl --verbose --header "Host: www.example.com" http://$GATEWAY_HOST/get
```

### Option B: through a port-forward

Use this when the Gateway has no external address, for example on kind or minikube.

```bash
export ENVOY_SERVICE=$(kubectl -n platform get svc \
  -l gateway.envoyproxy.io/owning-gateway-namespace=platform,gateway.envoyproxy.io/owning-gateway-name=eg \
  -o jsonpath='{.items[0].metadata.name}')
kubectl -n platform port-forward svc/$ENVOY_SERVICE 8888:80 &

export GATEWAY_HOST=localhost:8888
curl --verbose --header "Host: www.example.com" http://$GATEWAY_HOST/get
```

### Expected result

`HTTP/1.1 200 OK` with a JSON body from the echo server. `namespace` is `backend`:

```json
{
  "path": "/get",
  "host": "www.example.com",
  "method": "GET",
  "namespace": "backend",
  "pod": "backend-xxxxxxxxxx-xxxxx",
  ...
}
```

### Negative tests

A request with a different host gets a `404`, which shows that the route matches on hostname:

```bash
curl -i --header "Host: other.example.com" http://$GATEWAY_HOST/get
```

Removing the namespace label detaches the route, which shows that `allowedRoutes` is enforced:

```bash
kubectl label namespace backend shared-gateway-access-
kubectl -n backend get httproute backend -o jsonpath='{.status.parents[0].conditions[0]}{"\n"}'
# Accepted=False, reason NotAllowedByListeners
curl -i --header "Host: www.example.com" http://$GATEWAY_HOST/get    # 404

kubectl label namespace backend shared-gateway-access=true            # restore
```

## Adding a new use case

1. Create a namespace for the application and add the label `shared-gateway-access: "true"`.
2. Deploy the workload and an HTTPRoute in that namespace, with
   `parentRefs: [{name: eg, namespace: platform, sectionName: http}]` and its own hostname.
3. Leave `platform.yaml` unchanged unless the use case needs a new listener (for example HTTPS on 443).
   Listeners are platform-team changes.

`backend.yaml` is the template for step 2.

## Troubleshooting

| Symptom | What to check |
|---------|---------------|
| Gateway `PROGRAMMED` is `False` | `kubectl -n platform describe gateway eg`, and the controller logs: `kubectl -n envoy-gateway-system logs deploy/envoy-gateway` |
| Gateway has no `ADDRESS` | The cluster has no load balancer; use Option B |
| Route `Accepted=False`, reason `NotAllowedByListeners` | The route's namespace is missing the `shared-gateway-access=true` label |
| Route `Accepted=False`, reason `NoMatchingParent` | `parentRefs` is wrong: check that `namespace: platform` is set and `sectionName` matches the listener name |
| Route `ResolvedRefs=False`, reason `RefNotPermitted` | The route points at a Service in another namespace without a ReferenceGrant |
| `404` for `www.example.com` | The route isn't attached; see the rows above |
| `503` | The backend isn't ready: `kubectl -n backend get pods,endpoints` |
| No Envoy pods in `platform` | The controller is still in `ControllerNamespace` mode: check for pods in `envoy-gateway-system`, then see [Proxy placement](../installation/README.md#proxy-placement) |
| Connection refused on port 8888 | The port-forward has stopped; start it again |

## Clean up

```bash
kill %1 2>/dev/null                          # stop the port-forward, if you started one
kubectl delete -f quickstart/backend.yaml    # application team
kubectl delete -f quickstart/platform.yaml   # platform team; this removes the shared Gateway for every use case
```
