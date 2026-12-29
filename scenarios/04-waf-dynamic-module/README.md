# 04 – Web Application Firewall with a dynamic module (Coraza + OWASP CRS)

A WAF protects `waf.api-gateway.demo` (HTTPS). The Coraza WAF engine runs **inside Envoy as a dynamic module**, a native shared library loaded by the proxy.
Rules are the OWASP Core Rule Set (CRS) plus one custom rule.

## Tested with

| Component | Version |
|-----------|---------|
| Envoy Gateway | v1.10.1 |
| Envoy proxy | v1.40.2 (distroless image) |
| Dynamic module | Built On Envoy **composer 0.18.0** (`ghcr.io/tetratelabs/built-on-envoy/composer:0.18.0`), filter `coraza-waf`, OWASP CRS 4.25.3 |
| Kubernetes | Amazon EKS v1.37 (image volumes, GA in 1.35+), containerd 2.3.7 |
| Tested on | 2026-12-29: **10/10 checks passed** |

## What it shows

| Request to `waf.api-gateway.demo` | Result |
|-----------------------------------|--------|
| Normal GET and JSON POST | 200 |
| SQL injection (`?id=1' OR '1'='1`, form body `user=admin'--`) | **403** |
| Cross-site scripting (`<script>`) | **403** |
| Path traversal (`../../etc/passwd`) | **403** |
| Command injection (`;cat /etc/passwd`) | **403** |
| Scanner user agent (`sqlmap`) | **403** |
| `/admin/*` (custom rule 100001) | **403** |
| Same SQL injection on `tls.api-gateway.demo` (no policy) | 200: the WAF applies only where it's attached |

## How it works

```
               platform team                                application team
┌──────────────────────────────────────────┐   ┌─────────────────────────────────────────────┐
│ EnvoyProxy platform/eg-proxy             │   │ EnvoyExtensionPolicy waf-demo/waf            │
│  pod volume (image): composer:0.18.0     │   │  targetRefs: HTTPRoute waf                   │
│  mounted at /etc/envoy/dynamic-modules/  │◄──│  dynamicModule: name composer               │
│  dynamicModules (allowlist):             │   │                 filterName coraza-waf        │
│    composer → .../libcomposer.so         │   │                 config.directives: CRS + rule│
└──────────────────────────────────────────┘   └─────────────────────────────────────────────┘
```

1. **Delivering the module.** The module is a `.so` file shipped in an OCI image. The platform component ([`platform/kustomization.yaml`](platform/kustomization.yaml)) mounts that image into the Envoy pod as a **Kubernetes image volume**: no custom Envoy image and no init container.
2. **Allowlisting it.** The component registers the module in `EnvoyProxy.spec.dynamicModules`. This list is an allowlist: an EnvoyExtensionPolicy can only use modules named in it.
3. **Attaching it.** The application team's policy ([`app.yaml`](app.yaml)) attaches filter `coraza-waf` from that module to its own HTTPRoute, and passes the SecLang directives as JSON config.
4. **Blocking.** `SecRuleEngine On` makes it block with 403; the default mode only detects and logs.

It is a kustomize **Component**: JSON patches that append to the `eg-proxy` EnvoyProxy. It's enabled in the platform build [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml), next to the other scenarios' platform features, so applying the platform never drops one of them.
The base Gateway therefore doesn't depend on module images, and re-applying `scenarios/00-quickstart/platform.yaml` removes the module again.

## Files

| File | Purpose |
|------|---------|
| [`platform/kustomization.yaml`](platform/kustomization.yaml) | Platform component: the composer image volume, `GODEBUG=cgocheck=0`, and the module registration |
| [`app.yaml`](app.yaml) | Namespace `waf-demo`, echo backend, HTTPRoute, EnvoyExtensionPolicy with CRS and a custom rule |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

- Kubernetes **1.35+** with image volumes, and a container runtime that supports them (containerd 2.1+).
- Platform base with the HTTPS listener: `./scenarios/00-quickstart/certs.sh`.

## Deploy

```bash
kubectl apply -k scenarios/00-quickstart     # platform team: platform build with this component enabled (Envoy pods roll)
kubectl -n platform rollout status deploy/eg
kubectl apply -f scenarios/04-waf-dynamic-module/app.yaml     # application team: app + WAF policy
kubectl -n waf-demo get envoyextensionpolicy waf    # Accepted
```

## Test

```bash
./scenarios/04-waf-dynamic-module/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
c() { curl -s -o /dev/null -w '%{http_code}\n' --cacert scenarios/00-quickstart/certs/ca.crt --connect-to waf.api-gateway.demo:443:$GW:443 "$@"; }
c "https://waf.api-gateway.demo/products?id=42"                       # 200
c "https://waf.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"       # 403
c "https://waf.api-gateway.demo/search?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E"   # 403
kubectl -n platform logs deploy/eg -c envoy | grep -i coraza | tail   # rule matches
```

## Results

Recorded on 2026-12-29 with `./scenarios/04-waf-dynamic-module/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. The WAF module is registered and the policy is accepted

    # Which dynamic modules does the EnvoyProxy load?
    $ kubectl -n platform get envoyproxy eg-proxy -o "jsonpath={.spec.dynamicModules[*].name}"
    | composer redis-ratelimit

    # Is the WAF policy accepted by Envoy Gateway?
    $ kubectl -n waf-demo get envoyextensionpolicy waf -o 'jsonpath={.spec.dynamicModule[0].name}{" / "}{.spec.dynamicModule[0].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | composer / coraza-waf  Accepted=True

1. Normal traffic passes

    # Harmless GET with a query parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/products?id=42"
  PASS GET /products?id=42 (got 200)

    # Harmless JSON POST
    $ curl -X POST -H "Content-Type: application/json" -d '{"item":"book","qty":1}' -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/orders
  PASS POST JSON body (got 200)

2. OWASP CRS blocks common attacks

    # what a blocked client receives:
    # Classic SQL injection: see what the client gets
    $ curl -D - "https://waf.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
    | HTTP/2 403

    # SQL injection in the query string
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
  PASS SQL injection in query (got 403)

    # Script tag in the query string (XSS)
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/search?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E"
  PASS XSS in query (got 403)

    # ../ path traversal in a parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/download?file=..%2F..%2F..%2Fetc%2Fpasswd"
  PASS path traversal (got 403)

    # Shell command chained onto a parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/ping?host=127.0.0.1%3Bcat%20%2Fetc%2Fpasswd"
  PASS remote command injection (got 403)

    # User agent of the sqlmap attack tool
    $ curl -A sqlmap/1.7 -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/
  PASS scanner user agent (got 403)

    # SQL injection in a form body
    $ curl -X POST -d "user=admin'--&pass=x" -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/login
  PASS SQL injection in form body (got 403)

    # Coraza log in Envoy: which rules matched the requests above (count, rule id, message):
    # Read the WAF's decisions from the Envoy log
    $ kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=1m | grep coraza | jq -r .msg | grep -o '[id ...] [msg ...]'
    |    3 942100  SQL Injection Attack Detected via libinjection
    |    2 932160  Remote Command Execution: Unix Shell Code Found
    |    2 930120  OS File Access Attempt
    |    1 941390  Javascript method detected
    |    1 941160  NoScript XSS InjectionChecker: HTML Injection
    |    1 941110  XSS Filter - Category 1: Script Tag Vector
    |    1 941100  XSS Attack Detected via libinjection
    |    1 930110  Path Traversal Attack (/../) or (/.../)
    |    1 930100  Path Traversal Attack (/../) or (/.../)
    |    1 913100  Found User-Agent associated with security scanner

3. Custom rule

    # /admin is blocked by our own rule 100001
    $ curl -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/admin/users
  PASS /admin blocked by rule 100001 (got 403)

4. The WAF applies only to routes the policy targets

    # Same attack on a host without the WAF
    $ curl -o /dev/null -w "%{http_code}" "https://tls.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
  PASS same SQLi on tls.api-gateway.demo (no WAF) (got 200)

10 passed, 0 failed
```

## Notes

- **Module and Envoy versions must be compatible.** composer 0.18.0 requires Envoy ≥ 1.39 and works on Envoy 1.40.2 in this test.
  Envoy logs `Dynamic module ABI version v0.1.0 is deprecated` at load time: composer was built against an older SDK. It still loads and works, but pick a composer release built for your Envoy version when one is available.
  Check this again on every Envoy Gateway upgrade, because the upgrade brings a new Envoy.
- **A module that fails to load blocks the whole listener.** This happened in [scenario 05](../05-ratelimit-dynamic-module) during development.
  Envoy rejects the listener update, here the shared `https` listener for every `*.api-gateway.demo` app. It keeps serving the last good config, but no route or policy change on that listener takes effect until the module loads.
  Test new modules on a non-production Gateway first, and watch Envoy logs for `Failed to load dynamic module`.
- **Policy scope.** Targeting an HTTPRoute limits the WAF to that app. A policy targeting the Gateway would cover every route on it.
- **`GODEBUG=cgocheck=0`** is required by Go-based modules such as composer. The component sets it on the Envoy container.
- **Tuning.** CRS defaults to paranoia level 1. Add exclusions with `SecRuleRemoveById` or `SecRuleUpdateTargetById` directives in the policy config when legitimate traffic is blocked.
  Use `log_to_envoy: true` in the config to see rule matches in the Envoy log.

## Clean up

```bash
kubectl delete -f scenarios/04-waf-dynamic-module/app.yaml
# to unregister the module: comment out its component in scenarios/00-quickstart/kustomization.yaml, then
kubectl apply -k scenarios/00-quickstart
```
