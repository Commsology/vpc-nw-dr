# Plan redundant Direct Link 2 for on-premises to VPC DR

Choose a redundant Direct Link 2 design for private connectivity between on-premises and IBM Cloud VPCs set up for active/passive disaster recovery.

This page is the first of five. It covers what Direct Link 2 is, how it attaches and what it costs. The next pages compare four designs and set the route filters.

![Option B: one Direct Link per region, both attached to one global Transit Gateway](./diagrams/dual-region-dl.drawio.svg)

[Download the diagram](./diagrams/dual-region-dl.drawio.svg) of Option B, the lower-cost design. Bold items are built for DR; grey items already exist. The numbered key is in the picture.

## Before you begin

This page is for network architects choosing private connectivity for a DR design. Read [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md) first. This series covers the connectivity underneath that design.

## Terms used on this page

| Term | Meaning |
|---|---|
| **Direct Link 2 (DL2)** | IBM Cloud's private circuit service. It carries layer 3 traffic and uses only BGP. |
| **BGP** | Border Gateway Protocol, which exchanges routes between your router and IBM's. |
| **CER** | Customer-edge router, the router on your side of the circuit. |
| **TGW** | IBM Cloud Transit Gateway. A global TGW spans regions; a local TGW stays in one. |
| **`/32` flip** | Advertising a single-host route so one VM's traffic moves to the DR site. |
| **Connect and Dedicated** | The two DL2 variants. Connect uses a shared network-to-network interface (NNI) through a partner. Dedicated is a single-tenant cross-connect. |
| **AS-path prepending** | Repeating your autonomous system number in a route so that path looks longer and loses route selection. |
| **PoP** | A Direct Link point of presence, where your circuit enters IBM's network. |
| **BFD** | Bidirectional Forwarding Detection, a fast check that a BGP neighbour is still alive. |

---

## Strategic summary

Direct Link 2 (DL2) is IBM Cloud's L3, BGP-only private-circuit service. It comes in two real variants — **Connect** (shared NNI via a partner) and **Dedicated** (single-tenant fibre cross-connect). DL2 is **not** redundant by itself; redundancy is your responsibility, expressed through how many circuits you order and how you engineer BGP across them.

**The single fact that dominates every redundancy design:** DL2 only honours **AS-path prepending** as a BGP traffic-engineering knob on the IBM side. Local-preference, MED, and BGP communities have **no effect** on IBM's path selection. Anything you want to do beyond AS-prepending has to happen on your customer-edge router (CER), not IBM's.

In this design production advertises one `/24`. A `/32` is added only to fail over a single server (see [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md)). The goal is to survive the loss of either region. The options compare as follows:

- **Designed to meet the goal, to be confirmed with IBM:** **Option D** has a global TGW in each region, each with its own DL. IBM names a mirrored gateway in a second region for protection against a full region loss. IBM's pages differ on whether a VPC can attach to both gateways; read [the check in Option D](./05-dl2-options-c-and-d.md).
- **Lower cost:** **Option B** has one DL per region, both on one global TGW. It does not survive the loss of the region that hosts the TGW. It uses as many ports and cross-connects as Option A. It survives the loss of one PoP, and **a failover needs no BGP changes**.
- **One circuit:** **Option C** is a single DL with VPN backup (close to IBM's TGW use case 10). It suits a case where a second circuit can't be cost-justified. While the DL is down, you have only VPN throughput. It also depends on one TGW in one region.
- **No redundancy:** one DL serving both regions, with no backup, fails with that circuit or its PoP.

---

## What DL2 is

### The two variants

| Trait | **Direct Link Dedicated** | **Direct Link Connect** |
|---|---|---|
| Physical model | Single-tenant fibre cross-connect from your cage / colo to IBM's XCR | Shared NNI between IBM and a partner (Megaport, Equinix, PacketFabric, Cologix, BT, DE-CIX, Console Connect, etc.); you order a Virtual Cross-Connect (VXC) from the partner |
| Termination | IBM PoP **or** IBM Data Center | IBM PoP only |
| Optics | 1Gig-LX or 10Gig-LR, 1310 nm | None on your side; partner runs the optic |
| Smallest commit | 1 Gbps port (sub-divided into VLANs) | 50 Mbps per Connect (typically — partner-dependent) |
| MACsec | Selected PoPs (Chennai, Dallas, Madrid, Montreal, Toronto, Mumbai) | Not available |
| Lead time | 30–60 days | 1–7 days (partner-dependent) |
| Cost shape | Higher fixed; same regardless of utilisation | Lower fixed + per-Connect; partner adds markup |
| When to pick | Compliance / MACsec / >10 Gbps / single-tenant requirement | Fastest path to up-and-running; flexible bandwidth |

DL2 is the only variant that supports VPC connectivity, BFD, BGP MD5 via Secrets Manager, editable BGP IP and ASN, Transit Gateway attachment, MACsec on Dedicated, and fully-automated single-click ordering with major partners. Direct Link on Classic is in maintenance mode; order new connectivity as DL2.

### BGP feature set (the engineering surface)

| Feature | Supported? | Notes |
|---|---|---|
| eBGP | ✅ | The only routing protocol on DL2 — no static routes |
| BGP MD5 | ✅ | Custodial via IBM Secrets Manager |
| BFD | ✅ | 300 ms / 3-multiplier minimum; sub-second failover detection |
| AS-path prepend (your side, advertising to IBM) | ✅ | Works |
| AS-path prepend (IBM side, advertising to you) | ✅ | Works |
| **Local-preference (IBM side)** | ❌ | Your CER can use it locally; IBM ignores it |
| **MED (IBM side)** | ❌ | Same caveat |
| **BGP communities** | ❌ | Not implemented on IBM XCR |
| Graceful Restart | ✅ (helper enabled on IBM side) | Conflicts with BFD-fast-failover unless you disable GR on your CER |
| IPv6 BGP | ❌ | BGP session is IPv4-only; you must give an IPv4 `/30` even for v6 traffic |
| Multi-hop eBGP | ❌ | Single-hop only — your CER must peer directly with the XCR |
| Route refresh | ✅ | Standard BGP capability |

### MTU

- **DL2 standard:** 1500-byte MTU end-to-end. Even though VPC supports 9000-byte jumbo internally, traffic over DL is 1500.
- **DL Dedicated Hosting (legacy variant):** 9000-byte jumbo if both ends agree.

For replication-heavy DR workloads, plan TCP MSS accordingly. DL2 standard is fine for SSH-based replication (RMM); jumbo is only worth pursuing if you're bulk-streaming over the WAN.

---

## How DL attaches — VPC vs TGW termination

DL2 can terminate **directly on a VPC** or **on a Transit Gateway**. Both are supported, but the choice has long-tail consequences:

| | DL → VPC directly | DL → TGW |
|---|---|---|
| Reach across regions | No — single VPC | **Yes** with global TGW |
| Reach to other VPCs in same region | No — only the attached VPC | Yes — all TGW-attached VPCs |
| Filter visibility into VPC | Custom routing table on the VPC | TGW connection prefix filter |
| Number of DLs per attachment | 1:1 | Many DLs, one TGW |
| Fits active/passive DR | ❌ — needs cross-region | ✅ |

**For our DR design: always TGW termination.** The whole point of the design is an attachment that reaches both prod and DR; DL→VPC direct can't reach the DR VPC in a different region.

---

## Pricing (shape, not numbers)

IBM doesn't publish per-port rate cards in the docs — get a quote from the cost estimator or your IBM rep. The shape is:

```
Two billing modes, switchable on a live link:

  Metered:   monthly port fee  +  per-GB egress over the link
  Unmetered: higher monthly port fee  +  no per-GB charge (flat)
```

**Not** in the IBM bill (you handle these separately):
- **Cross-connect / virtual circuit** — your provider (Equinix, Megaport, etc.) or colo bills the meet-me-room cross-connect.
- **Last-mile circuit** — your carrier from your premises to the PoP.
- **Secrets Manager** — separate IBM service for MD5 / MACsec key custody.

**Connect is typically cheaper per-Mbps than Dedicated** because the partner amortises the IBM-side NNI across many tenants. You pay the partner too, but partner markups vary.

**Global routing is free on DL2** (it was a recurring monthly add-on on DL Classic). One of the strongest economic reasons to migrate any remaining Classic links.

---

---

## Next steps

- [Compare Direct Link 2 options A and B for VPC DR](./04-dl2-options-a-and-b.md)
- [Compare Direct Link 2 options C and D for VPC DR](./05-dl2-options-c-and-d.md)
- [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md)
- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
