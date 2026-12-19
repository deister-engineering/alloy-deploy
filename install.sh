#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this installer as root on a Proxmox VE host." >&2
  exit 1
fi

for command_name in pct pveam pvesh pvesm whiptail ip python3; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "Required command not found: ${command_name}" >&2
    exit 1
  fi
done

cancel() {
  echo "Cancelled. No container was created."
  exit 0
}

ask_input() {
  local title="$1"
  local prompt="$2"
  local default="$3"

  if ! REPLY=$(whiptail --title "$title" --inputbox "$prompt" 10 72 "$default" 3>&1 1>&2 2>&3); then
    cancel
  fi
}

ask_menu() {
  local title="$1"
  local prompt="$2"
  shift 2

  if ! REPLY=$(whiptail --title "$title" --menu "$prompt" 18 72 10 "$@" 3>&1 1>&2 2>&3); then
    cancel
  fi
}

ask_number() {
  local title="$1"
  local prompt="$2"
  local default="$3"
  local minimum="$4"
  local maximum="$5"

  while true; do
    ask_input "$title" "$prompt" "$default"
    if [[ "$REPLY" =~ ^[0-9]+$ ]] && (( 10#$REPLY >= minimum && 10#$REPLY <= maximum )); then
      return
    fi
    whiptail --title "Invalid value" --msgbox "Enter a whole number from ${minimum} to ${maximum}." 8 64
  done
}

valid_ipv4() {
  local address="$1"
  local -a octets
  local octet

  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

is_public_ssh_key_file() {
  local path="$1"

  [[ -f "$path" && -r "$path" && -s "$path" ]] || return 1
  if grep -q 'PRIVATE KEY-----' "$path"; then
    return 1
  fi
  grep -Eq '(^|[[:space:]])(ssh-[[:alnum:]@._+-]+|ecdsa-sha2-[[:alnum:]@._+-]+|sk-[[:alnum:]@._+-]+)[[:space:]]+[A-Za-z0-9+/]+={0,2}([[:space:]]|$)' "$path"
}

next_ctid=$(pvesh get /cluster/nextid)
if [[ ! "$next_ctid" =~ ^[0-9]+$ ]]; then
  echo "Could not get a valid next container ID from Proxmox." >&2
  exit 1
fi

ask_input "Container ID" "Enter an unused Proxmox container ID (100-999999999)." "$next_ctid"
while [[ ! "$REPLY" =~ ^[0-9]+$ ]] || (( 10#$REPLY < 100 || 10#$REPLY > 999999999 )) || pct config "$REPLY" >/dev/null 2>&1; do
  whiptail --title "Invalid container ID" --msgbox "Choose an unused container ID from 100 to 999999999." 8 68
  ask_input "Container ID" "Enter an unused Proxmox container ID (100-999999999)." "$next_ctid"
done
CTID="$REPLY"

ask_input "Hostname" "Enter the container hostname (letters, numbers, and hyphens)." "grafana-alloy"
while [[ ! "$REPLY" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; do
  whiptail --title "Invalid hostname" --msgbox "Use 1-63 letters, numbers, or hyphens; the first and last characters must be letters or numbers." 8 72
  ask_input "Hostname" "Enter the container hostname." "grafana-alloy"
done
HOSTNAME="$REPLY"

ask_number "CPU cores" "Number of CPU cores for the container." "2" 1 8192
CORES="$REPLY"
ask_number "Memory" "Memory for the container in MiB." "1024" 256 1048576
MEMORY_MB="$REPLY"
ask_number "Swap" "Swap for the container in MiB (0 disables swap)." "512" 0 1048576
SWAP_MB="$REPLY"
ask_number "Root disk" "Root disk size in GiB." "8" 2 1048576
DISK_GB="$REPLY"

mapfile -t rootfs_storages < <(pvesm status --content rootdir | awk 'NR > 1 && $3 == "active" { print $1 }')
if (( ${#rootfs_storages[@]} == 0 )); then
  echo "No active Proxmox storage supports container root disks." >&2
  exit 1
fi
storage_menu=()
for storage in "${rootfs_storages[@]}"; do
  storage_menu+=("$storage" "Container disk storage")
done
ask_menu "Root disk storage" "Choose storage for the LXC root disk." "${storage_menu[@]}"
STORAGE="$REPLY"

mapfile -t template_storages < <(pvesm status --content vztmpl | awk 'NR > 1 && $3 == "active" { print $1 }')
if (( ${#template_storages[@]} == 0 )); then
  echo "No active Proxmox storage supports container templates." >&2
  exit 1
fi
template_menu=()
for storage in "${template_storages[@]}"; do
  template_menu+=("$storage" "Container template storage")
done
ask_menu "Template storage" "Choose storage for the Debian LXC template." "${template_menu[@]}"
TEMPLATE_STORAGE="$REPLY"

TEMPLATE=$(pveam available --section system | awk '$2 ~ /^debian-(12|13)-standard_/ { print $2 }' | sort -V | tail -n 1)
if [[ -z "$TEMPLATE" ]]; then
  echo "No Debian 12 or 13 standard template is available in the Proxmox catalog." >&2
  exit 1
fi

mapfile -t bridges < <(ip -o link show | awk -F': ' '$2 ~ /^vmbr[0-9]+/ { sub(/@.*/, "", $2); print $2 }')
if (( ${#bridges[@]} == 0 )); then
  echo "No vmbr* network bridge was found on this Proxmox host." >&2
  exit 1
fi

network_json=$(pvesh get "/nodes/$(hostname -s)/network" --output-format json)
bridge_comments=$(python3 -c '
import json
import sys

for interface in json.load(sys.stdin):
    name = interface.get("iface")
    if name:
        comment = " ".join(str(interface.get("comments") or "").split())
        print(f"{name}\t{comment}")
' <<< "$network_json")
declare -A interface_comments=()
while IFS=$'\t' read -r interface comment; do
  [[ -n "$interface" ]] && interface_comments["$interface"]="$comment"
done <<< "$bridge_comments"

bridge_menu=()
for bridge in "${bridges[@]}"; do
  comment="${interface_comments[$bridge]:-No Proxmox comment set}"
  if (( ${#comment} > 100 )); then
    comment="${comment:0:97}..."
  fi
  bridge_menu+=("$bridge" "$comment")
done
ask_menu "Network bridge" "Choose the bridge for the container network interface. Descriptions come from the Proxmox interface comments." "${bridge_menu[@]}"
BRIDGE="$REPLY"

ask_menu "Container IPv4" "Choose how the container receives its IPv4 address." \
  "dhcp" "Get an address from DHCP" \
  "static" "Configure a static address"
if [[ "$REPLY" == "dhcp" ]]; then
  IP_CONFIG="ip=dhcp"
else
  while true; do
    ask_input "Static IPv4 address" "Enter the container address in CIDR notation (for example 192.168.1.20/24)." "192.168.1.20/24"
    if [[ "$REPLY" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})/([0-9]{1,2})$ ]]; then
      candidate_address="${BASH_REMATCH[1]}"
      candidate_prefix="${BASH_REMATCH[3]}"
      if valid_ipv4 "$candidate_address" && (( 10#$candidate_prefix <= 32 )); then
        STATIC_ADDRESS="$candidate_address"
        STATIC_PREFIX="$candidate_prefix"
        break
      fi
    fi
    whiptail --title "Invalid IPv4 address" --msgbox "Enter a valid IPv4 address and prefix from 0 to 32, such as 192.168.1.20/24." 8 72
  done

  while true; do
    ask_input "IPv4 gateway" "Enter the IPv4 gateway for this network." "192.168.1.1"
    if valid_ipv4 "$REPLY"; then
      STATIC_GATEWAY="$REPLY"
      break
    fi
    whiptail --title "Invalid gateway" --msgbox "Enter a valid IPv4 gateway address." 8 64
  done
  IP_CONFIG="ip=${STATIC_ADDRESS}/${STATIC_PREFIX},gw=${STATIC_GATEWAY}"
fi

while true; do
  ask_input "DNS server (optional)" "Enter an IPv4 DNS server, or leave blank to use the Proxmox host setting." ""
  DNS_SERVER="$REPLY"
  if [[ -z "$DNS_SERVER" ]] || valid_ipv4 "$DNS_SERVER"; then
    break
  fi
  whiptail --title "Invalid DNS server" --msgbox "Enter a valid IPv4 DNS server or leave the field blank." 8 64
done

SSH_PUBLIC_KEYS_FILE=""
if whiptail --title "SSH public keys" --defaultno --yesno \
  "Would you like to install SSH public key(s) in the new container? This uses a public-key file on the Proxmox host; private keys are not needed." \
  10 72; then
  while true; do
    ask_input "SSH public-key file" "Enter the absolute path to a public-key file (one OpenSSH key per line, for example /root/.ssh/id_ed25519.pub)." ""
    if [[ "$REPLY" == /* ]] && is_public_ssh_key_file "$REPLY"; then
      SSH_PUBLIC_KEYS_FILE="$REPLY"
      break
    fi
    whiptail --title "Invalid public-key file" --msgbox "Choose a readable, non-empty OpenSSH public-key file. Do not select a private key." 8 72
  done
  SSH_ACCESS="Public key(s) from ${SSH_PUBLIC_KEYS_FILE}"
else
  ssh_prompt_status=$?
  if (( ssh_prompt_status != 1 )); then
    cancel
  fi
  SSH_ACCESS="Not configured"
fi

whiptail --title "Confirm deployment" --yesno \
  "Create an unprivileged Debian LXC with Grafana Alloy?\n\nContainer ID: ${CTID}\nHostname: ${HOSTNAME}\nCPU / memory / swap: ${CORES} / ${MEMORY_MB} MiB / ${SWAP_MB} MiB\nRoot disk: ${DISK_GB} GiB on ${STORAGE}\nTemplate: ${TEMPLATE} on ${TEMPLATE_STORAGE}\nBridge: ${BRIDGE}\nIPv4: ${IP_CONFIG#ip=}\nSSH keys: ${SSH_ACCESS}\n\nAlloy will scrape container metrics locally. No metrics are sent to an external service by default." \
  20 76 || cancel

if ! pveam list "$TEMPLATE_STORAGE" | awk -v template="$TEMPLATE" '{ name=$1; sub(/^.*\//, "", name); if (name == template) found=1 } END { exit !found }'; then
  echo "Downloading ${TEMPLATE} to ${TEMPLATE_STORAGE}..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi

SETUP_SCRIPT=$(mktemp)
trap 'rm -f -- "$SETUP_SCRIPT"' EXIT
cat > "$SETUP_SCRIPT" <<'LXC_SETUP'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y ca-certificates curl
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg-full.key -o /etc/apt/keyrings/grafana.asc
chmod 0644 /etc/apt/keyrings/grafana.asc
echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
apt-get update
apt-get install -y alloy

cat > /etc/alloy/config.alloy <<'ALLOY_CONFIG'
prometheus.exporter.unix "local" {}

prometheus.scrape "local" {
  targets    = prometheus.exporter.unix.local.targets
  forward_to = []
}
ALLOY_CONFIG

systemctl enable --now alloy
systemctl restart alloy
systemctl is-active --quiet alloy
LXC_SETUP

net_config="name=eth0,bridge=${BRIDGE},${IP_CONFIG}"
create_args=(
  --hostname "$HOSTNAME"
  --cores "$CORES"
  --memory "$MEMORY_MB"
  --swap "$SWAP_MB"
  --rootfs "${STORAGE}:${DISK_GB}"
  --net0 "$net_config"
  --unprivileged 1
  --onboot 1
  --description "Grafana Alloy metrics collector"
)
if [[ -n "$DNS_SERVER" ]]; then
  create_args+=(--nameserver "$DNS_SERVER")
fi
if [[ -n "$SSH_PUBLIC_KEYS_FILE" ]]; then
  create_args+=(--ssh-public-keys "$SSH_PUBLIC_KEYS_FILE")
fi

echo "Creating LXC ${CTID}..."
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" "${create_args[@]}"
pct start "$CTID"

ready=0
for _ in {1..60}; do
  if pct exec "$CTID" -- test -e /etc/debian_version >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if (( ready == 0 )); then
  echo "Container ${CTID} did not become ready. It was created and left intact for troubleshooting." >&2
  exit 1
fi

pct push "$CTID" "$SETUP_SCRIPT" /root/alloy-setup.sh
pct exec "$CTID" -- bash /root/alloy-setup.sh
pct exec "$CTID" -- rm -f /root/alloy-setup.sh

echo
echo "Grafana Alloy is installed and running in LXC ${CTID}."
echo "Container address: pct exec ${CTID} -- hostname -I"
echo "Alloy service status: pct exec ${CTID} -- systemctl status alloy"
echo "Configuration: pct exec ${CTID} -- nano /etc/alloy/config.alloy"
echo "The default configuration scrapes local container metrics but does not forward them."
