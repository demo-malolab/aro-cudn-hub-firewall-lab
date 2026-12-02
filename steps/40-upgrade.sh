# shellcheck shell=bash
# Upgrade to the latest recommended TARGET_MINOR (4.22) release if the install version is older.
STEP_DESC="Upgrade to TARGET_MINOR (4.22) if needed ~60-90 min"

cur_ver() { ocx get clusterversion version -o jsonpath='{.status.desired.version}'; }
ver_minor_ge() { # ver minor -> 0 if ver's x.y >= minor
  local a b; a=$(echo "$1" | cut -d. -f1,2); b=$2
  [ "$(printf '%s\n%s\n' "$a" "$b" | sort -t. -k1,1n -k2,2n | head -1)" = "$b" ]
}
upgrade_settled() {
  oc_ready || return 1
  [ "$(ocx get clusterversion version -o jsonpath='{.status.history[0].state}')" = Completed ] || return 1
  ver_minor_ge "$(cur_ver)" "$TARGET_MINOR" || return 1
  [ -z "$(ocx get co --no-headers | awk '$3!="True" || $4!="False" || $5!="False"')" ] || return 1
  [ -z "$(ocx get mcp --no-headers | awk '$3!="True" || $4!="False"')" ]
}

step_run() {
  oc_ready || die "No cluster access"
  if ver_minor_ge "$(cur_ver)" "$TARGET_MINOR"; then ok "Cluster already on $(cur_ver)"; return 0; fi
  if [ "$(ocx get clusterversion version -o jsonpath='{.status.history[0].state}')" = Partial ]; then
    info "Upgrade already in progress to $(cur_ver)"
  else
    info "Switching channel to stable-$TARGET_MINOR"
    ocx adm upgrade channel "stable-$TARGET_MINOR" >/dev/null
    # Known admin-ack gate for 4.21 -> 4.22 (boot image management). Review the linked docs for production.
    ocx -n openshift-config patch configmap admin-acks --type=merge \
      --patch '{"data":{"ack-4.21-boot-image-opt-out-in-4.22":"true"}}' >/dev/null 2>&1 || true
    local target=""
    pick_target() {
      target=$(ocx get clusterversion version -o json | jq -r --arg m "$TARGET_MINOR." \
        '[.status.availableUpdates[]?.version | select(startswith($m))] | sort_by(split(".")|map(tonumber)) | last // empty')
      [ -n "$target" ]
    }
    wait_until 900 30 "a recommended $TARGET_MINOR.z update appears in the graph" pick_target \
      || die "No recommended $TARGET_MINOR update from $(cur_ver). Check 'oc adm upgrade' (may need an intermediate z-stream)."
    info "Upgrading $(cur_ver) -> $target"
    ocx adm upgrade --to="$target" >/dev/null || die "oc adm upgrade --to=$target failed"
  fi
  wait_until 9000 60 "upgrade completed and operators/MCPs settled" upgrade_settled || die "Upgrade did not settle in 150 min (check 'oc get clusterversion,co,mcp')"
}
step_verify() { upgrade_settled && ok "OpenShift $(cur_ver), all operators and MCPs settled"; }
