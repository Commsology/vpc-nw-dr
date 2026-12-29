# VPC same-address DR

Guides, a tutorial and a prototype script for disaster recovery between two IBM Cloud VPCs in different regions that hold the same subnet range. A failover keeps every IP address. You can fail over one virtual server (a `/32` route) or the whole subnet, and RackWare RMM keeps the DR side in step with production. The guides also plan redundant Direct Link 2 connections from an on-premises network to this design.

This is not an IBM product. It is not supported by IBM or RackWare.

## Status

As of 28 December 2026:

- The design guides are written from IBM and RackWare documentation and from a lab prototype.
- The prototype script was last run on 12 and 13 May 2026, in one IBM Cloud account. It has had small fixes since, tested offline only.
- By default the script uses a plain Ubuntu server as a stand-in for RackWare RMM. The paid RackWare RMM tile (`RMM_MODE=catalog`) has never been run.
- The Direct Link 2 pages are design guidance and have not been built.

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

- An IBM Cloud account that can create VPCs, Transit Gateways, virtual server instances, security groups, public gateways, SSH keys and a resource group, and that can order a Classic virtual server.
- The `ibmcloud` CLI with the `is`, `tg` and `sl` plugins.
- `bash`, `jq`, `ssh-keygen`, `curl`, `ping` and an OpenVPN client.

The script creates three Transit Gateways and a Classic virtual server that runs OpenVPN, as well as the VPCs and test servers. Its own estimate is about 10 to 12 US dollars a day while everything runs.

`./dr-proto.sh teardown` deletes the cloud resources. It keeps the local key pair and the VPN profile. A full teardown has no recorded end-to-end run, so check the IBM Cloud console afterwards.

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
