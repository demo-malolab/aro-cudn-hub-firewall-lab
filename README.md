# aro-cudn-hub-firewall-lab
This is a demo to show how ARO Virtualization can segregate L2 and routing between CUDN segment happening externally to the OpenShift Cluster in a different Azure VNET

```
 ┌──────────────── aro-vnet ─────────────────────────────────────┐        ┌───────── hub-vnet ──────────┐
 │  ARO (3 workers, all BGP routers)                             │        │                             │
 │  ┌──────────┐      ┌──────────┐      ┌──────────┐             │        │   ┌─────────────────────┐   │
 │  │ worker-1 │      │ worker-2 │      │ worker-3 │             │        │   │ hub-fw (RHEL)       │   │
 │  │  ┌─────┐ │      │          │      │  ┌─────┐ │             │        │   │ nftables allow/deny │   │
 │  │  │ VM1 │ │      │          │      │  │ VM2 │ │             │        │   │ 10.10.0.4, no NAT   │   │
 │  │  └──┬──┘ │      │          │      │  └──▲──┘ │             │        │   └──▲───────────┬──────┘   │
 │  └─────┼────┘      └──────────┘      └─────┼────┘             │        │      │           │          │
 │   CUDN-1 10.201.0.0/16              CUDN-2 10.202.0.0/16      │        │      │           │          │
 │        │                                   │                  │        │      │           │          │
 │        └─① worker UDR: 10.202/16 → fw ─────┼──────────────────┼─peering┼──────┘           │          │
 │                                            └─③ OVN to VM2 ◄───┼─peering┼── ② BGP route ◄──┘          │
 │                                                               │        │   10.202/16 → workers       │
 └───────────────────────────────────────────────────────────────┘        └─────────────────────────────┘
   VM1 → VM2 in the SAME CUDN never leaves OpenShift (OVN L2 / Geneve). The firewall sees nothing.
```

## Demo

Terminal 1, on **VM1** (cudn1, 10.201.0.3), pinging **VM2** (cudn2, 10.202.0.3), with the flow closed on the firewall:

```console
[cloud-user@cudn1-vm1 ~]$ ping -c 3 -W 2 10.202.0.3
PING 10.202.0.3 (10.202.0.3) 56(84) bytes of data.

--- 10.202.0.3 ping statistics ---
3 packets transmitted, 0 received, 100% packet loss, time 2025ms
```

Terminal 2, on **hub-fw**: the live log shows the drops, then one command opens the flow:

```console
[azureuser@hub-fw ~]$ fw-live
TIME      ACTION   FLOW       SOURCE                        DESTINATION                 PROTO PORT/TYPE
03:06:48   DENY    EAST-WEST  10.201.0.3 (cudn1)         -> 10.202.0.3 (cudn2)          ICMP  type 8
03:06:49   DENY    EAST-WEST  10.201.0.3 (cudn1)         -> 10.202.0.3 (cudn2)          ICMP  type 8
03:06:50   DENY    EAST-WEST  10.201.0.3 (cudn1)         -> 10.202.0.3 (cudn2)          ICMP  type 8

[azureuser@hub-fw ~]$ fw-open-12
OPEN  cudn1 -> cudn2
OPEN  cudn2 -> cudn1
```

Back on VM1, the same ping now works. The firewall logs the new flow (`03:07:25   ALLOW   EAST-WEST  10.201.0.3 (cudn1) -> 10.202.0.3 (cudn2)  ICMP`), and the original IPs are kept on both sides:

```console
[cloud-user@cudn1-vm1 ~]$ ping -c 3 -W 2 10.202.0.3
64 bytes from 10.202.0.3: icmp_seq=1 ttl=59 time=27.3 ms
64 bytes from 10.202.0.3: icmp_seq=2 ttl=59 time=15.1 ms
64 bytes from 10.202.0.3: icmp_seq=3 ttl=59 time=5.44 ms
3 packets transmitted, 3 received, 0% packet loss
```

`ttl=59` is the trip out of the cluster and back. A VM in the same CUDN answers with `ttl=64`, because it's one L2 hop.

> ⚠️ **Lab only.** Cross-CUDN routing needs `advertised-udn-isolation-mode: loose`, which is **unsupported without a Red Hat support exception** (`./lab.sh isolation strict` removes it). Steering CUDN prefixes to an NVA with worker UDRs, BGP Cloud Connector on ARO, and NAT Gateway with `UserDefinedRouting` should be confirmed with Red Hat/Microsoft before any production use.

---

## Setting up the lab

Everything goes through one wrapper, `./lab.sh`. It asks for what it needs, builds in order, checks each step after it runs, and can be re-run at any time: completed steps that still pass their check are skipped.

### Prerequisites

| | |
|---|---|
| **Azure rights** | **Owner** (or Contributor + User Access Administrator) on the subscription **or** on the target resource group. Role assignments are required: ARO grants Network Contributor to its service principals, and the lab grants the cluster SP Network Contributor on Route Server. |
| **Quota** | About 24 vCPU DSv3 (masters) and 28 vCPU DSv5 (workers + small VMs) in the region. Preflight checks this. |
| **Pull secret** | From https://console.redhat.com/openshift/install/pull-secret (must include `registry.redhat.io`) |
| **Workstation** | macOS or Linux with `az` (logged in), `oc`, `jq`, `ssh`, `nc`, `curl`, `python3`, `tar`, `base64`. The default macOS bash works. |
| **Time / cost** | About 2.5–3 h to build (ARO ~45 min, upgrade to 4.22 ~60–90 min); roughly **$4–5/hour** while running |

**RHDP "Azure open environment"**: enter the provided `openenv-xxxxx` group as `RESOURCE_GROUP`. The lab only adds resources there, and `down` only removes its own. If the tenant blocks app registrations, choose `SP_MODE=existing` and paste the service principal from the RHDP page. Check the environment's lifetime against the ~3 h build.

### Quick start

```bash
git clone git@github.com:demo-malolab/aro-cudn-hub-firewall-lab.git && cd aro-cudn-hub-firewall-lab
az login
./lab.sh up          # asks the questions below, then builds everything
./lab.sh test        # end-to-end PASS/FAIL
./lab.sh ssh fw      # on the firewall: fw-help, fw-status, fw-live
```

### Configuration

The questions appear on the first `up`, or with `./lab.sh configure` (`--reconfigure` to change answers, `--advanced` for the addressing and sizing ones). Each prompt shows its default in `[brackets]` and secrets as `[*****]`. Answers are validated and saved to `lab.env` (mode 600, git-ignored).

To run without prompts, copy `config/lab.env.example` to `lab.env`, edit it, then run `LAB_NONINTERACTIVE=1 ./lab.sh up`.

| Variable | Default | Description |
|---|---|---|
| `SUBSCRIPTION_ID` | current `az` account | Target subscription |
| `LOCATION` | `eastus` | Region (needs the quota above) |
| `RESOURCE_GROUP` | `aro-fwlab-rg` | Existing group (e.g. RHDP `openenv-xxxxx`) or a new one |
| `CLUSTER` | `aro-fwlab` | ARO cluster name |
| `ARO_VERSION` | latest offered in region | Install version; upgraded to `TARGET_MINOR` if older |
| `PULL_SECRET_FILE` | newest `~/Downloads/pull-secret*.txt` | Red Hat pull secret |
| `SP_MODE` | `create` | `create` a cluster service principal, or use an `existing` one |
| `SP_CLIENT_ID` / `SP_CLIENT_SECRET` | — | Only for `SP_MODE=existing`; the secret is masked |
| `SSH_KEY` | `./.ssh/lab_ed25519` | Private key used to log in. Generated only if neither key file exists; can be absent if the key is in ssh-agent or a hardware token |
| `SSH_PUBLIC_KEY` | `${SSH_KEY}.pub` | Public key installed on every VM (any path; must pair with `SSH_KEY` or be loaded in the agent) |
| `ADMIN_SOURCE_IP` | your current public IP | The only IP allowed to SSH to the jump VM |
| `NUM_CUDNS` | `3` | 2–5 CUDNs: `10.201.0.0/16`, `10.202.0.0/16`, … |
| `VMS_PER_CUDN` | `2` | 1–3 VMs per CUDN (2+ enables the same-CUDN L2 test) |
| `ROUTER_NODES` | `all` | Workers acting as BGP routers (`all` or a number). VMs only run on router nodes |
| `ENABLE_ONPREM` | `yes` | Simulated on-prem VNet behind the firewall (INGRESS/EGRESS flows) |
| `ENABLE_INTERNET` | `yes` | Route `8.8.8.8/32` and `1.1.1.1/32` through the firewall with SNAT |
| `ENABLE_LOOSE_ISOLATION` | `yes` | Cross-CUDN through the firewall (**unsupported**, lab only); `no` blocks it inside the cluster |
| **Advanced** (`--advanced`) | | |
| `FW_DEFAULT_ALLOW` | `cudn1>cudn2 cudn2>cudn1 onprem>cudn1 cudn1>onprem onprem>cudn2 cudn2>onprem` | Default firewall policy (`src>dst`) |
| `FW_DEFAULT_INTERNET` | `cudn1` | CUDNs allowed out to the internet test prefixes |
| `INET_TEST_PREFIXES` | `8.8.8.8/32 1.1.1.1/32` | Internet prefixes routed through the firewall |
| `TARGET_MINOR` | `4.22` | Minimum OpenShift version (BGP Cloud Connector needs 4.22+) |
| `MASTER_VM_SIZE` / `WORKER_VM_SIZE` / `WORKER_COUNT` | `Standard_D8s_v3` / `Standard_D8s_v5` / `3` | Cluster sizing |
| `VNET_CIDR`, `MASTER_CIDR`, `WORKER_CIDR`, `RS_SUBNET_CIDR`, `JUMP_SUBNET_CIDR` | `10.0.0.0/20`, `10.0.0.0/23`, `10.0.2.0/23`, `10.0.4.64/26`, `10.0.5.0/24` | ARO VNet layout |
| `HUB_CIDR`, `FW_SUBNET_CIDR`, `FW_IP` | `10.10.0.0/24`, `10.10.0.0/27`, `10.10.0.4` | Hub VNet and firewall |
| `ONPREM_CIDR`, `ONPREM_IP` | `192.168.100.0/24`, `192.168.100.4` | Simulated on-prem |
| `CUDN_BASE`, `LOCAL_ASN`, `SOCKS_PORT` | `10.201`, `65001`, `10800` | First CUDN /16, cluster BGP ASN, local tunnel port |

### What `./lab.sh up` builds

| Step | Action | Checked by |
|---|---|---|
| `00-preflight` | Tools, login, roles, providers, quota, ARO version, pull secret, SSH keys, CIDR overlaps | — |
| `10-network` | Resource group, ARO VNet + subnets, route tables, NAT gateways, hub VNet, jump VM, firewall VM | Subnets, route table, IP forwarding, SSH to jump |
| `12-firewall` | Generates the nftables policy, `fwctl`, `fw-live` and aliases for your CUDN count; installs them on hub-fw | nft table, forwarding, tools |
| `15-routeserver-start` | Starts Azure Route Server in the background (~30 min, alongside ARO) | Resource exists |
| `20-service-principal` | Creates or validates the SP, **waits for Entra propagation** | SP resolvable |
| `30-aro` | Private ARO with `UserDefinedRouting`; **deletes and retries once** on early failure | `Succeeded` |
| `32-routeserver-wait` | Waits for Route Server | Endpoint IPs |
| `34-peering` | Hub ⇄ ARO peering (gateway transit / use remote gateways) | Connected |
| `36-access` | SOCKS tunnel via jump + kubeadmin login into a **lab-only kubeconfig** | Nodes Ready |
| `40-upgrade` | Upgrades to the latest recommended 4.22.z | Version, operators and machine pools settled |
| `50-frr-virt` | FRR + route advertisements, router labels (+ MachineSets), OpenShift Virtualization | HCO Available, KVM on routers |
| `55-bgp-connector` | Route Server RBAC, deny-assignment check, BGP Cloud Connector 1.1.0, configuration | Conditions True, 2 sessions per router |
| `60-cudns` | One BGPRouting per CUDN; **detects and fixes the missing node ip-rule race** | ip rules on every router, routes learned |
| `65-vms` | VMs spread across nodes, each serving its hostname on :8080 | Reachable from the jump VM |
| `70-udrs` | Worker UDR per CUDN → firewall | UDR Active on workers (BGP Invalid), BGP Active on the firewall |
| `75-onprem` | *(optional)* On-prem VNet + VM, peered to the hub only | Web server up, peering |
| `77-internet` | *(optional)* Internet /32 UDRs + firewall NSG rule | Routes, NSG |
| `80-isolation` | Loose (or strict) isolation; waits for the OVN rollout | Mode + rollout |

If a step fails, fix the cause and run `./lab.sh up` again. Logs are in `.logs/<step>.log`. Use `./lab.sh up --only 60` to run one step, or `--from 60` to continue from one.

### Using it

```bash
./lab.sh status               # step progress, Azure and cluster state, VM IPs
./lab.sh test                 # resets the firewall to default and checks every flow (PASS/FAIL)
./lab.sh ssh fw | jump | onprem | cudn1-vm1
./lab.sh fw status            # fwctl remotely: 'fw open cudn1 cudn3', 'fw close internet cudn1'
./lab.sh access               # console URL, browser SOCKS settings, kubeadmin command
./lab.sh oc get vmi -A        # oc against the lab only (never touches ~/.kube/config)
./lab.sh shell                # sub-shell with oc wired to the lab cluster
./lab.sh isolation strict     # back to the supported default
./lab.sh down                 # delete everything the lab created (+ its service principal)
```

On the firewall (`./lab.sh ssh fw`):

| | |
|---|---|
| `fw-status` | Policy matrix (rows = source) and counters |
| `fw-live [zone]` | Live ALLOW/DENY stream, labeled EAST-WEST / INGRESS / EGRESS. Each CUDN has its own color; anything else is bold blue |
| `fw-open-12` / `fw-close-12` | Open/close a CUDN pair both ways; `fw-open-1to2` for one way |
| `fw-open-onprem cudn3`, `fw-open-internet cudn2` | External zones (when enabled) |
| `fw-open-all`, `fw-close-all`, `fw-reset` | Everything / nothing / back to the default policy |
| `fw-dump`, `fw-conns`, `fw-rules`, `fw-log` | tcpdump, conntrack, raw nftables, recent decisions |

### Good to know

- **CUDN VMs have no internet access by default.** They keep their CUDN source IP, and the NAT Gateway only translates subnet addresses. With `ENABLE_INTERNET`, the test prefixes go through the firewall, which applies SNAT. **Ping won't get a reply**, because Azure NAT Gateway doesn't carry ICMP; TCP and UDP work.
- **SSH into CUDN VMs goes through the jump VM** (`./lab.sh ssh cudn1-vm1`, user `cloud-user`). `virtctl ssh` and port-forward can't reach primary-UDN VMs in this setup.
- **VMs must run on router nodes**: their traffic leaves through their node's NIC, and only router NICs have IP forwarding.
- **Not covered:** firewall HA failover, 35–50 CUDNs (route-table limits), ExpressRoute.
- **Troubleshooting:** if the tunnel fails, your public IP probably changed (`./lab.sh configure --reconfigure`, then `./lab.sh up --only 10`). If nothing reaches the firewall, check the effective routes on a worker NIC and the firewall NSG. If Azure → CUDN returns *No route to host*, run `./lab.sh up --only 60`.

### Repository layout

```
lab.sh               the wrapper
lib/common.sh        logging, waiters, retries, safe az/oc/ssh wrappers, tunnel
lib/params.sh        variables, defaults, validation, prompts
steps/NN-*.sh        build steps (step_run + step_verify)
firewall/            fwctl, fw-watch, installer (policy and aliases generated by steps/12)
tests/run-tests.sh   end-to-end checks
config/              lab.env.example
```

Based on the Red Hat Experts guide [BGP Cloud Connector on ARO](https://cloud.redhat.com/experts/aro/bgp-cloud-connector/).

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
