# Compare Direct Link 2 options A and B for VPC DR

Compare two redundant Direct Link 2 designs for same-CIDR DR: two circuits into one PoP, and one circuit per region on a shared global Transit Gateway.

![Option A: on-premises reaches two Direct Link gateways in one point of presence, both ending on a global Transit Gateway that connects vpc-prod and vpc-dr](./diagrams/option-a-one-pop.drawio.svg)

[Download the diagram](./diagrams/option-a-one-pop.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

![Option B: on-premises reaches a Direct Link gateway in the London point of presence and another in Frankfurt, both ending on a global Transit Gateway that connects vpc-prod and vpc-dr](./diagrams/dual-region-dl.drawio.svg)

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
- Same-CIDR `/24` in both VPCs, prefix-filtered at TGW; active site advertises a `/32` host route
- On-prem ASN: `65001` (private 2-byte; not in IBM's blocked list)
- IBM XCR uses ASN **`13884`** by default

## Option A — Dual DL into one PoP, diverse XCRs (cheapest "real" HA)

Two physical DLs land in the **same** PoP but on different cross-connect routers (XCRs). On-prem CER peers with both XCRs.

**Covers:** single XCR failure, single cross-connect cut, single optic fail.
**Doesn't cover:** PoP-wide outage, regional outage, IBM TGW regional outage, Region-A loss.

**BGP design:** AS-prepend on DL-B for symmetric traffic engineering — DL-A active, DL-B standby. Both DLs see the active site's `/32` from the same TGW.

**Cost:** 2× port + 2× cross-connect. Same shape as Option B.

**When to pick:** budget allows two circuits and PoP locality matters more than regional resilience.

---

## Option B — Dual DL, one per region (best fit for prod/DR)

![Option B: one Direct Link per region on one global Transit Gateway, with the production /32 advertised and the DR /32 silent](./diagrams/dual-region-dl.drawio.svg)

Two physical DLs, one terminating in each region's PoP, both attached to the same global TGW.

**Covers:** XCR fail, PoP fail, region-A workload outage, region-B workload outage (the VPC and DL in the failed region).
**Doesn't cover:** **loss of the region hosting the global TGW itself.** Per IBM's [HA/DR docs for Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway), TGW is a *regional* service — global TGWs hold cross-region connections, but the TGW resource lives in one region and goes down with it. If you lose the TGW's home region, the TGW API is unreachable and the `/32` flip cannot be executed; the runbook breaks at the moment you need it. IBM's published mitigation is a mirrored TGW in a second region — see [Option D](./05-dl2-options-c-and-d.md). Also doesn't cover total IBM Cloud control-plane outage (residual risk; cannot defend against this with cloud-native tooling).

### BGP design — IBM side advertises
- DL-A (Region A PoP): vpc-prod prefixes WITHOUT prepend; vpc-dr prefixes WITH 3× prepend
- DL-B (Region B PoP): vpc-prod prefixes WITH 3× prepend; vpc-dr prefixes WITHOUT prepend

### BGP design — on-prem advertises
- DL-A: no prepend on prefixes that normally exit via Region A's PoP
- DL-B: 3× prepend on those same prefixes (used only when DL-A is down)

### Failover during a `/32` flip (the elegant property)

1. Operator runs the existing `/32` flip: `--advertise true` on the dr-side route, `--advertise false` on the prod-side route.
2. TGW reconverges.
3. **The DL-A connection no longer learns the `/32` from prod** (prod isn't advertising it anymore).
4. **The DL-B connection now learns the `/32` from dr** (dr is advertising it).
5. On-prem still receives the `/32`, but only via DL-B. Traffic shifts to DL-B automatically.
6. **No BGP-config change needed during cutover.** AS-prepend rules are static; the path selection follows the TGW route propagation, which follows the `/32` flip.

This is why Option B is the best fit: failover automation is *less* code than Option A because the network design directly drives DL path selection.

**Edge case worth testing:** Partial Region-A failure where the prod VSI is up but the on-prem PoP-A reachability is broken. On-prem won't learn the `/32` from DL-A (circuit down). Will it learn from DL-B? Yes — global TGW propagates the `/32` to both DL connections. AS-prepend on DL-B for prod prefixes biases against DL-B normally, but with DL-A down, DL-B becomes the only path, and the longer AS-path is the only AS-path. Failover happens.

**Cost:** 2× port + 2× cross-connect. Same shape as Option A but vastly better blast radius.

---

---

## Next steps

- [Compare Direct Link 2 options C and D for VPC DR](./05-dl2-options-c-and-d.md)
- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
