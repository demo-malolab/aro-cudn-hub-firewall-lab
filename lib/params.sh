# shellcheck shell=bash
# Parameter catalog. Defaults reproduce the reference lab (3 CUDNs x 2 VMs, on-prem sim, internet demo).
#
# P NAME  "default (may contain \$(...), evaluated at prompt time)"  "Question"  FLAGS  "WHEN (shell test)"  VALIDATOR
#   FLAGS: s = secret (masked as *****), a = advanced (only asked with --advanced), - = none
#   WHEN : only ask/use when this evaluates true ("" = always)
#   VALIDATOR: function name + args, called with the value appended ("" = none)

PARAMS=()
P() { PARAMS+=("$1"); eval "P_DEF_$1=\$2; P_Q_$1=\$3; P_F_$1=\$4; P_W_$1=\${5:-}; P_V_$1=\${6:-}"; }

# --- Azure ---
P SUBSCRIPTION_ID   '$(az account show --query id -o tsv 2>/dev/null)'  "Azure subscription ID"                         - "" v_nonempty
P LOCATION          'eastus'                    "Azure region (needs ~50 vCPU DSv3+DSv5 quota)"                      - "" v_nonempty
P RESOURCE_GROUP    'aro-fwlab-rg'              "Resource group (existing, e.g. an RHDP 'openenv-xxxxx' group, or new)" - "" v_nonempty
P CLUSTER           'aro-fwlab'                 "ARO cluster name"                                                   - "" v_name
P ARO_VERSION       '$(latest_aro_version)'     "ARO install version (latest offered in region; upgraded later if < TARGET_MINOR)" - "" v_nonempty
P TARGET_MINOR      '4.22'                      "Minimum OpenShift minor required (BGP Cloud Connector needs 4.22+)"  a "" v_nonempty
P MASTER_VM_SIZE    'Standard_D8s_v3'           "Control-plane VM size"                                              a "" v_nonempty
P WORKER_VM_SIZE    'Standard_D8s_v5'           "Worker VM size (must support nested virtualization)"                a "" v_nonempty
P WORKER_COUNT      '3'                         "Number of workers (3-6)"                                            a "" "v_range 3 6"
P PULL_SECRET_FILE  '$(ls -t "$HOME"/Downloads/pull-secret*.txt 2>/dev/null | head -1)' "Path to Red Hat pull secret (console.redhat.com/openshift/install/pull-secret)" - "" v_pullsecret
P SP_MODE           'create'                    "Cluster service principal: 'create' a new one, or use an 'existing' one (RHDP often provides one)" - "" "v_enum create existing"
P SP_CLIENT_ID      ''                          "Existing service principal client (app) ID"                         - 'test "${SP_MODE:-}" = existing' v_nonempty
P SP_CLIENT_SECRET  ''                          "Existing service principal client secret"                           s 'test "${SP_MODE:-}" = existing' v_nonempty

# --- Access ---
P SSH_KEY           '$LAB_ROOT/.ssh/lab_ed25519' "SSH private key path (generated if neither it nor the public key exists; may be absent if the key lives in ssh-agent)" - "" v_nonempty
P SSH_PUBLIC_KEY    '${SSH_KEY}.pub'            "SSH public key installed on jump/firewall/on-prem/CUDN VMs"          - "" v_pubkey
P ADMIN_SOURCE_IP   '$(curl -s -4 -m5 https://ifconfig.me 2>/dev/null)' "Your public IP allowed to SSH to the jump VM" - "" v_ipv4
P SOCKS_PORT        '10800'                     "Local SOCKS port for the tunnel to the private cluster"             a "" "v_range 1025 65535"

# --- Addressing (advanced) ---
P VNET_CIDR         '10.0.0.0/20'    "ARO VNet CIDR"                              a "" v_cidr
P MASTER_CIDR       '10.0.0.0/23'    "Control-plane subnet"                       a "" v_cidr
P WORKER_CIDR       '10.0.2.0/23'    "Worker subnet"                              a "" v_cidr
P RS_SUBNET_CIDR    '10.0.4.64/26'   "RouteServerSubnet (/26 or larger)"          a "" v_cidr
P JUMP_SUBNET_CIDR  '10.0.5.0/24'    "Jump/tester subnet"                         a "" v_cidr
P HUB_CIDR          '10.10.0.0/24'   "hub-vnet CIDR"                              a "" v_cidr
P FW_SUBNET_CIDR    '10.10.0.0/27'   "Firewall subnet"                            a "" v_cidr
P FW_IP             '10.10.0.4'      "Firewall private IP"                        a "" v_ipv4
P LOCAL_ASN         '65001'          "Cluster BGP ASN (not 65515)"                a "" "v_range 64512 65534"

# --- CUDNs and VMs ---
P NUM_CUDNS         '3'              "Number of CUDNs (2-5)"                       - "" "v_range 2 5"
P CUDN_BASE         '10.201'         "First CUDN /16 (cudnN = base+N-1, e.g. 10.201 -> 10.201.0.0/16, 10.202.0.0/16 ...)" a "" v_base
P VMS_PER_CUDN      '2'              "VMs per CUDN (1-3; 2+ enables the intra-CUDN L2 test)" - "" "v_range 1 3"
P ROUTER_NODES      'all'            "BGP router workers: 'all' or a number (VMs only run on router nodes)" - "" v_routers

# --- Optional features ---
P ENABLE_ONPREM     'yes'            "Build the simulated on-prem VNet behind the firewall (ingress/egress demo)" - "" v_yesno
P ONPREM_CIDR       '192.168.100.0/24' "Simulated on-prem CIDR"                    a 'yes_ "${ENABLE_ONPREM:-}"' v_cidr
P ONPREM_IP         '192.168.100.4'  "Simulated on-prem VM IP"                    a 'yes_ "${ENABLE_ONPREM:-}"' v_ipv4
P ENABLE_INTERNET   'yes'            "Steer internet test prefixes through the firewall with SNAT"  - "" v_yesno
P INET_TEST_PREFIXES '8.8.8.8/32 1.1.1.1/32' "Internet prefixes routed via the firewall" a 'yes_ "${ENABLE_INTERNET:-}"' v_nonempty
P ENABLE_LOOSE_ISOLATION 'yes'       "Enable advertised-udn-isolation-mode=loose (UNSUPPORTED without a Red Hat support exception; required for cross-CUDN via firewall)" - "" v_yesno

# --- Firewall default policy ---
P FW_DEFAULT_ALLOW  'cudn1>cudn2 cudn2>cudn1 onprem>cudn1 cudn1>onprem onprem>cudn2 cudn2>onprem' "Default allowed flows (src>dst, zone names cudnN/onprem)" a "" v_nonempty
P FW_DEFAULT_INTERNET 'cudn1'        "CUDNs allowed to the internet by default (space separated, may be empty)" a "" ""

# Fixed resource names (not prompted; override in lab.env if needed)
: "${VNET_NAME:=aro-vnet}" "${MASTER_SUBNET:=master}" "${WORKER_SUBNET:=worker}" "${JUMP_SUBNET:=tester}"
: "${MASTER_RT:=rt-master}" "${WORKER_RT:=rt-worker}" "${NATGW:=natgw-aro}" "${HUB_VNET:=hub-vnet}" "${FW_SUBNET:=fw}"
: "${FW_VM:=hub-fw}" "${HUB_NATGW:=natgw-hub}" "${ROUTE_SERVER_NAME:=rs-aro}" "${JUMP_VM:=jump}"
: "${ONPREM_VNET:=onprem-vnet}" "${ONPREM_SUBNET:=servers}" "${ONPREM_VM:=onprem-vm}" "${ONPREM_RT:=rt-onprem}"
: "${ROUTER_LABEL_KEY:=bgp_router}" "${RHEL_IMAGE:=RedHat:RHEL:9-lvm-gen2:latest}"
: "${VM_IMAGE:=quay.io/containerdisks/fedora@sha256:1571d49ee43106e9c7cc4e9f487f6f885ee7c156dc5834fad87ad1e38768b778}"

# ---------- validators ----------
v_nonempty() { [ -n "$1" ]; }
v_name()     { printf '%s' "$1" | grep -qE '^[a-z][a-z0-9-]{2,29}$'; }
v_range()    { printf '%s' "$3" | grep -qE '^[0-9]+$' && [ "$3" -ge "$1" ] && [ "$3" -le "$2" ]; }
v_enum()     { local v=${!#} i; for ((i=1; i<$#; i++)); do [ "${!i}" = "$v" ] && return 0; done; return 1; }
v_yesno()    { case "$1" in yes|no) return 0;; *) return 1;; esac; }
v_ipv4()     { printf '%s' "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
v_cidr()     { printf '%s' "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'; }
v_base()     { printf '%s' "$1" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}$'; }
v_routers()  { [ "$1" = all ] || printf '%s' "$1" | grep -qE '^[1-9][0-9]*$'; }
# valid public key file, or the default path of a key that preflight will generate
v_pubkey() {
  if [ -f "$1" ]; then ssh-keygen -l -f "$1" >/dev/null 2>&1; return; fi
  [ "$1" = "${SSH_KEY}.pub" ] && [ ! -f "$SSH_KEY" ]
}
v_pullsecret() { [ -f "$1" ] && jq -e '.auths["registry.redhat.io"]' "$1" >/dev/null 2>&1; }

latest_aro_version() {
  az aro get-versions -l "${LOCATION:-eastus}" -o tsv 2>/dev/null | sort -t. -k1,1n -k2,2n -k3,3n | tail -1
}

# ---------- prompting ----------
# configure [--reconfigure] [--advanced]   (LAB_NONINTERACTIVE=1 -> defaults, fail on missing)
configure() {
  local reconf=0 adv=0 a
  for a in "$@"; do case $a in --reconfigure) reconf=1;; --advanced) adv=1;; esac; done
  [ -f "$LAB_ENV_FILE" ] && { set -a; . "$LAB_ENV_FILE"; set +a; }
  hdr "Lab configuration  (Enter = keep the value in [brackets])"
  local name def q f w v cur shown input
  for name in "${PARAMS[@]}"; do
    eval "def=\$P_DEF_$name; q=\$P_Q_$name; f=\$P_F_$name; w=\$P_W_$name; v=\$P_V_$name"
    if [ -n "$w" ] && ! eval "$w" 2>/dev/null; then continue; fi
    cur=${!name:-}
    if [ -n "$cur" ] && [ $reconf = 0 ]; then continue; fi
    [ -z "$cur" ] && cur=$(eval "printf '%s' \"$def\"" 2>/dev/null)
    if [ "$f" = a ] && [ $adv = 0 ] && [ $reconf = 0 ] && [ -n "$cur" ]; then printf -v "$name" '%s' "$cur"; export "${name?}"; continue; fi
    if [ "${LAB_NONINTERACTIVE:-0}" = 1 ]; then
      [ -n "$v" ] && ! $v "$cur" && die "Missing/invalid $name (non-interactive). $q"
      printf -v "$name" '%s' "$cur"; export "${name?}"; continue
    fi
    while :; do
      if [ "$f" = s ]; then shown=$([ -n "$cur" ] && echo '*****'); else shown=$cur; fi
      printf '%s%s%s\n  %s [%s]: ' "$C_B" "$q" "$C_N" "$name" "$shown"
      if [ "$f" = s ]; then IFS= read -rs input; echo; else IFS= read -r input; fi
      [ -z "$input" ] && input=$cur
      if [ -z "$v" ] || $v "$input"; then break; fi
      warn "Invalid value for $name: '$( [ "$f" = s ] && echo '*****' || echo "$input")'"
    done
    printf -v "$name" '%s' "$input"; export "${name?}"
  done
  save_env
  derive_vars
}
save_env() {
  local name
  ( umask 077
    { echo "# Generated by lab.sh configure on $(date). Contains secrets: keep out of git (.gitignore covers it)."
      for name in "${PARAMS[@]}"; do [ -n "${!name:-}" ] && printf '%s=%q\n' "$name" "${!name}"; done
    } > "$LAB_ENV_FILE" )
  ok "Saved configuration to $LAB_ENV_FILE (mode 600)"
}
show_config() {
  local name f
  for name in "${PARAMS[@]}"; do
    eval "f=\$P_F_$name"
    if [ "$f" = s ] && [ -n "${!name:-}" ]; then printf '  %-24s %s\n' "$name" '*****'; else printf '  %-24s %s\n' "$name" "${!name:-}"; fi
  done
}
