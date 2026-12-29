# 05 – Rate limiting with a dynamic module and Redis

`ratelimit.api-gateway.demo` (HTTPS) allows **5 requests per user per minute**.
The limiter is a **custom Envoy dynamic module** written in Rust ([`module/`](module)). It keeps its counters in **Redis**, so every Envoy replica enforces one shared, global budget.

No ready-made dynamic module for Redis rate limiting existed, so this scenario includes one: about 300 lines of Rust on Envoy's own dynamic module SDK.

## Tested with

| Component | Version |
|-----------|---------|
| Envoy Gateway | v1.10.1 |
| Envoy proxy | v1.40.2 (distroless image) |
| Dynamic module | `redis-ratelimit` 0.1.2 (this repo), built against Envoy SDK **v1.40.2** (ABI v0.2.0) |
| Redis | 8.12.2 (alpine) |
| Kubernetes | Amazon EKS v1.37 (image volumes), containerd 2.3.7, amd64 nodes |
| Tested on | 2026-12-29: **11/11 checks passed** |

## What it shows

| Check | Result |
|-------|--------|
| Requests 1-5 from `x-user-id: alice` | 200, `x-ratelimit-remaining` counts down 4 → 0 |
| Requests 6+ | **429** with `retry-after`, `x-ratelimit-limit`, `x-ratelimit-remaining: 0` |
| Another user | Separate budget |
| No `x-user-id` header | Limited per **client IP** |
| 3 requests through Envoy pod A, then 3 through Envoy pod B | 6th rejected: **one global counter** in Redis |
| Redis key | `rl:ratelimit-demo:x-user-id=<user>:<window>`, value = request count, TTL = window |
| Redis down | Traffic **fails open** (allowed) |
| Redis back | Limit enforced again, with no Envoy restart |

## How it works

```
request ──► Envoy worker thread ── on_request_headers ──┐ (request paused, worker not blocked)
                                                        ▼
                                  Redis worker thread: MULTI; INCR key; EXPIRE key 60; EXEC
                                                        │ scheduler.commit(count)
            Envoy worker thread ◄── on_scheduled(count) ┘
              count <= 5  → continue to backend (+ x-ratelimit-* response headers)
              count >  5  → local reply 429
              Redis error → continue (fail open)  or 503 if failure_mode_deny
```

**Module** ([`module/src/lib.rs`](module/src/lib.rs)):
- **Fixed-window counters.** The key is `<prefix>:<client>:<unix_time / window>`, and the client is the `key_header` value or else the client IP (`source.address`).
- **The Envoy worker never blocks on Redis.** The request is paused (`StopIteration`), and a small pool of Redis worker threads does the I/O.
  The result comes back through Envoy's scheduler (`commit` → `on_scheduled`), with the counter value passed as the event id.
- **Reconnects.** Each worker keeps a pooled connection and retries once on a fresh one, so a Redis restart doesn't cause a burst of missed counts.
- **Configuration** is JSON from the EnvoyExtensionPolicy: `redis_url`, `requests_per_unit`, `unit_seconds`, `key_header`, `key_prefix`, `failure_mode_deny`, `workers`.

**Packaging** ([`module/Dockerfile`](module/Dockerfile), [`module/build.sh`](module/build.sh)):
- **Matching SDK.** The build sparse-checks out Envoy's Rust SDK and ABI headers at the proxy's exact Envoy version.
- **Image layout.** It compiles a `cdylib` for linux/amd64 and packages it in a `FROM scratch` image: `/libredis_ratelimit.so` plus `/libgcc_s.so.1`.
- **Push.** `build.sh` pushes the image to ECR in the current AWS account.

**Platform** ([`platform/kustomization.yaml`](platform/kustomization.yaml)) is a kustomize Component, enabled in the platform build [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml). It adds:
- the module image as an image volume
- a mount at `/etc/envoy/dynamic-modules/redis-ratelimit`
- the allowlist entry `redis-ratelimit`

**Application** ([`app.yaml`](app.yaml)): an EnvoyExtensionPolicy attaches `redis-ratelimit` to the app's HTTPRoute with its limits.

## Files

| File | Purpose |
|------|---------|
| [`module/`](module) | Rust source, Dockerfile and `build.sh` for the dynamic module |
| [`redis.yaml`](redis.yaml) | Redis in namespace `redis-system` (single instance, no persistence) |
| [`platform/kustomization.yaml`](platform/kustomization.yaml) | Platform component: the `redis-ratelimit` module (**set the image URI to your registry**) |
| [`app.yaml`](app.yaml) | Namespace `ratelimit-demo`, echo backend, HTTPRoute, EnvoyExtensionPolicy |
| [`test.sh`](test.sh) | Automated checks. Waits for a fresh 60 s window, and briefly scales Redis to 0 for the fail-open check |

## Prerequisites

- Everything from [scenario 04](../04-waf-dynamic-module) (Kubernetes 1.35+ image volumes, HTTPS listener).
- To build the module: Docker with buildx (amd64 target), the AWS CLI, and push access to ECR. Worker nodes need ECR pull access; the standard EKS node role has it.

## Build and deploy

```bash
# 1. Build and push the module (about 3 minutes; amd64 under emulation on Apple silicon)
./scenarios/05-ratelimit-dynamic-module/module/build.sh
#    -> <account>.dkr.ecr.<region>.amazonaws.com/envoy-dynamic-modules/redis-ratelimit:0.1.2-envoy-v1.40.2
#    Put that URI in platform/kustomization.yaml if it differs.

# 2. Redis, then the platform build with this component (Envoy pods roll), then the app
kubectl apply -f scenarios/05-ratelimit-dynamic-module/redis.yaml
kubectl apply -k scenarios/00-quickstart
kubectl -n platform rollout status deploy/eg
kubectl apply -f scenarios/05-ratelimit-dynamic-module/app.yaml
```

## Test

```bash
./scenarios/05-ratelimit-dynamic-module/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
for i in $(seq 7); do
  curl -s -o /dev/null -D - --cacert scenarios/00-quickstart/certs/ca.crt \
    --connect-to ratelimit.api-gateway.demo:443:$GW:443 -H 'x-user-id: alice' \
    https://ratelimit.api-gateway.demo/api | grep -iE '^HTTP|x-ratelimit-remaining|retry-after'
done
kubectl -n redis-system exec deploy/redis -- redis-cli --scan --pattern 'rl:*'
```

## Results

Recorded on 2026-12-29 with `./scenarios/05-ratelimit-dynamic-module/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Module registered, Redis up

    # Which dynamic modules does the EnvoyProxy load?
    $ kubectl -n platform get envoyproxy eg-proxy -o "jsonpath={.spec.dynamicModules[*].name}"
    | composer redis-ratelimit

    # Is Redis reachable?
    $ kubectl -n redis-system exec deploy/redis -- redis-cli PING
    | PONG

1. Per-user limit: 5 requests per minute, then 429

    # 7 requests as alice; the limit is 5 per minute
    $ for i in 1..7: curl -H "x-user-id: alice-17604" -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/api
  PASS alice: requests 1-7 (got 200 200 200 200 200 429 429)

    # the 8th request, with headers:
    # One more as alice, showing the rate-limit headers
    $ curl -D - -H "x-user-id: alice-17604" https://ratelimit.api-gateway.demo/api
    | HTTP/2 429
    | x-ratelimit-limit: 5
    | x-ratelimit-remaining: 0
    | x-ratelimit-reset: 23
    | retry-after: 23
    | rate limited by redis-ratelimit dynamic module
  PASS 429 carries Retry-After (got yes)
  PASS 429 carries X-RateLimit-Remaining: 0 (got x-ratelimit-remaining: 0)

    # bob has his own counter
    $ curl -H "x-user-id: bob-17604" -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/api
  PASS bob has his own budget (got 200)

    # bob's second request: remaining should be 3
    $ curl -H "x-user-id: bob-17604" -o /dev/null -D - https://ratelimit.api-gateway.demo/api
    | HTTP/2 200
    | x-ratelimit-limit: 5
    | x-ratelimit-remaining: 3
    | x-ratelimit-reset: 21
  PASS allowed responses count down (got x-ratelimit-remaining: 3)

2. Without x-user-id the client IP is the key

    # 7 requests without x-user-id: the key is the client IP
    $ for i in 1..7: curl -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/api
  PASS anonymous requests from one IP: 1-7 (got 200 200 200 200 200 429 429)

3. The limit is global: both Envoy replicas share the Redis counter

    # Reach Envoy replica 1 directly
    $ kubectl -n platform port-forward pod/eg-65fbdf9549-g4nnk 18443:10443 &

    # Reach Envoy replica 2 directly
    $ kubectl -n platform port-forward pod/eg-65fbdf9549-htlbf 18444:10443 &

    # 6 requests as carol: 3 through each Envoy replica
    $ for port in 18443 18443 18443 18444 18444 18444: curl --connect-to 'ratelimit.api-gateway.demo:443:127.0.0.1:$port' -H "x-user-id: carol-17604" https://ratelimit.api-gateway.demo/api
  PASS 3 requests via eg-65fbdf9549-g4nnk, then 3 via eg-65fbdf9549-htlbf (got 200 200 200 200 200 429)

    # Find carol's counter key in Redis
    $ kubectl -n redis-system exec deploy/redis -- redis-cli --scan --pattern "rl:ratelimit-demo:x-user-id=carol-17604:*"
    | rl:ratelimit-demo:x-user-id=carol-17604:29976011

    # Read carol's counter
    $ kubectl -n redis-system exec deploy/redis -- redis-cli GET rl:ratelimit-demo:x-user-id=carol-17604:29976011
  PASS Redis counter for carol (got 6)

    # Seconds until the counter expires
    $ kubectl -n redis-system exec deploy/redis -- redis-cli TTL rl:ratelimit-demo:x-user-id=carol-17604:29976011
  PASS counter expires with the window (TTL <= 60s) (got yes)

4. Fail open: with Redis down, traffic is allowed

    # Take Redis down
    $ kubectl -n redis-system scale deploy/redis --replicas=0
    | deployment.apps/redis scaled

    # Wait until the Redis pod is gone
    $ kubectl -n redis-system wait --for=delete pod -l app=redis --timeout=60s

    # 7 requests as dave while Redis is down
    $ for i in 1..7: curl -H "x-user-id: dave-17604" -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/api
  PASS dave: 7 requests while Redis is down (got 200 200 200 200 200 200 200)

    # Bring Redis back
    $ kubectl -n redis-system scale deploy/redis --replicas=1
    | deployment.apps/redis scaled

    # Wait until Redis is ready
    $ kubectl -n redis-system rollout status deploy/redis --timeout=120s
    | Waiting for deployment "redis" rollout to finish: 0 of 1 updated replicas are available...
    | deployment "redis" successfully rolled out

    # 6 requests as erin: the limit should apply again
    $ for i in 1..6: curl -H "x-user-id: erin-17604" -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/api
  PASS limit enforced again after Redis returns (got 200 200 200 200 200 429)

11 passed, 0 failed
```

## Notes and lessons learned

- **Bundle `libgcc_s`.** The distroless Envoy image has glibc but **no `libgcc_s.so.1`**, which Rust's standard library links dynamically.
  The first build failed with `Unable to load dynamic module ... libgcc_s.so.1`.
  The Dockerfile now copies `libgcc_s.so.1` next to the module and links it with `RPATH=$ORIGIN`, so the loader finds it there.
- **A module that fails to load blocks the whole listener.** Envoy rejected the update for the shared `https` listener (`lds: listener 'platform/eg/https' config rejected`). It kept serving the previous config, but **no change** to any `*.api-gateway.demo` route applied until the module was fixed.
  Validate new module images on a test Gateway first.
- **The module must match the Envoy version.** Rebuild with `ENVOY_VERSION=vX.Y.Z ./module/build.sh` whenever an Envoy Gateway upgrade changes the Envoy version.
  The image tag includes the Envoy version for this reason.
- **Don't load two Go-based modules in one Envoy.** Each Go `c-shared` library brings its own Go runtime, and running several in one process isn't supported.
  This module is Rust, so it can sit next to the Go-based composer (WAF) module from scenario 04.
- **Fixed windows allow bursts at the boundary:** up to 2 × limit within a few seconds across two windows. For smoother limiting, change the module to a sliding window or token bucket (for example a Lua script in Redis).
- **Failure mode.** Fail open (the default) keeps the API up when Redis is down. Set `failure_mode_deny: true` to answer 503 instead.
- **The alternative without custom code** is Envoy Gateway's built-in global rate limit (`BackendTrafficPolicy.rateLimit.global`). It also uses Redis, through the Envoy rate limit service that Envoy Gateway deploys, and is configured with `config.envoyGateway.rateLimit` Helm values.
  This scenario shows the dynamic module route, which gives full control over the algorithm and keys.

## Clean up

```bash
kubectl delete -f scenarios/05-ratelimit-dynamic-module/app.yaml
# to unregister the module: comment out its component in scenarios/00-quickstart/kustomization.yaml, then
kubectl apply -k scenarios/00-quickstart
kubectl delete -f scenarios/05-ratelimit-dynamic-module/redis.yaml
```
