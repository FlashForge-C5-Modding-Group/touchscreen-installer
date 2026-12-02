#!/usr/bin/env python3
# eMMC at 100 MHz on FlashForge's stock kernels, which run it at 25 MHz in
# HS200 (8 bits, 1.8 V) only because their device tree caps the host there
# (max-frequency 25 MHz). debugfs can set the clock up to that cap, so the
# cap (mmc_host.f_max) is raised in RAM first: the struct is found by its
# f_max next to the caps/caps2 words debugfs shows, and only a single match is
# changed. A read of the read-only root filesystem has to give the same data
# before and after, or the clock goes back to 25 MHz. On a Creator 5 Pro
# (kernel 2.0.7) reads went from 22 to 41 MB/s.
#
# Shared by OpenCreator's boot (startup/scripts/09-emmc-clock.sh) and the
# installer (payload/common/emmc_clock.py); keep both copies the same.
import hashlib
import os
import struct
import subprocess
import sys

MMC = '/sys/kernel/debug/mmc0'
STOCK_HZ = 25000000
TARGET_HZ = 100000000
CHECK = '/dev/mmcblk0p4'  # squashfs root, mounted read-only
CHECK_BYTES = 32 << 20


def log(msg):
    print('emmc: ' + msg)
    sys.stdout.flush()


def actual_clock():
    with open(MMC + '/ios') as f:
        for line in f:
            if line.startswith('actual clock:'):
                return int(line.split()[2])
    return 0


def set_clock(hz):
    with open(MMC + '/clock', 'w') as f:
        f.write('%d\n' % hz)


def devmem(addr, value=None):
    cmd = ['busybox', 'devmem', '%#x' % addr, '32']
    if value is not None:
        cmd.append('%#x' % value)
    out = subprocess.check_output(cmd).decode().strip()
    return None if value is not None else int(out, 16)


def check_sum():
    with open('/proc/sys/vm/drop_caches', 'w') as f:
        f.write('3\n')
    h = hashlib.md5()
    with open(CHECK, 'rb') as f:
        left = CHECK_BYTES
        while left:
            buf = f.read(min(left, 1 << 20))
            if not buf:
                break
            h.update(buf)
            left -= len(buf)
    return h.hexdigest()


def mmc_errors():
    out = subprocess.check_output(['dmesg']).decode(errors='replace').lower()
    return sum(1 for line in out.splitlines()
               if ('mmc' in line and any(w in line for w in
                                         ('error', 'timeout', 'crc', 'fail')))
               or 'i/o error' in line)


def lowmem_end():
    with open('/proc/iomem') as f:
        for line in f:
            if line.startswith('00000000-') and 'System RAM' in line:
                return int(line.split('-')[1].split()[0], 16) + 1
    return 0


def find_fmax():
    with open(MMC + '/caps') as f:
        caps = int(f.read(), 16)
    with open(MMC + '/caps2') as f:
        caps2 = int(f.read(), 16)
    want = struct.pack('<I', STOCK_HZ)
    tail = struct.pack('<II', caps, caps2)
    hits = []
    chunk = 1 << 20
    with open('/dev/mem', 'rb', buffering=0) as mem:
        for base in range(0, lowmem_end(), chunk):
            try:
                mem.seek(base)
                buf = mem.read(chunk + 128)
            except OSError:
                continue
            i = buf.find(want)
            while 0 <= i < chunk:
                if buf.find(tail, i + 4, i + 96) != -1:
                    hits.append(base + i)
                i = buf.find(want, i + 1)
    return hits


def main():
    if os.path.exists('/proc/config.gz'):
        return 0  # OpenCreator's kernel runs the eMMC at 100 MHz itself
    if not os.path.isdir(MMC):
        subprocess.call(['mount', '-t', 'debugfs', 'none', '/sys/kernel/debug'])
    if not os.path.isdir(MMC):
        log('no %s; left as it is' % MMC)
        return 0
    now = actual_clock()
    if now >= TARGET_HZ:
        log('already at %d MHz' % (now // 1000000))
        return 0
    if now != STOCK_HZ:
        log('clock is %d Hz, not the stock 25 MHz; left as it is' % now)
        return 0
    hits = find_fmax()
    if len(hits) != 1:
        log('found the host %d times instead of once; left at 25 MHz' % len(hits))
        return 0
    addr = hits[0]
    before = check_sum()
    errors = mmc_errors()
    devmem(addr, TARGET_HZ)
    try:
        set_clock(TARGET_HZ)
        ok = check_sum() == before and mmc_errors() == errors
    except (OSError, subprocess.CalledProcessError):
        ok = False
    if not ok:
        set_clock(STOCK_HZ)
        devmem(addr, STOCK_HZ)
        log('reads changed at 100 MHz; back to 25 MHz')
        return 1
    log('%d MHz (cap at %#x raised from 25 MHz)' % (actual_clock() // 1000000, addr))
    return 0


if __name__ == '__main__':
    sys.exit(main())
