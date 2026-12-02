# shellcheck shell=bash
# Optional: steer a few internet test prefixes from the worker subnet to the firewall, which SNATs them.
# Node egress in general stays on the NAT gateway. NOTE: Azure NAT Gateway does not carry ICMP (ping fails; TCP/UDP work).
STEP_DESC="Internet test prefixes via firewall SNAT (optional)"
STEP_WHEN='yes_ "$ENABLE_INTERNET"'
step_run() {
  local p prefixes=""
  for p in $INET_TEST_PREFIXES; do
    azv network route-table route create -g "$RESOURCE_GROUP" --route-table-name "$WORKER_RT" -n "to-inet-$(printf '%s' "$p" | tr './' '--')" \
      --address-prefix "$p" --next-hop-type VirtualAppliance --next-hop-ip-address "$FW_IP" -o none || die "UDR $p failed"
  done
  for p in $CUDN_LIST; do prefixes="$prefixes ${p#*:}"; done
  # Default AllowVnetInBound requires a VNet destination; internet-bound transit through the firewall NIC needs this rule.
  # shellcheck disable=SC2086
  azv network nsg rule create -g "$RESOURCE_GROUP" --nsg-name "$FW_VM-nsg" -n allow-cudn-transit-to-internet --priority 200 \
    --direction Inbound --access Allow --protocol '*' --source-address-prefixes $prefixes \
    --destination-address-prefixes Internet --destination-port-ranges '*' -o none || die "NSG rule failed"
}
step_verify() {
  local p
  for p in $INET_TEST_PREFIXES; do
    azq network route-table route show -g "$RESOURCE_GROUP" --route-table-name "$WORKER_RT" -n "to-inet-$(printf '%s' "$p" | tr './' '--')" --query id -o tsv | grep -q . || return 1
  done
  azq network nsg rule show -g "$RESOURCE_GROUP" --nsg-name "$FW_VM-nsg" -n allow-cudn-transit-to-internet --query id -o tsv | grep -q . && \
    ok "Internet test prefixes ($INET_TEST_PREFIXES) routed via firewall SNAT"
}
