# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is the `deevnet.mgmt` Ansible collection for management plane services. It provides roles for centralized logging, monitoring (Grafana), and observability infrastructure. The collection supports Fedora/RHEL systems.

Roles map to ADRs in `deevnet-docs`: `site_cert` (ADR-0031, ADR-0030 §5-§8), `powerdns` (ADR-0004), `minio` (ADR-0007),
`deevnet_api` (ADR-0012, ADR-0015), `openbao` (ADR-0016), `omada_controller` (ADR-0009, ADR-0013),
`vernemq` (ADR-0012), `victorialogs` (ADR-0022, ADR-0027), `grafana` (ADR-0024; tenant dashboards, CHG-0024),
`backup` (CHG-0039; a recovery shortcut under ADR-0033, not the recovery path),
`service_proxy` (ADR-0036; HTTPS on 443 for a service VM's tenant-facing services, CHG-0046),
`ntp_appliance` (ADR-0059; the GPS time server's console, on a Raspberry Pi OS host, not Fedora).

## Rules that are easy to get wrong

- **Grafana's tenant organisations are the Deevnet API's**, not this role's. The role runs the server;
  a wiped database is repaired by reconciling tenants. Keep `GF_USERS_AUTO_ASSIGN_ORG` on: Grafana 13
  ignores the organisation the API names on user create when it is off.

- **Tenant-facing HTTP services listen on loopback; `service_proxy` is their only listener** (ADR-0036).
  One proxy per service VM, on the host's segment address, routing by name to `127.0.0.1`. It holds
  the host's one server certificate; Grafana, vmauth, the tenant downloads and MinIO hold none. A new
  service on such a host is a loopback listener, a DNS alias in the host's `cnames`, and an entry in
  its `service_proxy_vhosts`: never a new port opened to the zone. The proxy's play runs last in
  `site.yml`, after every service it fronts. It routes only: each service still authenticates its
  own callers.
- **No Terraform here.** Management-plane workloads are Ansible-only
  (`extended-services.md` §5). That is not an oversight to be corrected.
- **Addressing follows the segment.** A domain VM on management is addressed by
  DHCP reservation: the MAC is declared in inventory, the core router's Kea
  reservation pins the address to it, and the A record follows. Platform and
  IoT Backend have no DHCP pool, so VMs there set `dhcp_reservation: false` and
  take `static_ip`/`static_gateway`/`nameserver` through cloud-init. The derived
  MAC is still asserted either way.
- **One VM, one segment** (ADR-0013 §2). A domain that needs two segments is
  two VMs, never a second NIC.
- **Container roles go through `podman_service`.** It pushes the image tarball
  from the control node's image store (`/srv/deevnet-http/container-images`),
  loads it, creates the container from a recorded definition, and runs it
  under systemd. Don't reintroduce `get_url` from the artifact server: Platform
  and IoT Backend VMs have no path back to management under the zone policy.
- **Secrets reach containers through `podman_service_env`**, which becomes a
  root-only env file. Never put them in `podman_service_create_args`.
- **Never pin a template VMID.** Proxmox reassigns it on every image-factory
  rebuild. `proxmox_vm` matches the template by name prefix and takes the newest.
- **`powerdns` creates zones and keys, never records.** Records are tenant
  content, written by the tenant's own Terraform over RFC 2136 (ADR-0004). A
  TSIG key is bound to one tenant's zones, which is what makes the namespace
  boundary a control rather than a convention.
- **OpenBao is configured over its HTTP API with `ansible.builtin.uri`**, not
  `community.hashi_vault`, whose modules need `hvac`, which the Builder lacks.
  After first initialisation Ansible works through its own AppRole
  (`vault_openbao_ansible_*`); the root token is revoked in the same run.
- **Every substrate TLS certificate goes through the `site_cert` role** (ADR-0031 §4). It is
  signed on the control node by the site's Substrate CA (`deevnet.builder.substrate_cert`,
  key `vault_site_substrate_ca_key`), never by OpenBao: OpenBao's own listener included, so a
  substrate rebuilt from nothing has no cycle. Trust is the Deevnet Root CA from the inventory
  (`site_root_ca_file`, `pki/deevnet-root-ca.pem`). A cert is reissued when it stops chaining
  to that root, or lacks a name it is asked for (CHG-0045), not when the CA file differs. OpenBao holds two issuing CAs, each on its own mount and neither for the substrate: the Tenant Device CA (ADR-0031 §3) and the Tenant Service CA (ADR-0037), which signs server certificates for names in a tenant's own zone through one role the Deevnet API may use and may not change. Both keys are the vault's (`vault_tenant_device_ca_key`, `vault_tenant_service_ca_key`, made by `playbooks/tenant-cas.yml`), imported with the ceremony's certificate through `roles/openbao/tasks/issuing_ca.yml` (ADR-0042 §4); OpenBao never makes a CA key of its own.
- **The Root CA's and Site CA's keys are never here, in any form** (Certificates standard 5.1).
  Issuing CAs are signed offline; `scripts/pki/` moves their requests and certificates.
- **The Deevnet API holds only its AppRole.** Its backend credentials are written
  into OpenBao KV by the `deevnet_api` role, never into its env file.
- **The backup host never holds the backup's private key.** The `backup` role encrypts to
  `backup_age_recipient`, a public key; `vault_backup_age_identity` is read only by
  `make backup-verify` and a restore, in memory. The drive's filesystem is plain on purpose:
  what is written to it is already ciphertext. Preparing a drive erases it, so it is a
  separate playbook that asks for the serial, never part of the role.
- **TSIG secrets are imported from the vault, not generated on the server.**
  A generated key would not survive a rebuild, and every tenant's Terraform
  would need re-issuing.

## Commands

Run `make help` for build targets. Note this collection splits install into
`install-dev` (project-local) and `install-user` (user-level) — there is no plain
`make install`. The playbook requires the external inventory at
`../ansible-inventory-deevnet.mobile/mobile` (see `ansible.cfg`).

## Variable Conventions

When implementing roles, follow these patterns:
- `logging_*` - Logging role configuration
- `grafana_*` - Grafana role configuration
- Role-specific variables should be prefixed with the role name

## Notes

- All roles assume Fedora/RHEL (uses `dnf`, systemd)
- Remote user is `a_autoprov` with become enabled
- Inventory is external to this repo (see `ansible.cfg`)
- This collection is part of the deevnet virtual control plane alongside `deevnet.builder`
