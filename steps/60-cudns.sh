# shellcheck shell=bash
# One namespace + BGPRouting (-> Layer2 CUDN + RouteAdvertisement) per CUDN, created sequentially.
# Guard against the known race: the node "ip rule to <cidr> lookup <vrf-table>" can be missing for a CUDN
# (traffic from Azure then gets "No route to host"). Detect on every router node and recreate the BGPRouting.
STEP_DESC="CUDNs via BGPRouting (with ip-rule race detection + auto-remediation)"

bgpr_ready() { [ "$(ocx get bgprouting "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = Ready ] && \
               ocx get clusteruserdefinednetwork "cluster-udn-$1" -o jsonpath='{.status.conditions[?(@.type=="NetworkCreated")].status}' 2>/dev/null | grep -q True; }
cudn_gone() { ! ocx get clusteruserdefinednetwork "cluster-udn-$1" >/dev/null 2>&1; }
# prints "<node> <cidr>" for each missing rule
missing_rules() {
  local n rules c
  for n in $(router_nodes); do
    rules=$(node_exec "$n" "ip rule")
    for c in "$@"; do printf '%s' "$rules" | grep -q "to $c lookup" || echo "$n $c"; done
  done
}
apply_cudn() { # name cidr
  ocx apply -f - >/dev/null <<Y
apiVersion: v1
kind: Namespace
metadata:
  name: $1-vms
  labels: {cluster-udn: $1, k8s.ovn.org/primary-user-defined-network: ""}
---
apiVersion: networking.openshift.io/v1beta1
kind: BGPRouting
metadata: {name: $1}
spec:
  network: {name: $1, subnets: ["$2"]}
Y
}
step_run() {
  oc_ready || die "No cluster access"
  local e name cidr try miss
  for e in $CUDN_LIST; do
    name=${e%%:*}; cidr=${e#*:}
    try=1
    while :; do
      apply_cudn "$name" "$cidr" || die "apply $name failed"
      wait_until 600 10 "$name ($cidr) BGPRouting Ready + CUDN created" bgpr_ready "$name" || die "$name not ready"
      sleep 20
      miss=$(missing_rules "$cidr")
      [ -z "$miss" ] && { ok "$name: ip rule present on all router nodes"; break; }
      warn "$name: missing node ip rule(s) (known OVN reconcile race):"; printf '      %s\n' "$miss" >&2
      [ $try -ge 3 ] && die "$name still missing ip rules after 3 recreations"
      info "Recreating BGPRouting $name (attempt $((try+1))/3)"
      ocx delete vm --all -n "$name-vms" --wait=true >/dev/null 2>&1 || true
      ocx delete bgprouting "$name" >/dev/null
      wait_until 600 10 "$name CUDN deleted" cudn_gone "$name" || die "CUDN $name not deleted"
      sleep 20; try=$((try+1))
    done
    sleep 15
  done
}
step_verify() {
  oc_ready || return 1
  local e cidrs="" miss learned exp
  for e in $CUDN_LIST; do bgpr_ready "${e%%:*}" || { warn "${e%%:*} not ready"; return 1; }; cidrs="$cidrs ${e#*:}"; done
  # shellcheck disable=SC2086
  miss=$(missing_rules $cidrs); [ -z "$miss" ] || { warn "missing ip rules:"; printf '      %s\n' "$miss" >&2; return 1; }
  exp=$(( NUM_CUDNS * $(router_nodes | wc -l) ))
  learned=0
  for e in $(azq network routeserver peering list -g "$RESOURCE_GROUP" --routeserver "$ROUTE_SERVER_NAME" --query '[].name' -o tsv); do
    learned=$(( learned + $(azq network routeserver peering list-learned-routes -g "$RESOURCE_GROUP" --routeserver "$ROUTE_SERVER_NAME" -n "$e" -o json \
      | jq --arg b "${CUDN_BASE%%.*}." '[.RouteServiceRole_IN_0[]? | select(.network|startswith($b))] | length') ))
  done
  [ "$learned" -ge "$exp" ] || { warn "Route Server learned $learned CUDN routes, expected $exp"; return 1; }
  ok "$NUM_CUDNS CUDNs ready; node ip rules OK; Route Server learned $learned routes"
}
