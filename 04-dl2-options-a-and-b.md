# Compare Direct Link 2 options A and B for VPC DR

Compare two Direct Link 2 designs for DR: two circuits into one PoP, or one per region. Neither survives losing its gateway's region.

![Option A: on-premises reaches two Direct Link gateways in one point of presence, both ending on a global Transit Gateway that connects vpc-prod and vpc-dr](./diagrams/option-a-one-pop.drawio.svg)

[Download the diagram](./diagrams/option-a-one-pop.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

![Option B: on-premises reaches a Direct Link gateway in the Frankfurt point of presence and another in London, both ending on a global Transit Gateway that connects vpc-prod and vpc-dr](./diagrams/dual-region-dl.drawio.svg)

[Download the diagram](./diagrams/dual-region-dl.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

## Before you begin

Read [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) first.

## Terms used on this page

| Term | Meaning |
|---|---|
| **Direct Link 2 (DL2)** | IBM Cloud's private circuit service. It carries layer 3 traffic and uses only BGP. |
| **BGP** | Border Gateway Protocol, which exchanges routes between your router and IBM's. |
| **CER** | Customer-edge router, the router on your side of the circuit. |
| **TGW** | IBM Cloud Transit Gateway. A global TGW spans regions; a local TGW stays in one. |
| **`/32` flip** | Advertising a single-host route so one VM's traffic moves to the DR site. |
| **XCR** | Cross-connect router, the IBM router a Direct Link circuit lands on. |
| **AS-path prepending** | Repeating your autonomous system number in a route so that path looks longer and loses route selection. |
| **PoP** | A Direct Link point of presence, where your circuit enters IBM's network. |

---

## Assumptions

Both options assume:
- `vpc-prod` in Region A (for example eu-de, Frankfurt), `vpc-dr` in Region B (for example eu-gb, London)
- Both VPCs attached to one **global** Transit Gateway
- Same-CIDR `/24` in both VPCs, prefix-filtered at TGW; the production VPC advertises the `/24`, and the DR VPC advertises a `/32` host route only while that server is failed over
- On-prem ASN: `65001` (private 2-byte; not in IBM's blocked list)
- IBM XCR uses ASN **`13884`** by default

## Option A: two Direct Links, one PoP

Two physical DLs land in the **same** PoP but on different cross-connect routers (XCRs). On-prem CER peers with both XCRs.

**Covers:** single XCR failure, single cross-connect cut, single optic fail.
**Doesn't cover:** PoP-wide outage, regional outage, IBM TGW regional outage, Region-A loss.

**BGP design:** AS-prepend on DL-B for symmetric traffic engineering — DL-A active, DL-B standby. Both DLs get the same routes from the one TGW: the `/24`, plus a `/32` for each server that is failed over.

**Cost:** 2× port + 2× cross-connect. Same shape as Option B.

**When to pick:** budget allows two circuits and PoP locality matters more than regional resilience.

---

## Option B: one Direct Link per region

Option B is the lower-cost design. It does not survive the loss of the region that hosts its Transit Gateway.

![Option B: one Direct Link per region on one global Transit Gateway, with the production /24 advertised and the DR /24 denied](./diagrams/dual-region-dl.drawio.svg)

Two physical DLs, one terminating in each region's PoP, both attached to the same global TGW.

**Covers:** the failure of one XCR or one PoP. It is also expected to cover the loss of a region that does not host the TGW.
**Doesn't cover:** the loss of the region that hosts the TGW, or a total IBM Cloud control plane outage.

### Which region hosts the Transit Gateway

IBM's [HA and DR page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway) calls Transit Gateway "a regional service". A global TGW can connect VPCs in other regions, but it is still created in one region. If that region is lost, both DL connections are expected to lose their routes to both VPCs. This outcome is inferred from IBM's description and has not been tested.

The region that hosts the TGW decides which loss the design survives. The outcomes in this table are also inferred, not tested.

| TGW hosted in | Production region is lost | DR region is lost |
|---|---|---|
| Production region | The TGW is lost with production, and failover to DR cannot be run on it. | On-premises still reaches production. There is no DR site until the region returns. |
| DR region | On-premises reaches the DR VPC through DL-B, after the full failover. | On-premises is cut off from a healthy production. |

*Table: what happens in Option B when a region is lost, by the region that hosts the TGW.*

A TGW hosted in the DR region leaves a failover possible when the production region is lost. The cost is that losing the DR region cuts on-premises off from production.

For a regional failure, IBM says it restores the service "as quickly as possible" and that gateway instances are restored as part of that process. IBM also makes you responsible for "being ready to re-create an instance of the service in a new region". Until the gateway is restored or re-created, expect the outcome in the table.

### BGP design — IBM side advertises

Set the preference by circuit, not by VPC. Production and DR use the same addresses, so a prefix does not show which VPC it came from. IBM's [AS prepend setting](https://cloud.ibm.com/apidocs/direct_link) selects routes by direction (import or export) and by prefix, and IBM's documentation describes no way to select them by VPC.

- DL-A (Region A PoP): no prepend
- DL-B (Region B PoP): an export prepend of length 3 with no prefix list, so that it applies to every prefix

DL-A is active and DL-B is standby. IBM says [three or more prepends](https://cloud.ibm.com/docs/dl?topic=dl-models-for-diversity-and-redundancy-in-direct-link) ensure a significant difference.

> **Not yet tested.** This preference rule comes from IBM's documentation. It has not been tested on live Direct Links, so which circuit on-premises traffic uses in steady state, after a failover and with DL-A down is not yet proved.

### BGP design — on-prem advertises
- DL-A: no prepend
- DL-B: 3× prepend on every prefix (used only when DL-A is down)

### Failover without a BGP change

To fail over a single server:

1. The operator sets `--advertise true` on that server's `/32` route in the DR VPC. Nothing changes on the production side.
2. The TGW adds the `/32` next to the production `/24`.
3. Both DL connections learn the `/32`, because one global TGW serves both.
4. On-premises sends that one address to DR by longest-prefix match. Every other address stays on the production `/24`.
5. Both circuits offer the `/32`. DL-A has the shorter AS path, so DL-A carries it, and the global TGW passes the traffic on to the DR region.

To roll back, the operator sets `--advertise false` on the same route.

To fail over the whole range, the operator denies the `/24` on the production VPC connection, then removes the deny from the DR VPC connection. The `/24` that on-premises learns now leads to the DR VPC.

### Which Direct Link carries traffic after a failover

Neither the single-server failover nor the whole-range failover needs a BGP change. The prepend rules are static, and on-premises follows the routes that the TGW passes on. Which circuit carries traffic from on-premises into IBM Cloud then depends on whether DL-A is still up.

- **DL-A is down.** The PoP in Region A is lost, or on-premises cannot reach it. This can happen whether the rest of Region A is lost or the production servers are still up. On-premises learns nothing from DL-A while that circuit is down. It still learns every route from DL-B, because the global TGW passes them to both DL connections.

    DL-B is the only path, so traffic enters through DL-B and return traffic leaves through it. The prepend on DL-B has no effect, because no shorter path is left. The global TGW passes the traffic to the DR VPC for the addresses that have failed over, and to the production VPC for the rest. If the whole of Region A is lost, this case holds only when the TGW is hosted outside Region A.

- **DL-A is still up.** Single servers have failed over, or the whole range has, and the PoP in Region A still works. Both circuits offer the routes, and DL-A has the shorter AS path. Traffic for the DR VPC therefore enters through DL-A and crosses to the DR region on the global TGW. An on-premises router that sets a local preference overrides AS path length, and then that preference decides the circuit.

    To make traffic enter through DL-B instead, you have to change the BGP preference, for example by swapping the export prepends on the two Direct Links. Swap the on-premises prepends too, so that return traffic uses the same circuit.

Both cases depend on the global TGW. IBM describes the TGW as a [regional service](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway). If the region that hosts it is lost, both circuits are expected to lose their routes to the VPCs; this is inferred from IBM's description.

[Option D](./05-dl2-options-c-and-d.md) places a TGW in each region for that case. It is to be confirmed with IBM, and its section states what to ask.

**Cost:** 2× port + 2× cross-connect, as many as Option A. Unlike Option A, Option B still has a working circuit when one PoP is lost. [Option D](./05-dl2-options-c-and-d.md) costs more, because it adds a second global TGW and its connections.

---

---

## Next steps

- [Compare Direct Link 2 options C and D for VPC DR](./05-dl2-options-c-and-d.md)
- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
- IBM Cloud, [Models for diversity and redundancy in Direct Link](https://cloud.ibm.com/docs/dl?topic=dl-models-for-diversity-and-redundancy-in-direct-link)
- IBM Cloud, [Direct Link API reference](https://cloud.ibm.com/apidocs/direct_link)
