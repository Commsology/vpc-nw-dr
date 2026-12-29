# Compare Direct Link 2 options C and D for VPC DR

Compare a single Direct Link with VPN backup against mirrored Transit Gateways, one per region, for same-CIDR DR connectivity from on-premises.

![Option C: on-premises reaches one Transit Gateway over a Direct Link in the production region, with a dashed IPsec VPN backup, and the gateway reaches vpc-prod and vpc-dr](./diagrams/single-dl-vpn-backup.drawio.svg)

[Download the diagram](./diagrams/single-dl-vpn-backup.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

![Option D: Direct Link A reaches Transit Gateway A in region A and Direct Link B reaches Transit Gateway B in region B; each gateway is attached to both vpc-prod and vpc-dr, with solid same-region and dashed cross-region attachments](./diagrams/mirrored-tgws.drawio.svg)

[Download the diagram](./diagrams/mirrored-tgws.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

## Before you begin

Read [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) and [Compare Direct Link 2 options A and B for VPC DR](./04-dl2-options-a-and-b.md) first.

## Terms used on this page

| Term | Meaning |
|---|---|
| **Direct Link 2 (DL2)** | IBM Cloud's private circuit service. It carries layer 3 traffic and uses only BGP. |
| **BGP** | Border Gateway Protocol, which exchanges routes between your router and IBM's. |
| **CER** | Customer-edge router, the router on your side of the circuit. |
| **TGW** | IBM Cloud Transit Gateway. A global TGW spans regions; a local TGW stays in one. |
| **`/32` flip** | Advertising a single-host route so one VM's traffic moves to the DR site. |
| **VPN for VPC** | An IBM Cloud VPN gateway. Attached to a Transit Gateway, it uses four redundant GRE tunnels with BGP over them. |
| **GRE** | Generic Routing Encapsulation, the tunnel type between a VPN gateway and the Transit Gateway. |
| **MED** | Multi-Exit Discriminator, a BGP hint your router can use to prefer one path. |
| **IaC** | Infrastructure as code, such as Terraform, used to keep configuration identical in two places. |

---

## Option C — Single DL + VPN backup (cost-optimised; IBM-published TGW use-case 10)

![Option C: a Direct Link carries traffic and a VPN for VPC is the standby path, both ending on the global Transit Gateway in front of vpc-prod and vpc-dr](./diagrams/single-dl-vpn-backup.drawio.svg)

One DL as primary; a VPN-for-VPC gateway attached to the same TGW as a redundant spoke. IBM's TGW about-doc explicitly covers this as **use-case 10**. Four redundant GRE tunnels are auto-provisioned between the VPN gateway and TGW routers; BGP runs over the GREs.

**Covers:** single DL down (VPN backup carries traffic over public internet). Region failure of prod side covered if the VPN gateway is in vpc-dr or in a hub that reaches both VPCs.
**Doesn't cover:** joint internet + DL outage, throughput cap of the VPN gateway when DL is down (typically 650 Mbps – 10 Gbps depending on profile).

### BGP design

- **On-prem:** prefer DL via local-pref / shorter AS-path on your side. De-prefer the VPN path.
- **IBM side:** cannot influence directly; AS-prepend on the on-prem side of both BGP sessions, or accept whatever path TGW's BGP picks.
- **MED on the on-prem device** is documented as a knob — DL itself ignores MED, but *your* router can use it locally to bias outbound based on path origin (a quirk: works for you, doesn't work for IBM).

**Cost:** 1× DL port + 1× DL cross-connect + 1× VPN gateway (4 GRE tunnels billed) + internet bandwidth. Substantially cheaper than dual DL.

**When to pick:** DR is "warm" not "hot"; recovery time tolerates VPN-grade throughput; second DL can't be capex-justified. Layer this *on top of* a dual-DL Option B for tier-0 financial-services workloads (belt-and-braces).

---

## Option D — Mirrored TGWs, one per region (highest resilience for region-loss DR)

![Option D: two global Transit Gateways, one per region, each attached to both vpc-prod and vpc-dr, so the surviving gateway and its Direct Link keep serving traffic after a region loss](./diagrams/mirrored-tgws.drawio.svg)

> **Check before you commit to Option D.** IBM's [planning page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips) says you can connect a VPC, Direct Link or classic infrastructure to multiple local gateways and a single global gateway. A second global attachment for the same VPC returns `invalid_state: The requested network is already connected to an existing transit gateway`. The same page documents redundancy groups for global gateways: a group holds one gateway per region, and you add each connection to every gateway in the group yourself. It does not say whether one VPC may attach to two global gateways in a group. Confirm this with IBM Support before you size Option D. Other workable shapes are one global and one local gateway, which loses cross-region reach on the local one, or each region's VPCs on their own global gateway. The planning page also states that VPN gateway connections are not supported on redundant global gateways, so Option C's VPN backup cannot be combined with a redundancy group.

Two **global** TGWs — TGW-A in Region A, TGW-B in Region B. Both VPCs (vpc-prod and vpc-dr) attached to **both** TGWs. DL-A terminates on TGW-A; DL-B terminates on TGW-B. This is the architecture IBM's HA/DR docs explicitly recommend for protection against full-region TGW outage: *"To protect against full-region outages, deploy a mirrored Transit Gateway in a secondary region, replicate your attachments and routing configurations, and plan failover mechanisms accordingly."*

**Covers:** everything Option B covers, **plus** loss of the region hosting the global TGW itself. The surviving TGW continues to serve traffic via its DL. IBM's targeted inter-region data-path failover is < 15 min (see [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)).

**Doesn't cover:** total IBM Cloud control-plane outage (residual risk).

### BGP design

- DL-A peers only with TGW-A; DL-B peers only with TGW-B.
- IBM-side AS-prepend on each DL — same shape as Option B but applied per-TGW:
  - DL-A: vpc-prod prefixes WITHOUT prepend; vpc-dr prefixes WITH 3× prepend
  - DL-B: vpc-prod prefixes WITH 3× prepend; vpc-dr prefixes WITHOUT prepend
- On-prem CER prepends DL-B by 3× for symmetric outbound preference — DL-A active, DL-B standby.

### Filter symmetry

- The prefix filters from [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md) are **duplicated on both TGWs' VPC connections**. In steady state that is the deny `/24` on each DR connection; the production connections have no filter. The permit `/32` must also be on both TGWs before one `/32` change works on both. This is the operational tax of Option D — TGW state lives in two places.
- Each VPC has connections to both TGWs; VPC routing-table `advertise=true` propagates to whichever TGWs the VPC is connected to, so one `/32` change fails a single server over on both TGWs at once. A full failover is a prefix filter change, which is made on each TGW.

### Failover behaviour

1. *VSI-/host-level failover* (the same change Option B uses): operator runs `--advertise true` on the dr-side `/32`, and changes nothing on the prod side; both TGWs reconverge in parallel; both DLs see the new `/32`; on-prem follows AS-prepend rules and settles on DL-A → TGW-A → vpc-dr.
2. *Loss of the region hosting TGW-A* (the failure mode this option exists for): TGW-A, vpc-prod, and DL-A all go down together. The operator runs the full failover on TGW-B through the surviving region's API: deny the `/24` on the vpc-prod connection, then remove the deny from the vpc-dr connection. DL-B learns the `/24` from TGW-B and shifts on-prem traffic. No dependency on Region A's API.
3. *Loss of the region hosting TGW-B*: symmetric — vpc-prod / DL-A / TGW-A keep serving traffic; the runbook doesn't apply (DR side is what failed).

**Cost:** 2× DL port + 2× cross-connect (same as Option B) **+ 2× global TGW** + the operational cost of keeping both TGWs' configurations in sync. Order-of-magnitude: Option B plus the price of one extra global TGW.

### Operational caveats

- IBM is explicit: *"Transit Gateway does not automatically replicate configuration or state across regional instances."* Configuration drift between TGW-A and TGW-B is the new failure mode. **Codify all TGW state in IaC** (`ibm_tg_gateway`, `ibm_tg_connection`, `ibm_tg_connection_prefix_filter`) and require both gateways to change in lockstep.
- Persist `ibmcloud tg gateways` and `ibmcloud tg connections <id>` snapshots (per IBM's recommendation) — both a recovery aid and a drift-detection signal.
- DR-test runs exercise *both* failure modes: the host-level `/32` flip (no region loss) and a simulated region-API blackout (force the full failover via Region B's API only) so you catch any code path that assumes Region A reachability.

**When to pick:** workloads where loss of the TGW's home region is unacceptable — financial-services tier-0, regulated DR with contractual region-loss continuity commitments, or any environment where the answer to "what happens if the region IBM placed your TGW in goes down?" must be "we keep working." For everything else, Option B remains the cleaner default — Option D is real money and real ops cost.

---

---

## Next steps

- [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md)
- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
