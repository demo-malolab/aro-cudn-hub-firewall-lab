# shellcheck shell=bash
# Preflight: tools, login, permissions, providers, quota, versions, pull secret, SSH key, CIDR sanity.
STEP_DESC="Preflight checks (tools, permissions, quota, inputs)"
STEP_ALWAYS=1

step_run() {
  local fail=0 t
  for t in az jq oc ssh ssh-keygen nc curl python3 base64 tar; do
    command -v "$t" >/dev/null || { warn "Missing tool: $t"; fail=1; }
  done
  [ $fail = 0 ] || die "Install the missing tools above (oc: https://mirror.openshift.com/pub/openshift-v4/clients/ocp/)"
  ok "Local tools present"

  azq account show >/dev/null || die "Not logged in: run 'az login'"
  azq account set -s "$SUBSCRIPTION_ID" || die "Cannot select subscription $SUBSCRIPTION_ID"
  ok "Azure subscription: $(azq account show --query name -o tsv) ($SUBSCRIPTION_ID)"

  # Permissions: role assignments are required (az aro create assigns Network Contributor; Route Server RBAC).
  local me scope_rg roles
  me=$(azq ad signed-in-user show --query id -o tsv)
  scope_rg="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RESOURCE_GROUP"
  if [ -n "$me" ]; then
    roles=$(azq role assignment list --assignee "$me" --all --include-inherited \
      --query "[?scope=='/subscriptions/$SUBSCRIPTION_ID' || scope=='$scope_rg'].roleDefinitionName" -o tsv | sort -u | tr '\n' ',')
    info "Your roles (subscription/RG): ${roles:-none found}"
    case ",$roles" in
      *",Owner,"*|*"User Access Administrator"*) ok "Can create role assignments";;
      *) warn "You need Owner (or Contributor + User Access Administrator) on the subscription or on $RESOURCE_GROUP. ARO creation will fail without it.";;
    esac
    if ! azq group show -n "$RESOURCE_GROUP" >/dev/null; then
      case ",$roles" in *",Owner,"*|*",Contributor,"*) :;; *) warn "Resource group $RESOURCE_GROUP does not exist and you may not be able to create it at subscription scope.";; esac
    fi
  else
    warn "Signed in as a service principal or guest; skipping role inspection"
  fi

  local p st
  for p in Microsoft.RedHatOpenShift Microsoft.Compute Microsoft.Network Microsoft.Storage Microsoft.Authorization; do
    st=$(azq provider show -n "$p" --query registrationState -o tsv)
    if [ "$st" != Registered ]; then info "Registering provider $p"; azq provider register -n "$p" --wait >/dev/null || die "Cannot register $p"; fi
  done
  ok "Resource providers registered"

  # Quota (vCPU)
  local need_m need_w need_small usage lim cur
  need_m=$(( 3 * $(vcpu_of "$MASTER_VM_SIZE") ))
  need_w=$(( WORKER_COUNT * $(vcpu_of "$WORKER_VM_SIZE") ))
  need_small=$(( 2 * 2 ))
  usage=$(azq vm list-usage -l "$LOCATION" -o json)
  check_quota() { # family-name-substring needed
    lim=$(printf '%s' "$usage" | jq -r --arg f "$1" '[.[] | select(.name.value==$f)][0].limit // 0')
    cur=$(printf '%s' "$usage" | jq -r --arg f "$1" '[.[] | select(.name.value==$f)][0].currentValue // 0')
    if [ $(( lim - cur )) -lt "$2" ]; then warn "Quota $1: need $2 vCPU, available $(( lim - cur )) (limit $lim)"; return 1; fi
    ok "Quota $1: need $2, available $(( lim - cur ))"
  }
  fam() { case "$1" in *D*ds_v5) echo standardDDSv5Family;; *D*s_v5) echo standardDSv5Family;; *D*s_v3) echo standardDSv3Family;; *) echo "";; esac; }
  fail=0
  if [ "$(fam "$MASTER_VM_SIZE")" = "$(fam "$WORKER_VM_SIZE")" ]; then
    check_quota "$(fam "$MASTER_VM_SIZE")" $(( need_m + need_w )) || fail=1
  else
    [ -n "$(fam "$MASTER_VM_SIZE")" ] && { check_quota "$(fam "$MASTER_VM_SIZE")" "$need_m" || fail=1; }
    [ -n "$(fam "$WORKER_VM_SIZE")" ] && { check_quota "$(fam "$WORKER_VM_SIZE")" $(( need_w + need_small )) || fail=1; }
  fi
  check_quota cores $(( need_m + need_w + need_small + 2 )) || fail=1
  [ $fail = 0 ] || die "Insufficient quota in $LOCATION. Pick another region or request a quota increase."

  azq aro get-versions -l "$LOCATION" -o tsv | grep -qx "$ARO_VERSION" \
    || die "ARO version $ARO_VERSION not offered in $LOCATION. Offered: $(azq aro get-versions -l "$LOCATION" -o tsv | tr '\n' ' ')"
  ok "ARO $ARO_VERSION available in $LOCATION"

  v_pullsecret "$PULL_SECRET_FILE" || die "Pull secret $PULL_SECRET_FILE missing or has no registry.redhat.io entry"
  ok "Pull secret valid (registries: $(jq -r '.auths|keys|join(", ")' "$PULL_SECRET_FILE"))"

  if [ ! -f "$SSH_KEY" ] && [ ! -f "$SSH_PUB" ]; then
    [ "$SSH_PUB" = "${SSH_KEY}.pub" ] || die "SSH_PUBLIC_KEY $SSH_PUB does not exist"
    mkdir -p "$(dirname "$SSH_KEY")"; chmod 700 "$(dirname "$SSH_KEY")"
    ssh-keygen -q -t ed25519 -N '' -C "aro-cudn-hub-firewall-lab" -f "$SSH_KEY" || die "ssh-keygen failed"
    ok "Generated lab SSH key $SSH_KEY"
  fi
  derive_vars
  ssh-keygen -l -f "$SSH_PUB" >/dev/null 2>&1 || die "SSH_PUBLIC_KEY $SSH_PUB is not a valid public key"
  if [ -f "$SSH_KEY" ]; then
    local derived; derived=$(ssh-keygen -y -P '' -f "$SSH_KEY" 2>/dev/null | awk '{print $2}')
    if [ -z "$derived" ]; then
      warn "Cannot read $SSH_KEY without its passphrase; make sure it matches $SSH_PUB (ssh-agent recommended)"
    elif [ "$derived" != "$(awk '{print $2}' "$SSH_PUB")" ]; then
      die "SSH_KEY ($SSH_KEY) and SSH_PUBLIC_KEY ($SSH_PUB) are not a key pair: VMs would get one key while SSH uses the other"
    fi
    ok "SSH key: $SSH_KEY  (public: $SSH_PUB)"
  else
    ssh-add -L 2>/dev/null | grep -qF "$(awk '{print $2}' "$SSH_PUB")" \
      || die "No private key file at $SSH_KEY and ssh-agent does not hold the key for $SSH_PUB (run ssh-add, or unlock your token)"
    ok "SSH key: public $SSH_PUB, private key from ssh-agent"
  fi
  mkdir -p "$LAB_ROOT/.ssh"

  # CIDR sanity: CUDNs must not overlap the VNets / on-prem
  local e c
  for e in $CUDN_LIST; do c=${e#*:}
    for t in "$VNET_CIDR" "$HUB_CIDR" "$( yes_ "$ENABLE_ONPREM" && echo "$ONPREM_CIDR")"; do
      [ -n "$t" ] && cidr_overlap "$c" "$t" && die "CUDN $c overlaps $t"
    done
  done
  ok "CUDNs: $CUDN_LIST"
  if yes_ "$ENABLE_LOOSE_ISOLATION"; then
    warn "ENABLE_LOOSE_ISOLATION=yes sets advertised-udn-isolation-mode=loose: UNSUPPORTED without a Red Hat support exception (lab use only)."
  fi
  if [ "$ROUTER_NODES" != all ] && [ "$ROUTER_NODES" -gt "$WORKER_COUNT" ]; then die "ROUTER_NODES ($ROUTER_NODES) > WORKER_COUNT ($WORKER_COUNT)"; fi
}
step_verify() { return 0; }

vcpu_of() { printf '%s' "$1" | sed -E 's/^Standard_[A-Z]+([0-9]+).*/\1/'; }
ip2int() { local IFS=.; set -- $1; echo $(( ($1<<24) + ($2<<16) + ($3<<8) + $4 )); }
cidr_overlap() { # a b -> 0 if overlap
  local a=${1%/*} al=${1#*/} b=${2%/*} bl=${2#*/} m ai bi
  m=$(( al < bl ? al : bl )); ai=$(ip2int "$a"); bi=$(ip2int "$b")
  [ $(( ai >> (32 - m) )) -eq $(( bi >> (32 - m) )) ]
}
