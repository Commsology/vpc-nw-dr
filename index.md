# Design same-CIDR VPC disaster recovery on IBM Cloud

Read six guides in order: the same-CIDR DR design with RackWare RMM on VPC, then a five-page series on redundant Direct Link 2 connectivity from on-premises.

![Same-CIDR DR on IBM Cloud VPC. vpc-prod and vpc-dr hold the same 10.50.10.0/24 range. A global Transit Gateway routes the range to production and moves a single server with a /32 route. RackWare RMM keeps the DR server in step. Direct Link 2 connects on-premises to the Transit Gateway.](./diagrams/guides-index.drawio.svg)

[Download the editable diagram](./diagrams/guides-index.drawio.svg) to open it in draw.io. Bold labels are what the guides cover. Each number matches a line of the key.

Key to the diagram:

1. RackWare RMM keeps the DR server in step with the production server.
1. The Transit Gateway routes 10.50.10.0/24 to production, and a /32 route moves a single server.
1. Direct Link 2 carries on-premises traffic to the Transit Gateway.

The prototype behind the design was last run in May 2026. The Direct Link 2 pages are design guidance and have not been built.

## Terms used in this page

- **Same-CIDR DR:** disaster recovery between two VPCs that hold the same subnet range.
- **RackWare RMM:** the RackWare Management Module, the appliance that replicates servers and runs the DR steps.
- **Transit Gateway:** the IBM Cloud router that connects VPCs and Direct Link gateways.
- **Direct Link 2:** the IBM Cloud private connection between an on-premises network and IBM Cloud.
- **/32 route:** a route for one server address. It moves a single server to the DR site.

## Reading order

1. [Design same-CIDR active/passive DR with RackWare on VPC](01-dr-with-rmm.md): the design, how the /32 route works and where RackWare RMM fits.
1. [Plan redundant Direct Link 2 for on-premises to VPC DR](03-networking-dl2.md): what Direct Link 2 is, how it attaches and what it costs. First of five pages.
1. [Compare Direct Link 2 options A and B for VPC DR](04-dl2-options-a-and-b.md): two circuits into one PoP, or one circuit per region. Neither survives the loss of its Transit Gateway's region.
1. [Compare Direct Link 2 options C and D for VPC DR](05-dl2-options-c-and-d.md): one circuit with VPN backup, or a Transit Gateway in each region, the design for surviving the loss of either region (to be confirmed with IBM).
1. [Filter Direct Link and Transit Gateway routes for DR](06-dl2-filters-and-32-routes.md): where each route filter sits.
1. [Choose a Direct Link 2 design and check its limits](07-dl2-choose-and-limits.md): a decision tree, known gotchas and quotas.

## Next steps

To build the design in your own account, follow [Build a same-CIDR DR prototype on IBM Cloud VPC](02-tutorial.md).
