# Design same-CIDR active/passive DR with RackWare on VPC

Design disaster recovery between two IBM Cloud VPCs that share one subnet range, using RackWare RMM to replicate and Transit Gateway routes to fail over.

![Same-CIDR DR topology: a VPN client reaches a global Transit Gateway, which routes 10.50.10.0/24 to vpc-prod while vpc-dr holds the same range with RackWare RMM beside it](./diagrams/same-ip-topology.drawio.svg)

[Download the diagram](./diagrams/same-ip-topology.drawio.svg). Bold items are the DR design; grey items are the existing access path. The numbered key is in the picture. Numbers 1 to 4 are the Transit Gateway, the production VSI, the DR VSI and RackWare RMM.

## Before you begin

This page is for solution engineers and customer DR architects. You need a working knowledge of IBM Cloud VPC, Transit Gateway and RackWare RMM. Two companion pages build on it:

- [Build a same-CIDR DR prototype on IBM Cloud VPC](./02-tutorial.md) runs the design with a script.
- [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) covers redundant private connectivity.

## Terms used in this page

| Term | Meaning |
|---|---|
| **`/32` advert** | A VPC custom route with a single-host destination (`10.50.10.15/32`) and `advertise=true`, propagated to the attached TGW connection. The lever for selective failover. |
| **Auto-advert** | A VPC's address-prefix CIDR is automatically advertised to TGW unless filtered out. The reason both VPCs would collide on the `/24` without a filter. |
| **DR test** | Operationally: a deliberate, time-bounded failover of selected VMs (typically one or a handful) to validate that DR works. Fully reversible. |
| **Full failover** | Withdrawal of the entire `/24` from prod and advertisement from DR. Either planned (cutover) or unplanned (incident). |
| **Mgmt plane** | The non-overlapping CIDRs (`10.61/10.62`) and the second NIC on each test VSI; RMM operates here. |
| **Pattern A / B** | RackWare's two replication architectures: A = staged sync (image on RMM ZFS), B = host sync (image streams to target). |
| **PNAC** | Primary Network Attachment — the modern IBM Cloud VPC NIC model (vs. legacy `--primary-network-interface`). |
| **Prefix filter** | A per-TGW-connection ACL on advertised prefixes. Action `permit` or `deny`, plus `--ge`/`--le` length bounds. |
| **Production plane** | The colliding `10.50.10.0/24` — what failover actually routes around. |
| **RMM** | RackWare Management Module — the single-VM appliance that drives replication and orchestrates DR. |
| **TGW** | Transit Gateway — IBM Cloud's regional/global L3 router that interconnects VPCs (and DLs, and classic, and GREs). |

---

## 1. What this gives you

Two outcomes a customer can demonstrate in their own account:

1. **Selective `/32` failover** — pick *one* VM (or a handful) and route just those IPs to the DR site. The rest of the subnet stays on prod. Used for: weekly DR fire-drills, partial application failover, single-VM forensic tests, "we want to prove DR works without taking the business down."
2. **Full `/24` flip** — withdraw the whole subnet from prod, advertise it from DR. Used for: a real disaster, a planned migration window, or as the final state of a tested failover.

Both work because the two VPCs hold the **same** production CIDR (`10.50.10.0/24` in this prototype). Failover preserves IPs end-to-end — no DNS dance, no client reconfiguration, no in-application IP awareness. Listeners, certificates, hardcoded backend URLs, AD service principal names: all unchanged.

### How this design differs from native multi-VPC DR

| Concern | Native multi-VPC DR | This pattern |
|---|---|---|
| IPs on failover | New IPs in DR VPC; clients must re-resolve | **Same IPs preserved** |
| Granularity | Whole VPC or nothing | **Per-VM via `/32` advert** |
| Replication | Customer's problem | **RackWare RMM** syncs source→target on a schedule |
| Test cadence | Disruptive | Non-disruptive: advertise one `/32`, verify, withdraw |
| Cutover orchestration | DNS, NLB, WAF, app config | One API flip — `--advertise true` |

The pattern needs network design discipline: TGW prefix filters and pre-staged `/32` routes. In normal operation production advertises one route for the whole range, the `/24`, and no `/32` is advertised. In return, a DR test is a change to `advertise` on selected routes.

---

## 2. The same-CIDR design — primer

### 2.1 Topology

The topology diagram at the top of this page shows the layout.

Two VPCs in different regions, both holding `10.50.10.0/24`. They attach to a **global** Transit Gateway. Without intervention TGW would reject the second `/24` it sees (overlap), which is why the design exists: a **prefix filter** on the standby VPC's connection controls which prefix lengths are accepted from it. In normal operation the DR connection denies the `/24`, and the production connection has no filter.

A laptop reaches `10.50.10.x` over a VPN that attaches to a Transit Gateway, and from there to whichever side currently advertises that destination. The prototype in [Build a same-CIDR DR prototype on IBM Cloud VPC](./02-tutorial.md) uses OpenVPN on a Classic VSI and two local Transit Gateways for this path, and keeps one global Transit Gateway between the two VPCs.

### 2.2 The three building blocks

The design is three mechanisms working together:

1. **TGW prefix filter — deny `/24`** on the dr connection (and on prod when failed over). The colliding `/24` never enters the TGW route table from the standby side.
2. **TGW prefix filter — permit `/32`** on the side that wants to advertise individual host routes. The permit rule is ordered ahead of the deny rule so it matches first.
3. **VPC custom route with `advertise=true`** for each `/32` you want failed over. The route lives in the VPC's egress routing table and gets propagated to the attached TGW connection — *unless* the connection's prefix filter blocks it.

Failover is a **flip of `advertise=true|false` on a small number of routes plus a filter swap**, not a redeployment.

### 2.3 Network and management planes

The "production plane" — the colliding `10.50.10.0/24` — is what failover routes around. But RackWare RMM needs to keep the DR target VSI in sync with the prod source VSI. RMM cannot reach the DR target via its production IP because that IP collides with prod.

Solution: a second NIC on every test VSI, attached to a **management subnet** with a *non-overlapping* CIDR per VPC.

- vpc-prod mgmt: `10.61.10.0/24`
- vpc-dr   mgmt: `10.62.10.0/24`

These auto-advertise to the TGW (no filters; no collision). RMM uses mgmt IPs to talk to source and target. The production-plane IPs are never used by RMM. This mirrors RackWare's published guidance (Prerequisites doc §4): **the network containing the source servers is isolated from the network containing the target servers — RMM is the only bridge.**

---

## 3. The three operational states

| State | prod-conn filters | dr-conn filters | DR `/32` adverts | What's reachable at `10.50.10.15` | Used for |
|---|---|---|---|---|---|
| **Steady** | — (auto-advert /24) | deny /24 | none | vsi-prod-15 | normal operation |
| **DR test (selective)** | — | permit /32, deny /24 | `10.50.10.15/32` advertise=true | vsi-dr-15 (LPM wins) | partial DR drills, single-VM tests |
| **Full failover** | deny /24 | — (auto-advert /24) | none | vsi-dr-15 | actual disaster, planned cutover |

The DR-test state is the headline. The customer picks the VMs they want to fail over (one, or several up to the limit in section 8.5), advertises a `/32` for each from the DR side, and TGW longest-prefix match diverts those IPs to DR while every other address in the subnet keeps landing on prod. **The application is partially failed over without anyone touching DNS or stopping the prod-side workload.**

### 3.1 Why the order matters during cutover

In a full failover, the prefix that moves is the `/24`. Withdraw it from the active side **first**, then advertise it from the new side. The same prefix from two connections is the overlap that TGW rejects, so even a brief overlap recreates the failure the design prevents. Expect a handful of dropped packets in the gap; that is correct.

A single-server failover has nothing to withdraw, because production advertises no `/32`. The DR `/32` wins over the production `/24` by longest-prefix match.

The prototype script does not fully follow this rule. It removes the scenario filters, sets all `/32` routes to `advertise=false`, adds the new filters and then advertises the new `/32`. Between the first and third steps, neither local gateway filters the `/24`.

---

## 4. Where RMM fits

### 4.1 Placement: RMM lives in vpc-dr

RackWare's reference architecture (§4.1 of their Prerequisites doc) puts RMM **inside the Target Environment** — the DR site. Three reasons this matters:

1. **Survives a prod failure.** RMM in vpc-prod would die in the very scenario where you most need it.
2. **Data locality on the assign side.** Pattern A staged-sync writes captured images to RMM's ZFS storage; recovery sequences read from local disk, not across the WAN.
3. **Clean failure-domain break.** If prod loses the network, RMM is unaffected and can drive the cutover from the safe side.

A single instance per protected estate. Per RackWare §5.3, HA is **not** active-active — it's "snapshot the storage, recover into a fresh VM in seconds." Per §5.4, the licence expires if RMM is powered off >8 days, ruling out cold-standby duplicates.

### 4.2 Network access pattern

```
                 ┌──────────────────────┐
                 │  pretend-rmm-dr or   │
                 │  RackWare DR (VSI)   │  10.62.10.5
                 │  in vpc-dr mgmt      │
                 └──────┬───────┬───────┘
                        │       │
              SSH (mgmt)│       │SSH (mgmt)
                        │       │
                ┌───────▼─┐   ┌─▼───────┐
                │ vsi-prod│   │ vsi-dr  │
                │ .15/.20 │   │ .15/.20 │  prod IP collides;
                │  prod   │   │  prod   │  mgmt IPs unique.
                │  + mgmt │   │  + mgmt │
                └─────────┘   └─────────┘
                  vpc-prod      vpc-dr
                  (eu-de)       (eu-gb)
```

Each test VSI has two NICs:
- **Production NIC** in `10.50.10.0/24` — what listeners bind to, what clients connect to, what fails over.
- **Management NIC** in `10.61.10.0/24` (prod) or `10.62.10.0/24` (dr) — what RMM uses for SSH-based replication.

For production, allow inbound traffic on the mgmt NICs only from RMM's IP (`10.62.10.5/32`) and the operator's range, so that RMM is the only bridge between source and target.

The prototype is looser than that. Its mgmt security groups allow SSH and ICMP from `10.0.0.0/8`, which covers the VPN server, and from the other VPC's mgmt subnet.

### 4.3 No floating IP on RMM

RMM needs **outbound** internet for NTP, yum/EPEL, IBM Cloud API (target auto-provisioning), licence heartbeat, and optional SMTP notifications. It needs **no inbound** — operators reach it over the VPN→TGW mgmt path; the IBM Cloud Marketplace listing pre-installs the licence so no inbound mail-round-trip is required.

The script attaches a **Public Gateway** to the dr-mgmt subnet. PGW gives outbound NAT without exposing any inbound surface. A floating IP would expose `:22` and `:443` to the public internet for no benefit.

---

## 5. RMM replication architectures

RMM offers two fundamentally different paths for getting source data into the DR environment. Pick per workload — you can mix both inside one RMM.

No pattern or sub-option below was run with the prototype.

### 5.1 Pattern A — Staged Sync

![Pattern A, staged sync: capture from vsi-prod into the RMM, then assign to vsi-dr at recovery](./diagrams/pattern-a-staged-sync.drawio.svg)

[Download the diagram](./diagrams/pattern-a-staged-sync.drawio.svg). The numbered key is in the picture.

Source data lands on the **RMM's ZFS storage**. The captured image lives there; a target VSI is created (or already exists, powered off) and gets the image applied at recovery time.

**Recovery artefact = the image on RMM ZFS.** Same substrate doubles as a backup / ransomware-recovery store — you can keep multiple incrementals and roll back to a clean point.

**Three target-provisioning sub-options** (cost vs RTO tradeoff):

| Sub-option | Steady state | At recovery | Cost | RTO | Use for |
|---|---|---|---|---|---|
| **Dynamic** | Image on RMM ZFS only; no target VSI | Provision target → assign image → reboot | Lowest | Longest | Tier-2 / cold workloads |
| **Pre-prov, OFF** | Image on ZFS; target VSI exists, powered off; booted weekly to verify | Boot target → final stage-2 sync from ZFS → reboot | Medium | Short | **Default for tier-1** |
| **Pre-prov, ON** | Image on ZFS; target VSI continuously running with delta sync | Reboot only | Highest | Shortest | RPO-critical tier-0 |

### 5.2 Pattern B — Host Sync (Direct / Flex Sync)

![Pattern B, host sync: data streams from vsi-prod through the RMM to vsi-dr](./diagrams/pattern-b-host-sync.drawio.svg)

[Download the diagram](./diagrams/pattern-b-host-sync.drawio.svg). The numbered key is in the picture.

Source data streams **directly to the target VSI** through an RMM tunnel. RMM holds only the CMDB (no image storage). The recovery artefact is the target VSI's own disks.

**Pros:** Best RTO. Minimal RMM storage requirements. Simplest mental model — "source disks ↔ target disks, RMM in the middle."
**Cons:** Target must be pre-provisioned and powered on. No built-in backup / ransomware substrate (you'd need a separate solution). Less suitable for very large workload counts on one RMM.

### 5.3 Choosing between A and B

| Criterion | Pattern A | Pattern B |
|---|---|---|
| RPO | sync interval plus sync duration | sync interval plus sync duration |
| RTO | varies by sub-option (minutes to ~1 hour) | shortest |
| Storage model | RMM ZFS (single tenant) | target VSI disks |
| Backup substrate | yes (incrementals on ZFS) | no |
| Ransomware recoverability | yes (multiple snapshots) | limited (only the latest target state) |
| RMM sizing | grows with protected estate | minimal |
| Best fit | tier-1/2 with backup needs | latency-critical / small estates |

For most DR-only deployments where backup is handled separately, **Pattern A pre-provisioned-OFF is the default**. Pattern B is the right call when you need the shortest RTO.

### 5.4 Replication flow

![Replication flow: RMM captures from vsi-prod over the Transit Gateway and assigns to vsi-dr inside vpc-dr](./diagrams/replication-flow.drawio.svg)

[Download the diagram](./diagrams/replication-flow.drawio.svg). The numbered key is in the picture.

The lifecycle: **Discover → Capture → Assign → Sync → Validate → ready for failover**. Capture and Sync repeat on a schedule in DR mode (delta-only after the initial full sync). Assign is the moment a target VSI receives an image (Pattern A) or completes its initial bootstrap (Pattern B). Validate is mandatory before declaring a target "DR-ready."

---

## 6. The failover playbook

### 6.1 Selective DR test (the everyday operation)

**Goal:** Prove DR works for a chosen set of VMs without disturbing the rest of the workload.

1. Confirm replication is healthy for the chosen VMs (`rw rmm show` on RMM, mgmt-plane SSH from RMM to source/target).
2. On the DR VPC's egress routing table, set `advertise=true` on the `/32` route(s) for the chosen VM IPs.
3. The DR side's `permit /32` filter (ordered ahead of its `deny /24`) lets the `/32`s through into the TGW.
4. TGW longest-prefix match: clients hitting those specific IPs land on the DR target VSI; everything else still lands on prod.
5. From the laptop / external test rig, validate the DR target answers (HTTP banner, app health check, SSH to a sentinel file written only on DR).
6. **Rollback:** flip the `/32`s back to `advertise=false`. The `permit /32` filter can stay in place, because there is nothing left for it to permit. TGW reconverges and the `/24` from prod resumes serving those IPs.

Convergence depends on the path to the client. Allow a few seconds inside one Transit Gateway. In the prototype, a filter change on a local gateway took 60 to 120 seconds to reach the Classic network (12 May 2026).

### 6.2 Controlled full failover (planned cutover)

1. Ensure all VMs are in a clean replicated state.
2. Quiesce the source workload (stop the application; the OS continues running for a final delta sync).
3. RMM kicks off a final sync (Pattern A: stage-2 from RMM ZFS to target; Pattern B: drain residual stream).
4. Power on / reboot the DR target VSIs into their final assigned state.
5. **Network flip — withdraw first, advertise second:**
   - On vpc-prod: set the prod-conn filter to `deny /24` (or simply remove the auto-advert by adding a deny). Prod's `/24` no longer enters TGW.
   - On vpc-dr: remove the `deny /24` (or replace with permit). DR's `/24` now auto-advertises.
6. TGW reconverges. Clients now reach DR for the entire `/24`.
7. Source side: optionally power off, optionally configure RMM for **reverse replication** (DR → prod) so a future fall-back doesn't start from zero.

### 6.3 Unplanned failover (origin gone)

Source is unreachable (region outage, infra failure). Skip the quiesce / final-sync steps from §6.2 — accept the RPO-bound data loss and proceed:

1. Power on DR target VSIs from their last known-good state.
2. Apply the same network flip as §6.2 (remove `deny /24` on dr-conn).
3. Validate.
4. Once prod recovers, plan the fall-back — same flip in reverse, but with reverse-replication freshness as a precondition.

### 6.4 Fall-back to origin

After running on DR for a while, you eventually want to return:

1. Make sure RMM has been replicating **DR → prod** for long enough to have a clean copy on the prod side. (RackWare supports this without re-installing; it's a wave-direction reversal.)
2. Quiesce DR-side workload.
3. Final delta sync.
4. Network flip in reverse (DR `/24` → silent; prod `/24` → advertised).
5. Power on / reboot prod-side VSIs.

---

## 7. Validation and testing

### 7.1 Steady-state replication health

- RMM GUI: each wave's last-sync timestamp is within the configured RPO window.
- RMM CLI: `rw rmm show` (overall), `rw host show <name>` (per-host).
- Mgmt-plane SSH from RMM to source and target succeeds continuously. Run a synthetic check from RMM cron.
- Target VSI's mgmt NIC is reachable; its production NIC will *not* be reachable from outside vpc-dr (by design — same-CIDR collision).

### 7.2 DR test (selective)

After running the §6.1 flip:

1. **Functional:** `curl http://<chosen-IP>` from the laptop (over VPN). Banner should say `vsi-dr-<n>` for the failed-over IPs and `vsi-prod-<n>` for the rest.
2. **Control plane:** `ibmcloud tg route-report-create <tgw>; ibmcloud tg route-report <tgw> <id>` — assert the `/32` you advertised appears via the dr connection, and that the prod `/24` is still present via prod.
3. **Both-sides invariant:** there should be **no** `/32` from both connections for the same destination. If you see this, your withdraw-then-advertise ordering broke.

### 7.3 The both-sides-advertising failure mode

If you ever advertise the same `/32` from both vpc-prod and vpc-dr simultaneously, TGW filters one of them as overlapping and the route report shows a conflict. Traffic for that IP is unpredictable. Production advertises no `/32` in this design, so keep every production `/32` route at `advertise=false`, and withdraw before you advertise. The prototype script withdraws every `/32` before it advertises a new one; if you script your own DR orchestration, do the same.

---

## 8. Special considerations

### 8.1 Active Directory

Domain controllers in DR mode require care: AD doesn't tolerate two DCs claiming the same identity simultaneously. RackWare supports DC replication under specific conditions — contact RackWare support before assuming the standard wave config will work. In practice, most customers replicate **member servers** with this design and let AD handle DC replication separately (AD itself is a DR mechanism for AD).

### 8.2 Databases

| DB type | Notes |
|---|---|
| MS SQL Always-On / AG | Replicate participating nodes individually; the AG itself is DR for the data tier. RMM is for OS-and-installation level. |
| Oracle RAC / Data Guard | Same pattern: replicate the OS, let Data Guard handle the data. |
| Single-instance MS SQL / MySQL / Postgres | Standard wave config; quiesce before final sync. Brief outage for stage-2. |
| In-memory caches (Redis, Memcached) | Replicate; expect to warm up after failover. RPO doesn't apply meaningfully. |

### 8.3 Clusters

Per RackWare guidance: replicate cluster members individually, *don't* try to maintain a clustered state across the WAN. The cluster reforms after failover from the replicated members.

### 8.4 MTU and fragmentation

IBM Cloud VPC default MTU is 9000 (jumbo). Most replication traffic is bulk, MTU benefits are real. Make sure the VPN client negotiates a sensible MSS; check `tracepath` from RMM to source/target if you see slow first-byte after a stall.

### 8.5 TGW prefix limits at `/32` scale

A Transit Gateway VPC connection accepts **50 prefixes** by default, and each advertised `/32` uses one ([Transit Gateway quotas and service limits](https://cloud.ibm.com/docs/transit-gateway?topic=transit-gateway-service-limits), read 28 December 2026). More needs an IBM Support case. The same page allows prefix filters on 2 connections per gateway and 10 filters per connection.

The steady state advertises no `/32`, so this limit does not cap how many servers the design holds. It caps how many single servers can be failed over at once. If you need to fail over more than a few dozen single servers at once, you may need a different design (for example, route summarisation, or splitting into multiple connections).

### 8.6 RMM appliance sizing

Per the RackWare Prerequisites doc, an RMM with **4 vCPU / 32 GB RAM** can support:

| Average RPO | Servers protected |
|---|---|
| ≤ 1 hour | 20 |
| 2 hours | 25 |
| 3 hours | 30 |
| 4 hours | 33 |

Beyond that, deploy additional RMMs. The IBM Cloud Marketplace tile defaults to `mx3d-2x20` (2 vCPU / 20 GB), which is **under** RackWare's published minimum — fine for a prototype, **upsize to `mx3d-4x32`** before production use. ZFS storage for staged syncs needs to be ≥ total used data of all protected hosts.

---

## 9. Decision tradeoffs

| Decision | Pick A when… | Pick B when… |
|---|---|---|
| Pattern A vs B | You also need backup / ransomware recovery substrate, RPO can tolerate sync schedule | You need shortest-possible RTO, backup is handled elsewhere, small estate |
| Pattern A sub-option (Dynamic / Pre-prov-OFF / Pre-prov-ON) | Tier-1 default = Pre-prov-OFF; tier-0 = Pre-prov-ON; tier-2 = Dynamic | Driven by per-workload RTO/RPO and cost ceiling |
| Cross-region vs cross-zone | DR scope includes regional outage | Regional outage is acceptable; lower latency & cost matter more |
| TGW: dedicated vs shared | Strong blast-radius isolation needed; existing TGW has supernet conflicts | Lean cost; existing TGW is well-managed and has spare quota |
| Single RMM vs snapshot-recovered standby | Default; RackWare's standard pattern | You can't tolerate a 5-minute RMM-recovery window during DR |

---

## 10. Limits and gotchas

- **TGW prefix overlap is enforced.** Two `/32`s for the same destination from two connections → one gets filtered. Always withdraw before advertising.
- **VPC custom routes don't auto-advertise unless `advertise=true`.** Easy to forget; the route exists and resolves *within* the VPC, but the TGW doesn't see it.
- **Prefix-filter ordering matters.** A `permit /32` placed *after* a `deny /24` doesn't permit anything because the deny is matched first. Order permits ahead of denies.
- **VPN client NAT.** If your VPN server translates client addresses, packets reach the test VSI with the VPN server's own address as the source, not an address from the client pool. Set SG rules accordingly.
- **Marketplace RMM has Internet egress needs.** Pre-licensed, but still needs PGW for NTP / yum / API. Block all egress and RMM will appear healthy briefly then drift.
- **The RackWare licence expires after 8 days powered off.** If you stop the RMM VSI between DR drills, plan the boot/test cadence to stay inside that window.
- **Catalog tile sizing.** `mx3d-2x20` is under RackWare's published minimum. Override to `mx3d-4x32` (or larger) before relying on this in production.

---

---

## References

- [Build a same-CIDR DR prototype on IBM Cloud VPC](./02-tutorial.md) — hands-on script walkthrough (build the prototype in your account)
- [Plan redundant Direct Link 2 for on-premises to VPC DR](./03-networking-dl2.md) — Direct Link 2 redundancy that can sit underneath this design
- `dr-proto.sh` — the prototype script
- RackWare RMM 7.4 Prerequisites and Operational Requirements
- IBM Cloud catalog: [RackWare - Disaster Recovery (DR)](https://cloud.ibm.com/catalog/content/rackware-rmm-cloud-protect-aa282fc7-58ae-4be3-ad36-0ed68c20cc56-global)
