#!/usr/bin/env bash
#
# install-mona.sh - stage everything mona v3 needs for an OFFLINE install on a
#                   Windows VM, into a folder you redirect over RDP.
#
# Upstream: https://github.com/corelan/mona3
#           https://github.com/corelan/CorelanTraining   (pykd-ext, runtimes)
#
# What changed vs. the old (mona v2) version of this script:
#   - mona.py / windbglib.py now come from corelan/mona3 (Python 2 AND 3 capable)
#   - pykd is no longer a pykd.pyd dropped into winext. We now stage:
#       * pykd-ext 2.0.0.25  (pykd.dll - the WinDBG bootstrapper extension)
#       * pykd python wheels (one per interpreter: cp27-win32, cp39-win32)
#   - Python 2.7.18 AND Python 3.9.13 (32-bit) are staged, because pykd-ext
#     lets you pick the interpreter at runtime: !py -2.7 ... / !py -3.9 ...
#   - keystone-engine wheel is included (mona uses it for 64-bit assembly)
#   - 32-bit only: WinDBG x86 + pykd-ext x86 + 32-bit Python is the one
#     supported combination, and it runs fine on 64-bit Windows under WOW64
#   - VC++ 2010 SP1 x86 runtime replaces the old VC++ 2008 (msdia90) runtime;
#     the DIA dll that matters now is msdia140.dll, which ships in the wheel
#
# Usage:
#   ./install-mona.sh                 # stage the payload into ~/mona-share
#   OFFLINE=1 ./install-mona.sh       # use offline/ only, never the network
#   OFFLINE=0 ./install-mona.sh       # ignore offline/, always download
#   SAVE_OFFLINE=1 ./install-mona.sh  # also copy what it fetches into offline/
#   LIST=1 ./install-mona.sh          # print "filename|url" per line and exit
#   SHAREDIR=/tmp/mona ./install-mona.sh
#   FORCE=1 ./install-mona.sh         # ignore offline/ and re-download everything
#
# Lookup order per file: already staged in $SHAREDIR -> offline/ -> download.
#
set -uo pipefail
 
SHARENAME="${SHARENAME:-mona-share}"
SHAREDIR="${SHAREDIR:-$HOME/$SHARENAME}"
FORCE="${FORCE:-0}"
RDP_USER="${RDP_USER:-Offsec}"
RDP_HOST="${RDP_HOST:-<windows-vm-ip>}"
WEW_SRC="${WEW_SRC:-}"   # custom WinDBG workspace (.reg or .WEW); auto-detected
OFFLINE="${OFFLINE:-auto}"         # auto = offline/ first then network
                                   # 1 = never download, 0 = ignore offline/
SAVE_OFFLINE="${SAVE_OFFLINE:-0}"  # 1 = vendor what we fetch into offline/
LIST="${LIST:-0}"                  # 1 = print the manifest and exit
 
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OFFLINEDIR="${OFFLINEDIR:-$SCRIPT_DIR/offline}"
SHARE="\\\\tsclient\\$SHARENAME"
 
# versions (bump here, filenames below follow)
PYKD_VER="0.3.4.15"
PYKDEXT_VER="2.0.0.25"
PY2_VER="2.7.18"
PY3_VER="3.9.13"
KEYSTONE_VER="0.9.2"
 
MONA_RAW="https://raw.githubusercontent.com/corelan/mona3/main"
CT_RAW="https://github.com/corelan/CorelanTraining/raw/refs/heads/master"
PYPI="https://files.pythonhosted.org/packages"
 
# "filename|url" - filename is what install-mona.ps1 looks for, so don't rename
DOWNLOADS=(
    "mona.py|$MONA_RAW/mona.py"
    "windbglib.py|$MONA_RAW/windbglib.py"
    "python-${PY2_VER}.msi|https://www.python.org/ftp/python/${PY2_VER}/python-${PY2_VER}.msi"
    "python-${PY3_VER}.exe|https://www.python.org/ftp/python/${PY3_VER}/python-${PY3_VER}.exe"
    "pykd-${PYKD_VER}-cp27-none-win32.whl|$PYPI/f1/ff/8e1ec7634d26e06178820f2b4a0bd024f73de72b9ab9f2afdeae66665f1b/pykd-${PYKD_VER}-cp27-none-win32.whl"
    "pykd-${PYKD_VER}-cp39-none-win32.whl|$PYPI/67/f7/19b2380834b6b4312a89731b0f00c8185b7f1ac015f2947da2969de5b37d/pykd-${PYKD_VER}-cp39-none-win32.whl"
    "keystone_engine-${KEYSTONE_VER}-py2.py3-none-win32.whl|$PYPI/88/b9/a9d8b6837346b86bcdda56e5c3fe4ac51f98f4ed40bf71fb6bd8605516da/keystone_engine-${KEYSTONE_VER}-py2.py3-none-win32.whl"
    "pykd-ext-${PYKDEXT_VER}-x86.zip|$CT_RAW/pykd-ext/${PYKDEXT_VER}/x86.zip"
    "vc2010_runtime_redist_x86.exe|$CT_RAW/runtimes/vc2010_runtime_redist_x86.exe"
)
 
 
# sha256 for the files published with hashes on PyPI (python.org / Corelan
# artifacts are not hash-checked here, they only get a sanity check)
declare -A SHA256=(
    ["pykd-${PYKD_VER}-cp27-none-win32.whl"]="5f790c51232e8d356a5d343298123d4f2a24a1bcfe53e4b3d1e8c46993ae2039"
    ["pykd-${PYKD_VER}-cp39-none-win32.whl"]="c0b688ddd62c9509efe13d2977967c1069a0aecbf10b1317886a8bb54cd415af"
    ["keystone_engine-${KEYSTONE_VER}-py2.py3-none-win32.whl"]="9f81e480904a405ef008f1d9f0e4a05e37d2bd83c5218a27136e1a294b02c1f6"
)
 
fail=0
 
say()  { echo -e "[+] $*"; }
note() { echo -e "[=] $*"; }
warn() { echo -e "[!] $*" >&2; }
 
manifest_hash() {
    # hash for <name> from offline/SHA256SUMS, for the files PyPI publishes none
    # for (the python.org installers, the Corelan zips). Empty when not listed.
    [[ -f "$OFFLINEDIR/SHA256SUMS" ]] || return 0
    awk -v n="$1" '$2 == n { print $1; exit }' "$OFFLINEDIR/SHA256SUMS"
}
 
verify() {
    # verify <path>: size, optional sha256, and "did we get an HTML error page"
    local path="$1" name="${1##*/}" size want got
 
    size=$(stat -c %s "$path" 2>/dev/null || echo 0)
    if [[ "$size" -lt 1024 ]]; then
        warn "$name is only ${size} bytes - download looks wrong"
        return 1
    fi
 
    if head -c 512 "$path" | grep -qiE '<!doctype html|<html'; then
        warn "$name contains HTML, not the real file (check the URL)"
        return 1
    fi
 
    # a hardcoded PyPI hash always wins over the local manifest, so a tampered
    # offline/ copy cannot authorise itself by shipping a matching line
    want="${SHA256[$name]:-}"
    [[ -z "$want" ]] && want="$(manifest_hash "$name")"
    if [[ -n "$want" ]] && command -v sha256sum >/dev/null; then
        got=$(sha256sum "$path" | cut -d' ' -f1)
        if [[ "$got" != "$want" ]]; then
            warn "$name sha256 mismatch"
            warn "    expected $want"
            warn "    got      $got"
            return 1
        fi
    fi
    return 0
}
 
fetch() {
    local name="${1%%|*}"
    local url="${1#*|}"
    local dest="$SHAREDIR/$name"
 
    if [[ -s "$dest" && "$FORCE" != "1" ]] && verify "$dest" >/dev/null 2>&1; then
        note "already staged: $name"
        return 0
    fi
 
    local src="$OFFLINEDIR/$name"
    if [[ -f "$src" && "$FORCE" != "1" && "$OFFLINE" != "0" ]]; then
        cp -f "$src" "$dest"
        if verify "$dest"; then
            note "from offline/: $name"
            return 0
        fi
        warn "offline/$name failed verification - ignoring that copy"
        rm -f "$dest"
    fi
 
    if [[ "$OFFLINE" == "1" ]]; then
        warn "OFFLINE=1 but $name is not usable in $OFFLINEDIR"
        fail=1
        return 1
    fi
 
    note "downloading $name"
    if ! wget -q --show-progress --tries=3 --timeout=30 -O "$dest" "$url"; then
        warn "failed to download $url"
        rm -f "$dest"
        fail=1
        return 1
    fi
 
    if ! verify "$dest"; then
        fail=1
        return 1
    fi
 
    if [[ "$SAVE_OFFLINE" == "1" ]]; then
        mkdir -p "$OFFLINEDIR"
        cp -f "$dest" "$src"
        note "vendored into offline/: $name"
    fi
}
 
if [[ "$LIST" == "1" ]]; then
    for item in "${DOWNLOADS[@]}"; do
        echo "$item"
    done
    exit 0
fi
 
mkdir -p "$SHAREDIR"
say "staging payload in $SHAREDIR"
[[ "$OFFLINE" == "1" ]] && note "OFFLINE=1 - using $OFFLINEDIR only, no downloads"
[[ "$OFFLINE" == "0" ]] && note "OFFLINE=0 - ignoring $OFFLINEDIR, downloading everything"
[[ "$OFFLINE" != "0" && -d "$OFFLINEDIR" ]] && note "offline payload: $OFFLINEDIR"
 
for item in "${DOWNLOADS[@]}"; do
    fetch "$item"
done
 
 
if [[ "$SAVE_OFFLINE" == "1" ]]; then
    if compgen -G "$OFFLINEDIR/*" >/dev/null; then
        # written outside the directory so the manifest never hashes its own
        # temp file into itself
        tmpsums="$(mktemp)"
        rm -f "$OFFLINEDIR/SHA256SUMS"
        if ( cd "$OFFLINEDIR" && sha256sum -- * ) > "$tmpsums"; then
            mv "$tmpsums" "$OFFLINEDIR/SHA256SUMS"
            say "wrote $OFFLINEDIR/SHA256SUMS"
        else
            rm -f "$tmpsums"
            warn "could not write $OFFLINEDIR/SHA256SUMS"
            fail=1
        fi
    else
        warn "SAVE_OFFLINE=1 but nothing landed in $OFFLINEDIR"
    fi
fi
 
# your custom WinDBG workspace, if you keep one in the repo. Not downloadable,
# so it is copied from workspace/ (or next to this script, or $WEW_SRC).
stage_workspace() {
    local candidates=()
 
    shopt -s nullglob nocaseglob
    if [[ -n "$WEW_SRC" ]]; then
        candidates=("$WEW_SRC")
    else
        # .reg first: it imports silently, a .WEW pops a Security Warning
        candidates=("$SCRIPT_DIR"/workspace/*.reg "$SCRIPT_DIR"/workspace/*.wew \
                    "$SCRIPT_DIR"/*.reg "$SCRIPT_DIR"/*.wew)
    fi
    shopt -u nullglob nocaseglob
 
    if [[ ${#candidates[@]} -eq 0 ]]; then
        note "no workspace (.reg or .WEW) found - skipping (optional)"
        return 0
    fi
 
    if [[ ! -f "${candidates[0]}" ]]; then
        warn "WEW_SRC=${candidates[0]} does not exist"
        fail=1
        return 1
    fi
 
    cp -f "${candidates[0]}" "$SHAREDIR/"
    note "staged workspace: $(basename "${candidates[0]}")"
    case "${candidates[0]}" in
        *.wew|*.WEW) warn "a .WEW makes WinDBG show its Security Warning on every launch;"
                     warn "  export a .reg instead - see 'Workspaces' in the README" ;;
    esac
    if [[ ${#candidates[@]} -gt 1 ]]; then
        warn "found ${#candidates[@]} workspace files, staged only $(basename "${candidates[0]}")"
    fi
}
 
stage_workspace
 
# the PowerShell scripts travel with this one; they are source, never payload,
# so they are always taken from the clone and never from offline/
if [[ -f "$SCRIPT_DIR/install-mona.ps1" ]]; then
    cp -f "$SCRIPT_DIR/install-mona.ps1" "$SHAREDIR/"
    note "copied install-mona.ps1 from $SCRIPT_DIR"
else
    warn "install-mona.ps1 not found next to this script - put it in $SHAREDIR yourself"
    fail=1
fi
 
if [[ -f "$SCRIPT_DIR/attach-process.ps1" ]]; then
    cp -f "$SCRIPT_DIR/attach-process.ps1" "$SHAREDIR/"
    note "copied attach-process.ps1 from $SCRIPT_DIR"
else
    note "no attach-process.ps1 next to this script - skipping (optional)"
fi
 
echo
say "staged files:"
ls -lh "$SHAREDIR"
echo
 
if [[ "$fail" != "0" ]]; then
    warn "one or more items failed - fix those before running the installer"
fi
 
cat <<EOF
[+] next steps
 
    1) start RDP with the share redirected:
 
       xfreerdp3 /u:$RDP_USER /v:$RDP_HOST /drive:$SHARENAME,$SHAREDIR +clipboard /dynamic-resolution
       (older client: xfreerdp /u:$RDP_USER /v:$RDP_HOST /drive:$SHARENAME,$SHAREDIR)
 
    2) in the VM, open an **Administrator** terminal and run:
 
       powershell -ExecutionPolicy Bypass -File $SHARE\\install-mona.ps1
 
       That works as-is from cmd.exe and from PowerShell, and -File parses the
       whole script at once. (The old pipe form still works but executes one
       top-level statement at a time:
        powershell -c "cat $SHARE\\install-mona.ps1 | powershell -")
 
    3) when it finishes, open WinDBG (x86) and check:
 
       !load pykd
       !pykd.info
       !py -3.9 C:\\Tools\\mona3\\mona.py
       !py -2.7 C:\\Tools\\mona3\\mona.py
EOF
 