#!/usr/bin/env bash
# Scenario 04 - WAF dynamic module: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=waf.api-gateway.demo

step "0. The WAF module is registered and the policy is accepted"
require_module composer
why "Is the WAF policy accepted by Envoy Gateway?"
run kubectl -n waf-demo get envoyextensionpolicy waf -o jsonpath='{.spec.dynamicModule[0].name}{" / "}{.spec.dynamicModule[0].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. Normal traffic passes"
why "Harmless GET with a query parameter"
check "GET /products?id=42" 200 "$(code $H '/products?id=42')"
why "Harmless JSON POST"
check "POST JSON body" 200 "$(code $H /orders -X POST -H 'Content-Type: application/json' -d '{"item":"book","qty":1}')"

step "2. OWASP CRS blocks common attacks"
note "what a blocked client receives:"
why "Classic SQL injection: see what the client gets"
resp $H "/products?id=1'%20OR%20'1'%3D'1"
why "SQL injection in the query string"
check "SQL injection in query"   403 "$(code $H "/products?id=1'%20OR%20'1'%3D'1")"
why "Script tag in the query string (XSS)"
check "XSS in query"             403 "$(code $H '/search?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E')"
why "../ path traversal in a parameter"
check "path traversal"           403 "$(code $H '/download?file=..%2F..%2F..%2Fetc%2Fpasswd')"
why "Shell command chained onto a parameter"
check "remote command injection" 403 "$(code $H '/ping?host=127.0.0.1%3Bcat%20%2Fetc%2Fpasswd')"
why "User agent of the sqlmap attack tool"
check "scanner user agent"       403 "$(code $H / -A 'sqlmap/1.7')"
why "SQL injection in a form body"
check "SQL injection in form body" 403 "$(code $H /login -X POST -d "user=admin'--&pass=x")"
note "Coraza log in Envoy: which rules matched the requests above (count, rule id, message):"
why "Read the WAF's decisions from the Envoy log"
cmd kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=1m "| grep coraza | jq -r .msg | grep -o '[id ...] [msg ...]'"
sleep 2
kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=1m --tail=-1 2>/dev/null \
  | grep '"caller":"coraza' | jq -r .msg 2>/dev/null | grep -oE '\[id "[0-9]+"\] \[rev "[^"]*"\] \[msg "[^"]*"\]' \
  | sed -E 's/\[rev "[^"]*"\] //; s/\[id "([0-9]+)"\] \[msg "(.*)"\]/\1  \2/' | grep -vE '^(949110|949111|980170) ' \
  | sort | uniq -c | sort -rn | out 10

step "3. Custom rule"
why "/admin is blocked by our own rule 100001"
check "/admin blocked by rule 100001" 403 "$(code $H /admin/users)"

step "4. The WAF applies only to routes the policy targets"
why "Same attack on a host without the WAF"
check "same SQLi on tls.api-gateway.demo (no WAF)" 200 "$(code tls.api-gateway.demo "/products?id=1'%20OR%20'1'%3D'1")"

summary
