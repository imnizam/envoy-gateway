# Envoy Gateway labs

Installation, a shared platform Gateway, and 16 tested API gateway scenarios for open source [Envoy Gateway](https://gateway.envoyproxy.io/).
Each scenario has its own folder, with manifests, a `test.sh` that checks the behavior automatically, and a README that includes the recorded results.

## Tested with

| Component | Version |
|-----------|---------|
| Envoy Gateway | v1.10.1 (Helm chart vendored in [`installation/charts/gateway-helm`](installation/charts/gateway-helm)) |
| Envoy proxy | v1.40.2 |
| Gateway API CRDs | v1.6.1, experimental channel |
| Kubernetes | Amazon EKS v1.37, 2 × m6a.xlarge in us-west-2a and us-west-2b, containerd 2.3.7 |
| AWS Load Balancer Controller | v2.7.1 |
| Tested on | 2026-12-29: **165/165 checks passed** across all scenarios |

## Layout

```
envoy-gateway/
├── installation/          Install Envoy Gateway (Argo CD or Helm), upgrade the chart
└── scenarios/
    ├── 00-quickstart/     Shared Gateway platform/eg, NLB settings, wildcard certificate, platform build
    │                      with every scenario's platform component; base for every scenario
    ├── common/lib.sh      Helpers used by every test.sh
    ├── 01-… to 16-…       One scenario each (below); platform pieces in each one's platform/ folder
    └── run-all-tests.sh   Runs every scenario's test.sh
```

| Folder | What | Owner |
|--------|------|-------|
| [`installation/`](installation/README.md) | Install Envoy Gateway with Argo CD (GitOps) or Helm, and upgrade the chart | Platform |
| [`scenarios/00-quickstart/`](scenarios/00-quickstart/README.md) | Shared Gateway `platform/eg` (HTTP + HTTPS `*.api-gateway.demo`), NLB settings, wildcard certificate, sample app, and the [platform build](scenarios/00-quickstart/README.md#platform-features-kustomize-components) with every scenario's platform component | Platform |
| [`scenarios/common/lib.sh`](scenarios/common/lib.sh) | Helpers used by every `test.sh` | n/a |
| `scenarios/01-…` to `scenarios/16-…` | One scenario each (below). Platform-level pieces in each one's `platform/` folder | Application (and platform) |

Commands in all READMEs are written to run from the repo root (`envoy-gateway/`). The scripts work from any directory.

## Scenarios

| # | Scenario | Host | Key resources | Checks |
|---|----------|------|---------------|--------|
| 01 | [TLS termination](scenarios/01-tls-termination/README.md) | `tls.api-gateway.demo` | HTTPS listener, wildcard cert, HTTP→HTTPS redirect | 10 ✅ |
| 02 | [Path, header, session and client-IP routing](scenarios/02-advanced-routing/README.md) | `tls.api-gateway.demo` | HTTPRoute matches, `sessionPersistence`, `x-envoy-external-address` | 12 ✅ |
| 03 | [JWT auth with Keycloak](scenarios/03-jwt-auth/README.md) | `token-auth.api-gateway.demo` | SecurityPolicy `jwt` + `authorization`, `claimToHeaders`, [Keycloak setup script](scenarios/03-jwt-auth/keycloak-setup.sh) | 19 ✅ |
| 04 | [WAF with a dynamic module](scenarios/04-waf-dynamic-module/README.md) | `waf.api-gateway.demo` | EnvoyExtensionPolicy `dynamicModule`, Coraza + OWASP CRS (Built On Envoy composer) | 10 ✅ |
| 05 | [Rate limiting with a dynamic module + Redis](scenarios/05-ratelimit-dynamic-module/README.md) | `ratelimit.api-gateway.demo` | Custom Rust dynamic module ([source](scenarios/05-ratelimit-dynamic-module/module)), Redis | 11 ✅ |
| 06 | [Request and response header manipulation](scenarios/06-header-manipulation/README.md) | `headers.api-gateway.demo` | `RequestHeaderModifier`, `ResponseHeaderModifier` | 12 ✅ |
| 07 | [Circuit breaker and outlier detection](scenarios/07-circuit-breaker-outlier-detection/README.md) | `resilience.api-gateway.demo` | BackendTrafficPolicy `circuitBreaker`, `healthCheck.passive` | 9 ✅ |
| 08 | [Locality-aware routing and zone failover](scenarios/08-locality-aware-routing/README.md) | `locality.api-gateway.demo` | BackendTrafficPolicy `loadBalancer.zoneAware.preferLocal` | 6 ✅ |
| 09 | [Priority-based failover](scenarios/09-priority-failover/README.md) | `failover.api-gateway.demo` | HTTPRouteFilter `backendPriority`, active and passive health checks, retries | 7 ✅ |
| 10 | [Load balancing: round robin vs least request](scenarios/10-load-balancing/README.md) | `lb.api-gateway.demo` | BackendTrafficPolicy `loadBalancer.type` | 5 ✅ |
| 11 | [Login with OIDC (Keycloak)](scenarios/11-oidc-login/README.md) | `oidc.api-gateway.demo` | SecurityPolicy `oidc` + `jwt` + `authorization`, PKCE, bearer pass-through, logout, [Keycloak setup](scenarios/11-oidc-login/keycloak-setup.sh) | 13 ✅ |
| 12 | [Mutual TLS: client → Gateway and Gateway → backend](scenarios/12-mtls/README.md) | `mtls.api-gateway.demo` | Dedicated listener, ClientTrafficPolicy `clientValidation`, XFCC, BackendTLSPolicy, EnvoyProxy `backendTLS` | 11 ✅ |
| 13 | [gRPC and WebSocket](scenarios/13-grpc-websocket/README.md) | `grpc.` / `ws.api-gateway.demo` | GRPCRoute (method matching, reflection), WebSocket upgrade | 10 ✅ |
| 14 | [TCP and UDP](scenarios/14-tcp-udp/README.md) | Gateway `eg-l4` :9000/tcp, :9001/udp | Second Gateway with its own NLB, TCPRoute, UDPRoute | 6 ✅ |
| 15 | [HTTP/1.1, HTTP/2 and HTTP/3](scenarios/15-http-versions/README.md) | `proto.api-gateway.demo` | ALPN, h2c, ClientTrafficPolicy `http3`, upstream `appProtocol: kubernetes.io/h2c` | 11 ✅ |
| 16 | [Observability: metrics, logs, traces, Grafana](scenarios/16-observability/README.md) | `obs.api-gateway.demo` | EnvoyProxy `telemetry`, OpenTelemetry Collector, Prometheus, Tempo, Loki, lab dashboard | 13 ✅ |

## Getting started

```bash
# 1. Install Envoy Gateway (Argo CD or Helm)
cd installation && ./argocd-install.sh && ./eg-gitops-install.sh && argocd app sync envoy-gateway-gitops; cd ..
#    or: ./installation/eg-helm-install.sh

# 2. Shared platform Gateway + wildcard certificate, with the scenarios' platform components
./scenarios/00-quickstart/certs.sh
kubectl apply -k scenarios/00-quickstart     # see its kustomization.yaml for component prerequisites

# 3. Any scenario: follow its README, then run its test
kubectl apply -f scenarios/06-header-manipulation/app.yaml
./scenarios/06-header-manipulation/test.sh

# Run every scenario's test (all deployed)
./scenarios/run-all-tests.sh
```

> **Always apply the platform with `kubectl apply -k scenarios/00-quickstart`.** Scenarios 04, 05, 12, 14, 15 and 16 change the platform through kustomize components that this build combines.
> Applying plain `platform.yaml`, or one scenario's piece, replaces the whole EnvoyProxy/Gateway spec and removes the other features (for example, the WAF and rate-limit routes then return 500).
> See [Platform features](scenarios/00-quickstart/README.md#platform-features-kustomize-components).

### Reading the test output

Every `test.sh` prints what it runs, what came back, and the verdict:

```
    $ curl -H "Authorization: Bearer $BOB" -D - https://token-auth.api-gateway.demo/reports/q4
    | HTTP/2 403
    | RBAC: access denied
  PASS bob -> 403 (got 403)
```

- `$ ...` is a command. `curl https://<host>/...` is shorthand for `curl -sS --cacert scenarios/00-quickstart/certs/ca.crt --connect-to <host>:443:$GW:443 https://<host>/...`, and the test prints `GW` at the start.
  Tokens are shown as variables (`$ALICE`, `$BOB`).
- `| ...` is the output that matters for the check, trimmed to a few lines.
- `# ...` explains a step, such as a wait or a port-forward.
- `QUIET=1 ./scenarios/run-all-tests.sh` (or `QUIET=1 ./scenarios/03-jwt-auth/test.sh`) prints only the PASS/FAIL lines.

There's no DNS for `*.api-gateway.demo`. The tests and README examples send requests to the Gateway's load balancer with
`curl --connect-to <host>:443:<gateway-address>:443 --cacert scenarios/00-quickstart/certs/ca.crt`, which keeps the right SNI and Host header.

## Findings worth knowing

These came up during testing. Each scenario README has the details.

- **A dynamic module that fails to load blocks its whole listener.** Envoy keeps the last good config, but no route or policy update on that listener applies until the module loads ([05](scenarios/05-ratelimit-dynamic-module/README.md#notes-and-lessons-learned)).
- **Rust modules need `libgcc_s.so.1`**, which the distroless Envoy image lacks. Bundle it with `RPATH=$ORIGIN` ([05](scenarios/05-ratelimit-dynamic-module/module/Dockerfile)).
- **Expired JWTs are accepted for another 60 s** (Envoy's clock skew, not configurable in Envoy Gateway v1.10). A wrong audience returns **403**, not 401 ([03](scenarios/03-jwt-auth/README.md#notes)).
- **`maxPendingRequests: 0` rejects every request** with HTTP/1.1 backends. Envoy Gateway suppresses `x-envoy-overloaded` ([07](scenarios/07-circuit-breaker-outlier-detection/README.md#notes)).
- **Zone-aware routing is silently off below 6 endpoints** unless you lower `minEndpointsThreshold` ([08](scenarios/08-locality-aware-routing/README.md#notes)).
- **A priority tier with zero endpoints breaks priority failover** in Envoy Gateway v1.10.1: the route falls back to a weighted split ([09](scenarios/09-priority-failover/README.md#notes)).
- **Attaching a ClientTrafficPolicy dropped HTTP/2** in Envoy Gateway v1.10.1: the HTTPS listeners offered only `http/1.1` until `tls.alpnProtocols: [h2, http/1.1]` was set explicitly ([15](scenarios/15-http-versions/README.md#notes), [12](scenarios/12-mtls/README.md#notes)).
- **AWS Load Balancer Controller v2.7.1 drops UDP when a Service has TCP and UDP on the same port**, so HTTP/3 on UDP 443 never reached Envoy. HTTP/3 is published on UDP 8443 with `http3.advertisedPort` ([15](scenarios/15-http-versions/README.md#how-it-works)).
- **The OIDC issuer must be `https://`**, and giving all provider endpoints explicitly means Envoy Gateway never fetches discovery. That allows a private identity provider reached through a port-forward ([11](scenarios/11-oidc-login/README.md#how-it-works)).
- **The add-ons chart's defaults publish Grafana (anonymous Admin), Prometheus and Tempo on public load balancers**; override them on an internet-facing cluster ([16](scenarios/16-observability/README.md#how-it-works)).
- **Client-IP features need `preserve_client_ip` on the NLB**, and should match `X-Envoy-External-Address`, which can't be spoofed, rather than `X-Forwarded-For` ([02](scenarios/02-advanced-routing/README.md#how-it-works)).
