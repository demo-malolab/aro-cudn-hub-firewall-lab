# shellcheck shell=bash
# One UDR per CUDN prefix on the WORKER route table only -> hub firewall. (Never on the firewall subnet.)
STEP_DESC="Worker-subnet UDRs (each CUDN -> firewall)"
step_run() {
  local e
  for e in $CUDN_LIST; do
    azv network route-table route create -g "$RESOURCE_GROUP" --route-table-name "$WORKER_RT" -n "to-${e%%:*}" \
      --address-prefix "${e#*:}" --next-hop-type VirtualAppliance --next-hop-ip-address "$FW_IP" -o none || die "UDR ${e%%:*} failed"
  done
}
eff() { azq network nic show-effective-route-table "$@" -o json; }
step_verify() {
  local mrg nic e r fwr
  mrg=$(azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" --query clusterProfile.resourceGroupId -o tsv | sed 's|.*/||')
  nic=$(azq network nic list -g "$mrg" --query "[?contains(name,'worker')].name | [0]" -o tsv)
  r=$(eff -g "$mrg" -n "$nic"); fwr=$(eff -g "$RESOURCE_GROUP" -n "$FW_VM-nic")
  for e in $CUDN_LIST; do
    printf '%s' "$r" | jq -e --arg p "${e#*:}" --arg fw "$FW_IP" '.value[] | select(.addressPrefix[0]==$p and .source=="User" and .state=="Active" and .nextHopIpAddress[0]==$fw)' >/dev/null \
      || { warn "worker NIC: UDR for ${e#*:} not Active"; return 1; }
    printf '%s' "$fwr" | jq -e --arg p "${e#*:}" '.value[] | select(.addressPrefix[0]==$p and .source=="VirtualNetworkGateway" and .state=="Active")' >/dev/null \
      || { warn "firewall NIC: no Active BGP route for ${e#*:}"; return 1; }
  done
  ok "Worker NICs: CUDN UDRs Active (BGP Invalid); firewall NIC: BGP return routes Active"
}
