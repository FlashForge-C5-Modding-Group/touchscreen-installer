#!/usr/bin/env python3
"""Grow the Creator 5's userdata partition (/usr/data) onto a bigger eMMC.

A bigger eMMC flashed with the stock image still has the stock GPT: its backup
header sits where the stock 7.2 GiB eMMC ends, not at the end of the new one.
That is how a bigger eMMC is recognised; on a stock-size eMMC nothing changes.

On a bigger one the GPT is rewritten with userdata running to the end of the
eMMC (only that partition's end moves), the kernel is told the new size, and
the mounted ext4 filesystem is grown in place with resize2fs. If the kernel
won't take the new size while /usr/data is mounted, reboot and run --expand
again: the next boot reads the new table and the filesystem is grown then.
Some stock images have no resize2fs: --expand installs Entware's, and without
either nothing is changed, so the table never runs ahead of the filesystem.

Nothing is changed unless asked:
    emmc_expand.py            only report what --expand would do
    emmc_expand.py --expand   expand, if the eMMC is bigger
"""

import argparse
import array
import fcntl
import os
import platform
import shutil
import struct
import subprocess
import sys
import zlib

SECTOR = 512
ALIGN = 2048                    # partitions start/end on 1 MiB boundaries
BACKUP_RESERVE = 33             # backup entry area + header, as sgdisk leaves it
MIN_GROW = 16 * 1024 * 1024     # don't bother for less
GPT_HEADER = struct.Struct('<8sIIII QQQQ16sQIII')
LOCK = '/tmp/emmc-expand.lock'


class Refused(Exception):
    """Something isn't the layout this tool knows; nothing was written."""


def log(msg):
    print('emmc-expand: ' + msg, flush=True)


def crc32(data):
    return zlib.crc32(data) & 0xffffffff


def read_sys(path):
    with open(path) as f:
        return f.read().strip()


# ---------------------------------------------------------------- GPT

class Gpt(object):
    def __init__(self, raw):
        # raw: the disk's first 34 sectors
        hdr = raw[SECTOR:SECTOR + GPT_HEADER.size]
        (sig, self.revision, self.header_size, hcrc, _, my_lba, self.alt_lba,
         self.first_usable, self.last_usable, self.guid, self.entries_lba,
         self.n_entries, self.entry_size, ecrc) = GPT_HEADER.unpack(hdr)
        if sig != b'EFI PART' or my_lba != 1:
            raise Refused('no primary GPT on the disk')
        if not 92 <= self.header_size <= SECTOR:
            raise Refused('odd GPT header size %d' % self.header_size)
        check = bytearray(raw[SECTOR:SECTOR + self.header_size])
        check[16:20] = b'\0\0\0\0'
        if crc32(bytes(check)) != hcrc:
            raise Refused('primary GPT header checksum is wrong')
        self.extra = bytes(raw[SECTOR + 92:SECTOR + self.header_size])
        size = self.n_entries * self.entry_size
        start = self.entries_lba * SECTOR
        if self.entries_lba != 2 or self.entry_size < 128 or start + size > len(raw):
            raise Refused('odd GPT entry array (lba %d, %d x %d)'
                          % (self.entries_lba, self.n_entries, self.entry_size))
        self.entries = bytearray(raw[start:start + size])
        if crc32(bytes(self.entries)) != ecrc:
            raise Refused('GPT entry array checksum is wrong')
        self.mbr = bytearray(raw[:SECTOR])

    def entry(self, number):
        off = (number - 1) * self.entry_size
        e = self.entries[off:off + self.entry_size]
        first, last = struct.unpack('<QQ', e[32:48])
        name = e[56:128].decode('utf-16-le', 'replace').split('\0')[0]
        return off, first, last, name, e[:16] != b'\0' * 16

    def used(self):
        return [(n,) + self.entry(n)[1:4] for n in range(1, self.n_entries + 1)
                if self.entry(n)[4]]

    def set_last(self, number, last):
        off = (number - 1) * self.entry_size
        struct.pack_into('<Q', self.entries, off + 40, last)

    def header(self, my_lba, alt_lba, entries_lba):
        hdr = bytearray(GPT_HEADER.pack(
            b'EFI PART', self.revision, self.header_size, 0, 0, my_lba, alt_lba,
            self.first_usable, self.last_usable, self.guid, entries_lba,
            self.n_entries, self.entry_size, crc32(bytes(self.entries))) + self.extra)
        struct.pack_into('<I', hdr, 16, crc32(bytes(hdr)))
        return bytes(hdr).ljust(SECTOR, b'\0')


def plan(gpt, disk_sectors, number):
    """The new end of partition `number`, or None if the eMMC isn't bigger
    than the table describes."""
    if gpt.alt_lba + 1 >= disk_sectors:
        return None
    parts = gpt.used()
    mine = [p for p in parts if p[0] == number]
    if not mine:
        raise Refused('partition %d is not in the GPT' % number)
    _, first, last, name = mine[0]
    if name != 'userdata':
        raise Refused('partition %d is "%s", not userdata' % (number, name))
    if max(p[2] for p in parts) != last:
        raise Refused('userdata is not the last partition on the eMMC')
    new_last_usable = disk_sectors - BACKUP_RESERVE - 1
    new_last = (new_last_usable + 1) // ALIGN * ALIGN - 1
    if (new_last - last) * SECTOR < MIN_GROW:
        return None
    return new_last


def rewrite(gpt, disk_sectors, number, new_last):
    """(offset, bytes) writes for the grown table: backup first, then the
    primary, so an interrupted write leaves the old primary in charge."""
    gpt.set_last(number, new_last)
    gpt.last_usable = disk_sectors - BACKUP_RESERVE - 1
    alt = disk_sectors - 1
    backup_entries = disk_sectors - BACKUP_RESERVE
    entries = bytes(gpt.entries).ljust((BACKUP_RESERVE - 1) * SECTOR, b'\0')
    writes = [
        (backup_entries * SECTOR, entries),
        (alt * SECTOR, gpt.header(alt, 1, backup_entries)),
        (2 * SECTOR, bytes(gpt.entries)),
        (SECTOR, gpt.header(1, alt, 2)),
    ]
    mbr = gpt.mbr
    if mbr[510:512] == b'\x55\xaa' and mbr[446 + 4] == 0xee:
        struct.pack_into('<I', mbr, 446 + 12, min(disk_sectors - 1, 0xffffffff))
        writes.append((0, bytes(mbr)))
    return writes


# ---------------------------------------------------------------- disk

def find_data(mount):
    dev = None
    with open('/proc/mounts') as f:
        for line in f:
            fields = line.split()
            if fields[1] == mount:
                dev = fields[0]
    if dev is None or not dev.startswith('/dev/'):
        raise Refused('%s is not mounted from a block device' % mount)
    part = os.path.basename(os.path.realpath(dev))
    sysdir = '/sys/class/block/' + part
    if not os.path.exists(sysdir + '/partition'):
        raise Refused('%s is not a partition' % dev)
    disk = os.path.basename(os.path.dirname(os.path.realpath(sysdir)))
    if read_sys('/sys/class/block/%s/queue/logical_block_size' % disk) != str(SECTOR):
        raise Refused('/dev/%s does not use 512-byte sectors' % disk)
    return {
        'dev': '/dev/' + part, 'disk': '/dev/' + disk, 'disk_name': disk,
        'number': int(read_sys(sysdir + '/partition')),
        'start': int(read_sys(sysdir + '/start')),
        'kernel_sectors': int(read_sys(sysdir + '/size')),
        'disk_sectors': int(read_sys('/sys/class/block/%s/size' % disk)),
    }


def blkpg_ioctl():
    # BLKPG is _IO(0x12, 105). MIPS encodes "no data" as 1 in the top 3 bits.
    nr = 0x1269
    return nr | (1 << 29) if platform.machine().startswith('mips') else nr


def kernel_resize(disk, number, start, sectors):
    """Tell the kernel a partition's new size. False if it refused."""
    part = struct.pack('@qqi64s64s', start * SECTOR, sectors * SECTOR, number,
                       b'', b'')
    part += b'\0' * (-len(part) % 8)
    data = array.array('b', part)
    arg = struct.pack('@iiiP', 3, 0, len(part), data.buffer_info()[0])  # BLKPG_RESIZE_PARTITION
    fd = os.open(disk, os.O_RDONLY)
    try:
        fcntl.ioctl(fd, blkpg_ioctl(), arg)
        return True
    except OSError as e:
        log('the kernel did not take the new size now (%s)' % e)
        return False
    finally:
        os.close(fd)


def fs_bytes(dev):
    with open(dev, 'rb') as f:
        f.seek(1024)
        sb = f.read(1024)
    if struct.unpack_from('<H', sb, 0x38)[0] != 0xef53:
        return None
    blocks = struct.unpack_from('<I', sb, 0x4)[0]
    if struct.unpack_from('<I', sb, 0x60)[0] & 0x80:    # 64bit
        blocks |= struct.unpack_from('<I', sb, 0x150)[0] << 32
    return blocks * (1024 << struct.unpack_from('<I', sb, 0x18)[0])


def find_tool(name):
    return shutil.which(name, path=os.environ.get('PATH', '') +
                        ':/sbin:/usr/sbin:/opt/sbin:/opt/bin')


def resize_tool(check):
    """resize2fs, installed from Entware when the stock image has none.
    Reporting only (check) never installs: it names the tool --expand would
    install, or None when there's no way to get it."""
    tool = find_tool('resize2fs')
    if tool is not None:
        return tool
    opkg = find_tool('opkg')
    if opkg is None:
        return None
    if check:
        return 'resize2fs (from Entware, installed on --expand)'
    log('resize2fs missing: installing it from Entware')
    subprocess.call([opkg, 'update'])
    subprocess.call([opkg, 'install', 'resize2fs'])
    return find_tool('resize2fs')


def size(sectors):
    return '%.1f GiB' % (sectors * SECTOR / 1024.0 ** 3)


def run(mount, check):
    d = find_data(mount)
    with open(d['disk'], 'rb') as f:
        gpt = Gpt(f.read(34 * SECTOR))
    log('%s is %s; the GPT was made for %s; %s (%s) is %s' % (
        d['disk'], size(d['disk_sectors']), size(gpt.alt_lba + 1), d['dev'],
        mount, size(d['kernel_sectors'])))

    new_last = plan(gpt, d['disk_sectors'], d['number'])
    # Before the table changes: a partition grown without resize2fs to grow
    # its filesystem would leave the extra space unused
    resize2fs = None
    if new_last is not None:
        resize2fs = resize_tool(check)
        if resize2fs is None:
            raise Refused('resize2fs not found and no Entware to install it')
    if new_last is None:
        table_last = gpt.entry(d['number'])[2]
        log('the eMMC is not bigger than its partition table: nothing to expand')
    elif check:
        log('would grow %s to %s' % (d['dev'], size(new_last - d['start'] + 1)))
        return 0
    else:
        writes = rewrite(gpt, d['disk_sectors'], d['number'], new_last)
        fd = os.open(d['disk'], os.O_RDWR | os.O_SYNC)
        try:
            for offset, data in writes:
                os.lseek(fd, offset, os.SEEK_SET)
                os.write(fd, data)
            os.fsync(fd)
        finally:
            os.close(fd)
        table_last = new_last
        log('partition table updated: %s now runs to the end of the eMMC'
            % d['dev'])

    table_sectors = table_last - d['start'] + 1
    if d['kernel_sectors'] < table_sectors:
        if check:
            log('the kernel still sees the old size; it updates on expand or reboot')
            return 0
        if not kernel_resize(d['disk'], d['number'], d['start'], table_sectors):
            log('reboot the printer to finish; the filesystem is grown then')
            return 0
        d['kernel_sectors'] = int(read_sys(
            '/sys/class/block/%s/size' % os.path.basename(d['dev'])))

    fs = fs_bytes(d['dev'])
    if fs is None:
        raise Refused('%s is not ext2/3/4' % d['dev'])
    if d['kernel_sectors'] * SECTOR - fs < MIN_GROW:
        log('the filesystem already fills %s (%s)' % (d['dev'], size(fs // SECTOR)))
        return 0
    if resize2fs is None:
        resize2fs = resize_tool(check)
    if resize2fs is None:
        raise Refused('resize2fs not found and no Entware to install it')
    if check:
        log('would grow the filesystem from %s to %s'
            % (size(fs // SECTOR), size(d['kernel_sectors'])))
        return 0
    log('growing the filesystem from %s to %s' % (size(fs // SECTOR),
                                                  size(d['kernel_sectors'])))
    if subprocess.call([resize2fs, d['dev']]) != 0:
        log('resize2fs failed')
        return 1
    log('done: %s is now %s' % (mount, size(fs_bytes(d['dev']) // SECTOR)))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--expand', action='store_true',
                    help='expand (without it, only report)')
    ap.add_argument('--mount', default='/usr/data', help=argparse.SUPPRESS)
    args = ap.parse_args()
    check = not args.expand
    if not check and os.geteuid() != 0:
        log('needs root')
        return 1
    with open(LOCK, 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            status = run(args.mount, check)
            if check:
                log('nothing was changed; run with --expand to expand')
            return status
        except Refused as e:
            log('left alone: %s' % e)
            return 0 if check else 1


if __name__ == '__main__':
    sys.exit(main())
