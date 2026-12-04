# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 David Roper
package PVE::Storage::Custom::TrueNASNFSPlugin;

# Proxmox storage plugin: one TrueNAS ZFS child dataset + one NFS share per
# container volume. Each share allows only the Proxmox node(s) that use it.
# The node's source IP is taken from the kernel route to TrueNAS.
# API: TrueNAS websocket JSON-RPC (wss://host/api/current), TrueNAS 25.10+.
# Content: rootdir (LXC) only.

use strict;
use warnings;

use JSON::PP qw(encode_json decode_json);
use MIME::Base64 qw(encode_base64);
use Digest::SHA qw(sha1);
use IO::Socket::SSL;
use IO::Socket::INET;
use IO::Select;
use Socket qw(inet_aton inet_ntoa);
use File::Path qw(make_path);

use PVE::Tools qw(run_command);
use PVE::Storage::Plugin;

use base qw(PVE::Storage::Plugin);

# Storage API version. Reviewed against pve-storage's ApiChangeLog for versions 11 to 17:
# nothing in 12-16 touches a container-only plugin, and 17 only changes volume types
# (see parse_volname). Report Proxmox's own version when it is inside that range.
use constant API_MIN    => 11;
use constant API_TESTED => 17;

sub api {
    my ($ver, $age) = eval { require PVE::Storage; (PVE::Storage::APIVER(), PVE::Storage::APIAGE()) };
    return API_MIN if !defined $ver;
    return $ver if $ver >= API_MIN && $ver <= API_TESTED;
    # Newer Proxmox that is still backward compatible with the version we tested.
    return API_TESTED if $ver > API_TESTED && $ver - $age <= API_TESTED;
    return API_MIN;   # out of range: Proxmox refuses to load the plugin
}

sub type { return 'truenasnfs'; }

sub plugindata {
    return {
        content => [ { rootdir => 1 }, { rootdir => 1 } ],
        format  => [ { subvol => 1 },  'subvol' ],
        'sensitive-properties' => { tn_apikey => 1 },   # stored in a root-only file
        'advanced-properties'  => { tn_verify_tls => 1 },
        meta => { 'display-name' => 'TrueNAS NFS' },   # web UI, newer Proxmox only
    };
}

sub properties {
    return {
        tn_host       => { title => 'TrueNAS host', description => "TrueNAS host or IPv4.", type => 'string' },
        tn_apikey     => { title => 'API key', description => "TrueNAS API key.", type => 'string', sensitive => 1, maxLength => 512 },
        tn_parent     => { title => 'Parent dataset', description => "Parent dataset, e.g. tank/pve.", type => 'string' },
        tn_verify_tls => { title => 'Verify TLS certificate', description => "Verify the TrueNAS TLS certificate.", type => 'boolean', default => 1 },
    };
}

sub options {
    return {
        nodes         => { optional => 1 },
        disable       => { optional => 1 },
        content       => { optional => 1 },
        tn_host       => { fixed => 1 },
        tn_apikey     => { optional => 1 },
        tn_parent     => { fixed => 1 },
        tn_verify_tls => { optional => 1 },
    };
}

# ---------- API key storage (root-only file, not storage.cfg) ----------

sub _keyfile { my ($storeid) = @_; return "/etc/pve/priv/storage/$storeid.truenas-apikey"; }

sub _write_key {
    my ($storeid, $key) = @_;
    make_path('/etc/pve/priv/storage', { mode => 0700 });
    my $file = _keyfile($storeid);
    my $old = umask(0077);
    open(my $fh, '>', "$file.tmp") or do { umask($old); die "cannot write $file: $!\n" };
    print $fh $key;
    close($fh) or do { umask($old); die "cannot write $file: $!\n" };
    umask($old);
    chmod(0600, "$file.tmp");
    rename("$file.tmp", $file) or die "cannot write $file: $!\n";
}

sub _read_key {
    my ($storeid) = @_;
    my $file = _keyfile($storeid);
    return undef if !-e $file;
    open(my $fh, '<', $file) or die "cannot read $file: $!\n";
    local $/;
    my $key = <$fh>;
    close($fh);
    $key =~ s/\s+$//;
    return $key;
}

# Copy of the storage config with the API key filled in (file first, storage.cfg as fallback).
sub _resolve {
    my ($scfg, $storeid) = @_;
    my %c = %$scfg;
    my $key = _read_key($storeid);
    $c{tn_apikey} = $key if defined $key && length $key;
    die "no TrueNAS API key for storage '$storeid'\n" if !length($c{tn_apikey} // '');
    return \%c;
}

sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;
    if (defined $sensitive{tn_apikey}) {
        _write_key($storeid, $sensitive{tn_apikey});
    } elsif (!length($scfg->{tn_apikey} // '')) {
        die "missing value for required option 'tn_apikey'\n";
    }
    return;
}

sub on_update_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;
    return if !exists $sensitive{tn_apikey};
    if (defined $sensitive{tn_apikey}) {
        _write_key($storeid, $sensitive{tn_apikey});
    } else {
        unlink(_keyfile($storeid));
    }
    return;
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;
    unlink(_keyfile($storeid));
    return;
}

# ---------- websocket JSON-RPC client ----------

my %CONN;   # per-process cache: "host" => { sock, next_id }

sub _mask {
    my ($data, $m) = @_;
    my $mask = $m x (int(length($data) / 4) + 1);
    return $data ^ substr($mask, 0, length($data));
}

sub _ws_send {
    my ($sock, $payload) = @_;
    my $len = length($payload);
    my $lf = $len <= 125 ? pack('C', 0x80 | $len)
           : $len <= 0xFFFF ? pack('Cn', 0x80 | 126, $len)
           : pack('CQ>', 0x80 | 127, $len);
    my $key = join '', map { chr(int(rand(256))) } 1 .. 4;
    my $frame = pack('C', 0x81) . $lf . $key . _mask($payload, $key);
    my $off = 0;
    while ($off < length($frame)) {
        my $w = $sock->syswrite($frame, length($frame) - $off, $off);
        die "websocket write failed: $!\n" if !defined $w;
        $off += $w;
    }
}

sub _read_exact {
    my ($sock, $want) = @_;
    my $buf = '';
    my $sel = IO::Select->new($sock);
    while (length($buf) < $want) {
        die "websocket read timeout\n" if !($sock->pending || $sel->can_read(60));
        my $r = $sock->sysread(my $chunk, $want - length($buf));
        die "websocket closed\n" if !$r;
        $buf .= $chunk;
    }
    return $buf;
}

sub _ws_recv {
    my ($sock) = @_;
    my $msg = '';
    while (1) {
        my ($b1, $b2) = unpack('CC', _read_exact($sock, 2));
        my $fin = $b1 & 0x80;
        my $op  = $b1 & 0x0f;
        my $len = $b2 & 0x7f;
        $len = unpack('n',  _read_exact($sock, 2)) if $len == 126;
        $len = unpack('Q>', _read_exact($sock, 8)) if $len == 127;
        my $key = ($b2 & 0x80) ? _read_exact($sock, 4) : undef;
        my $p = $len ? _read_exact($sock, $len) : '';
        $p = _mask($p, $key) if defined $key;
        if ($op == 0x01 || $op == 0x00) {
            $msg .= $p;
            return $msg if $fin;
        } elsif ($op == 0x08) {
            die "websocket closed by server\n";
        } elsif ($op == 0x09) {   # ping -> pong (masked, as a client must)
            my $k = join '', map { chr(int(rand(256))) } 1 .. 4;
            $sock->syswrite(pack('CC', 0x8A, 0x80 | length($p)) . $k . _mask($p, $k));
        }
    }
}

sub _rpc_raw {
    my ($c, $method, $params) = @_;
    my $id = $c->{next_id}++;
    _ws_send($c->{sock}, encode_json({ jsonrpc => '2.0', id => $id, method => $method, params => $params // [] }));
    for (1 .. 50) {   # skip unsolicited events
        my $d = decode_json(_ws_recv($c->{sock}));
        next if ref $d ne 'HASH' || !defined $d->{id} || $d->{id} ne $id;
        die "TrueNAS $method failed: " . encode_json($d->{error}) . "\n" if $d->{error};
        return $d->{result};
    }
    die "TrueNAS $method: no response\n";
}

sub _connect {
    my ($scfg) = @_;
    my $host = $scfg->{tn_host};
    my $verify = ($scfg->{tn_verify_tls} // 1) ? 1 : 0;
    my $sock = IO::Socket::SSL->new(
        PeerHost => $host, PeerPort => 443, Timeout => 15,
        SSL_verify_mode => $verify ? 0x02 : 0x00,
        SSL_hostname    => $host,
    ) or die "TrueNAS wss connect to $host failed: $SSL_ERROR\n";

    my $key = encode_base64(join('', map { chr(int(rand(256))) } 1 .. 16), '');
    print $sock "GET /api/current HTTP/1.1\r\nHost: $host\r\nUpgrade: websocket\r\n"
        . "Connection: Upgrade\r\nSec-WebSocket-Key: $key\r\nSec-WebSocket-Version: 13\r\n\r\n";
    my $resp = '';
    while ($resp !~ /\r\n\r\n/ && $sock->sysread(my $b, 1024)) { $resp .= $b; }
    die "TrueNAS websocket handshake failed\n" if $resp !~ m{^HTTP/1\.[01] 101};
    my ($acc) = $resp =~ /Sec-WebSocket-Accept:\s*(\S+)/i;
    my $exp = encode_base64(sha1($key . '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'), '');
    die "TrueNAS websocket handshake: bad accept key\n" if ($acc // '') ne $exp;

    my $c = { sock => $sock, next_id => 1 };
    _rpc_raw($c, 'auth.login_with_api_key', [ $scfg->{tn_apikey} ])
        or die "TrueNAS API key login failed\n";
    return $c;
}

sub _call {
    my ($scfg, $method, @params) = @_;
    my $k = "$scfg->{tn_host}\0$scfg->{tn_apikey}";
    my $res;
    for my $try (1, 2) {
        $CONN{$k} //= _connect($scfg);
        my @r = eval { _rpc_raw($CONN{$k}, $method, \@params) };
        if (!$@) { $res = $r[0]; last; }
        my $err = $@;
        delete $CONN{$k};                       # drop and retry once on transport errors
        die $err if $try == 2 || $err =~ /^TrueNAS /;
    }
    # A bare integer from a non-query method is a background job id: wait for it.
    if ($method !~ /\.(?:query|get_instance)$/ && defined $res && !ref($res) && $res =~ /^\d+$/) {
        return _wait_job($scfg, $method, $res);
    }
    return $res;
}

sub _wait_job {
    my ($scfg, $method, $job_id, $timeout) = @_;
    $timeout //= 300;
    my $waited = 0;
    my $delay  = 0.2;
    while ($waited < $timeout) {
        my $jobs = _call($scfg, 'core.get_jobs', [ [ 'id', '=', $job_id + 0 ] ]);
        my $job = $jobs && ref $jobs eq 'ARRAY' ? $jobs->[0] : undef;
        if ($job) {
            return $job->{result} if $job->{state} eq 'SUCCESS';
            die "TrueNAS $method job $job_id failed: " . ($job->{error} // 'unknown error') . "\n"
                if $job->{state} eq 'FAILED' || $job->{state} eq 'ABORTED';
        }
        select(undef, undef, undef, $delay);
        $waited += $delay;
        $delay = $delay < 2 ? $delay * 2 : 2;
    }
    die "TrueNAS $method job $job_id did not finish within ${timeout}s\n";
}

# ---------- helpers ----------

# Source IP the kernel uses to reach TrueNAS.
sub _node_ip {
    my ($scfg) = @_;
    my $packed = inet_aton($scfg->{tn_host}) or die "cannot resolve $scfg->{tn_host}\n";
    my $dest = inet_ntoa($packed);
    my $out = '';
    run_command(['ip', '-j', '-4', 'route', 'get', $dest],
        outfunc => sub { $out .= shift }, errmsg => 'ip route get failed');
    my $ip = decode_json($out)->[0]->{prefsrc}
        or die "no source address found for route to $dest\n";
    return $ip;
}

sub _ds { my ($scfg, $name) = @_; return "$scfg->{tn_parent}/$name"; }
sub _mountpoint { my ($scfg, $name) = @_; return '/mnt/' . _ds($scfg, $name); }

sub _find_share {
    my ($scfg, $name) = @_;
    my $res = _call($scfg, 'sharing.nfs.query', [ [ 'path', '=', _mountpoint($scfg, $name) ] ]);
    return $res->[0];
}

sub _get_ds {
    my ($scfg, $id) = @_;
    my $res = _call($scfg, 'pool.dataset.query', [ [ 'id', '=', $id ] ]);
    return $res->[0];
}

sub _create_share {
    my ($scfg, $storeid, $name) = @_;
    return _call($scfg, 'sharing.nfs.create', {
        path => _mountpoint($scfg, $name),
        hosts => [ _node_ip($scfg) ],          # only this node; others are added on mount
        networks => [],
        maproot_user => 'root', maproot_group => 'root',   # LXC needs root ownership
        security => [ 'SYS' ],
        ro => JSON::PP::false, enabled => JSON::PP::true,
        comment => "pve:$storeid:$name",
    });
}

sub _localpath { my ($class, $scfg, $storeid, $name) = @_; return "/mnt/pve/$storeid/$name"; }
sub _is_mounted { return system('mountpoint', '-q', $_[0]) == 0; }

# Make sure this node is allowed on the share, then mount it.
sub _mount_vol {
    my ($class, $scfg, $storeid, $name) = @_;
    my $ip = _node_ip($scfg);
    my $share = _find_share($scfg, $name) or die "no NFS share for $name on TrueNAS\n";
    if (!grep { $_ eq $ip } @{ $share->{hosts} // [] }) {
        _call($scfg, 'sharing.nfs.update', $share->{id}, { hosts => [ @{ $share->{hosts} // [] }, $ip ] });
    }
    my $dir = $class->_localpath($scfg, $storeid, $name);
    make_path($dir);
    return $dir if _is_mounted($dir);
    run_command(['mount', '-t', 'nfs', '-o', "vers=4,hard,clientaddr=$ip",
        "$scfg->{tn_host}:" . _mountpoint($scfg, $name), $dir],
        errmsg => "mount of $name failed");
    return $dir;
}

sub _umount_vol {
    my ($class, $scfg, $storeid, $name) = @_;
    my $dir = $class->_localpath($scfg, $storeid, $name);
    run_command(['umount', $dir], errmsg => "umount of $name failed") if _is_mounted($dir);
}

# ---------- PVE plugin interface ----------

sub parse_volname {
    my ($class, $volname) = @_;
    if ($volname =~ m!^(subvol-(\d+)-[a-zA-Z0-9_\-]+)$!) {
        # Like the in-tree ZFS plugin: 'images' before API 17, 'ct-vol' from 17 on.
        my $vtype = $class->can('guest_volume_vtype') ? $class->guest_volume_vtype('subvol', $1) : 'images';
        return ($vtype, $1, $2, undef, undef, undef, 'subvol');
    }
    die "unable to parse volume name '$volname'\n";
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;
    die "snapshots are not supported\n" if defined $snapname;
    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    return ($class->_localpath($scfg, $storeid, $name), $vmid, $vtype);
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size_kib) = @_;
    $scfg = _resolve($scfg, $storeid);
    die "only subvol format is supported\n" if $fmt ne 'subvol';
    if (!$name) {
        my %used = map { ($_->{volid} =~ s/^.*://r) => 1 } @{ $class->list_images($storeid, $scfg, $vmid) };
        my $i = 0;
        $i++ while $used{"subvol-$vmid-disk-$i"};
        $name = "subvol-$vmid-disk-$i";
    }
    my $bytes = $size_kib * 1024;

    _call($scfg, 'pool.dataset.create', {
        name => _ds($scfg, $name), type => 'FILESYSTEM',
        refquota => $bytes, acltype => 'POSIX', aclmode => 'DISCARD', atime => 'OFF',
    });

    eval {
        _create_share($scfg, $storeid, $name);
        $class->_mount_vol($scfg, $storeid, $name);
    };
    if (my $err = $@) {
        eval { $class->free_image($storeid, $scfg, $name, 0) };
        die $err;
    }
    return $name;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $format) = @_;
    $scfg = _resolve($scfg, $storeid);
    my (undef, $name) = $class->parse_volname($volname);
    eval { $class->_umount_vol($scfg, $storeid, $name) };
    warn $@ if $@;
    my $share = _find_share($scfg, $name);
    _call($scfg, 'sharing.nfs.delete', $share->{id}) if $share;
    _call($scfg, 'pool.dataset.delete', _ds($scfg, $name), { recursive => JSON::PP::false });
    return undef;
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    $scfg = _resolve($scfg, $storeid);
    my $res = _call($scfg, 'pool.dataset.query',
        [ [ 'id', '^', "$scfg->{tn_parent}/" ] ], { extra => { flat => JSON::PP::true } });
    my @out;
    for my $d (@{ $res // [] }) {
        my ($short, $id) = $d->{name} =~ m!^\Q$scfg->{tn_parent}\E/(subvol-(\d+)-[^/]+)$! or next;
        next if defined $vmid && $id != $vmid;
        my $volid = "$storeid:$short";
        next if $vollist && !grep { $_ eq $volid } @$vollist;
        push @out, { volid => $volid, format => 'subvol', vmid => $id + 0,
                     size => $d->{refquota}{parsed} // 0 };
    }
    return \@out;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    $scfg = _resolve($scfg, $storeid);
    my $d = _get_ds($scfg, $scfg->{tn_parent}) or die "parent dataset $scfg->{tn_parent} not found\n";
    my $used  = $d->{used}{parsed}      // 0;
    my $avail = $d->{available}{parsed} // 0;
    return ($used + $avail, $avail, $used, 1);
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    $scfg = _resolve($scfg, $storeid);
    _get_ds($scfg, $scfg->{tn_parent}) or die "parent dataset $scfg->{tn_parent} not found\n";
    make_path("/mnt/pve/$storeid");
    return 1;
}

sub deactivate_storage { return 1; }

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    $scfg = _resolve($scfg, $storeid);
    my (undef, $name) = $class->parse_volname($volname);
    $class->_mount_vol($scfg, $storeid, $name);
    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    my (undef, $name) = $class->parse_volname($volname);
    $class->_umount_vol($scfg, $storeid, $name);
    return 1;
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running) = @_;
    $scfg = _resolve($scfg, $storeid);
    my (undef, $name) = $class->parse_volname($volname);
    _call($scfg, 'pool.dataset.update', _ds($scfg, $name), { refquota => $size });
    return $size;
}

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    $scfg = _resolve($scfg, $storeid);
    my (undef, $name) = $class->parse_volname($volname);
    my $d = _get_ds($scfg, _ds($scfg, $name)) or die "dataset for $name not found\n";
    my $size = $d->{refquota}{parsed} // 0;
    return wantarray ? ($size, 'subvol', $d->{used}{parsed} // 0, undef) : $size;
}

# No snapshots, templates or clones.
sub volume_has_feature { return undef; }

1;
