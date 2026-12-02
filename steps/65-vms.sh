# shellcheck shell=bash
# VMS_PER_CUDN Fedora VMs per CUDN on router nodes, spread across nodes (preferred anti-affinity).
# Each VM serves its hostname on :8080 (systemd unit; no package installs: CUDN VMs have no internet by default).
STEP_DESC="Virtual machines (VMS_PER_CUDN per CUDN) serving HTTP :8080"

vm_names() { local e i; for e in $CUDN_LIST; do i=1; while [ $i -le "$VMS_PER_CUDN" ]; do echo "${e%%:*} ${e%%:*}-vm$i"; i=$((i+1)); done; done; }
vm_ip() { ocx get vmi "$2" -n "$1-vms" -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null; }
vm_web() { vmssh "$1" 'curl -s -m3 localhost:8080' 2>/dev/null | grep -q .; }
step_run() {
  oc_ready || die "No cluster access"
  local pub cudn vm
  pub=$(cat "$SSH_PUB")
  while read -r cudn vm; do
    ocx apply -f - >/dev/null <<Y || die "VM $vm apply failed"
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata: {name: $vm, namespace: $cudn-vms, labels: {lab-cudn: $cudn}}
spec:
  runStrategy: Always
  template:
    metadata: {labels: {app: $vm, lab-cudn: $cudn}}
    spec:
      nodeSelector: {$ROUTER_LABEL_KEY: "true"}
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 100
            podAffinityTerm:
              labelSelector: {matchLabels: {lab-cudn: $cudn}}
              topologyKey: kubernetes.io/hostname
      domain:
        resources: {requests: {memory: 2Gi}}
        devices:
          disks:
          - {name: rootdisk, disk: {bus: virtio}}
          - {name: cloudinit, disk: {bus: virtio}}
          interfaces:
          - {name: default, bridge: {}}
      networks:
      - {name: default, pod: {}}
      volumes:
      - name: rootdisk
        containerDisk: {image: "$VM_IMAGE"}
      - name: cloudinit
        cloudInitNoCloud:
          userData: |-
            #cloud-config
            user: cloud-user
            ssh_authorized_keys: ["$pub"]
            write_files:
            - path: /etc/systemd/system/lab-web.service
              content: |
                [Unit]
                Description=lab web :8080
                After=network-online.target
                [Service]
                ExecStartPre=/bin/sh -c 'mkdir -p /srv/www && hostname > /srv/www/index.html'
                ExecStart=/usr/bin/python3 -m http.server 8080 --directory /srv/www
                Restart=always
                [Install]
                WantedBy=multi-user.target
            runcmd:
            - [systemctl, daemon-reload]
            - [systemctl, enable, --now, lab-web.service]
Y
  done <<<"$(vm_names)"
  local ip
  while read -r cudn vm; do
    wait_until 900 15 "$vm running with IP" vm_has_ip "$cudn" "$vm" || die "$vm did not start"
    ip=$(vm_ip "$cudn" "$vm")
    wait_until 600 15 "$vm ($ip) web server reachable from the jump VM" vm_web "$ip" || die "$vm web/ssh not reachable via jump ($ip)"
  done <<<"$(vm_names)"
}
vm_has_ip() { [ "$(ocx get vmi "$2" -n "$1-vms" -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] && [ -n "$(vm_ip "$1" "$2")" ]; }
step_verify() {
  oc_ready || return 1
  local cudn vm ip
  while read -r cudn vm; do
    ip=$(vm_ip "$cudn" "$vm"); [ -n "$ip" ] || { warn "$vm has no IP"; return 1; }
    vm_web "$ip" || { warn "$vm ($ip) not serving :8080 via jump"; return 1; }
  done <<<"$(vm_names)"
  ocx get vmi -A -l lab-cudn -o 'custom-columns=VM:.metadata.name,IP:.status.interfaces[0].ipAddress,NODE:.status.nodeName' | sed 's/^/    /'
  ok "All $(vm_names | wc -l | tr -d ' ') VMs running and reachable"
}
