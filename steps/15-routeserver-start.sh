# shellcheck shell=bash
# Start Azure Route Server creation in the background (~30 min). Step 32 waits for it.
STEP_DESC="Start Azure Route Server creation (background, ~30 min)"


rs_exists() { [ -n "$(rs_state)" ]; }
step_run() {
  case "$(rs_state)" in Succeeded|Updating|Creating|Provisioning) ok "Route Server already $(rs_state)"; return 0;; esac
  azq network public-ip show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME-pip" >/dev/null || \
    azv network public-ip create -g "$RESOURCE_GROUP" -l "$LOCATION" -n "$ROUTE_SERVER_NAME-pip" --sku Standard \
      --version IPv4 --allocation-method Static --tags lab=aro-cudn-hub-firewall-lab -o none || die "Route Server public IP failed"
  local sid; sid=$(azq network vnet subnet show -g "$RESOURCE_GROUP" --vnet-name "$VNET_NAME" -n RouteServerSubnet --query id -o tsv)
  info "Launching Route Server creation in background (log: .logs/routeserver.log)"
  nohup env -u HTTPS_PROXY PYTHONWARNINGS=ignore az network routeserver create -g "$RESOURCE_GROUP" -l "$LOCATION" \
    -n "$ROUTE_SERVER_NAME" --hosted-subnet "$sid" --public-ip-address "$ROUTE_SERVER_NAME-pip" -o none \
    > "$LOG_DIR/routeserver.log" 2>&1 &
  wait_until 300 15 "Route Server resource appears" rs_exists
}
step_verify() { case "$(rs_state)" in Succeeded|Updating|Creating|Provisioning) return 0;; *) warn "Route Server state: $(rs_state)"; tail -5 "$LOG_DIR/routeserver.log" 2>/dev/null; return 1;; esac; }
