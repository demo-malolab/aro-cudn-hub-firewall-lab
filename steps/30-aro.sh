# shellcheck shell=bash
# ARO Standard: UserDefinedRouting outbound, private API/ingress. Retries once (delete + recreate) on early failure.
STEP_DESC="ARO cluster (private, UserDefinedRouting) ~40-50 min"

aro_exists() { [ -n "$(aro_state)" ]; }
aro_not_creating() { [ "$(aro_state)" != Creating ]; }

aro_create_bg() {
  info "Launching az aro create in background (log: .logs/aro-create.log)"
  # shellcheck disable=SC2016
  nohup env -u HTTPS_PROXY PYTHONWARNINGS=ignore az aro create -g "$RESOURCE_GROUP" -n "$CLUSTER" -l "$LOCATION" \
    --version "$ARO_VERSION" --vnet "$VNET_NAME" --master-subnet "$MASTER_SUBNET" --worker-subnet "$WORKER_SUBNET" \
    --client-id "$(sp_client_id)" --client-secret "$(sp_client_secret)" --pull-secret @"$PULL_SECRET_FILE" \
    --outbound-type UserDefinedRouting --apiserver-visibility Private --ingress-visibility Private \
    --master-vm-size "$MASTER_VM_SIZE" --worker-vm-size "$WORKER_VM_SIZE" --worker-count "$WORKER_COUNT" \
    --tags lab=aro-cudn-hub-firewall-lab > "$LOG_DIR/aro-create.log" 2>&1 &
  wait_until 600 20 "ARO resource registered" aro_exists
}

step_run() {
  local attempt=1 st
  while [ $attempt -le 2 ]; do
    st=$(aro_state)
    case "$st" in
      Succeeded) ok "ARO cluster $CLUSTER is Succeeded"; return 0;;
      Creating)  info "ARO create already in progress";;
      Failed)    warn "ARO is in Failed state. Last log lines:"; tail -15 "$LOG_DIR/aro-create.log" 2>/dev/null | grep -v -iE 'SyntaxWarning|excludedActions' >&2
                 info "Deleting failed cluster and retrying (attempt $((attempt+1))/2)"
                 azv aro delete -g "$RESOURCE_GROUP" -n "$CLUSTER" --yes || die "Cannot delete failed cluster"
                 sleep 60; aro_create_bg;;
      "")        aro_create_bg;;
      *)         info "ARO state: $st";;
    esac
    wait_until 4200 60 "ARO provisioning finished (state != Creating)" aro_not_creating \
      || die "ARO creation exceeded 70 minutes"
    [ "$(aro_state)" = Succeeded ] && { ok "ARO cluster created"; return 0; }
    attempt=$((attempt+1))
  done
  tail -30 "$LOG_DIR/aro-create.log" >&2; die "ARO creation failed twice. See .logs/aro-create.log"
}
step_verify() { [ "$(aro_state)" = Succeeded ]; }
