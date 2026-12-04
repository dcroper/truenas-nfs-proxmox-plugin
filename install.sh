#!/bin/sh
# Install the TrueNAS NFS storage plugin on a Proxmox node.
# Usage: curl -fsSL https://raw.githubusercontent.com/dcroper/truenas-nfs-proxmox-plugin/main/install.sh | sh
#        (set REF=<tag-or-commit> to pin a version)
set -eu

REPO="${REPO:-dcroper/truenas-nfs-proxmox-plugin}"
REF="${REF:-main}"
DEST=/usr/share/perl5/PVE/Storage/Custom
FILE=TrueNASNFSPlugin.pm

die() { echo "ERROR: $*" >&2; exit 1; }

# --- checks that need nothing downloaded ---
[ "$(id -u)" -eq 0 ] || die "run as root"
command -v pveversion >/dev/null 2>&1 || die "this is not a Proxmox VE node (pveversion not found)"
perl -MPVE::Storage -e1 2>/dev/null || die "PVE::Storage Perl module not found"
for m in IO::Socket::SSL JSON::PP Digest::SHA; do
    perl -M$m -e1 2>/dev/null || die "Perl module $m is missing (apt install libio-socket-ssl-perl)"
done
echo "Found: $(pveversion)"

# --- download, then check the plugin against this Proxmox ---
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
curl -fsSL "https://raw.githubusercontent.com/$REPO/$REF/PVE/Storage/Custom/$FILE" -o "$tmp" \
    || die "download failed for $REPO@$REF"

# Syntax check with the real PVE modules loaded.
perl -I"$(dirname "$tmp")" -MPVE::Storage -c "$tmp" >/dev/null 2>&1 || die "plugin does not compile on this node"

# PVE accepts a plugin only if APIVER-APIAGE <= api() <= APIVER.
apiver=$(perl -MPVE::Storage -e 'print PVE::Storage::APIVER')
apiage=$(perl -MPVE::Storage -e 'print PVE::Storage::APIAGE')
plugin_api=$(perl -MPVE::Storage -e 'require $ARGV[0]; print PVE::Storage::Custom::TrueNASNFSPlugin->api()' "$tmp" 2>/dev/null) \
    || die "cannot read the plugin api() version"
[ -n "$plugin_api" ] || die "cannot read the plugin api() version"
min=$((apiver - apiage))
if [ "$plugin_api" -gt "$apiver" ] || [ "$plugin_api" -lt "$min" ]; then
    die "plugin API $plugin_api is not accepted by this Proxmox (accepts $min to $apiver). Not installed."
fi
echo "Plugin API $plugin_api is accepted (Proxmox accepts $min to $apiver)."

# --- install ---
command -v mount.nfs >/dev/null 2>&1 || apt-get install -y nfs-common

mkdir -p "$DEST"
install -m 0644 "$tmp" "$DEST/$FILE"

systemctl restart pvedaemon pveproxy pvestatd pvescheduler
echo "Installed $FILE ($REPO@$REF). Add storage with: pvesm add truenasnfs ..."
