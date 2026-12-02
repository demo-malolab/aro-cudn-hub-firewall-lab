# shellcheck shell=bash
STEP_DESC="Wait for Azure Route Server"
rs_succeeded() { [ "$(rs_state)" = Succeeded ]; }
step_run() {
  wait_until 3600 30 "Route Server Succeeded" rs_succeeded \
    || { tail -20 "$LOG_DIR/routeserver.log" >&2; die "Route Server not ready"; }
}
step_verify() {
  local ips; ips=$(azq network routeserver show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" --query "join(',',virtualRouterIps)" -o tsv)
  [ -n "$ips" ] && ok "Route Server endpoints: $ips (ASN 65515)"
}
