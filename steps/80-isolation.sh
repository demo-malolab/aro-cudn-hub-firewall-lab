# shellcheck shell=bash
# advertised-udn-isolation-mode. 'loose' lets advertised CUDNs reach each other via the external route (firewall).
# UNSUPPORTED without a Red Hat support exception. ENABLE_LOOSE_ISOLATION=no keeps (or restores) strict isolation.
STEP_DESC="CUDN isolation mode (loose = cross-CUDN via firewall; LAB ONLY)"
want() { yes_ "$ENABLE_LOOSE_ISOLATION" && echo loose || echo strict; }
have() { [ "$(ocx get cm ovn-kubernetes-config-overrides -n openshift-network-operator -o jsonpath='{.data.advertised-udn-isolation-mode}' 2>/dev/null)" = loose ] && echo loose || echo strict; }
rolled() { local s; s=$(ocx get ds ovnkube-node -n openshift-ovn-kubernetes -o jsonpath='{.status.updatedNumberScheduled} {.status.numberAvailable} {.status.desiredNumberScheduled}')
           set -- $s; [ "$1" = "$3" ] && [ "$2" = "$3" ]; }
gen_bumped() { [ "$(ocx get ds ovnkube-node -n openshift-ovn-kubernetes -o jsonpath='{.metadata.generation}')" != "$GEN0" ]; }
net_settled() { ocx get co network -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}' | grep -q False && rolled; }
step_run() {
  oc_ready || die "No cluster access"
  [ "$(have)" = "$(want)" ] && { ok "Isolation already $(want)"; return 0; }
  GEN0=$(ocx get ds ovnkube-node -n openshift-ovn-kubernetes -o jsonpath='{.metadata.generation}')
  if [ "$(want)" = loose ]; then
    warn "Applying advertised-udn-isolation-mode=loose (UNSUPPORTED without support exception; lab only)"
    ocx apply -f - >/dev/null <<'Y' || die "configmap apply failed"
apiVersion: v1
kind: ConfigMap
metadata: {name: ovn-kubernetes-config-overrides, namespace: openshift-network-operator}
data: {advertised-udn-isolation-mode: loose}
Y
  else
    ocx delete configmap ovn-kubernetes-config-overrides -n openshift-network-operator --ignore-not-found >/dev/null
  fi
  wait_until 300 10 "network operator starts the ovnkube-node rollout" gen_bumped || warn "No ovnkube-node rollout observed (continuing)"
  wait_until 1800 20 "ovnkube-node rollout finished" net_settled || die "OVN rollout did not finish"
}
step_verify() { oc_ready && [ "$(have)" = "$(want)" ] && net_settled && ok "Isolation mode: $(have)"; }
