#!/usr/bin/env bash
# Optional macOS helper. Build separately so the default app needs no extra tools.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
rev=decb38238e110bb144e866921f6c8245958aebae # openfortivpn v1.24.2
ssl=$(brew --prefix openssl@3)
dest="$root/macos/Resources/bin"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
git init -q
git fetch -q --depth=1 https://github.com/adrienverge/openfortivpn.git "$rev"
git checkout -q --detach "$rev"
git apply --unidiff-zero "$root/scripts/fortinet/openfortivpn.patch"
cp "$root/scripts/fortinet/wayfork_trust.c" src/
flags=(-O2)
case "$#" in
0) ;;
1) [[ "$1" == --test ]] || exit 2
   flags+=(-DWF_LOOPBACK_FIXTURE)
   # Disposable, non-root test executable. No PPP allocation.
   sed -i '' 's/if (geteuid() != 0)/if (0)/' src/main.c
   sed -i '' 's/ret = auth_request_vpn_allocation(&tunnel);/_exit(0);/' src/tunnel.c ;;
*) exit 2 ;;
esac
clang -mmacosx-version-min=26.0 -arch arm64 "${flags[@]}" \
  -DHAVE_USR_SBIN_PPPD=1 -DHAVE_UTIL_H=1 -DHAVE_MACH_MACH_H=1 \
  -DHAVE_STRUCT_TERMIOS=1 -DLEGACY_PPPD=1 -DHAVE_VDPRINTF=1 \
  -DSYSCONFDIR='"/etc"' -DPPP_PATH='"/usr/sbin/pppd"' \
  -DNETSTAT_PATH='"/usr/sbin/netstat"' -DRESOLVCONF_PATH='""' \
  -DREVISION='"1.24.2"' -DVERSION='"1.24.2"' -DPACKAGE='"openfortivpn"' \
  -I"$ssl/include" src/*.c "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a" \
  -framework CoreFoundation -framework Security -lutil -o helper
if [[ $# == 1 ]]; then
    python3 "$root/scripts/fortinet/test.py" "$ssl/bin/openssl"
    exit
fi
mkdir -p "$dest"
cp LICENSE "$dest/openfortivpn-license.txt"
cp LICENSE.OpenSSL "$dest/openfortivpn-exception.txt"
cp "$ssl/LICENSE.txt" "$dest/openfortivpn-openssl.txt"
install -m 755 helper "$dest/openfortivpn"
