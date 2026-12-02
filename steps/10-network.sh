# shellcheck shell=bash
# Resource group, ARO spoke VNet (master/worker/RouteServer/jump subnets), route tables, NAT gateways,
# hub VNet + RHEL firewall VM (IP forwarding, no public IP), jump VM (public SSH from ADMIN_SOURCE_IP only).
STEP_DESC="Networking, jump VM and hub firewall VM"

exists() { azq "$@" --query id -o tsv | grep -q .; }

step_run() {
  local L=(-l "$LOCATION") G=(-g "$RESOURCE_GROUP") TAG=(--tags lab=aro-cudn-hub-firewall-lab)
  if ! azq group show -n "$RESOURCE_GROUP" >/dev/null; then
    azv group create -n "$RESOURCE_GROUP" "${L[@]}" "${TAG[@]}" -o none || die "Cannot create resource group"
    echo "created" > "$STATE_DIR/rg.created"; ok "Created resource group $RESOURCE_GROUP"
  else ok "Using existing resource group $RESOURCE_GROUP"; fi

  info "ARO spoke VNet $VNET_NAME ($VNET_CIDR)"
  exists network vnet show "${G[@]}" -n "$VNET_NAME" || azv network vnet create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$VNET_NAME" --address-prefixes "$VNET_CIDR" -o none
  exists network public-ip show "${G[@]}" -n "$NATGW-pip" || azv network public-ip create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$NATGW-pip" --sku Standard -o none
  exists network nat gateway show "${G[@]}" -n "$NATGW" || azv network nat gateway create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$NATGW" --public-ip-addresses "$NATGW-pip" -o none
  exists network route-table show "${G[@]}" -n "$MASTER_RT" || azv network route-table create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$MASTER_RT" -o none
  exists network route-table show "${G[@]}" -n "$WORKER_RT" || azv network route-table create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$WORKER_RT" -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n "$MASTER_SUBNET" || azv network vnet subnet create "${G[@]}" --vnet-name "$VNET_NAME" -n "$MASTER_SUBNET" \
    --address-prefixes "$MASTER_CIDR" --route-table "$MASTER_RT" --nat-gateway "$NATGW" --private-link-service-network-policies Disabled -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n "$WORKER_SUBNET" || azv network vnet subnet create "${G[@]}" --vnet-name "$VNET_NAME" -n "$WORKER_SUBNET" \
    --address-prefixes "$WORKER_CIDR" --route-table "$WORKER_RT" --nat-gateway "$NATGW" -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n RouteServerSubnet || azv network vnet subnet create "${G[@]}" --vnet-name "$VNET_NAME" -n RouteServerSubnet \
    --address-prefixes "$RS_SUBNET_CIDR" -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n "$JUMP_SUBNET" || azv network vnet subnet create "${G[@]}" --vnet-name "$VNET_NAME" -n "$JUMP_SUBNET" \
    --address-prefixes "$JUMP_SUBNET_CIDR" -o none

  info "Hub VNet $HUB_VNET ($HUB_CIDR)"
  exists network vnet show "${G[@]}" -n "$HUB_VNET" || azv network vnet create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$HUB_VNET" --address-prefixes "$HUB_CIDR" -o none
  exists network public-ip show "${G[@]}" -n "$HUB_NATGW-pip" || azv network public-ip create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$HUB_NATGW-pip" --sku Standard -o none
  exists network nat gateway show "${G[@]}" -n "$HUB_NATGW" || azv network nat gateway create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$HUB_NATGW" --public-ip-addresses "$HUB_NATGW-pip" -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$HUB_VNET" -n "$FW_SUBNET" || azv network vnet subnet create "${G[@]}" --vnet-name "$HUB_VNET" -n "$FW_SUBNET" \
    --address-prefixes "$FW_SUBNET_CIDR" --nat-gateway "$HUB_NATGW" -o none

  info "Jump VM (SSH only from $ADMIN_SOURCE_IP)"
  exists network nsg show "${G[@]}" -n "$JUMP_VM-nsg" || azv network nsg create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$JUMP_VM-nsg" -o none
  azv network nsg rule create "${G[@]}" --nsg-name "$JUMP_VM-nsg" -n ssh-from-admin --priority 100 \
    --source-address-prefixes "$ADMIN_SOURCE_IP/32" --destination-port-ranges 22 --protocol Tcp --access Allow -o none
  exists vm show "${G[@]}" -n "$JUMP_VM" || azv vm create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$JUMP_VM" --image "$RHEL_IMAGE" --size Standard_D2s_v5 \
    --vnet-name "$VNET_NAME" --subnet "$JUMP_SUBNET" --nsg "$JUMP_VM-nsg" --public-ip-address "$JUMP_VM-pip" --public-ip-sku Standard \
    --admin-username azureuser --ssh-key-values "$SSH_PUB" --os-disk-delete-option Delete --nic-delete-option Delete -o none \
    || die "Jump VM creation failed"

  info "Hub firewall VM $FW_VM ($FW_IP, IP forwarding, no public IP)"
  exists network nsg show "${G[@]}" -n "$FW_VM-nsg" || azv network nsg create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$FW_VM-nsg" -o none
  exists network nic show "${G[@]}" -n "$FW_VM-nic" || azv network nic create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$FW_VM-nic" --vnet-name "$HUB_VNET" --subnet "$FW_SUBNET" \
    --private-ip-address "$FW_IP" --ip-forwarding true --network-security-group "$FW_VM-nsg" -o none
  exists vm show "${G[@]}" -n "$FW_VM" || azv vm create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$FW_VM" --image "$RHEL_IMAGE" --size Standard_D2s_v5 \
    --nics "$FW_VM-nic" --admin-username azureuser --ssh-key-values "$SSH_PUB" --os-disk-delete-option Delete -o none \
    || die "Firewall VM creation failed"
}

step_verify() {
  local G=(-g "$RESOURCE_GROUP") s
  for s in "$MASTER_SUBNET" "$WORKER_SUBNET" RouteServerSubnet "$JUMP_SUBNET"; do
    exists network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n "$s" || { warn "subnet $s missing"; return 1; }
  done
  [ "$(azq network vnet subnet show "${G[@]}" --vnet-name "$VNET_NAME" -n "$WORKER_SUBNET" --query routeTable.id -o tsv | sed 's|.*/||')" = "$WORKER_RT" ] || { warn "worker RT not attached"; return 1; }
  [ "$(azq network nic show "${G[@]}" -n "$FW_VM-nic" --query enableIPForwarding -o tsv)" = true ] || { warn "FW NIC IP forwarding off"; return 1; }
  for s in "$JUMP_VM" "$FW_VM"; do
    [ "$(azq vm get-instance-view "${G[@]}" -n "$s" --query "instanceView.statuses[?starts_with(code,'PowerState')].displayStatus|[0]" -o tsv)" = "VM running" ] || { warn "$s not running"; return 1; }
  done
  wait_until 300 10 "SSH to jump VM $(jump_ip)" jssh true || return 1
  ok "Network ready (jump $(jump_ip))"
}
