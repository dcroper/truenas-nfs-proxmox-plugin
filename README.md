# truenas-nfs-proxmox-plugin

TrueNAS ZFS-over-NFS storage plugin for Proxmox (LXC volumes).

> **Not official.** This is an independent project. It is not made, endorsed or
> supported by TrueNAS, iXsystems or Proxmox. It is untested and comes with no
> guarantee that it works. Use it at your own risk, and try it on a test system
> first.

One ZFS child dataset + one NFS share per container disk.
Each share allows only the Proxmox node IPs that mount it. The node IP is the
source address of the kernel route to `tn_host` (`ip route get`).
No snapshots, templates or clones.

## Requirements
- TrueNAS 25.10 or newer, with the NFS service on. The plugin uses the websocket API on port 443.
- Proxmox VE with storage API version 11 to 17. The plugin reports Proxmox's own version, and also loads on a newer Proxmox that is backward compatible with 17.
- `nfs-common` on each node (the install script adds it).

## TrueNAS prep
1. Create the parent dataset, e.g. `tank/pve`.
2. Enable the NFS service (NFSv4 on).
3. Make an API key for a user that may manage datasets and NFS shares.

## Install (every node that will use the storage)
One line, as root (add `REF=v0.1.0` to pin a version):

    curl -fsSL https://raw.githubusercontent.com/dcroper/truenas-nfs-proxmox-plugin/main/install.sh | sh

The script checks that this is a Proxmox node, that the Perl modules exist, and that the plugin API version is accepted. If a check fails, it stops and installs nothing.

Manual install: copy `PVE/Storage/Custom/TrueNASNFSPlugin.pm` to
`/usr/share/perl5/PVE/Storage/Custom/`, then
`systemctl restart pvedaemon pveproxy pvestatd pvescheduler`.

## Add storage (once; the config is cluster-wide)
Use the command line. The web UI may list the type on newer Proxmox, untested.

    pvesm add truenasnfs tn1 --tn_host 10.0.0.5 --tn_apikey 'KEY' \
      --tn_parent tank/pve --content rootdir

| Part | Meaning |
|---|---|
| `truenasnfs` | Storage type. Must be exactly this. |
| `tn1` | Name you pick for this storage in Proxmox. |
| `--tn_host` | TrueNAS IPv4 address or DNS name. Also the NFS server. |
| `--tn_apikey` | TrueNAS API key. Needs rights to manage datasets and NFS shares. Stored in `/etc/pve/priv/storage/<name>.truenas-apikey` (root only), not in `storage.cfg`. |
| `--tn_parent` | Existing dataset that holds one child dataset per disk, e.g. `tank/pve`. Cannot be changed later. |
| `--content rootdir` | Use for container disks. The only content type supported. |
| `--tn_verify_tls 0` | Optional. Skip TLS certificate checks. For self-signed certificates. Default is on. |
| `--nodes pve1,pve2` | Optional. Limit the storage to these nodes. |
| `--disable 1` | Optional. Turn the storage off without removing it. |

## Update
Run the install command again on each node. It replaces the plugin file and restarts the Proxmox services. The storage settings, the API key file, running containers and mounted disks are not touched.

## Uninstall
1. Move or delete every container disk on the storage.
2. `pvesm remove tn1` (this also deletes the API key file).
3. On each node: `rm /usr/share/perl5/PVE/Storage/Custom/TrueNASNFSPlugin.pm`, then `systemctl restart pvedaemon pveproxy pvestatd pvescheduler`.

Removing the storage does not delete datasets or shares on TrueNAS. Delete leftovers there by hand.

## Test
    pvesm status                              # tn1 should be active, with sizes
    pct create 900 local:vztmpl/<template>.tar.zst --rootfs tn1:4 --unprivileged 1
    pct start 900 && pct exec 900 -- touch /root/hello
    pct stop 900
    pct destroy 900

Check the API key is not in the config: `grep apikey /etc/pve/storage.cfg` prints nothing, and `ls -l /etc/pve/priv/storage/` shows `<name>.truenas-apikey`.

Check on TrueNAS after each step: Datasets (`tank/pve/subvol-900-disk-0`) and
Shares > NFS (path, and `hosts` holds only the node IP).
On the node: `mount | grep /mnt/pve/tn1` and `pvesm list tn1`.

## Debug
    journalctl -u pvedaemon -u pvestatd -f
    # TrueNAS API from a node:
    perl -e 'use PVE::Storage::Custom::TrueNASNFSPlugin; use Data::Dumper;
      print Dumper(PVE::Storage::Custom::TrueNASNFSPlugin::_call(
        {tn_host=>"10.0.0.5", tn_apikey=>"KEY", tn_verify_tls=>0}, "core.ping"))'

## Known gaps
- Untested. TrueNAS method names and result fields come from the TrueNAS plugin and docs.
- No backup/ISO content, no VM disks.
- Not loaded on a Proxmox whose storage API is more than 17 and no longer backward compatible with 17.

## License
GPL-3.0-or-later. See `LICENSE`.
