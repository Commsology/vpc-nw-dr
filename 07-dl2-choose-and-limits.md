# Choose a Direct Link 2 design and check its limits

Decide whether DR must survive losing either region, pick a Direct Link 2 design, then check the known problems, quotas and Transit Gateway recovery targets.

![Option B, the lower-cost design: one Direct Link per region on one global Transit Gateway](./diagrams/dual-region-dl.drawio.svg)

[Download the diagram](./diagrams/dual-region-dl.drawio.svg) of Option B, which does not survive the loss of its Transit Gateway's region. Bold items are built for DR; grey items already exist. The numbered key is in the picture.

## Before you begin

Read the two option pages first: [options A and B](./04-dl2-options-a-and-b.md) and [options C and D](./05-dl2-options-c-and-d.md).

## Terms used on this page

| Term | Meaning |
|---|---|
| **Direct Link 2 (DL2)** | IBM Cloud's private circuit service. It carries layer 3 traffic and uses only BGP. |
| **BGP** | Border Gateway Protocol, which exchanges routes between your router and IBM's. |
| **CER** | Customer-edge router, the router on your side of the circuit. |
| **TGW** | IBM Cloud Transit Gateway. A global TGW spans regions; a local TGW stays in one. |
| **`/32` flip** | Advertising a single-host route so one VM's traffic moves to the DR site. |
| **MACsec** | A layer 2 encryption standard. Direct Link Dedicated supports it at selected PoPs. |
| **VRF** | Virtual routing and forwarding, a separate routing table. Direct Link 2 puts your account in a VRF. |
| **ECMP** | Equal-cost multi-path routing, which spreads traffic over several equal paths. |
| **BFD** | Bidirectional Forwarding Detection, a fast check that a BGP neighbour is still alive. |
| **Redundancy group** | A set of global Transit Gateways, at most one per region, that operate together. |
| **Graceful Restart** | A BGP feature that keeps routes while a neighbour restarts. It can delay BFD failover. |

---

## Decision tree

```
Q1: Are prod and DR in different IBM Cloud regions?
    │
    ├── No → the loss of that region takes both sites. Consider
    │        single-DL + VPN backup (Option C). Skip to Q3.
    │
    └── Yes → continue.

Q2: Must the design survive the loss of either region?
    │
    ├── Yes → Option D (a global TGW and a DL in each region).
    │         To be confirmed with IBM Support before you size it.
    │         Until IBM confirms it, no design here is confirmed to
    │         survive the loss of either region. Skip to Q3.
    │
    └── No  → continue to Q2.5.

Q2.5: Can a second physical DL be cost-justified?
    │
    ├── No  → Option C (single DL + VPN backup). Document the throughput
    │         constraint during DL outage in the DR runbook.
    │
    └── Yes → Option B (dual DL, one per region, one global TGW).

Options B and C do not survive the loss of the region that hosts
their TGW. For Option B, the options A and B page shows what happens
for each hosting region.

Q3: Is MACsec compliance required?
    │
    ├── No  → Connect or Dedicated; Connect typically faster + cheaper.
    │
    └── Yes → Dedicated only, in a MACsec-supporting PoP
              (Chennai, Dallas, Madrid, Montreal, Toronto, Mumbai).

Q4: Do you need >10 Gbps single-flow throughput?
    │
    ├── No  → Connect is fine (sub-divides cleanly into VXCs).
    │
    └── Yes → Dedicated 100 Gbps (selected PoPs) or aggregate multiple Connects.

Q5: Lead time tolerance?
    │
    ├── Tight (days) → Connect with an existing partner.
    │
    └── Slack (weeks) → either; Dedicated is the long pole if chosen.
```

---

## Gotchas

| Gotcha | Detail | Mitigation |
|---|---|---|
| **No BGP communities, MED, local-pref on IBM side** | Only AS-prepend works on IBM's side | Engineer all IBM-direction TE via prepend; do other tricks on your CER side |
| **First-to-advertise tie-break** | When AS path lengths are equal, IBM prefers the oldest learned BGP session | Don't rely on equal-length path selection; always make one side longer via prepend |
| **ECMP reality** | "ECMP across two DLs" works *into* IBM Cloud, not *out of* it. Two 10G DLs ≠ 20G | Don't size for ECMP gain; treat second DL as failover capacity, not bandwidth aggregation |
| **MTU 1500 cap on standard DL** | VPC supports 9000 internally but DL traffic is 1500 | Size TCP MSS, plan replication throughput |
| **MACsec PoP availability** | Six PoPs only as of latest doc | Check live PoP list before architecting |
| **BFD + Graceful Restart conflict** | IBM has GR helper enabled. If your CER also has GR, BFD-detected failures wait 300s before route withdrawal | Disable GR on your CER for this BGP session, or accept slow failover |
| **No IPv6 BGP** | Session is IPv4 only — even for v6 traffic | Plan a small IPv4 management range for the link |
| **No QoS** | IBM cannot guarantee DSCP/MPLS class treatment end-to-end | Use a private-MPLS overlay from your carrier, not DL, if you need QoS |
| **DL Dedicated is access-mode** | No 802.1Q on the IBM-side switchport | Use Connect (VXC per VLAN) or buy more Dedicated ports for multiple VLANs |
| **Cannot backhaul** | IBM forbids using the IBM backbone to carry traffic between two on-prem sites | Don't design "site-to-site via IBM PoPs"; use your own WAN |
| **VRF conflict with IBM SSL/IPsec VPN** | DL2 forces your account into a VRF; IBM's managed SSL/IPsec VPN services aren't VRF-compatible | Run your own VPN on a VSI, or use VPN-for-VPC with VRF caveats |
| **Lead time** | 30–60 days end-to-end; carrier circuit is the long pole | Order both DLs together — can't compress with money |
| **Billing onset** | Billing starts when BGP comes up OR 30 days post-order, whichever first | Don't sit on a half-built circuit |
| **ASN reservations** | Long blocked-list including IBM's `13884` and some 4-byte ranges | Pick once, check against the reserved list |
| **Connect 100 Mbps caveat** | Not available with Equinix Exchange or Connect Equinix | Step up to 200 Mbps or use a different partner |
| **One global TGW per VPC** | IBM's planning page allows a VPC, DL or classic network **multiple local** TGWs and **a single global** TGW. A second global attachment has been rejected with `invalid_state: The requested network is already connected to an existing transit gateway`. That rule is on IBM's [planning page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips). IBM's [use case 11](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns) shows VPCs on two global gateways in a redundancy group. | A second-purpose global TGW outside a redundancy group cannot share a hub VPC with the production global TGW. Confirm with IBM Support before you size [Option D](./05-dl2-options-c-and-d.md). |

---

## Layering on the same-CIDR `/32` pattern

Adding Direct Link 2 to a working same-CIDR design changes only the connections, the route filters on the Direct Link side and the AS-path prepending. The VPC filters, the `/32` routes and the withdraw-before-advertise order stay the same. [Filter Direct Link and Transit Gateway routes for DR](./06-dl2-filters-and-32-routes.md) lists what stays and what is new.

## Limits and quotas

Default limits from IBM's [Transit Gateway quotas and service limits](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-service-limits), read 28 December 2026. Check that page before you size a design. To raise a limit, open an IBM Support case.

| Limit | Default | Bump path |
|---|---|---|
| Transit Gateways | 10 per account, 5 per region | IBM Support case |
| Connections per gateway | 10 VPC, 5 classic, 5 Direct Link | IBM Support case |
| Prefixes per connection | 50 for VPC; 120 for Direct Link, classic and GRE | IBM Support case |
| Connections with prefix filters | 2 per gateway | IBM Support case |
| Prefix filters per connection | 10 | IBM Support case |
| BGP sessions per DL | 1 (one IBM XCR per circuit) | Order more circuits |
| Connect VXCs per partner connection | partner-defined | Through your partner's portal |
| Global TGW attachments per VPC / DL / classic | **1** ([planning page](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)); two shown for VPCs in a redundancy group ([use case 11](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns)) | Confirm with IBM Support (see [Option D](./05-dl2-options-c-and-d.md)) |
| Local TGW attachments per VPC / DL / classic | many ([source](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)) | Quota request if hit |

On a VPC connection, the 50-prefix default limits how many single servers can be failed over at once, because each takes a `/32`. It does not limit how many servers the design holds: in steady state the whole range is one `/24`.

### IBM-published RTO targets for Transit Gateway

These are *targets* IBM publishes for the TGW service, not contractual SLAs. Useful for honest capacity / runbook planning when a customer-side RTO commitment must be met.

| Failure type | IBM-targeted RTO |
|---|---|
| Control plane availability | < 1 hour |
| Data path failover (intra-region) | < 5 min |
| Data path failover (inter-region) | < 15 min |
| Portal / API access | < 1 hour |
| Configuration restoration | < 4 hours |

Source: [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway).

IBM's Transit Gateway HA/DR documentation advises preserving the output of `ibmcloud tg gateways` and `ibmcloud tg connections <id>` as a recovery aid in case full re-creation is needed. Treat these snapshots as part of the backup surface — ideally produced as a CI artefact or read by a drift-detection job, not a manual habit.

IBM does not say which design the inter-region target applies to, and it has not been measured for Option D. IBM's table does not include on-premises BGP convergence. BFD speeds up failure detection, as described in [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md).

---

---

## Next steps

No further pages in this series. Return to [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md).

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Transit Gateway use cases](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-patterns)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
