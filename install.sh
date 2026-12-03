#!/bin/sh
# Install the TrueNAS NFS storage plugin on a Proxmox node.
# Usage: curl -fsSL https://raw.githubusercontent.com/dcroper/truenas-nfs-proxmox-plugin/main/install.sh | sh
#        (set REF=<tag-or-commit> to pin a version)
set -eu

REPO="${REPO:-dcroper/truenas-nfs-proxmox-plugin}"
REF="${REF:-main}"
DEST=/usr/share/perl5/PVE/Storage/Custom
FILE=TrueNASNFSPlugin.pm

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

command -v mount.nfs >/dev/null 2>&1 || apt-get install -y nfs-common

mkdir -p "$DEST"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
curl -fsSL "https://raw.githubusercontent.com/$REPO/$REF/PVE/Storage/Custom/$FILE" -o "$tmp"
perl -c "$tmp" >/dev/null
install -m 0644 "$tmp" "$DEST/$FILE"

systemctl restart pvedaemon pveproxy pvestatd pvescheduler
echo "Installed $FILE ($REPO@$REF). Add storage with: pvesm add truenasnfs ..."
