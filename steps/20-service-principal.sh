# shellcheck shell=bash
# Cluster service principal: create one (Contributor on the RG) or validate an existing one.
STEP_DESC="Cluster service principal"

step_run() {
  local rg_id="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RESOURCE_GROUP" out
  if [ "$SP_MODE" = existing ]; then
    azq ad sp show --id "$SP_CLIENT_ID" --query id -o tsv | grep -q . || die "Service principal $SP_CLIENT_ID not found in this tenant"
    ok "Using existing service principal $SP_CLIENT_ID"; return 0
  fi
  if [ -s "$STATE_DIR/sp.json" ]; then ok "Service principal already created ($(jq -r .appId "$STATE_DIR/sp.json"))"; else
    info "Creating service principal $CLUSTER-sp (Contributor on $RESOURCE_GROUP)"
    out=$(azq ad sp create-for-rbac -n "$CLUSTER-sp" --role Contributor --scopes "$rg_id" -o json) \
      || die "Cannot create a service principal (tenant may forbid app registrations). Re-run 'lab.sh configure --reconfigure' with SP_MODE=existing."
    ( umask 077; printf '%s' "$out" > "$STATE_DIR/sp.json" )
    ok "Created service principal $(jq -r .appId "$STATE_DIR/sp.json") (secret stored in .state/sp.json, mode 600)"
  fi
  # Entra propagation: ARO rejects brand-new SPs. Wait until it's resolvable and a bit more.
  wait_until 600 15 "service principal visible in Entra ID" sp_visible
  info "Extra 120s for Entra/ARM propagation (avoids the silent early ARO failure)"; sleep 120
}
step_verify() {
  local id; id=$(sp_client_id); [ -n "$id" ] && azq ad sp show --id "$id" --query id -o tsv | grep -q .
}
