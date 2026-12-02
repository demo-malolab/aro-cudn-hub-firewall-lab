#!/usr/bin/env bash
# aro-cudn-hub-firewall-lab — one wrapper to build, test, use and tear down the lab.
# Run './lab.sh help' for usage.
set -u -o pipefail
LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export LAB_ROOT
# shellcheck source=lib/common.sh
. "$LAB_ROOT/lib/common.sh"
# shellcheck source=lib/params.sh
. "$LAB_ROOT/lib/params.sh"

usage() {
  cat <<EOF
${C_B}aro-cudn-hub-firewall-lab${C_N} — ARO + BGP Cloud Connector + CUDNs, inter-CUDN traffic forced through a hub firewall

Usage: ./lab.sh <command> [options]

  configure [--reconfigure] [--advanced]  Ask for parameters (defaults shown, secrets as *****), save to lab.env
  up [--from STEP] [--only STEP]          Build everything (resumable: completed+verified steps are skipped)
  status                                  Step progress + live resource/cluster status
  test                                    End-to-end tests (PASS/FAIL against the configured policy)
  access                                  Open the SOCKS tunnel, print oc/console/browser instructions
  shell                                   Sub-shell with oc/virtctl wired to the lab cluster (KUBECONFIG + proxy)
  oc <args...>                            Run oc against the lab cluster (never touches ~/.kube/config)
  ssh <jump|fw|onprem|VM-NAME|IP>         SSH to a lab machine (CUDN VMs via the jump VM)
  fw <fwctl args...>                      Run fwctl on the hub firewall (e.g. 'fw status', 'fw open cudn1 cudn3')
  isolation <loose|strict>                Switch advertised-udn-isolation-mode (loose = UNSUPPORTED, lab only)
  steps                                   List the build steps
  config                                  Show the current configuration (secrets masked)
  down [--yes]                            Delete everything the lab created

Environment: LAB_NONINTERACTIVE=1 (use defaults/lab.env, never prompt), LAB_ENV_FILE=path (alternate config).
EOF
}

step_files() { ls "$LAB_ROOT"/steps/[0-9]*.sh | sort; }
step_id()    { basename "$1" .sh; }

ensure_config() {
  local name w missing=0
  [ -f "$LAB_ENV_FILE" ] && { set -a; . "$LAB_ENV_FILE"; set +a; }
  for name in "${PARAMS[@]}"; do
    eval "w=\$P_W_$name"
    if [ -n "$w" ] && ! eval "$w" 2>/dev/null; then continue; fi
    [ -z "${!name:-}" ] && missing=1
  done
  if [ $missing = 1 ] || [ ! -f "$LAB_ENV_FILE" ]; then configure; else derive_vars; fi
}

# run_step <file>  -> 0 ok, 1 fail
run_step() {
  local f=$1 id; id=$(step_id "$f")
  local log="$LOG_DIR/$id.log"
  (
    STEP_ALWAYS=0; STEP_WHEN=""; STEP_DESC="$id"
    # shellcheck source=/dev/null
    . "$f"
    if [ -n "$STEP_WHEN" ] && ! eval "$STEP_WHEN"; then info "[$id] skipped (disabled by configuration)"; exit 0; fi
    hdr "[$id] $STEP_DESC"
    if [ "$STEP_ALWAYS" != 1 ] && step_done "$id" && step_verify; then ok "[$id] already done and verified"; exit 0; fi
    clear_done "$id"
    step_run || exit 1
    local a=1
    until step_verify; do
      [ $a -ge 4 ] && { warn "[$id] verification failed after $a attempts"; exit 1; }
      warn "[$id] verification not passing yet — rechecking in 30s ($a/3)"; sleep 30; a=$((a+1))
    done
    mark_done "$id"
  ) 2>&1 | tee -a "$log"
  return "${PIPESTATUS[0]}"
}

cmd_up() {
  local from="" only="" f id started=0 t0=$SECONDS
  while [ $# -gt 0 ]; do case $1 in --from) from=$2; shift;; --only) only=$2; shift;; esac; shift; done
  ensure_config
  info "Logs: $LOG_DIR/<step>.log"
  for f in $(step_files); do
    id=$(step_id "$f")
    if [ -n "$only" ]; then case $id in "$only"*) :;; *) continue;; esac; fi
    if [ -n "$from" ] && [ $started = 0 ]; then case $id in "$from"*) started=1;; 00-*) :;; *) continue;; esac; fi
    run_step "$f" || die "Step $id failed — fix the issue and re-run './lab.sh up' (it resumes). Log: $LOG_DIR/$id.log"
  done
  write_ssh_config
  [ -n "$only" ] && { ok "Step(s) '$only' done"; return 0; }
  hdr "Lab ready in $(( (SECONDS - t0) / 60 )) min"
  echo "  ./lab.sh test      run the end-to-end checks"
  echo "  ./lab.sh ssh fw    then: fw-help, fw-status, fw-live"
  echo "  ./lab.sh access    console / oc instructions"
}

cmd_status() {
  ensure_config
  hdr "Steps"
  local f id d
  for f in $(step_files); do id=$(step_id "$f"); d=$(grep -m1 '^STEP_DESC=' "$f" | cut -d'"' -f2)
    if step_done "$id"; then printf '  %s✔%s %-22s %s\n' "$C_G" "$C_N" "$id" "$d"; else printf '  %s·%s %-22s %s\n' "$C_Y" "$C_N" "$id" "$d"; fi
  done
  hdr "Azure"
  printf '  ARO cluster   : %s\n' "$(azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" --query "join(' ', [provisioningState, clusterProfile.version])" -o tsv || echo -)"
  printf '  Route Server  : %s\n' "$(azq network routeserver show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" --query "join(' ', [provisioningState, join(',', virtualRouterIps)])" -o tsv || echo -)"
  printf '  Jump VM       : %s\n' "$(jump_ip || echo -)"
  printf '  Worker UDRs   : %s\n' "$(azq network route-table route list -g "$RESOURCE_GROUP" --route-table-name "$WORKER_RT" --query "join(' ', [].addressPrefix)" -o tsv || echo -)"
  if oc_ready 2>/dev/null; then
    hdr "Cluster"
    ocx get clusterversion --no-headers 2>/dev/null | awk '{print "  version       : "$2"  available="$3"  progressing="$4}'
    printf '  BGP sessions  : %s Established\n' "$(ocx get bgpsessionstate -n openshift-frr-k8s --no-headers 2>/dev/null | grep -c Established)"
    printf '  Isolation     : %s\n' "$(ocx get cm ovn-kubernetes-config-overrides -n openshift-network-operator -o jsonpath='{.data.advertised-udn-isolation-mode}' 2>/dev/null || echo strict)"
    ocx get vmi -A -l lab-cudn -o 'custom-columns=  VM:.metadata.name,IP:.status.interfaces[0].ipAddress,NODE:.status.nodeName' 2>/dev/null
  fi
}

write_ssh_config() {
  local jip; jip=$(jump_ip); [ -n "$jip" ] || return 0
  mkdir -p "$LAB_ROOT/.ssh"
  cat > "$LAB_ROOT/.ssh/config" <<EOF
# Generated by lab.sh — use: ssh -F $LAB_ROOT/.ssh/config <host>
Host jump
  HostName $jip
  User azureuser
Host fw
  HostName $FW_IP
  User azureuser
  ProxyJump jump
Host onprem
  HostName ${ONPREM_IP:-192.168.100.4}
  User azureuser
  ProxyJump fw
Host ${CUDN_BASE%%.*}.*
  User cloud-user
  ProxyJump jump
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
Host *
  IdentityFile $SSH_IDENT
  IdentitiesOnly yes
  ServerAliveInterval 30
  StrictHostKeyChecking accept-new
  UserKnownHostsFile $LAB_ROOT/.ssh/known_hosts
EOF
}

cmd_ssh() {
  ensure_config; write_ssh_config
  local t=${1:-}; shift || true
  [ -n "$t" ] || die "usage: lab.sh ssh <jump|fw|onprem|VM-NAME|IP> [command]"
  case $t in
    jump|fw|onprem) exec ssh -F "$LAB_ROOT/.ssh/config" "$t" "$@";;
    [0-9]*.*)       exec ssh -F "$LAB_ROOT/.ssh/config" "$t" "$@";;
    *) oc_ready || die "No cluster access"
       local ns ip; ns="${t%%-vm*}-vms"
       ip=$(ocx get vmi "$t" -n "$ns" -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null)
       [ -n "$ip" ] || die "VM $t not found (names look like cudn1-vm1)"
       exec ssh -F "$LAB_ROOT/.ssh/config" "$ip" "$@";;
  esac
}

cmd_access() {
  ensure_config; oc_ready || die "Cannot reach the cluster (is './lab.sh up' done?)"
  write_ssh_config
  local console; console=$(azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" --query consoleProfile.url -o tsv)
  cat <<EOF

${C_B}SOCKS tunnel${C_N}: 127.0.0.1:$SOCKS_PORT (via jump $(jump_ip))
${C_B}oc${C_N}:          ./lab.sh oc get nodes        (or ./lab.sh shell)
${C_B}Console${C_N}:     $console
             Browser: SOCKS v5 proxy 127.0.0.1:$SOCKS_PORT with "Proxy DNS when using SOCKS v5" (Firefox), or
             open -na "Google Chrome" --args --user-data-dir=/tmp/aro-lab-chrome --proxy-server=socks5://127.0.0.1:$SOCKS_PORT
${C_B}kubeadmin${C_N}:   az aro list-credentials -g $RESOURCE_GROUP -n $CLUSTER --query kubeadminPassword -o tsv
${C_B}SSH${C_N}:         ./lab.sh ssh fw | jump | onprem | cudn1-vm1    (config: $LAB_ROOT/.ssh/config)
EOF
}

cmd_shell() {
  ensure_config; oc_ready || die "No cluster access"
  info "Sub-shell wired to the lab cluster (exit to leave). oc/virtctl use KUBECONFIG=$KUBECONFIG_LAB via SOCKS :$SOCKS_PORT"
  HTTPS_PROXY="socks5://127.0.0.1:$SOCKS_PORT" KUBECONFIG="$KUBECONFIG_LAB" \
  NO_PROXY=".azure.com,.microsoft.com,.microsoftonline.com,.windows.net" PS1="(aro-lab) \\w \\$ " \
    bash --norc -i
}

cmd_isolation() {
  ensure_config
  case "${1:-}" in loose) ENABLE_LOOSE_ISOLATION=yes;; strict) ENABLE_LOOSE_ISOLATION=no;; *) die "usage: lab.sh isolation loose|strict";; esac
  export ENABLE_LOOSE_ISOLATION; save_env
  clear_done 80-isolation; run_step "$LAB_ROOT/steps/80-isolation.sh"
}

cmd_down() {
  ensure_config
  local yes=0; [ "${1:-}" = --yes ] && yes=1
  hdr "Teardown"
  echo "  This deletes ARO cluster '$CLUSTER' and every lab resource in '$RESOURCE_GROUP'."
  [ -f "$STATE_DIR/rg.created" ] && echo "  The resource group was created by the lab and will be deleted entirely."
  [ -f "$STATE_DIR/sp.json" ] && echo "  The lab-created service principal $(jq -r .appId "$STATE_DIR/sp.json") will be deleted."
  if [ $yes = 0 ]; then printf '  Type the cluster name to confirm: '; read -r ans; [ "$ans" = "$CLUSTER" ] || die "Aborted"; fi
  tunnel_down
  if azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" >/dev/null; then
    info "Deleting ARO cluster (10-20 min)"; azv aro delete -g "$RESOURCE_GROUP" -n "$CLUSTER" --yes || warn "ARO delete returned an error"
  fi
  if [ -f "$STATE_DIR/rg.created" ]; then
    info "Deleting resource group $RESOURCE_GROUP"; azv group delete -n "$RESOURCE_GROUP" --yes || warn "RG delete returned an error"
  else
    info "Deleting lab resources inside existing group $RESOURCE_GROUP"
    local vm; for vm in "$JUMP_VM" "$FW_VM" "$ONPREM_VM"; do azq vm show -g "$RESOURCE_GROUP" -n "$vm" >/dev/null && azv vm delete -g "$RESOURCE_GROUP" -n "$vm" --yes -o none; done
    azq network routeserver show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" >/dev/null && { info "Deleting Route Server (~10 min)"; azv network routeserver delete -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" --yes; }
    local pass ids
    for pass in 1 2 3 4 5; do
      ids=$(azq resource list -g "$RESOURCE_GROUP" --tag lab=aro-cudn-hub-firewall-lab --query "[].id" -o tsv)
      ids="$ids $(azq disk list -g "$RESOURCE_GROUP" --query "[?starts_with(name,'$JUMP_VM') || starts_with(name,'$FW_VM') || starts_with(name,'$ONPREM_VM')].id" -o tsv)"
      [ -z "${ids// /}" ] && break
      info "Cleanup pass $pass: $(echo $ids | wc -w | tr -d ' ') resources"
      # shellcheck disable=SC2086
      azq resource delete --ids $ids >/dev/null || true
      sleep 20
    done
  fi
  if [ -f "$STATE_DIR/sp.json" ]; then azq ad app delete --id "$(jq -r .appId "$STATE_DIR/sp.json")" && ok "Service principal deleted"; fi
  rm -rf "$STATE_DIR" "$LAB_ROOT/.kube" "$LAB_ROOT/.ssh/config" "$LAB_ROOT/.ssh/known_hosts"
  ok "Teardown complete (lab.env and the SSH key are kept; delete them manually if no longer needed)"
}

main() {
  local c=${1:-help}; shift || true
  case $c in
    configure)  configure "$@";;
    up)         cmd_up "$@";;
    status)     cmd_status;;
    test)       ensure_config; . "$LAB_ROOT/tests/run-tests.sh"; run_tests;;
    access)     cmd_access;;
    shell)      cmd_shell;;
    oc)         ensure_config; oc_ready || die "No cluster access"; ocx "$@";;
    ssh)        cmd_ssh "$@";;
    fw)         ensure_config; runcmd "$FW_VM" "/usr/local/bin/fwctl $*";;
    isolation)  cmd_isolation "$@";;
    steps)      for f in $(step_files); do printf '  %-22s %s\n' "$(step_id "$f")" "$(grep -m1 '^STEP_DESC=' "$f" | cut -d'"' -f2)"; done;;
    config)     ensure_config; show_config;;
    down)       cmd_down "$@";;
    help|-h|--help) usage;;
    *) usage; exit 1;;
  esac
}
main "$@"
