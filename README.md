# alloy-deploy

### This is still in development and not ready for production use.

Interactive Proxmox VE installer for Grafana Alloy in an unprivileged Debian LXC.

## Install from a Proxmox VE host

Run as `root` from a local console or SSH session with an interactive terminal:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/deister-engineering/alloy-deploy/main/install.sh)"
```

The whiptail wizard configures the container ID, hostname, CPU, memory, swap,
root disk, Proxmox storage, network bridge (showing each bridge's Proxmox
interface comment), IPv4 (DHCP or static), and optional DNS server. It selects
the newest available Debian 12 or 13 standard template, downloads it if needed,
creates the LXC, installs Alloy from Grafana's official
APT repository, and enables the Alloy systemd service.

The wizard asks whether to install SSH public keys (default: No). If enabled,
provide an absolute path on the Proxmox host to a public-key file; private keys
are not used. If skipped, no SSH public keys are added to the container.

Defaults are 2 CPU cores, 1 GiB memory, 512 MiB swap, an 8 GiB root disk,
DHCP, and an unprivileged container with start-at-boot enabled. Review
`install.sh` before running it on a Proxmox host.

## Alloy configuration

The generated starter configuration scrapes Unix metrics from inside the LXC
and does not forward telemetry anywhere. Configure a destination in
`/etc/alloy/config.alloy` (for example, Prometheus `remote_write` or Loki),
then restart Alloy:

```sh
pct exec <CTID> -- nano /etc/alloy/config.alloy
pct exec <CTID> -- systemctl restart alloy
```

The installer does not expose Alloy's HTTP server on the network. The wizard
requires an interactive terminal and the Proxmox `pct`, `pveam`, `pvesh`,
`pvesm`, `whiptail`, `ip`, and `python3` commands.
