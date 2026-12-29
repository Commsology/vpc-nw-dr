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
- Same-CIDR `/24` in both VPCs, prefix-filtered at TGW; the production VPC advertises the `/24`, and the DR VPC advertises a `/32` host route only while that server is failed over
- On-prem ASN: `65001` (private 2-byte; not in IBM's blocked list)
- IBM XCR uses ASN **`13884`** by default

## Option A — Dual DL into one PoP, diverse XCRs (cheapest "real" HA)

Two physical DLs land in the **same** PoP but on different cross-connect routers (XCRs). On-prem CER peers with both XCRs.

**Covers:** single XCR failure, single cross-connect cut, single optic fail.
**Doesn't cover:** PoP-wide outage, regional outage, IBM TGW regional outage, Region-A loss.

**BGP design:** AS-prepend on DL-B for symmetric traffic engineering — DL-A active, DL-B standby. Both DLs get the same routes from the one TGW: the `/24`, plus a `/32` for each server that is failed over.

**Cost:** 2× port + 2× cross-connect. Same shape as Option B.

**When to pick:** budget allows two circuits and PoP locality matters more than regional resilience.

---

## Option B — Dual DL, one per region (best fit for prod/DR)

![Option B: one Direct Link per region on one global Transit Gateway, with the production /24 advertised and the DR /24 denied](./diagrams/dual-region-dl.drawio.svg)

Two physical DLs, one terminating in each region's PoP, both attached to the same global TGW.

**Covers:** XCR fail, PoP fail, region-A workload outage, region-B workload outage (the VPC and DL in the failed region).
**Doesn't cover:** **loss of the region hosting the global TGW itself.** Per IBM's [HA/DR docs for Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway), TGW is a *regional* service — global TGWs hold cross-region connections, but the TGW resource lives in one region and goes down with it. If you lose the TGW's home region, the TGW API is unreachable and the prefix filters cannot be changed, so a full failover cannot be run; the runbook breaks at the moment you need it. IBM's published mitigation is a mirrored TGW in a second region — see [Option D](./05-dl2-options-c-and-d.md). Also doesn't cover total IBM Cloud control-plane outage (residual risk; cannot defend against this with cloud-native tooling).

### BGP design — IBM side advertises
- DL-A (Region A PoP): vpc-prod prefixes WITHOUT prepend; vpc-dr prefixes WITH 3× prepend
- DL-B (Region B PoP): vpc-prod prefixes WITH 3× prepend; vpc-dr prefixes WITHOUT prepend

### BGP design — on-prem advertises
- DL-A: no prepend on prefixes that normally exit via Region A's PoP
- DL-B: 3× prepend on those same prefixes (used only when DL-A is down)

### Failover without a BGP change

To fail over a single server:

1. The operator sets `--advertise true` on that server's `/32` route in the DR VPC. Nothing changes on the production side.
2. The TGW adds the `/32` next to the production `/24`.
3. Both DL connections learn the `/32`, because one global TGW serves both.
4. On-premises sends that one address to DR by longest-prefix match. Every other address stays on the production `/24`.
5. Under the Option B prepend rules, the `/32` is a vpc-dr prefix, so DL-B offers the shorter path and carries it.

To roll back, the operator sets `--advertise false` on the same route.

To fail over the whole range, the operator denies the `/24` on the production VPC connection, then removes the deny from the DR VPC connection. The `/24` that on-premises learns now leads to the DR VPC.

Neither failover needs a BGP change. The prepend rules are static, and on-premises follows the routes that the TGW passes on.

**Edge case worth testing:** a partial Region-A failure, where the production VSI is up but on-premises cannot reach PoP-A. On-premises learns nothing from DL-A while that circuit is down. It still learns every route from DL-B, because the global TGW passes them to both DL connections. The AS-prepend on DL-B for production prefixes normally biases against DL-B. With DL-A down, DL-B is the only path, so traffic uses it.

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
