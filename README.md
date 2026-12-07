# VPC same-address DR

Guides, a tutorial and a prototype script for disaster recovery between two IBM Cloud VPCs in different regions that hold the same subnet range. A failover keeps every IP address. You can fail over one virtual server (a `/32` route) or the whole subnet, and RackWare RMM keeps the DR side in step with production. The guides also plan redundant Direct Link 2 connections from an on-premises network to this design.

This is not an IBM product. It is not supported by IBM or RackWare.

## Status

The design guides are written from IBM and RackWare documentation and from a lab prototype. The prototype script builds the two VPCs, a global Transit Gateway and test servers, and it has been run in one IBM Cloud account. By default it uses a free stand-in server instead of RackWare RMM. The real RackWare RMM tile (`RMM_MODE=catalog`) is paid, and a full test with it is not shown here. The Direct Link 2 pages are design guidance and have not been built.

## What is here

| Path | Contents |
|---|---|
| `index.md` | Landing page and reading order |
| `01-dr-with-rmm.md` | The design, and where RackWare RMM fits |
| `02-tutorial.md` | Build the prototype and walk three failover scenarios |
| `03` to `07-*.md` | Redundant Direct Link 2 options, route filters and limits |
| `dr-proto.sh` | The prototype script |
| `.env.example` | Settings for the script; copy it to `.env` |
| `diagrams/` | The diagrams, as draw.io SVG files |

## Requirements

To run the prototype you need:

- An IBM Cloud account that can create VPCs, Transit Gateways, virtual server instances, security groups, public gateways, SSH keys and a resource group.
- An existing hub VPC with VPN access, in the production region.
- The `ibmcloud` CLI with the `is`, `tg` and `resource` plugins, and `jq`, `bash`, `ssh-keygen` and `curl`.

The prototype costs a few dollars a day while it runs. `./dr-proto.sh teardown` removes everything the script created; the tutorial shows when to run it.

## Use it

```
git clone https://github.com/commsology/vpc-nw-dr.git
cd vpc-nw-dr
cp .env.example .env
```

Edit `.env`, then follow [the tutorial](https://www.commsology.com/tutorials/vpc-nw-dr/). The design guides are at [www.commsology.com/guides/vpc-nw-dr](https://www.commsology.com/guides/vpc-nw-dr/). The same pages are in this repository as Markdown files.

## Licence

Apache-2.0. See `LICENSE`.

## Contributions

This repository does not accept pull requests or issues. It is published from a private source repository, and each publish replaces the files here. Use the contact details on [commsology.com](https://www.commsology.com) to get in touch.
