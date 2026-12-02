# shellcheck shell=bash
# SOCKS tunnel through the jump VM + kubeadmin login into a lab-local kubeconfig (never ~/.kube/config).
STEP_DESC="Cluster access (SOCKS tunnel + lab kubeconfig)"
step_run() {
  retry 5 20 oc_login || die "Cannot log in to the private API through the jump VM tunnel"
  ok "Logged in: $(ocx whoami --show-server)"
}
step_verify() {
  oc_ready || return 1
  local notready; notready=$(ocx get nodes --no-headers | awk '$2!="Ready"' | wc -l | tr -d ' ')
  [ "$notready" = 0 ] && ok "All $(ocx get nodes --no-headers | wc -l | tr -d ' ') nodes Ready"
}
