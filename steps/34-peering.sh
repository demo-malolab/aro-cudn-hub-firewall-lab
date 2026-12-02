# shellcheck shell=bash
# Spoke<->hub peering. Hub uses the spoke's Route Server (remote gateways) so the firewall NIC learns
# the CUDN prefixes via BGP with the router workers as next hops.
STEP_DESC="Spoke <-> hub VNet peering (gateway transit / remote gateways)"
step_run() {
  azq network vnet peering show -g "$RESOURCE_GROUP" --vnet-name "$VNET_NAME" -n aro-to-hub >/dev/null || \
    azv network vnet peering create -g "$RESOURCE_GROUP" -n aro-to-hub --vnet-name "$VNET_NAME" --remote-vnet "$HUB_VNET" \
      --allow-vnet-access --allow-forwarded-traffic --allow-gateway-transit -o none || die "aro-to-hub peering failed"
  azq network vnet peering show -g "$RESOURCE_GROUP" --vnet-name "$HUB_VNET" -n hub-to-aro >/dev/null || \
    retry 5 60 azv network vnet peering create -g "$RESOURCE_GROUP" -n hub-to-aro --vnet-name "$HUB_VNET" --remote-vnet "$VNET_NAME" \
      --allow-vnet-access --allow-forwarded-traffic --use-remote-gateways -o none || die "hub-to-aro peering failed"
}
step_verify() {
  [ "$(azq network vnet peering show -g "$RESOURCE_GROUP" --vnet-name "$HUB_VNET" -n hub-to-aro --query "peeringState=='Connected' && useRemoteGateways" -o tsv)" = true ] &&
  [ "$(azq network vnet peering show -g "$RESOURCE_GROUP" --vnet-name "$VNET_NAME" -n aro-to-hub --query "peeringState=='Connected' && allowGatewayTransit" -o tsv)" = true ] &&
  ok "Peering connected (hub uses Route Server via remote gateways)"
}
