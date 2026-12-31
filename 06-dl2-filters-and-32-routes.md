# Filter Direct Link and Transit Gateway routes for DR

Place route filters on Direct Link and Transit Gateway so on-premises learns the active site's /24, plus a /32 only for each failed-over server.

![Filters between on-premises and the VSI: Direct Link route filters, Transit Gateway connection filters and the VPC route advertise flag](./diagrams/filter-and-32-layering.drawio.svg)

[Download the diagram](./diagrams/filter-and-32-layering.drawio.svg). Bold items are built for DR; grey items already exist. The numbered key is in the picture.

## Before you begin

Read [Design same-CIDR active/passive DR with RackWare on VPC](./01-dr-with-rmm.md) for the `/32` pattern and [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) for the connectivity.

## Terms used on this page

| Term | Meaning |
|---|---|
| **Direct Link 2 (DL2)** | IBM Cloud's private circuit service. It carries layer 3 traffic and uses only BGP. |
| **BGP** | Border Gateway Protocol, which exchanges routes between your router and IBM's. |
| **CER** | Customer-edge router, the router on your side of the circuit. |
| **TGW** | IBM Cloud Transit Gateway. A global TGW spans regions; a local TGW stays in one. |
| **`/32` flip** | Advertising a single-host route so one VM's traffic moves to the DR site. |
| **DL route filter** | A Direct Link rule, with a prefix and GE and LE length bounds, that decides which prefixes are announced. It is not a firewall. |
| **TGW prefix filter** | A rule on a Transit Gateway connection that permits or denies a prefix. |
| **GE and LE** | Greater-or-equal and less-or-equal bounds on prefix length in a filter rule. |
| **`advertise`** | A VPC custom-route flag. When `true`, the route is sent to the attached Transit Gateway connection. |

---

Three independent filtering layers between an on-prem device and a VPC VSI:

```
[on-prem CER]   ──  DL route filters  ──   [IBM XCR]
[IBM XCR]       ──                    ──   [global TGW]   ← TGW connection prefix filter (DL connection)
[global TGW]    ──                    ──   [VPC]          ← TGW connection prefix filter (VPC connection)
[VPC]           ──  egress RT route w/ advertise=true  ──  [TGW]
```

### What each filter controls

1. **DL route filters** (per IBM Cloud docs `dl-filter-routes`):
   - **Import filters:** routes IBM learns from your CER. Denied routes never enter the DL routing table.
   - **Export filters:** routes IBM advertises to your CER. Denied routes are kept on IBM side but not announced.
   - Same shape as TGW prefix filters: prefix + GE/LE.
   - First-match semantics; default action applies if no rule matches.
   - **Not a firewall.** Affects only which prefixes are *announced*, not which packets are *forwarded*.

2. **TGW prefix filters on the DL connection:**
   - Filter prefixes **into** the TGW. The DL connection can see all prefixes the TGW already knows from VPCs / GREs / other connections.
   - There is **no "outbound from TGW to DL"** filter — you cannot hide a TGW-known prefix from the DL connection at this layer; you must hide it at the **VPC connection** prefix filter or at the **DL export** filter.

3. **TGW prefix filters on the VPC connections** (the existing same-CIDR design):
   - `--action deny --prefix 10.50.10.0/24 --ge 24 --le 24` — blocks the overlapping `/24` from entering TGW. It sits on the DR connection in normal operation, and on the production connection during a full failover.
   - `--action permit --prefix 10.50.10.0/24 --ge 32 --le 32 --before <deny-id>` — lets the `/32`s through. It is added on the DR connection for single-server failover, and can stay in place afterwards.
   - **These remain unchanged when DL is added.** The same-CIDR design is independent of the on-prem connectivity layer.

### Walkthrough: steady state and failover

In steady state, production advertises one route for the whole range, `10.50.10.0/24`, and no `/32` is advertised. The deny `/24` on the DR connection keeps the DR copy out of the TGW.

On-premises learns these prefixes from the Direct Link:

| Prefix | Why |
|---|---|
| `10.50.10.0/24` from vpc-prod | The VPC address prefix is advertised to the TGW; the production connection has no filter; the DL connection sees it; IBM exports it to the CER. |
| `10.50.10.0/24` from vpc-dr | **Blocked** by the deny `/24` on the DR connection. |
| `10.50.10.15/32` | Not advertised by either VPC. |
| Other VPC prefixes (hub, mgmt) | Inherited via TGW unless filtered. Use DL export filter or TGW deny on those VPC connections if you want narrower visibility. |

**Single-server failover** — the `/32` is advertised in vpc-dr:

| Prefix | Where it now comes from |
|---|---|
| `10.50.10.15/32` | DL learns it from vpc-dr (via TGW). On-prem now sends that address to the DR side. |
| `10.50.10.0/24` | Still from vpc-prod. Every other address stays on production. |

**Full failover** — the `/24` is denied on the production connection and the deny is removed from the DR connection:

| Prefix | Where it now comes from |
|---|---|
| `10.50.10.0/24` | DL learns it from vpc-dr (via TGW). |

**No DL-side filter changes are needed for either failover.** With the permit `/32` rule in place, a single-server failover changes only the DR VPC routing table. A full failover changes only the TGW prefix filters on the VPC connections.

### Equal-length path tie-break

IBM doc on AS prepends notes: *"If duplicate route prefixes are received with the same AS path length from different origin routers, IBM Cloud gives preference to the oldest route received."*

For a full failover this applies to the `/24`. If the DR `/24` is let in before the production `/24` is denied, both VPCs offer the same prefix. TGW will then keep the **prod-side entry** because it learned that one first. **Your runbook ordering — deny production first, allow DR second — matters in production.** A brief overlap can go unnoticed in a lab with no real load; in production it is the failure mode that recreates the same-CIDR collision the design exists to prevent.

A single-server failover has no such overlap, because production advertises no `/32`.

---


## Layering on the same-CIDR `/32` pattern

To put it together — what changes vs. what stays the same when you add DL2 to a working same-CIDR DR setup:

**Stays the same** (DL is transparent to these):
- TGW VPC-connection prefix filters (deny `/24` on the standby side, permit `/32`s on the DR side)
- `/32` VPC custom routes, set to `advertise=true` only while a server is failed over
- The three operational states (steady / DR-test / full failover) and the runbook flips
- RMM placement, replication architecture, mgmt-plane CIDRs
- The withdraw-before-advertise ordering

### What's new
- **DL connections on the TGW** — one or two extra connections; plain VPC-style attachments otherwise
- **DL route filters (export side)** — optionally narrow what on-prem learns; usually let the VPC-connection deny-`/24`/permit-`/32` do the filtering and treat DL as transparent
- **AS-prepend on the IBM side** for traffic engineering (the preference for DL-A over DL-B in Options B and D)
- **AS-prepend on the on-prem CER** for the matching customer-side preference

In [Option D](./05-dl2-options-c-and-d.md), the VPC connection filters exist on both Transit Gateways, so you make each filter change twice.

### What you don't need to add
- DL-side filtering for the `/24` collision — already handled at the VPC connections
- Any per-VM DL configuration — `/32`s flow through naturally on `--advertise true`

---

---

## Next steps

- [Choose a Direct Link 2 design and check its limits](./07-dl2-choose-and-limits.md)

## Where these come from

- IBM Cloud, [Planning your IBM Cloud Transit Gateway deployment](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-helpful-tips)
- IBM Cloud, [Understanding HA and DR for IBM Cloud Transit Gateway](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-ha-dr-transit-gateway)
- IBM Cloud, [Direct Link documentation](https://cloud.ibm.com/docs/dl)
