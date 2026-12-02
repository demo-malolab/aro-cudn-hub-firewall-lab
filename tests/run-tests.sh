# shellcheck shell=bash
# End-to-end tests. Each check compares the observed result with the configured policy and prints PASS/FAIL.
# Resets the firewall to the default policy first.

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); printf '  %sPASS%s %s\n' "$C_G" "$C_N" "$*"; }
fail() { FAIL=$((FAIL+1)); printf '  %sFAIL%s %s\n' "$C_R" "$C_N" "$*"; }
check() { # desc expected(ALLOW|BLOCK) observed(ALLOW|BLOCK)
  if [ "$2" = "$3" ]; then pass "$1: $3"; else fail "$1: expected $2, got $3"; fi
}
in_list() { case " $2 " in *" $1 "*) return 0;; *) return 1;; esac; }
vm_ip_of() { ocx get vmi "$1-vm$2" -n "$1-vms" -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null; }
curl_from_vm() { # src-ip url expect-body -> ALLOW|BLOCK
  local out; out=$(vmssh "$1" "curl -sk -m5 $2 || true" 2>/dev/null)
  if [ -n "$3" ]; then [ "$out" = "$3" ] && echo ALLOW || echo BLOCK; else [ -n "$out" ] && echo ALLOW || echo BLOCK; fi
}
inet_from_vm() { # src-ip ip -> ALLOW if any HTTP status (not 000)
  local code; code=$(vmssh "$1" "curl -sk -m6 -o /dev/null -w '%{http_code}' https://$2/ || true" 2>/dev/null)
  case "$code" in ""|000) echo BLOCK;; *) echo ALLOW;; esac
}
fw_counters() { runcmd "$FW_VM" "nft list chain inet fwlab forward | grep -oE 'counter packets [0-9]+' | awk '{s=s\" \"\$3} END{print s}'"; }

run_tests() {
  oc_ready || die "No cluster access"
  local names; names=$(cudn_names)
  hdr "Reset firewall to default policy"
  runcmd "$FW_VM" '/usr/local/bin/fwctl reset' | sed 's/\x1b\[[0-9;]*m//g' | sed 's/^/  /'

  hdr "1. BGP"
  local exp got
  exp=$(( $(router_nodes | wc -l) * 2 )); got=$(ocx get bgpsessionstate -n openshift-frr-k8s --no-headers 2>/dev/null | grep -c Established)
  [ "$got" -ge "$exp" ] && pass "BGP sessions Established: $got/$exp" || fail "BGP sessions Established: $got/$exp"

  hdr "2. Azure (jump VM) <-> CUDN VMs: direct over BGP, source IP preserved"
  local c i ip jpriv
  jpriv=$(azq vm list-ip-addresses -g "$RESOURCE_GROUP" -n "$JUMP_VM" --query '[0].virtualMachine.network.privateIpAddresses[0]' -o tsv)
  for c in $names; do i=1; while [ $i -le "$VMS_PER_CUDN" ]; do
    ip=$(vm_ip_of "$c" $i)
    [ "$(jssh "curl -s -m4 http://$ip:8080/")" = "$c-vm$i" ] && pass "jump -> $c-vm$i ($ip)" || fail "jump -> $c-vm$i ($ip)"
    i=$((i+1)); done; done
  jssh 'sudo firewall-cmd -q --add-port=8081/tcp 2>/dev/null; systemctl is-active -q lab-probe || sudo systemd-run -q --unit=lab-probe --collect --working-directory=/tmp /usr/bin/python3 -m http.server 8081; sleep 1'
  for c in $names; do vmssh "$(vm_ip_of "$c" 1)" "curl -s -m4 -o /dev/null http://$jpriv:8081/from-$c" >/dev/null 2>&1; done
  local seen; seen=$(jssh 'sudo journalctl -u lab-probe --no-pager | grep -oE "[0-9.]+ - - .*GET /from-[a-z0-9]+"; sudo systemctl stop lab-probe; sudo firewall-cmd -q --remove-port=8081/tcp 2>/dev/null')
  for c in $names; do
    ip=$(vm_ip_of "$c" 1)
    printf '%s' "$seen" | grep -q "^$ip .*/from-$c\$" && pass "$c-vm1 -> jump arrives with source $ip (no SNAT)" || fail "$c-vm1 -> jump: source $ip not seen"
  done

  hdr "3. Cross-CUDN via firewall (vm1 -> vm1)"
  local a b e
  for a in $names; do for b in $names; do [ "$a" = "$b" ] && continue
    if yes_ "$ENABLE_LOOSE_ISOLATION" && in_list "$a>$b" "$FW_DEFAULT_ALLOW"; then e=ALLOW; else e=BLOCK; fi
    check "$a -> $b" "$e" "$(curl_from_vm "$(vm_ip_of "$a" 1)" "http://$(vm_ip_of "$b" 1):8080/" "$b-vm1")"
  done; done
  yes_ "$ENABLE_LOOSE_ISOLATION" || info "(strict isolation: all cross-CUDN expected BLOCK inside the cluster)"

  if [ "$VMS_PER_CUDN" -ge 2 ]; then
    hdr "4. Intra-CUDN L2 (vm1 -> vm2): stays in the cluster, firewall untouched"
    local before after ttl
    before=$(fw_counters)
    for c in $names; do
      check "$c-vm1 -> $c-vm2 HTTP" ALLOW "$(curl_from_vm "$(vm_ip_of "$c" 1)" "http://$(vm_ip_of "$c" 2):8080/" "$c-vm2")"
      ttl=$(vmssh "$(vm_ip_of "$c" 1)" "ping -c2 -W2 $(vm_ip_of "$c" 2) | grep -oE 'ttl=[0-9]+' | head -1")
      [ "$ttl" = "ttl=64" ] && pass "$c-vm1 -> $c-vm2 $ttl (no routed hop)" || fail "$c-vm1 -> $c-vm2 TTL '$ttl' (expected ttl=64)"
    done
    after=$(fw_counters)
    [ "$before" = "$after" ] && pass "firewall counters unchanged ($after)" || fail "firewall counters changed ($before -> $after)"
  fi

  if yes_ "$ENABLE_ONPREM"; then
    hdr "5. On-prem <-> CUDN via firewall (INGRESS / EGRESS, no NAT)"
    local res
    for c in $names; do
      in_list "onprem>$c" "$FW_DEFAULT_ALLOW" && e=ALLOW || e=BLOCK
      res=$(runcmd "$ONPREM_VM" "curl -s -m5 http://$(vm_ip_of "$c" 1):8080/ || true")
      [ "$res" = "$c-vm1" ] && res=ALLOW || res=BLOCK
      check "onprem -> $c (INGRESS)" "$e" "$res"
      in_list "$c>onprem" "$FW_DEFAULT_ALLOW" && e=ALLOW || e=BLOCK
      check "$c -> onprem (EGRESS)" "$e" "$(curl_from_vm "$(vm_ip_of "$c" 1)" "http://$ONPREM_IP:8080/" "$ONPREM_VM")"
    done
  fi

  if yes_ "$ENABLE_INTERNET"; then
    hdr "6. CUDN -> internet test prefix via firewall SNAT (TCP; ICMP not carried by NAT Gateway)"
    local tip; tip=$(echo "$INET_TEST_PREFIXES" | awk '{print $1}' | cut -d/ -f1)
    for c in $names; do
      in_list "$c" "$FW_DEFAULT_INTERNET" && e=ALLOW || e=BLOCK
      check "$c -> https://$tip" "$e" "$(inet_from_vm "$(vm_ip_of "$c" 1)" "$tip")"
    done
  fi

  hdr "Result"
  printf '  %s%d passed%s, %s%d failed%s\n' "$C_G" "$PASS" "$C_N" "$([ $FAIL -gt 0 ] && echo "$C_R")" "$FAIL" "$C_N"
  [ $FAIL -eq 0 ]
}
