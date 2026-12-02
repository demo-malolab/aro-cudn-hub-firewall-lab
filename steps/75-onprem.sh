# shellcheck shell=bash
# Optional: simulated on-prem VNet peered ONLY to the hub (non-transitive) -> must transit the firewall.
STEP_DESC="Simulated on-prem network behind the firewall (optional)"
STEP_WHEN='yes_ "$ENABLE_ONPREM"'
exists() { azq "$@" --query id -o tsv | grep -q .; }
step_run() {
  local G=(-g "$RESOURCE_GROUP") L=(-l "$LOCATION") TAG=(--tags lab=aro-cudn-hub-firewall-lab) e
  exists network route-table show "${G[@]}" -n "$ONPREM_RT" || azv network route-table create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$ONPREM_RT" -o none
  for e in $CUDN_LIST; do
    azv network route-table route create "${G[@]}" --route-table-name "$ONPREM_RT" -n "to-${e%%:*}" --address-prefix "${e#*:}" \
      --next-hop-type VirtualAppliance --next-hop-ip-address "$FW_IP" -o none
  done
  exists network vnet show "${G[@]}" -n "$ONPREM_VNET" || azv network vnet create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$ONPREM_VNET" --address-prefixes "$ONPREM_CIDR" -o none
  exists network vnet subnet show "${G[@]}" --vnet-name "$ONPREM_VNET" -n "$ONPREM_SUBNET" || azv network vnet subnet create "${G[@]}" --vnet-name "$ONPREM_VNET" -n "$ONPREM_SUBNET" \
    --address-prefixes "$ONPREM_CIDR" --route-table "$ONPREM_RT" -o none
  exists network vnet peering show "${G[@]}" --vnet-name "$ONPREM_VNET" -n onprem-to-hub || azv network vnet peering create "${G[@]}" -n onprem-to-hub --vnet-name "$ONPREM_VNET" \
    --remote-vnet "$HUB_VNET" --allow-vnet-access --allow-forwarded-traffic -o none
  exists network vnet peering show "${G[@]}" --vnet-name "$HUB_VNET" -n hub-to-onprem || azv network vnet peering create "${G[@]}" -n hub-to-onprem --vnet-name "$HUB_VNET" \
    --remote-vnet "$ONPREM_VNET" --allow-vnet-access --allow-forwarded-traffic -o none
  exists network nsg show "${G[@]}" -n "$ONPREM_VM-nsg" || azv network nsg create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$ONPREM_VM-nsg" -o none
  exists network nic show "${G[@]}" -n "$ONPREM_VM-nic" || azv network nic create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$ONPREM_VM-nic" --vnet-name "$ONPREM_VNET" \
    --subnet "$ONPREM_SUBNET" --private-ip-address "$ONPREM_IP" --network-security-group "$ONPREM_VM-nsg" -o none
  exists vm show "${G[@]}" -n "$ONPREM_VM" || azv vm create "${G[@]}" "${L[@]}" "${TAG[@]}" -n "$ONPREM_VM" --image "$RHEL_IMAGE" --size Standard_D2s_v5 \
    --nics "$ONPREM_VM-nic" --admin-username azureuser --ssh-key-values "$SSH_PUB" --os-disk-delete-option Delete -o none || die "on-prem VM failed"
  azv network route-table route create "${G[@]}" --route-table-name "$WORKER_RT" -n to-onprem --address-prefix "$ONPREM_CIDR" \
    --next-hop-type VirtualAppliance --next-hop-ip-address "$FW_IP" -o none || die "worker UDR to on-prem failed"
  runcmd "$ONPREM_VM" 'firewall-cmd -q --permanent --add-port=8080/tcp 2>/dev/null; firewall-cmd -q --reload 2>/dev/null
mkdir -p /srv/www; hostname > /srv/www/index.html
cat > /etc/systemd/system/lab-web.service <<U
[Unit]
Description=lab web :8080
[Service]
ExecStart=/usr/bin/python3 -m http.server 8080 --directory /srv/www
Restart=always
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now lab-web.service; sleep 1; curl -s localhost:8080' >/dev/null
}
step_verify() {
  [ "$(runcmd "$ONPREM_VM" 'curl -s -m3 localhost:8080')" = "$ONPREM_VM" ] || { warn "on-prem web not serving"; return 1; }
  [ "$(azq network vnet peering show -g "$RESOURCE_GROUP" --vnet-name "$ONPREM_VNET" -n onprem-to-hub --query peeringState -o tsv)" = Connected ] || { warn "on-prem peering not connected"; return 1; }
  ok "On-prem sim $ONPREM_VM ($ONPREM_IP) ready behind the firewall"
}
