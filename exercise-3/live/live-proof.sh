#!/usr/bin/env bash
# Live proof for the blue-green chart: runs it on a real cluster (kind + ingress-nginx)
# while a client sends requests through the Ingress the whole time, and records every answer.
#
#   1. install            blue serves, green is empty
#   2. failed release     smoke test expects 418: Helm must fail, traffic must stay on blue
#   3. release            hooks scale green, smoke test passes, cutover to green
#   4. second release     another release while green is live (the case Helm used to break by
#                         reverting the hooks' changes): must stay on green without errors
#   5. rollback           rollback.enabled=true: traffic back to blue
#   6. canary split       1000 requests per weight (0, 10, 50, 100) through the canary Ingress
#
# Phases 2-5 must not lose a single request. Results: $OUT/results.json, $OUT/summary.md,
# shields.io endpoint badges in $OUT/badges/. Needs kubectl, helm, curl, jq and an ingress on localhost:80.
set -euo pipefail

CHART=exercise-3/bluegreen
VALUES=exercise-3/live/values-live.yaml
HOST=bluegreen.local
CANARY_HOST=canary.local
OUT=${OUT:-live-proof}
REL=bg
NAME=bg-bluegreen
REQS=${CANARY_REQUESTS:-1000}

mkdir -p "$OUT/badges"
: > "$OUT/phases.jsonl"; : > "$OUT/canary.jsonl"; : > "$OUT/checks.txt"
FAILED=0

step() { printf '\n==== %s\n' "$*"; }
check() { # check "<description>" <command...>: record pass/fail, keep going
  local desc=$1; shift
  if "$@"; then echo "PASS  $desc" | tee -a "$OUT/checks.txt"
  else echo "FAIL  $desc" | tee -a "$OUT/checks.txt"; FAILED=1; fi
}
selector() { kubectl get service "$NAME" -o jsonpath='{.spec.selector.slot}'; }
replicas() { kubectl get deployment "$NAME-$1" -o jsonpath='{.spec.replicas}'; }
verdict() { kubectl get deployment "$NAME-green" -o "jsonpath={.metadata.annotations['bluegreen-smoke-result']}"; }
is() { [ "$1" = "$2" ]; }

# ---- traffic recorder: one request every ~50 ms; logs "<epoch> <http code> <slot>"
traffic_start() {
  PHASE=$1; : > "$OUT/$PHASE.log"; rm -f "$OUT/.stop"
  (
    while [ ! -f "$OUT/.stop" ]; do
      r=$(curl -s -m 2 -H "Host: $HOST" -w ' %{http_code}' http://localhost/hostname || true)
      code=${r##* }; slot=none
      case "$r" in *"$NAME-blue-"*) slot=blue ;; *"$NAME-green-"*) slot=green ;; esac
      echo "$(date +%s.%N) ${code:-000} $slot" >> "$OUT/$PHASE.log"
      sleep 0.05
    done
  ) &
  TRAFFIC_PID=$!
  sleep 2   # a little traffic before the change
}
traffic_stop() {
  sleep 3   # and a little after
  touch "$OUT/.stop"; wait "$TRAFFIC_PID" || true
  awk -v p="$PHASE" '
    { t=$1; n++; if (n==1) t0=t; last=t
      if ($2 ~ /^2/) { ok++; if (es) { if (t-es > gap) gap=t-es; es=0 } } else { err++; if (!es) es=t }
      if ($3=="blue") { b++; lb=t } if ($3=="green") { g++; if (!fg) fg=t } }
    END { if (es && last-es > gap) gap=last-es
      printf "{\"phase\":\"%s\",\"requests\":%d,\"ok\":%d,\"errors\":%d,\"blue\":%d,\"green\":%d,\"duration_s\":%.1f,\"longest_error_window_s\":%.2f,\"first_green_s\":%s,\"last_blue_s\":%s}\n",
        p, n, ok, err, b, g, last-t0, gap, (fg ? sprintf("%.1f", fg-t0) : "null"), (lb ? sprintf("%.1f", lb-t0) : "null") }' \
    "$OUT/$PHASE.log" | tee -a "$OUT/phases.jsonl"
}
errors_in() { jq -r --arg p "$1" 'select(.phase==$p) | .errors' "$OUT/phases.jsonl"; }

# ---- 1. install
step "1. install"
helm install "$REL" "$CHART" -f "$VALUES" --wait --timeout 180s
for i in $(seq 60); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" http://localhost/hostname)" = 200 ] && break; sleep 2
done
curl -fsS -H "Host: $HOST" http://localhost/hostname; echo
check "install: Service selects blue" is "$(selector)" blue
check "install: green has 0 replicas" is "$(replicas green)" 0

# ---- 2. failed release
step "2. failed release (smoke test expects HTTP 418)"
traffic_start failed-release
if helm upgrade "$REL" "$CHART" -f "$VALUES" --set canary.tests.expectedStatus=418 --wait --timeout 300s; then
  HELM_FAILED=no; else HELM_FAILED=yes; fi
traffic_stop
check "failed release: helm upgrade reports failure" is "$HELM_FAILED" yes
check "failed release: smoke test verdict is fail" is "$(verdict)" fail
check "failed release: Service still selects blue" is "$(selector)" blue
check "failed release: green scaled back to 0" is "$(replicas green)" 0
check "failed release: no request failed" is "$(errors_in failed-release)" 0

# ---- 3. release
step "3. release (scale green, smoke test, cutover)"
traffic_start release
helm upgrade "$REL" "$CHART" -f "$VALUES" --wait --timeout 300s
traffic_stop
check "release: smoke test verdict is pass" is "$(verdict)" pass
check "release: Service selects green" is "$(selector)" green
check "release: blue scaled to 0" is "$(replicas blue)" 0
check "release: traffic ends on green" is "$(tail -1 "$OUT/release.log" | cut -d' ' -f3)" green
check "release: no request failed" is "$(errors_in release)" 0

# ---- 4. second release while green is live
step "4. second release after the cutover"
traffic_start second-release
helm upgrade "$REL" "$CHART" -f "$VALUES" -f exercise-3/live/values-live-next.yaml --wait --timeout 300s
traffic_stop
check "second release: Service still selects green" is "$(selector)" green
check "second release: blue stays at 0" is "$(replicas blue)" 0
check "second release: green runs the new version" is "$(kubectl get deployment "$NAME-green" -o jsonpath='{.spec.template.spec.containers[0].env[1].value}')" next
check "second release: traffic ends on green" is "$(tail -1 "$OUT/second-release.log" | cut -d' ' -f3)" green
check "second release: no request failed" is "$(errors_in second-release)" 0

# ---- 5. rollback
step "5. rollback (rollback.enabled=true)"
traffic_start rollback
helm upgrade "$REL" "$CHART" -f "$VALUES" -f exercise-3/live/values-live-next.yaml --set rollback.enabled=true --wait --timeout 300s
traffic_stop
check "rollback: Service selects blue" is "$(selector)" blue
check "rollback: green scaled to 0" is "$(replicas green)" 0
check "rollback: traffic ends on blue" is "$(tail -1 "$OUT/rollback.log" | cut -d' ' -f3)" blue
check "rollback: no request failed" is "$(errors_in rollback)" 0
helm history "$REL" | tee "$OUT/helm-history.txt"

# ---- 6. canary split, rendered from the chart (no hooks), in its own namespace
step "6. canary split through the NGINX canary Ingress"
kubectl create namespace canary --dry-run=client -o yaml | kubectl apply -f -
for w in 0 10 50 100; do
  helm template cn "$CHART" -n canary -f "$VALUES" --no-hooks \
    --set canary.weight=$w --set green.replicas=2 --set ingress.host=$CANARY_HOST | kubectl apply -n canary -f -
  kubectl -n canary rollout status deployment/cn-bluegreen-blue --timeout=120s
  kubectl -n canary rollout status deployment/cn-bluegreen-green --timeout=120s
  sleep 8   # let ingress-nginx pick up the new weight
  curl -s -H "Host: $CANARY_HOST" "http://localhost/hostname?[1-$REQS]" > "$OUT/canary-$w.txt" || true
  blue=$( { grep -o 'cn-bluegreen-blue-' "$OUT/canary-$w.txt" || true; } | wc -l | tr -d ' ')
  green=$( { grep -o 'cn-bluegreen-green-' "$OUT/canary-$w.txt" || true; } | wc -l | tr -d ' ')
  share=$(awk -v g="$green" -v n="$REQS" 'BEGIN { printf "%.1f", 100 * g / n }')
  echo "{\"weight\":$w,\"requests\":$REQS,\"blue\":$blue,\"green\":$green,\"green_share\":$share}" | tee -a "$OUT/canary.jsonl"
  check "canary $w%: all $REQS requests answered" is "$((blue + green))" "$REQS"
  case $w in
    0)   check "canary 0%: no request reaches green" is "$green" 0 ;;
    100) check "canary 100%: every request reaches green" is "$blue" 0 ;;
    *)   lo=$((w * REQS / 100 - REQS / 20 - (w == 50 ? REQS * 3 / 100 : 0)))
         hi=$((w * REQS / 100 + REQS / 20 + (w == 50 ? REQS * 3 / 100 : 0)))
         check "canary $w%: green got $green of $REQS (expected $lo-$hi)" test "$green" -ge "$lo" -a "$green" -le "$hi" ;;
  esac
done

# ---- results
step "results"
jq -n --slurpfile phases "$OUT/phases.jsonl" --slurpfile canary "$OUT/canary.jsonl" \
  --arg sha "${GITHUB_SHA:-local}" --arg run "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg k8s "$(kubectl version -o json | jq -r .serverVersion.gitVersion)" \
  --argjson passed "$(grep -c '^PASS' "$OUT/checks.txt")" --argjson failed "$(grep -c '^FAIL' "$OUT/checks.txt" || true)" \
  '{at:$at, commit:$sha, run:$run, kubernetes:$k8s, checks:{passed:$passed, failed:$failed},
    phases:$phases, canary:$canary,
    totals:{requests:([$phases[].requests]|add), errors:([$phases[].errors]|add)}}' > "$OUT/results.json"
cat "$OUT/results.json"

total=$(jq .totals.requests "$OUT/results.json"); errs=$(jq .totals.errors "$OUT/results.json")
badge() { jq -n --arg l "$1" --arg m "$2" --arg c "$3" '{schemaVersion:1, label:$l, message:$m, color:$c}' > "$OUT/badges/$4.json"; }
if [ "$errs" = 0 ]; then badge "zero-downtime releases" "0 errors / $total requests" brightgreen zero-downtime
else badge "zero-downtime releases" "$errs errors / $total requests" red zero-downtime; fi
if grep -q '^FAIL  canary' "$OUT/checks.txt"; then badge "canary split" "failed" red canary
else badge "canary split" "0 / 10 / 50 / 100% verified" brightgreen canary; fi

{
  echo "## Live proof: blue-green chart on a real cluster"
  echo
  echo "Kubernetes $(jq -r .kubernetes "$OUT/results.json") on kind, ingress-nginx, continuous traffic through the Ingress."
  echo
  echo "| Phase | Requests | Failed | Served by blue | Served by green | Longest error window |"
  echo "|---|---:|---:|---:|---:|---:|"
  jq -r '"| \(.phase) | \(.requests) | \(.errors) | \(.blue) | \(.green) | \(.longest_error_window_s) s |"' "$OUT/phases.jsonl"
  echo
  echo "| Canary weight | Requests | To green | Green share |"
  echo "|---:|---:|---:|---:|"
  jq -r '"| \(.weight)% | \(.requests) | \(.green) | \(.green_share)% |"' "$OUT/canary.jsonl"
  echo
  echo "<details><summary>Checks</summary>"; echo; echo '```'; cat "$OUT/checks.txt"; echo '```'; echo "</details>"
} > "$OUT/summary.md"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/summary.md" >> "$GITHUB_STEP_SUMMARY"

echo; cat "$OUT/checks.txt"
exit "$FAILED"
