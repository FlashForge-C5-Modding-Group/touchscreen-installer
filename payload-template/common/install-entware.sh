#!/bin/sh
# Entware on /usr/data/bin/opt, bind-mounted at /opt (Creator-5-Mods
# "Add Entware Package Manager" and "Enable Legacy NaN"), plus the
# packages the chosen mode needs.
set -eu
: "${OC_MODE:?}"
: "${OC_NAN_ADDR:?}"
DEMO_ROOT=${OC_DEMO_ROOT:-}
: "${OC_PAYLOAD:?}"
. "$OC_PAYLOAD/common/install-helpers.sh"

OPT_STORE=$DEMO_ROOT/usr/data/bin/opt
ENTWARE=http://bin.entware.net/mipselsf-k3.4
PACKAGES="git git-http curl ca-bundle gcc tar xz openssh-sftp-server"
# Offline fallback when the feed is unreachable (oc_fallback_install).
ENTWARE_FALLBACK_URL="https://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/packages.zip"
ENTWARE_FALLBACK_URL_ALT="http://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/packages.zip"
ENTWARE_FALLBACK_URL_BOOT="https://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/entware.zip"
ENTWARE_FALLBACK_URL_BOOT_ALT="http://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/entware.zip"
ENTWARE_FALLBACK_OPKG_URL="https://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/opkg"
ENTWARE_FALLBACK_OPKG_URL_ALT="http://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/opkg"
ENTWARE_FALLBACK_BINUTILS_URL="https://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/binutils-2.45.1.zip"
ENTWARE_FALLBACK_BINUTILS_URL_ALT="http://github.com/FlashForge-C5-Modding-Group/entware-packages/releases/latest/download/binutils-2.45.1.zip"
ENTWARE_OFFLINE=0
PAYLOAD_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# SoC: Python (and its libraries) come from python-hf, which is hard-float.
case "$OC_MODE" in
tunnel)
    PACKAGES="$PACKAGES socat"
    ;;
esac

die() { echo "ERROR $*"; exit 1; }

# opkg reports "Updated list" even when the download was an error page (a
# redirect or captive portal), and then knows no packages at all. Check for
# a package every feed has; fetch the list again over http, then https.
CONF=/opt/etc/opkg.conf
# The saved list itself (gzipped), not opkg's view, which includes installed packages.
list_ok() { { gunzip -c "$lists/$feed" 2>/dev/null || cat "$lists/$feed"; } 2>/dev/null | grep -q '^Package: tar$'; }
repair_package_list() {
    lists=$(sed -n 's/^lists_dir [a-z]* //p' "$CONF" | head -n 1)
    lists=${lists:-/opt/var/opkg-lists}
    feed=$(sed -n 's/^src\/gz \([^ ]*\) .*/\1/p' "$CONF" | head -n 1)
    feed=${feed:-entware}
    list_ok && return 0
    echo "WARN Entware's package list is empty or damaged ($(wc -c < "$lists/$feed" 2>/dev/null || echo 0) bytes); downloading it again"
    for arch in mipsel-3.4 mipsel-3x all; do
        grep -q "^arch $arch " "$CONF" || echo "arch $arch 150" >> "$CONF"
    done
    mkdir -p "$lists"
    for url in "$ENTWARE/Packages.gz" "https://bin.entware.net/mipselsf-k3.4/Packages.gz"; do
        rm -f "$lists/$feed.tmp"
        { /opt/bin/curl -fsSL -m 180 "$url" 2>/dev/null || wget -q -O - "$url"; } > "$lists/$feed.tmp" &&
            gunzip -c "$lists/$feed.tmp" 2>/dev/null | grep -q '^Package: tar$' &&
            mv "$lists/$feed.tmp" "$lists/$feed" && list_ok && return 0
        echo "STAGE Package list from $url unusable ($(wc -c < "$lists/$feed.tmp" 2>/dev/null || echo 0) bytes)"
    done
    rm -f "$lists/$feed.tmp"
    df -h /opt 2>/dev/null | tail -n 1 | sed 's/^/STAGE Space on \/opt: /'
    die "Entware's package list can't be downloaded; check the printer's internet (a captive portal or DNS filter can block bin.entware.net)"
}

if [ -n "$DEMO_ROOT" ]; then
    mkdir -p "$OPT_STORE"
    echo "STAGE Demo mode: would enable legacy NaN ($OC_NAN_ADDR), bind-mount" \
         "$OPT_STORE on /opt, install Entware from $ENTWARE and run:" \
         "opkg install" $PACKAGES
    exit 0
fi

echo "STAGE Setting the clock"
oc_set_clock || true

echo "STAGE Enabling legacy NaN"
busybox devmem "$OC_NAN_ADDR" 8 1

# Always start from a completely clean Entware tree. A half-extracted,
# damaged or wrong-architecture previous install (an /opt/bin/opkg that
# can't run) broke package postinsts later on (curl and git-http died right
# after "Configuring"), and the old move-aside-and-reinstall path kept the
# damaged tree's leftovers. Entware is stored in $OPT_STORE and bind-mounted
# at /opt; unmount first so rm cannot operate on the mounted view or an
# unexpected filesystem.
echo "STAGE Removing any existing Entware installation"
if grep -q ' /opt ' /proc/mounts; then
    umount /opt 2>/dev/null || umount -l /opt 2>/dev/null ||
        die "cannot unmount /opt; refusing to remove Entware while it is mounted"
fi
grep -q ' /opt ' /proc/mounts &&
    die "/opt is still mounted; refusing to remove Entware"

rm -rf "$OPT_STORE" "$OPT_STORE.broken" ||
    die "cannot remove the existing Entware directories"
mkdir -p "$OPT_STORE" || die "cannot create a clean Entware directory"
mount --bind "$OPT_STORE" /opt ||
    die "cannot bind-mount $OPT_STORE on /opt"

# Confirm /opt is mounted before beginning the installation.
grep -q ' /opt ' /proc/mounts ||
    die "the clean Entware directory was not mounted at /opt"

# opkg is checked after the clean install below; there is intentionally no
# reuse or repair path for a previous Entware installation.
opkg_works() {
    /opt/bin/opkg print-architecture >/dev/null 2>&1 &&
        /opt/bin/opkg list-installed >/dev/null 2>&1
}
# oc_unzip ZIP DEST
# busybox unzip handles the zip if DEST exists (it won't create it), else
# unzip; the last resort on a stock printer (before Entware brings python-hf)
# is stock's own Python 3.8, which needs its OpenSSL 1.0 libraries on
# LD_LIBRARY_PATH to import anything.
oc_unzip() {
    local zip=$1 dest=$2
    mkdir -p "$dest"
    busybox unzip -q -o "$zip" -d "$dest" 2>/dev/null && return 0
    unzip -q -o "$zip" -d "$dest" 2>/dev/null && return 0
    LD_LIBRARY_PATH=/usr/prog/Python-3.8.2/lib:/usr/prog/openssl-1.0.2d/lib:/usr/prog/libffi-3.4.4/lib \
        /usr/prog/Python-3.8.2/bin/python3 - "$zip" "$dest" <<'EOF'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
EOF
}

if [ ! -x /opt/bin/opkg ] || ! opkg_works; then
    # bin.entware.net sometimes answers 503 (busy) for opkg itself; Entware's
    # generic.sh then carries on without it and still says Congratulations.
    # Try again a few times before giving up.
    for wait in 0 15 30 60 120; do
        if [ "$wait" -gt 0 ]; then
            echo "WARN Entware's server didn't deliver opkg; trying again in ${wait}s"
            sleep "$wait"
        fi
        echo "STAGE Installing Entware"
        # With the system's tools: a leftover /opt/bin/wget or tar must not run it
        wget -O - "$ENTWARE/installer/generic.sh" | PATH=/usr/sbin:/usr/bin:/sbin:/bin sh || true
        if opkg_works; then
            break
        fi
    done
fi
# When bin.entware.net cannot deliver opkg itself, install the static opkg
# binary from the entware-packages GitHub release. Also unpack the snapshot's
# Packages.gz and compiler headers so the later steps need no Entware feed.
opkg_works || {
    dir=${TMPDIR:-/tmp}/oc-entware-boot.$$
    rm -rf "$dir"; mkdir -p "$dir"
    echo "WARN Falling back to the GitHub opkg binary from entware-packages"
    if ! { oc_download "$ENTWARE_FALLBACK_OPKG_URL" "$dir/opkg" ||
           oc_download "$ENTWARE_FALLBACK_OPKG_URL_ALT" "$dir/opkg"; }; then
        rm -rf "$dir"
        die "Entware's server (bin.entware.net) didn't deliver opkg and the GitHub opkg binary could not be downloaded; check the printer's internet and run the installer again later"
    fi
    if ! { oc_download "$ENTWARE_FALLBACK_URL_BOOT" "$dir/entware.zip" ||
           oc_download "$ENTWARE_FALLBACK_URL_BOOT_ALT" "$dir/entware.zip"; }; then
        rm -rf "$dir"
        die "the GitHub opkg binary downloaded but the entware-packages snapshot could not; check the printer's internet and run the installer again later"
    fi
    mkdir -p /opt/bin /opt/etc /opt/lib/opkg /opt/tmp /opt/var/lock /opt/var/opkg-lists /opt/include
    cp "$dir/opkg" /opt/bin/opkg && chmod 755 /opt/bin/opkg || {
        rm -rf "$dir"
        die "cannot install the GitHub opkg binary into /opt/bin/opkg"
    }
    cat > /opt/etc/opkg.conf <<'EOF'
src/gz entware http://bin.entware.net/mipselsf-k3.4
dest root /
lists_dir ext /opt/var/opkg-lists
arch all 100
arch mipsel-3x 150
arch mipsel-3.4 160
EOF
    mkdir -p "$dir/snapshot"
    if ! oc_unzip "$dir/entware.zip" "$dir/snapshot"; then
        rm -rf "$dir"
        die "cannot unpack the entware-packages snapshot"
    fi
    if [ -f "$dir/snapshot/Packages.gz" ]; then
        cp "$dir/snapshot/Packages.gz" /opt/var/opkg-lists/entware || {
            rm -rf "$dir"
            die "cannot install the snapshot package list"
        }
    fi
    if [ -f "$dir/snapshot/include.tar.gz" ] && [ ! -f /opt/include/stdio.h ]; then
        gunzip -c "$dir/snapshot/include.tar.gz" | tar x -C /opt/include || {
            rm -rf "$dir"
            die "cannot unpack compiler headers from the snapshot"
        }
    fi
    rm -rf "$dir"
    opkg_works || die "the GitHub opkg binary did not run; check the printer's internet and run the installer again later"
    ENTWARE_OFFLINE=1
}
# Package scripts need Entware's tools: gcc's postinst writes gcc's specs with
# "g++ -dumpspecs > .../specs", and with only the system's PATH g++ isn't found,
# the specs file is left empty and gcc then rejects every option.
export PATH=/opt/bin:/opt/sbin:$PATH

installed=$(/opt/bin/opkg list-installed 2>/dev/null | cut -d' ' -f1)
missing=
for package in $PACKAGES; do
    printf '%s\n' "$installed" | grep -qx "$package" || missing="$missing $package"
done
# oc_fallback_install PACKAGES...
# Last resort when bin.entware.net is unreachable (or opkg update can't fix
# the list): install the needed .ipk files from the entware-packages
# snapshot release (https://github.com/FlashForge-C5-Modding-Group/entware-packages),
# which is on GitHub and usually reachable when the Entware feed is not.
# Requires opkg itself to work (Entware installed); the bootstrap fallback
# above covers a printer without a working opkg (entware.zip).
oc_fallback_install() {
    need=
    for package in "$@"; do
        # Only what the snapshot carries; anything else must come from the feed.
        grep -qx "$package" "$PAYLOAD_DIR/entware-package-list" || continue
        installed=$(/opt/bin/opkg list-installed 2>/dev/null | cut -d' ' -f1)
        printf '%s\n' "$installed" | grep -qx "$package" || need="$need $package"
    done
    [ -n "$need" ] || return 0
    echo "WARN Falling back to the entware-packages snapshot for:$need"
    dir=${TMPDIR:-/tmp}/oc-entware-fallback.$$
    rm -rf "$dir"; mkdir -p "$dir"
    oc_download "$ENTWARE_FALLBACK_URL" "$dir/packages.zip" ||
        oc_download "$ENTWARE_FALLBACK_URL_ALT" "$dir/packages.zip" || {
        rm -rf "$dir"; return 1; }
    oc_unzip "$dir/packages.zip" "$dir" || { rm -rf "$dir"; return 1; }
    rc=0
    # shellcheck disable=SC2086
    oc_run_staged /opt/bin/opkg install --force-reinstall "$dir"/[a-z]*.ipk || rc=$?
    rm -rf "$dir"
    [ "$rc" -eq 0 ] || return "$rc"
    for package in $need; do
        /opt/bin/opkg list-installed 2>/dev/null | cut -d' ' -f1 | grep -qx "$package" ||
            { echo "WARN snapshot install did not provide $package"; return 1; }
    done
    echo "STAGE Entware packages installed from the snapshot"
}

if [ -n "$missing" ]; then
    if [ "$ENTWARE_OFFLINE" = 1 ]; then
        echo "STAGE Installing Entware packages from the snapshot:$missing"
        # shellcheck disable=SC2086
        oc_fallback_install $missing ||
            die "opkg install failed (Entware feed unreachable and the snapshot fallback failed)"
    else
        echo "STAGE Updating Entware package lists"
        /opt/bin/opkg update || true
        repair_package_list
        echo "STAGE Installing Entware packages:$missing (this takes a while)"
        # shellcheck disable=SC2086
        oc_run_staged /opt/bin/opkg install $missing ||
            oc_fallback_install $missing ||
            die "opkg install failed (online and offline)"
    fi
else
    echo "STAGE All Entware packages already installed"
fi

# A download cut short can leave a package marked installed with files
# missing, or a program whose library never arrived (git-remote-https
# without libatomic.so.1). Find those packages and reinstall them.
INFO=/opt/lib/opkg/info
broken_packages() {
    for list in "$INFO"/*.list; do
        [ -f "$list" ] || continue
        package=$(basename "$list" .list)
        while IFS= read -r file; do
            file=${file%%	*}
            [ -e "$file" ] || [ -L "$file" ] || { echo "$package"; break; }
        done < "$list"
    done
    for package in $PACKAGES; do
        [ -f "$INFO/$package.list" ] || continue
        while IFS= read -r file; do
            file=${file%%	*}
            case $file in *.so|*.so.*) continue ;; esac
            [ -f "$file" ] && [ -x "$file" ] || continue
            [ "$(dd if="$file" bs=1 skip=1 count=3 2>/dev/null)" = ELF ] || continue
            LD_TRACE_LOADED_OBJECTS=1 "$file" 2>&1 | grep -q 'not found' && { echo "$package"; break; }
        done < "$INFO/$package.list"
    done
}
broken=$(broken_packages | sort -u | tr '\n' ' ')
if [ -n "$broken" ]; then
    echo "WARN Damaged Entware packages (an interrupted download?): $broken"
    if [ "$ENTWARE_OFFLINE" = 1 ]; then
        # shellcheck disable=SC2086
        oc_fallback_install $broken || die "Entware package repair failed from the snapshot"
    else
        /opt/bin/opkg update || die "opkg update failed"
        repair_package_list
        echo "STAGE Reinstalling $broken"
        # shellcheck disable=SC2086
        oc_run_staged /opt/bin/opkg install --force-reinstall $broken || die "opkg reinstall failed"
    fi
    broken=$(broken_packages | sort -u | tr '\n' ' ')
    [ -z "$broken" ] || die "Entware packages still damaged after reinstalling: $broken"
    echo "STAGE Entware packages repaired"
fi

# Entware's binutils 2.46 ld crashes linking Pillow on MIPS (signal 11,
# "relocation truncated to fit: R_MIPS_CALL16", elfxx-mips.c assertion), even
# with -mxgot. 2.45.1 links it: install that from Entware's archive and hold it
# so an opkg upgrade doesn't bring 2.46 back.
BINUTILS_PIN=2.45.1-1
BINUTILS_PACKAGES="libbfd libctf libopcodes objdump ar binutils"
installed_binutils() { /opt/bin/ld --version 2>/dev/null | sed -n 's/.*Binutils) //p' | head -1; }
case "$(installed_binutils)" in
2.4[0-5]*|2.[0-3]*) ;;
*)
    echo "STAGE Installing binutils $BINUTILS_PIN (Entware's $(installed_binutils) ld can't link Pillow)"
    # Download the .ipk files, then install them with --force-downgrade AND
    # --force-reinstall. Passing the URLs straight to opkg with the packages
    # held made opkg keep the newer installed version ("Package binutils
    # (2.46.0-1) ... is up to date"), so ld stayed 2.46 and the link crashed
    # (issue #24).
    pin_dir=$(mktemp -d "${TMPDIR:-/tmp}/oc-binutils.XXXXXX") || die "cannot make a binutils download folder"
    fetched=1
    if [ "$ENTWARE_OFFLINE" != 1 ]; then
        for package in $BINUTILS_PACKAGES; do
            wget -q -O "$pin_dir/$package.ipk" \
                "$ENTWARE/archive/${package}_${BINUTILS_PIN}_mipsel-3.4.ipk" \
                || { fetched=; break; }
        done
    fi
    if [ -z "$fetched" ]; then
        echo "STAGE Downloading binutils $BINUTILS_PIN from the GitHub fallback"
        rm -f "$pin_dir"/*.ipk
        oc_download "$ENTWARE_FALLBACK_BINUTILS_URL" "$pin_dir/binutils.zip" ||
            oc_download "$ENTWARE_FALLBACK_BINUTILS_URL_ALT" "$pin_dir/binutils.zip" ||
            { rm -rf "$pin_dir"; die "cannot download binutils $BINUTILS_PIN fallback"; }
        oc_unzip "$pin_dir/binutils.zip" "$pin_dir" ||
            { rm -rf "$pin_dir"; die "cannot unpack binutils $BINUTILS_PIN fallback"; }
    fi
    /opt/bin/opkg flag hold $BINUTILS_PACKAGES >/dev/null 2>&1 || true
    oc_run_staged /opt/bin/opkg install --force-downgrade --force-reinstall \
        "$pin_dir"/*.ipk || die "cannot install binutils $BINUTILS_PIN"
    rm -rf "$pin_dir"
    case "$(installed_binutils)" in
    2.4[0-5]*|2.[0-3]*) ;;
    *) die "binutils is still $(installed_binutils) after the downgrade to $BINUTILS_PIN" ;;
    esac
    ;;
esac
for package in $BINUTILS_PACKAGES; do
    /opt/bin/opkg flag hold "$package" >/dev/null 2>&1 || true
done

if [ ! -f /opt/include/stdio.h ]; then
    echo "STAGE Installing compiler headers"
    mkdir -p /opt/include
    wget -O - "$ENTWARE/include/include.tar.gz" | gunzip -c | tar x -C /opt/include \
        || die "header download failed"
fi

[ "$OC_MODE" != tunnel ] || [ -x /opt/bin/socat ] || die "Entware socat missing"
[ -x /opt/bin/git ] || die "Entware git missing"
[ -x /opt/bin/gcc ] || die "Entware gcc missing"

# gcc's postinst writes its specs with g++; run without /opt/bin in PATH (as
# installers before the PATH export above did) it left the specs empty, and gcc rejected
# every option, even -Wall and --version ("unrecognized command line
# option"). Compile and link a trivial program now; if that fails, reinstall
# gcc once, which writes the specs again.
gcc_works() {
    t=$(mktemp -d "${TMPDIR:-/tmp}/oc-gcc.XXXXXX") || return 1
    printf 'int main(void){return 0;}\n' > "$t/t.c"
    /opt/bin/gcc -Wall -O2 -o "$t/t" "$t/t.c" > "$t/log" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || head -n 5 "$t/log" | sed 's/^/STAGE   /'
    rm -rf "$t"
    return "$rc"
}
if ! gcc_works; then
    echo "STAGE Entware's gcc can't compile; reinstalling it"
    if [ "$ENTWARE_OFFLINE" = 1 ]; then
        oc_fallback_install gcc || die "cannot reinstall gcc from the snapshot"
    else
        oc_run_staged /opt/bin/opkg install --force-reinstall gcc || die "cannot reinstall gcc"
    fi
    gcc_works || die "Entware's gcc still can't compile after reinstalling it"
    echo "STAGE gcc reinstalled and working"
fi

# install.sh's entware_ok runs --version on these and, if one fails, drops
# /opt/bin from PATH for every later step (no git, no gcc) although nothing
# above found a missing file or library. Same check here: reinstall the
# package that owns a failing tool; a failing file no package owns is moved
# aside so the system's tool is used instead.
tool_fails() { [ -e "/opt/bin/$1" ] && ! "/opt/bin/$1" --version >/dev/null 2>&1; }
for tool in tar grep find xz curl; do
    tool_fails "$tool" || continue
    owner=$(grep -l -e "^/opt/bin/$tool\$" -e "^/opt/bin/$tool	" "$INFO"/*.list 2>/dev/null |
        head -n 1)
    if [ -n "$owner" ]; then
        owner=$(basename "$owner" .list)
        echo "WARN Entware's $tool doesn't run; reinstalling $owner"
        if [ "$ENTWARE_OFFLINE" = 1 ]; then
            oc_fallback_install "$owner" ||
                die "cannot reinstall Entware's $owner from the snapshot"
        else
            /opt/bin/opkg update || die "opkg update failed"
            repair_package_list
            oc_run_staged /opt/bin/opkg install --force-reinstall "$owner" ||
                die "cannot reinstall Entware's $owner"
        fi
        tool_fails "$tool" && die "Entware's $tool still doesn't run after reinstalling $owner"
    else
        echo "WARN /opt/bin/$tool doesn't run and no Entware package owns it; moved to /opt/bin/$tool.broken"
        mv -f "/opt/bin/$tool" "/opt/bin/$tool.broken" || die "cannot move /opt/bin/$tool aside"
    fi
done

grep -q '/opt/bin' /etc/profile 2>/dev/null ||
    echo 'export PATH=/opt/bin:/opt/sbin:$PATH' >> /etc/profile
sync
echo "STAGE Entware ready"
