# truenas-nfs-proxmox-plugin

TrueNAS ZFS-over-NFS storage plugin for Proxmox (LXC volumes).

> **Not official.** This is an independent project. It is not made, endorsed or
> supported by TrueNAS, iXsystems or Proxmox. It is untested and comes with no
> guarantee that it works. Use it at your own risk, and try it on a test system
> first.

One ZFS child dataset + one NFS share per container disk.
Each share allows only the Proxmox node IPs that mount it. The node IP is the
source address of the kernel route to `tn_host` (`ip route get`).
No snapshots, templates or clones. Needs TrueNAS 25.10+.

## TrueNAS prep
1. Create the parent dataset, e.g. `tank/pve`.
2. Enable the NFS service (NFSv4 on).
3. Make an API key for a user that may manage datasets and NFS shares.

## Install (every Proxmox node)
One line, as root (add `REF=v0.1.0` to pin a version):

    curl -fsSL https://raw.githubusercontent.com/dcroper/truenas-nfs-proxmox-plugin/main/install.sh | sh

Check the plugin API version is accepted by your Proxmox:

    perl -MPVE::Storage -e 'print PVE::Storage::APIVER, " ", PVE::Storage::APIAGE, "\n"'
    # `sub api` in the plugin (11) must be between APIVER-APIAGE and APIVER.

Manual install: copy `PVE/Storage/Custom/TrueNASNFSPlugin.pm` to
`/usr/share/perl5/PVE/Storage/Custom/`, then
`systemctl restart pvedaemon pveproxy pvestatd pvescheduler`.

## Add storage (once; the config is cluster-wide)
    pvesm add truenasnfs tn1 --tn_host 10.0.0.5 --tn_apikey 'KEY' \
      --tn_parent tank/pve --content rootdir
    # add --tn_verify_tls 0 for a self-signed certificate

## Test
    pvesm status                              # tn1 should be active, with sizes
    pct create 900 local:vztmpl/<template>.tar.zst --rootfs tn1:4 --unprivileged 1
    pct start 900 && pct exec 900 -- touch /root/hello
    pct stop 900
    pct destroy 900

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
- Calls that TrueNAS runs as background jobs are not awaited.
- No backup/ISO content, no VM disks.

## License
GPL-3.0-or-later. See `LICENSE`.
