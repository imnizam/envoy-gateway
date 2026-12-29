#!/usr/bin/env bash
# Scenario 05 - Redis rate limiting with a dynamic module: automated checks.
# Limit under test: 5 requests per user per 60 s fixed window.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=ratelimit.api-gateway.demo
RUN=$RANDOM
RESP_HEADERS='x-ratelimit-|retry-after'; RESP_LINES=7

# Start at the beginning of a window so a test never straddles two windows.
wait_window() { local s=$(( $(date +%s) % 60 )); (( s > 30 )) && { note "sleep $((60 - s + 1))   (wait for a fresh 60 s window)"; sleep $((60 - s + 1)); }; true; }
# status_seq USER N [curl args] - N requests as USER, prints the status codes
status_seq() {
  cmd for i in "1..$2:" curl -H "x-user-id: $1" "${@:3}" -o /dev/null -w '%{http_code}' "https://$H/api"
  for _ in $(seq "$2"); do QUIET=1 code $H /api "${@:3}" -H "x-user-id: $1"; echo -n ' '; done; }
redis() { kubectl -n redis-system exec deploy/redis -- redis-cli "$@"; }

step "0. Module registered, Redis up"
require_module redis-ratelimit
why "Is Redis reachable?"
run kubectl -n redis-system exec deploy/redis -- redis-cli PING

wait_window
step "1. Per-user limit: 5 requests per minute, then 429"
why "7 requests as alice; the limit is 5 per minute"
check "alice: requests 1-7" "200 200 200 200 200 429 429" "$(status_seq alice-$RUN 7 | xargs)"
note "the 8th request, with headers:"
why "One more as alice, showing the rate-limit headers"
resp $H /api -H "x-user-id: alice-$RUN"
HDRS=$(QUIET=1 hcurl $H /api -H "x-user-id: alice-$RUN" -o /dev/null -D - | tr -d '\r')
check "429 carries Retry-After" yes "$(echo "$HDRS" | grep -qi '^retry-after: [0-9]' && echo yes || echo no)"
check "429 carries X-RateLimit-Remaining: 0" "x-ratelimit-remaining: 0" "$(echo "$HDRS" | grep -i '^x-ratelimit-remaining' | tr 'A-Z' 'a-z')"
why "bob has his own counter"
check "bob has his own budget" 200 "$(code $H /api -H "x-user-id: bob-$RUN")"
why "bob's second request: remaining should be 3"
H2=$(hcurl $H /api -H "x-user-id: bob-$RUN" -o /dev/null -D - | tr -d '\r')
show "$(echo "$H2" | grep -iE '^(HTTP/|x-ratelimit-)')"
check "allowed responses count down" "x-ratelimit-remaining: 3" "$(echo "$H2" | grep -i '^x-ratelimit-remaining' | tr 'A-Z' 'a-z')"

step "2. Without x-user-id the client IP is the key"
why "7 requests without x-user-id: the key is the client IP"
cmd for i in 1..7: curl -o /dev/null -w '%{http_code}' "https://$H/api"
IPCODES=$(for _ in $(seq 7); do QUIET=1 code $H /api; echo -n ' '; done | xargs)
check "anonymous requests from one IP: 1-7" "200 200 200 200 200 429 429" "${IPCODES}"

step "3. The limit is global: both Envoy replicas share the Redis counter"
PODS=($(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[*].metadata.name}'))
why "Reach Envoy replica 1 directly"
cmd kubectl -n platform port-forward "pod/${PODS[0]}" 18443:10443 '&'
kubectl -n platform port-forward "pod/${PODS[0]}" 18443:10443 >/dev/null 2>&1 & PF1=$!
why "Reach Envoy replica 2 directly"
cmd kubectl -n platform port-forward "pod/${PODS[1]}" 18444:10443 '&'
kubectl -n platform port-forward "pod/${PODS[1]}" 18444:10443 >/dev/null 2>&1 & PF2=$!
sleep 3
via() { curl -s -o /dev/null -w '%{http_code}' --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:$1" -H "x-user-id: carol-$RUN" "https://$H/api"; }
why "6 requests as carol: 3 through each Envoy replica"
cmd for port in 18443 18443 18443 18444 18444 18444: curl --connect-to "$H:443:127.0.0.1:\$port" -H "x-user-id: carol-$RUN" "https://$H/api"
SEQ="$(via 18443) $(via 18443) $(via 18443) $(via 18444) $(via 18444) $(via 18444)"
kill $PF1 $PF2 2>/dev/null
check "3 requests via ${PODS[0]}, then 3 via ${PODS[1]}" "200 200 200 200 200 429" "$SEQ"
why "Find carol's counter key in Redis"
cmd kubectl -n redis-system exec deploy/redis -- redis-cli --scan --pattern "rl:ratelimit-demo:x-user-id=carol-$RUN:*"
KEY=$(redis --scan --pattern "rl:ratelimit-demo:x-user-id=carol-$RUN:*" | head -1)
show "$KEY"
why "Read carol's counter"
cmd kubectl -n redis-system exec deploy/redis -- redis-cli GET "$KEY"
check "Redis counter for carol" 6 "$(redis GET "$KEY")"
why "Seconds until the counter expires"
cmd kubectl -n redis-system exec deploy/redis -- redis-cli TTL "$KEY"
TTL=$(redis TTL "$KEY")
check "counter expires with the window (TTL <= 60s)" yes "$([[ $TTL -gt 0 && $TTL -le 60 ]] && echo yes || echo "no ($TTL)")"

step "4. Fail open: with Redis down, traffic is allowed"
why "Take Redis down"
run kubectl -n redis-system scale deploy/redis --replicas=0
why "Wait until the Redis pod is gone"
run kubectl -n redis-system wait --for=delete pod -l app=redis --timeout=60s
why "7 requests as dave while Redis is down"
check "dave: 7 requests while Redis is down" "200 200 200 200 200 200 200" "$(status_seq dave-$RUN 7 | xargs)"
why "Bring Redis back"
run kubectl -n redis-system scale deploy/redis --replicas=1
why "Wait until Redis is ready"
run kubectl -n redis-system rollout status deploy/redis --timeout=120s
sleep 3
wait_window
why "6 requests as erin: the limit should apply again"
check "limit enforced again after Redis returns" "200 200 200 200 200 429" "$(status_seq erin-$RUN 6 | xargs)"

summary
