# Build a same-CIDR DR prototype on IBM Cloud VPC

Build two VPCs in different regions that share one subnet range, then walk three failover scenarios with the dr-proto.sh script and one curl check each.

The build takes about 30 minutes plus about 10 minutes for the scenarios. This page shows how to run the design, not why it works. For the design, read [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md).

By the end of this tutorial you will have:

- Two VPCs in different regions that share `10.50.10.0/24`.
- Four test VSIs, two per side at `.15` and `.20`, and a stand-in for the RackWare server (RMM).
- Three Transit Gateways: one global gateway between the two VPCs, and one local gateway in each region that connects the VPC to your VPN entry point.
- A Classic VSI that runs OpenVPN, so your computer can reach the test VSIs.
- A baseline, a selective `/32` failover and a full failover that you have walked and checked with `curl`.

![Same-CIDR DR prototype: a global Transit Gateway with a connection to the production VPC with two test servers, and a connection to the DR VPC with two test servers on the same addresses and a stand-in RMM](./diagrams/same-cidr-prototype.drawio.svg)

[Download the diagram](./diagrams/same-cidr-prototype.drawio.svg). Bold items are built by the script. The numbered key is in the picture. The picture shows the VPC side. The VPN entry point and the two local gateways are described in Step 2.

---

## Before you begin

You need:

- An **IBM Cloud account** that can create resource groups, VPCs, Transit Gateways, virtual server instances, security groups, public gateways and SSH keys, and that can order a Classic virtual server.
- Room for three more Transit Gateways: two in the production region and one in the DR region. The default limit is 5 gateways per region and 10 per account ([Transit Gateway quotas and service limits](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-service-limits), read 28 December 2026), so count the ones you already have.
- On your computer: `bash`, `jq`, `ssh-keygen`, `curl`, `ping`, an OpenVPN client, and the IBM Cloud CLI with the `is`, `tg` and `sl` plugins. The script checks for `ibmcloud`, `jq` and the three plugins, and stops with a message if one is missing.
- A CLI session: run `ibmcloud login` first. The script selects each region itself.
- The script [dr-proto.sh](dr-proto.sh) and the settings file [env.example](.env.example). Download both from this page, or from <https://github.com/commsology/vpc-nw-dr> where the settings file is named `.env.example`. Keep them in one empty folder. Make the script executable with `chmod +x dr-proto.sh`, and run every command in this page from that folder.

The script prints its own cost estimate with `./dr-proto.sh help`: about 10 to 12 US dollars a day while everything runs. Delete the resources when you finish, as described in [Clean up](#clean-up).

> **Heads up: `RMM_MODE=catalog`.** Setting that variable deploys the real RackWare DR Marketplace tile, which is billed. The default, `pretend`, is a plain Ubuntu VSI that stands in for it. Do the tutorial on `pretend` first.

## Terms used in this page

- **Same-CIDR DR:** disaster recovery between two VPCs that hold the same subnet range, here `10.50.10.0/24`. Failover keeps the same addresses.
- **Production plane:** the colliding `10.50.10.0/24` range in both VPCs. This is the range that failover moves.
- **Management plane:** the non-overlapping ranges `10.61.10.0/24` (production VPC) and `10.62.10.0/24` (DR VPC). Each test VSI has a second network interface here, and the RMM works over it.
- **TGW:** IBM Cloud Transit Gateway, which routes between VPCs and Classic networks. A global TGW spans regions. A local TGW stays in one region.
- **Prefix filter:** a rule on one TGW connection that permits or denies a route by prefix and prefix length. A `/24` can be blocked while a `/32` passes.
- **`/32` route:** a route for one host address. The longest matching prefix wins, so it overrides the `/24` for that host.
- **Advertise:** a VPC custom-route flag that, when `true`, sends the route to the attached TGW connection.
- **RMM:** RackWare Management Module, the appliance that replicates source servers to the DR site.
- **VSI:** a virtual server instance.

---

## Step 1: Configure

Copy the example file and open it. The file downloaded from this page is named `env.example`. In a clone of the repository it is named `.env.example`, so use that name in the first command.

```bash
cp env.example .env
$EDITOR .env
```

Every line in the file is a comment with its default value. Remove the `#` from the lines you want to change. The defaults are production region `eu-de`, DR region `eu-gb`, Classic data centre `fra02` and `RMM_MODE=pretend`. Set `OPERATOR_IP` to your public IPv4 address:

```bash
OPERATOR_IP=<your public IPv4 address>
```

The script locks the Classic VSI's public interface to that address. If you leave it out, the script looks the address up with `ifconfig.me`. If that fails, the script skips the lock and leaves the VSI open.

Check the script runs:

```bash
./dr-proto.sh help
```

The output starts with the line `dr-proto — Same-CIDR DR prototype (v2: Classic VSI VPN + 3-TGW topology)` and lists the subcommands that the steps use.

---

## Step 2: Build the network

```bash
./dr-proto.sh build-network
```

The script prints the values it resolved and waits 5 seconds. Press Ctrl-C in that time to stop. The build takes about 25 minutes, most of it the Classic VSI. It creates, in order:

1. The resource group `dr-proto-rg`.
2. One SSH key pair in `./.dr-proto/`, registered in both regions and in Classic.
3. `dr-proto-vpc-prod` in the production region and `dr-proto-vpc-dr` in the DR region, each with a management subnet (`10.61.10.0/24` and `10.62.10.0/24`).
4. Security groups for the management subnets.
5. Three Transit Gateways: `dr-proto-tgw` (global), `dr-proto-tgw-local-prod` and `dr-proto-tgw-local-dr`.
6. The Classic VSI `dr-proto-vpn`, which runs OpenVPN on UDP port 1194.
7. Six connections: both VPCs on the global gateway, each VPC on its own local gateway, and the Classic network on both local gateways.
8. A permanent prefix filter on the global gateway that denies `10.50.10.0/24` (prefix lengths 24 to 32) on both VPC connections. The global gateway carries only the management plane. The scenarios change the local gateways.
9. A Classic security group on the VSI's public interface that allows only UDP 1194, TCP 22 and ICMP from your address.
10. The client profile `dr-proto-client.ovpn` in the current folder.
11. Two management-plane test VSIs, `dr-proto-vsi-prod-repl-15` at `10.61.10.4` and `dr-proto-vsi-dr-repl-15` at `10.62.10.4`.

The script ends with `T1 build complete`. It finds its resources by name and tag (`dr-proto`), so you can run it again if it stops part way.

---

## Step 3: Connect and check the network

Import `dr-proto-client.ovpn` into your OpenVPN client and connect. Then run:

```bash
./dr-proto.sh test-network
```

The output has three lines that start with a tick: `ping 10.61.10.4 → reachable`, `ping 10.62.10.4 → reachable` and `prod-repl → dr-repl OK (TGW Global)`. A line that starts with `!` means the check failed. The last line is the cross-region check over the global gateway.

---

## Step 4: Build the DR overlay

```bash
./dr-proto.sh build-dr
```

The build takes about 5 minutes. It creates:

1. The colliding production-plane subnet `10.50.10.0/24` in both VPCs, and security groups that allow ports 22 and 80 and ICMP from the Classic network.
2. Four test VSIs, each with two network interfaces: a production-plane interface and a management-plane interface. They are `dr-proto-vsi-prod-15` and `dr-proto-vsi-prod-20` at `10.50.10.15` and `10.50.10.20`, and `dr-proto-vsi-dr-15` and `dr-proto-vsi-dr-20` at the same two addresses in the DR VPC. Each serves a banner on port 80 with its own name, such as `vsi-prod-15`.
3. A 10 GiB data volume on each production VSI (see Step 5).
4. The stand-in RMM `dr-proto-vsi-pretend-rmm` at `10.62.10.5`, and a public gateway on the DR management subnet.
5. In each VPC, a separate routing table for Transit Gateway advertisement that holds the routes `10.50.10.15/32` and `10.50.10.20/32` with `advertise=false`.

The script ends with `T2 build complete`. Check the result:

```bash
./dr-proto.sh status
```

Each test VSI line ends with two addresses, for example `ips=10.50.10.15, 10.61.10.15`. The last section lists the four `/32` routes with `advertise=false`.

---

## Step 5: Look at the data generator

The replication server needs changing data to copy. Each production VSI has a data volume mounted at `/data`, and a systemd timer that rewrites 43 blocks of 1 MiB at random places in `/data/dataset.bin` every 5 minutes. That is about 516 MiB an hour, about 5 percent of the 10 GiB file. Each run appends a line to `/var/log/dr-churn.log`. The DR VSIs have no data volume.

With the VPN connected, check the timer:

```bash
ssh -i .dr-proto/dr-proto-key ubuntu@10.61.10.15 'systemctl status dr-churn.timer'
```

The output shows the timer as `active`. After 5 minutes, `tail /var/log/dr-churn.log` on the same host shows a line that ends `churn_mb=43 scattered=1MB`.

---

## What the three scenarios change

The scenarios change prefix filters on the two local gateways. Your computer reaches the VPCs through the local gateways, so their filters decide which VSI answers. Every scenario first removes the filters on both VPC connections of the local gateways and sets all four `/32` routes to `advertise=false`.

| Scenario | Filters on the production VPC connection (`dr-proto-tgw-local-prod`) | Filters on the DR VPC connection (`dr-proto-tgw-local-dr`) | `10.50.10.15/32` route in the DR VPC | Which VSI answers |
|---|---|---|---|---|
| **1: Baseline** (production active) | none | `deny 10.50.10.0/24 ge=24 le=24` | `advertise=false` | `.15` and `.20` on production |
| **2: Selective `/32` failover** | none | `permit 10.50.10.0/24 ge=32 le=32` placed before `deny 10.50.10.0/24 ge=24 le=24` | `advertise=true` | `.15` on DR, `.20` on production |
| **3: Full failover** | `deny 10.50.10.0/24 ge=24 le=24` | none | `advertise=false` | `.15` and `.20` on DR |

*Table 1: Filters and route flags in each scenario.*

Read it column by column:

- The production filter changes only in scenario 3. It stops the production `/24` from reaching the Classic network.
- The DR filter blocks the DR `/24` in scenarios 1 and 2. In scenario 2 it also permits a `/32` ahead of the deny, so one host route passes.
- The `/32` flag is `true` only in scenario 2. It puts the route into the DR VPC's advertisement table. The filter then decides whether it crosses.

A change to a local gateway's filter takes 60 to 120 seconds to reach the Classic network. Wait 120 seconds after each `scenario` command.

---

## Step 6: Walk scenario 1, the baseline

```bash
./dr-proto.sh scenario 1
sleep 120
./dr-proto.sh test
```

`scenario 1` ends with `scenario 1 applied`. `test` curls both addresses, then fetches a route report of the global gateway. The output shows:

```
  curl http://10.50.10.15/ → 'vsi-prod-15'
  curl http://10.50.10.20/ → 'vsi-prod-20'
```

The route report lists the global gateway's routes. It has no entry for `10.50.10.0/24`, because the global gateway denies that range in every scenario. The two curl lines are the check.

---

## Step 7: Walk scenario 2, the selective `/32` failover

One address moves to DR. The rest of the `/24` stays on production.

```bash
./dr-proto.sh scenario 2
sleep 120
./dr-proto.sh test
```

The output shows:

```
  curl http://10.50.10.15/ → 'vsi-dr-15'
  curl http://10.50.10.20/ → 'vsi-prod-20'
```

The `/32` from the DR VPC wins for `.15` by longest-prefix match. No `/32` exists for `.20`, so the production `/24` still wins. No DNS change was made.

To roll back, run `./dr-proto.sh scenario 1`. It withdraws the `/32` and production serves `.15` again.

---

## Step 8: Walk scenario 3, the full failover

The whole `/24` moves to DR.

```bash
./dr-proto.sh scenario 3
sleep 120
./dr-proto.sh test
```

The output shows `vsi-dr-15` for `10.50.10.15` and `vsi-dr-20` for `10.50.10.20`.

To walk all three scenarios in one command, run `./dr-proto.sh demo`. It applies scenarios 1, 2 and 3, waits 120 seconds after each, curls both addresses and prints `scenario <n> PASS` or `scenario <n> mismatch`. It takes a little over 6 minutes.

To move the whole `/24` with one command, run `./dr-proto.sh failover`. With no argument it moves to the opposite side, with `prod` it applies scenario 1, and with `dr` it applies scenario 3. A background ping runs while it works, and the command prints a ping count 30 seconds after the change. Do not read that count as packet loss: a local gateway filter change can take longer than 30 seconds to arrive, and the count can miss lost pings.

---

## Step 9: Optional, replace the stand-in with RackWare RMM

The stand-in proves the network design. To demonstrate replication, replace it with the real RackWare product. The RackWare - Disaster Recovery (DR) tile in the IBM Cloud catalog is billed as soon as the VSI runs.

Check these three things before you start:

- Open `dr-proto.sh` and read the `RMM_MODE` and `RMM_CATALOG_PROFILE` settings, which choose the stand-in or the catalog tile and its profile.
- Read RackWare's published prerequisites for the minimum vCPU and memory. The `mx3d-2x20` profile is under that minimum, so choose a larger profile for real workloads.
- Read the catalog entry for [RackWare - Disaster Recovery (DR)](https://cloud.ibm.com/catalog/content/rackware-rmm-cloud-protect-aa282fc7-58ae-4be3-ad36-0ed68c20cc56-global) for the region, plan and licence.

Then run `./dr-proto.sh teardown-dr`, set `RMM_MODE=catalog` in `.env`, and run `./dr-proto.sh build-dr`. The post-deploy RMM setup (admin user, SSH keys, cloud user, waves and DR policy) is in RackWare's documentation. [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md), sections 4 to 7, describes the operating model.

---

## Clean up

```bash
./dr-proto.sh teardown
```

`teardown` runs `teardown-dr` and then `teardown-network`. Each waits 5 seconds before it starts. Together they delete the VSIs, the routes and the advertisement tables, the public gateway, the subnets, the security groups, the Classic VSI and its security group, the three Transit Gateways, the VPCs, the SSH keys and the resource group `dr-proto-rg`. The script keeps the local key pair in `./.dr-proto/` and `dr-proto-client.ovpn`. Delete them yourself, and remove the profile from your OpenVPN client.

A full `teardown` has no recorded end-to-end run, so check the result. Run `./dr-proto.sh status`, and look in the IBM Cloud console for anything left. It lists `(none)` for each Transit Gateway and for the Classic VSI. A public gateway delete can log `pgw delete failed` and finish a moment later. If the resource group is not deleted because something is still in it, the script prints a warning. Look in the IBM Cloud console for what remains.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `build-network` stops while creating a Transit Gateway with an error from IBM Cloud | The account has reached the limit of Transit Gateways in that region, or a deleted gateway still holds its slot | Delete Transit Gateways you do not need, wait for deleted ones to clear, then run the command again |
| `test-network` prints `!` lines for the pings | The VPN is not connected, or your public address changed after the build | Connect with `dr-proto-client.ovpn`. If the address changed, edit the Classic security group `dr-proto-vpn-public-sg` so that UDP 1194, TCP 22 and ICMP allow the new address |
| `scenario` stops with `TGW advert RT missing` | `build-dr` has not run | Run `./dr-proto.sh build-dr` |
| A curl line still shows the previous scenario's name | The local gateway filter change has not reached the Classic network | Wait another minute and run `./dr-proto.sh test` again |
| A curl line is empty | The VPN is not connected, or the VSI is not running | Check the VPN, then `./dr-proto.sh status` |
| The CLI exits with `rosetta error` on an Intel build of the CLI running on an Apple silicon Mac | The emulated CLI crashed | Run the failed command again. The build commands skip what exists, and `scenario` can be repeated |

*Table 2: Symptoms, causes and fixes.*

## Next steps

- Read [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md) for the design, the failover playbooks and the limits in its section 10.
- Read [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) to replace the VPN entry point with redundant private connectivity.
