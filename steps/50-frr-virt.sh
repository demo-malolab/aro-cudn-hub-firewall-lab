# shellcheck shell=bash
# FRR + RouteAdvertisements, router node labels (+ MachineSet templates), OpenShift Virtualization.
STEP_DESC="FRR/RouteAdvertisements, router nodes, OpenShift Virtualization"

frr_ready() { local r d; read -r r d <<<"$(ocx get ds frr-k8s -n openshift-frr-k8s -o jsonpath='{.status.numberReady} {.status.desiredNumberScheduled}' 2>/dev/null)"; [ -n "$d" ] && [ "$d" -gt 0 ] && [ "$r" = "$d" ]; }
hco_ready() { ocx get hco kubevirt-hyperconverged -n openshift-cnv -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null | grep -q True; }
select_routers() {
  if [ "$ROUTER_NODES" = all ]; then
    ocx get nodes -l node-role.kubernetes.io/worker -o name | cut -d/ -f2
  else
    ocx get nodes -l node-role.kubernetes.io/worker -o name | cut -d/ -f2 | sort | head -"$ROUTER_NODES"
  fi
}
step_run() {
  oc_ready || die "No cluster access"
  ocx patch network.operator.openshift.io cluster --type=merge --patch '{"spec":{
    "additionalRoutingCapabilities":{"providers":["FRR"]},
    "defaultNetwork":{"ovnKubernetesConfig":{"routeAdvertisements":"Enabled"}}}}' >/dev/null || die "network operator patch failed"
  wait_until 900 15 "frr-k8s daemonset exists" ocx get ds/frr-k8s -n openshift-frr-k8s
  wait_until 900 15 "frr-k8s pods ready" frr_ready

  local n m ms
  for n in $(select_routers); do
    ocx label node "$n" "$ROUTER_LABEL_KEY=true" --overwrite >/dev/null
    if [ "$ROUTER_NODES" = all ]; then
      m=$(ocx get node "$n" -o jsonpath='{.metadata.annotations.machine\.openshift\.io/machine}')
      ms=$(ocx get machine "${m##*/}" -n "${m%%/*}" -o jsonpath='{.metadata.labels.machine\.openshift\.io/cluster-api-machineset}')
      [ -n "$ms" ] && ocx patch machineset "$ms" -n openshift-machine-api --type=merge \
        --patch "{\"spec\":{\"template\":{\"spec\":{\"metadata\":{\"labels\":{\"$ROUTER_LABEL_KEY\":\"true\"}}}}}}" >/dev/null
    fi
  done
  ok "Router nodes: $(router_nodes | tr '\n' ' ')"

  ocx apply -f - >/dev/null <<'Y' || die "CNV subscription failed"
apiVersion: v1
kind: Namespace
metadata: {name: openshift-cnv}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata: {name: kubevirt-hyperconverged-group, namespace: openshift-cnv}
spec: {targetNamespaces: [openshift-cnv]}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata: {name: hco-operatorhub, namespace: openshift-cnv}
spec: {channel: stable, name: kubevirt-hyperconverged, source: redhat-operators, sourceNamespace: openshift-marketplace}
Y
  csv_ok() { ocx get csv -n openshift-cnv -o jsonpath='{.items[*].status.phase}' | grep -q Succeeded; }
  wait_until 1200 20 "OpenShift Virtualization operator installed" csv_ok || die "CNV operator not installed"
  ocx apply -f - >/dev/null <<'Y' || die "HyperConverged create failed"
apiVersion: hco.kubevirt.io/v1beta1
kind: HyperConverged
metadata: {name: kubevirt-hyperconverged, namespace: openshift-cnv}
spec: {}
Y
  wait_until 1500 20 "HyperConverged Available" hco_ready
}
step_verify() {
  oc_ready || return 1
  [ "$(ocx get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.routeAdvertisements}')" = Enabled ] || { warn "RouteAdvertisements not enabled"; return 1; }
  [ -n "$(router_nodes)" ] || { warn "no router nodes labeled"; return 1; }
  hco_ready || { warn "HCO not Available"; return 1; }
  local n kvm
  for n in $(router_nodes); do
    kvm=$(ocx get node "$n" -o jsonpath='{.status.allocatable.devices\.kubevirt\.io/kvm}')
    [ -n "$kvm" ] && [ "$kvm" != 0 ] || { warn "no KVM on $n"; return 1; }
  done
  ok "FRR + RouteAdvertisements enabled; OpenShift Virtualization ready; KVM on $(router_nodes | wc -l | tr -d ' ') router nodes"
}
