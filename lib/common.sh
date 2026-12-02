# shellcheck shell=bash
# Common helpers: logging, waiters, state, safe az/oc/ssh wrappers.
# Bash 3.2 compatible (macOS default bash): no associative arrays, no `timeout`, no `sed -i`.

LAB_ROOT="${LAB_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LAB_ENV_FILE="${LAB_ENV_FILE:-$LAB_ROOT/lab.env}"
STATE_DIR="$LAB_ROOT/.state"
LOG_DIR="$LAB_ROOT/.logs"
mkdir -p "$STATE_DIR" "$LOG_DIR"

# ---------- output ----------
if [ -t 1 ]; then C_B=$'\e[1m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_C=$'\e[36m'; C_N=$'\e[0m'
else C_B=""; C_G=""; C_Y=""; C_R=""; C_C=""; C_N=""; fi
ts()    { date '+%H:%M:%S'; }
log()   { printf '%s %s\n' "$(ts)" "$*"; }
info()  { printf '%s %s▸%s %s\n' "$(ts)" "$C_C" "$C_N" "$*"; }
ok()    { printf '%s %s✔%s %s\n' "$(ts)" "$C_G" "$C_N" "$*"; }
warn()  { printf '%s %s⚠%s %s\n' "$(ts)" "$C_Y" "$C_N" "$*" >&2; }
die()   { printf '%s %s✖ %s%s\n' "$(ts)" "$C_R" "$*" "$C_N" >&2; exit 1; }
hdr()   { printf '\n%s━━━ %s ━━━%s\n' "$C_B" "$*" "$C_N"; }

# ---------- waiters ----------
# wait_until <timeout-seconds> <interval-seconds> <description> <command...>
wait_until() {
  local t=$1 i=$2 d=$3; shift 3
  local start=$SECONDS
  info "Waiting (max $((t/60))m): $d"
  until "$@" >/dev/null 2>&1; do
    if [ $((SECONDS - start)) -ge "$t" ]; then warn "Timed out after $((t/60))m: $d"; return 1; fi
    sleep "$i"
  done
  ok "$d ($(( (SECONDS - start) ))s)"
}
# retry <attempts> <sleep> <command...>
retry() {
  local n=$1 s=$2 a=1; shift 2
  until "$@"; do
    [ $a -ge "$n" ] && return 1
    warn "Attempt $a/$n failed: $* — retrying in ${s}s"; a=$((a+1)); sleep "$s"
  done
}

# ---------- step state ----------
step_done()  { [ -f "$STATE_DIR/$1.done" ]; }
mark_done()  { date > "$STATE_DIR/$1.done"; }
clear_done() { rm -f "$STATE_DIR/$1.done"; }

# ---------- config ----------
load_env() { [ -f "$LAB_ENV_FILE" ] && { set -a; . "$LAB_ENV_FILE"; set +a; }; derive_vars; }
derive_vars() {
  : "${NUM_CUDNS:=2}" "${VMS_PER_CUDN:=1}" "${CUDN_BASE:=10.201}"
  CUDN_LIST=""; local i=1 o2
  o2=${CUDN_BASE#*.}
  while [ $i -le "$NUM_CUDNS" ]; do
    CUDN_LIST="$CUDN_LIST cudn$i:${CUDN_BASE%%.*}.$((o2 + i - 1)).0.0/16"; i=$((i+1))
  done
  CUDN_LIST=${CUDN_LIST# }
  SSH_PUB="${SSH_PUBLIC_KEY:-${SSH_KEY}.pub}"
  # Identity used by ssh: the private key file if present, otherwise the public key (ssh then asks ssh-agent for it)
  if [ -f "$SSH_KEY" ]; then SSH_IDENT="$SSH_KEY"; else SSH_IDENT="$SSH_PUB"; fi
  KUBECONFIG_LAB="$LAB_ROOT/.kube/config"
  export CUDN_LIST SSH_PUB SSH_IDENT KUBECONFIG_LAB
}
cudn_names() { local e; for e in $CUDN_LIST; do printf '%s ' "${e%%:*}"; done; }
cudn_cidr()  { local e; for e in $CUDN_LIST; do [ "${e%%:*}" = "$1" ] && { echo "${e#*:}"; return; }; done; }
yes_() { case "$1" in y|Y|yes|YES|true|1) return 0;; *) return 1;; esac; }

# ---------- az (never through the SOCKS proxy) ----------
azq() { env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY PYTHONWARNINGS=ignore az "$@" 2>/dev/null; }
azv() { env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY PYTHONWARNINGS=ignore az "$@" 2> >(grep -v -iE 'SyntaxWarning|excludedActions|deploymentstacks|preview and under development|altered by the following extension' >&2); }

# ---------- jump / tunnel ----------
SSH_OPTS=(-o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$LAB_ROOT/.ssh/known_hosts" -o ConnectTimeout=15 -o LogLevel=ERROR -o ServerAliveInterval=30)
VM_SSH_OPTS=(-o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR)
jump_ip() {
  if [ -z "${JUMP_PUBLIC_IP:-}" ]; then
    JUMP_PUBLIC_IP=$(azq network public-ip show -g "$RESOURCE_GROUP" -n "$JUMP_VM-pip" --query ipAddress -o tsv)
  fi
  echo "$JUMP_PUBLIC_IP"
}
jssh() { ssh -n -i "$SSH_IDENT" "${SSH_OPTS[@]}" "azureuser@$(jump_ip)" "$@"; }   # non-interactive
# vmssh <cudn-vm-ip> <command>  (CUDN VMs are reached over BGP routes via the jump)
vmssh() { local ip=$1; shift; ssh -n -i "$SSH_IDENT" "${VM_SSH_OPTS[@]}" -o "ProxyCommand=ssh -i $SSH_IDENT ${SSH_OPTS[*]} -W %h:%p azureuser@$(jump_ip)" "cloud-user@$ip" "$@"; }
tunnel_up() { nc -z 127.0.0.1 "$SOCKS_PORT" >/dev/null 2>&1; }
ensure_tunnel() {
  tunnel_up && return 0
  ssh -i "$SSH_IDENT" "${SSH_OPTS[@]}" -o ExitOnForwardFailure=yes -f -N -D "127.0.0.1:$SOCKS_PORT" "azureuser@$(jump_ip)" \
    || { warn "Could not open SOCKS tunnel on port $SOCKS_PORT"; return 1; }
  sleep 1; tunnel_up
}
tunnel_down() { pkill -f -- "-D 127.0.0.1:$SOCKS_PORT" 2>/dev/null || true; }

# ---------- oc (always the lab kubeconfig + tunnel; refuses any other cluster) ----------
ocx() {
  HTTPS_PROXY="socks5://127.0.0.1:$SOCKS_PORT" KUBECONFIG="$KUBECONFIG_LAB" oc "$@"
}
virtctlx() { HTTPS_PROXY="socks5://127.0.0.1:$SOCKS_PORT" KUBECONFIG="$KUBECONFIG_LAB" "$LAB_ROOT/.bin/virtctl" "$@"; }
aro_guard() {
  case "$(ocx whoami --show-server 2>/dev/null)" in
    *aroapp.io*|*"${ARO_DOMAIN:-__none__}"*) return 0;;
    *) return 1;;
  esac
}
oc_login() {
  ensure_tunnel || return 1
  mkdir -p "$(dirname "$KUBECONFIG_LAB")"
  local api pass
  api=$(azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" --query apiserverProfile.url -o tsv)
  pass=$(azq aro list-credentials -g "$RESOURCE_GROUP" -n "$CLUSTER" --query kubeadminPassword -o tsv)
  [ -n "$api" ] && [ -n "$pass" ] || return 1
  ocx login "$api" -u kubeadmin -p "$pass" --insecure-skip-tls-verify=true >/dev/null 2>&1 && aro_guard
}
# Keep a working session (tunnel may drop during long waits; tokens expire)
oc_ready() { ensure_tunnel && { aro_guard || oc_login; }; }

# ---------- hub firewall / other VMs via az run-command ----------
# runcmd <vm-name> <script-string>  -> prints stdout only
runcmd() {
  azq vm run-command invoke -g "$RESOURCE_GROUP" -n "$1" --command-id RunShellScript --scripts "$2" \
    --query 'value[0].message' -o tsv | sed -n '/^\[stdout\]/,/^\[stderr\]/p' | sed '1d;$d'
}

# ---------- node helpers ----------
router_nodes() { ocx get nodes -l "$ROUTER_LABEL_KEY=true" -o name 2>/dev/null | cut -d/ -f2; }
node_exec() { ocx debug "node/$1" -q -- chroot /host bash -c "$2" </dev/null 2>/dev/null; }

# ---------- shared Azure state helpers ----------
rs_state()  { azq network routeserver show -g "$RESOURCE_GROUP" -n "$ROUTE_SERVER_NAME" --query provisioningState -o tsv; }
aro_state() { azq aro show -g "$RESOURCE_GROUP" -n "$CLUSTER" --query provisioningState -o tsv; }
sp_client_id()     { if [ "$SP_MODE" = existing ]; then echo "$SP_CLIENT_ID"; else jq -r .appId "$STATE_DIR/sp.json" 2>/dev/null; fi; }
sp_client_secret() { if [ "$SP_MODE" = existing ]; then echo "$SP_CLIENT_SECRET"; else jq -r .password "$STATE_DIR/sp.json" 2>/dev/null; fi; }
sp_visible()       { azq ad sp show --id "$(sp_client_id)" --query id -o tsv | grep -q .; }
