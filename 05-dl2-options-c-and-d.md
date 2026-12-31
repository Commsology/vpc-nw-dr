# Compare Direct Link 2 options C and D for VPC DR

Option C is one Direct Link with VPN backup. Option D, a gateway per region, is designed to survive either region's loss.

![Option C: on-premises reaches one Transit Gateway over a Direct Link in the production region, with a dashed IPsec VPN backup, and the gateway reaches vpc-prod and vpc-dr](./diagrams/single-dl-vpn-backup.drawio.svg)

[Download the diagram](./diagrams/single-dl-vpn-backup.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

![Option D: Direct Link A reaches Transit Gateway A in region A and Direct Link B reaches Transit Gateway B in region B; each gateway is drawn attached to both vpc-prod and vpc-dr, with solid same-region and dashed cross-region attachments](./diagrams/mirrored-tgws.drawio.svg)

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
| **Redundancy group** | A set of global Transit Gateways, at most one per region, that operate together. |
| **IaC** | Infrastructure as code, such as Terraform, used to keep configuration identical in two places. |

---

## Option C: one Direct Link with VPN backup

![Option C: a Direct Link carries traffic and a VPN for VPC is the standby path, both ending on the global Transit Gateway in front of vpc-prod and vpc-dr](./diagrams/single-dl-vpn-backup.drawio.svg)

One DL as primary; a VPN-for-VPC gateway attached to the same TGW as a redundant spoke. IBM's [use case 10](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns) is the closest published pattern; its Direct Link ends in a transit VPC. Four redundant GRE tunnels are auto-provisioned between the VPN gateway and TGW routers; BGP runs over the GREs.

**Covers:** single DL down (VPN backup carries traffic over public internet). Loss of the production region is covered only if the TGW and the VPN gateway are both outside it. This is inferred and not tested.
**Doesn't cover:** loss of the region that hosts the one TGW. It also does not cover a joint internet and DL outage, or the throughput cap of the VPN gateway when DL is down (typically 650 Mbps – 10 Gbps depending on profile).

### BGP design

- **On-prem:** prefer DL via local-pref / shorter AS-path on your side. De-prefer the VPN path.
- **IBM side:** cannot influence directly; AS-prepend on the on-prem side of both BGP sessions, or accept whatever path TGW's BGP picks.
- **MED on the on-prem device** is documented as a knob — DL itself ignores MED, but *your* router can use it locally to bias outbound based on path origin (a quirk: works for you, doesn't work for IBM).

**Cost:** 1× DL port + 1× DL cross-connect + 1× VPN gateway (4 GRE tunnels billed) + internet bandwidth. Substantially cheaper than dual DL.

**When to pick:** DR is "warm" not "hot"; recovery time tolerates VPN-grade throughput; second DL can't be capex-justified. Adding this VPN backup to Option B gives a third path beside the two DLs. It ends on the same TGW, so it is expected to fail with that TGW's region.

---

## Option D: designed to meet the goal

Option D is the design meant to meet the goal of surviving the loss of either region. It is to be confirmed with IBM, and it has not been built or tested.

![Option D: two global Transit Gateways, one per region, each drawn attached to both vpc-prod and vpc-dr, intended so that either gateway and its Direct Link can carry traffic alone](./diagrams/mirrored-tgws.drawio.svg)

> **To be confirmed with IBM.** Option D attaches each VPC to two global gateways, and IBM's pages differ on whether that is allowed. The [planning page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips) allows "multiple local gateways and a single global gateway". IBM's [use case 11](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns) shows two global gateways in a redundancy group, with two VPCs "connected to both transit gateways". That example has no Direct Link, and its VPCs use different address ranges.
>
> Before you size Option D, ask IBM Support two questions:
>
> - Can two VPCs that share a range each attach to both gateways in a redundancy group?
> - Is one Direct Link per gateway supported? The planning page says to add connections to each gateway in a group "to achieve redundancy within the redundancy group and avoid asymmetric routing behavior". Option D adds each Direct Link to one gateway only.
>
> In May 2026, IBM Cloud rejected a second global attachment with `invalid_state: The requested network is already connected to an existing transit gateway`. `dr-proto.sh`, which meets this error, creates no redundancy group.

Replacing one global gateway with a local one does not help, because a local gateway cannot reach the other region's VPC. The planning page also says VPN gateway connections are not supported on redundant global gateways, so Option C's backup cannot be added to a redundancy group.

Option D uses two **global** TGWs in one redundancy group: TGW-A in Region A and TGW-B in Region B. Both VPCs (vpc-prod and vpc-dr) attach to **both** TGWs. DL-A terminates on TGW-A, and DL-B terminates on TGW-B. The path that return traffic takes is not known.

For a full region loss, IBM names a mirrored gateway on its [HA and DR page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway): "To protect against full-region outages, deploy a mirrored Transit Gateway in a secondary region, replicate your attachments and routing configurations, and plan failover mechanisms." The same page says redundancy groups "enable traffic to continue flowing if a region becomes unavailable".

**Designed to cover:** everything Option B covers, plus the loss of a region that hosts a TGW. The surviving TGW and its DL are expected to carry the traffic. IBM's target for inter-region data path failover is under 15 minutes, but IBM does not tie that target to this design.

**Doesn't cover:** a total IBM Cloud control plane outage.

### BGP design

- DL-A peers only with TGW-A; DL-B peers only with TGW-B.
- IBM-side AS-prepend, the [same rule as Option B](./04-dl2-options-a-and-b.md):
  - DL-A: no prepend
  - DL-B: an export prepend of length 3 on every prefix
- On-prem CER prepends DL-B by 3× for symmetric outbound preference — DL-A intended as active, DL-B as standby.

> **Not yet tested.** The preference rule comes from IBM's documentation. It has not been tested on live Direct Links, so which circuit on-premises traffic uses in steady state, after a failover and with DL-A down is not yet proved. See [Option B](./04-dl2-options-a-and-b.md).

### Filter symmetry

- The prefix filters from [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md) are **duplicated on both TGWs' VPC connections**. In steady state that is the deny `/24` on each DR connection; the production connections have no filter. The permit `/32` must also be on both TGWs before one `/32` change works on both. This is the operational tax of Option D — TGW state lives in two places.
- Each VPC has connections to both TGWs; VPC routing-table `advertise=true` propagates to whichever TGWs the VPC is connected to, so one `/32` change is expected to fail a single server over on both TGWs at once. A full failover is a prefix filter change, which is made on each TGW.

### Failover behaviour

These steps describe the intended behaviour. None of these steps has been run.

1. *VSI-/host-level failover* (the same change Option B uses): operator runs `--advertise true` on the dr-side `/32`, and changes nothing on the prod side; both TGWs and both DLs are expected to learn the new `/32`. On-premises sends that address to DR by longest-prefix match. DL-B's copy of the `/32` has the longer AS path, so the traffic is expected to go DL-A → TGW-A → vpc-dr.
2. *Loss of the region hosting TGW-A* (the failure mode this option exists for): TGW-A, vpc-prod, and DL-A are expected to go down together. The operator runs the full failover on TGW-B: deny the `/24` on the vpc-prod connection, then remove the deny from the vpc-dr connection. DL-B is expected to learn the `/24` from TGW-B and take the on-premises traffic. IBM's pages do not say whether the Transit Gateway API depends on Region A.
3. *Loss of the region hosting TGW-B*: vpc-prod, DL-A and TGW-A are expected to carry traffic as before. No failover is run, because the DR side is what failed.

**Cost:** the same ports and cross-connects as Option B, plus one more global TGW and its connections. You also have to keep the two TGW configurations identical.

### Operational caveats

- IBM says that, while Transit Gateway supports global routing, "it does not automatically replicate configuration or state across regional instances". Configuration drift between TGW-A and TGW-B is the new failure mode. **Codify all TGW state in IaC** (`ibm_tg_gateway`, `ibm_tg_connection`, `ibm_tg_connection_prefix_filter`) and require both gateways to change in lockstep.
- Persist `ibmcloud tg gateways` and `ibmcloud tg connections <id>` snapshots (per IBM's recommendation) — both a recovery aid and a drift-detection signal.
- DR-test runs exercise *both* failure modes: the host-level `/32` flip (no region loss) and a simulated loss of Region A (run the full failover on TGW-B only) so you catch any code path that assumes Region A is reachable.

**When to pick:** the design has to survive the loss of either region, and IBM has confirmed the attachments. If it does not have to, [Option B](./04-dl2-options-a-and-b.md) costs less and does not survive the loss of its TGW's region.

---

---

## Next steps

- [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md)
- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Transit Gateway use cases](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
