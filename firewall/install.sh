#!/bin/bash
# Runs ON the hub firewall VM (pushed by steps/12-firewall.sh via az vm run-command).
# Usage: install.sh <dir-with-rendered-files>
# Idempotent. Re-running resets the policy to the rendered default.
set -euo pipefail
src="$1"
systemctl disable --now firewalld 2>/dev/null || true
printf 'net.ipv4.ip_forward = 1\nnet.ipv4.conf.all.rp_filter = 0\nnet.ipv4.conf.default.rp_filter = 0\nnet.ipv4.conf.eth0.rp_filter = 0\n' \
  > /etc/sysctl.d/90-fwlab.conf
sysctl --system >/dev/null
rpm -q tcpdump conntrack-tools nftables >/dev/null 2>&1 || dnf -y -q install tcpdump nftables conntrack-tools
install -d /etc/fwlab
install -m 644 "$src/cudns.conf"          /etc/fwlab/cudns.conf
install -m 644 "$src/default-policy.txt"  /etc/fwlab/default-policy.txt
install -m 644 "$src/fwlab.nft"           /etc/nftables/fwlab.nft
install -m 755 "$src/fwctl"               /usr/local/bin/fwctl
install -m 755 "$src/fw-watch"            /usr/local/bin/fw-watch
install -m 644 "$src/profile.sh"          /etc/profile.d/fwlab.sh
if [ -f "$src/internet.enabled" ]; then touch /etc/fwlab/internet.enabled; else rm -f /etc/fwlab/internet.enabled; fi
grep -q fwlab.nft /etc/sysconfig/nftables.conf || echo 'include "/etc/nftables/fwlab.nft"' >> /etc/sysconfig/nftables.conf
systemctl enable nftables >/dev/null 2>&1
systemctl restart nftables
rm -rf "$src"
echo "ip_forward=$(sysctl -n net.ipv4.ip_forward)"
/usr/local/bin/fwctl status
