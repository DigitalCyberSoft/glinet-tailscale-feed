#!/usr/bin/env bash
# Build tailscale (full + micro) from a tailscale source checkout for every GL
# target architecture and package each as a gzip-tar .ipk under $OUT/<arch>/.
#
# gzip-tar (not ar) is mandatory: GL's opkg silently fails to extract the data
# member of an ar/deb-2.0 ipk. See tools/mkipk.py and the repo history.
#
# Env:
#   TS_SRC   path to a tailscale checkout at the release tag (has build_dist.sh)
#   TS_VER   tailscale version, e.g. 1.98.8
#   PKG_REV  packaging revision (default 1)
#   OUT      output dir (creates $OUT/<arch>/*.ipk and $OUT/bin/*)
set -euo pipefail

TS_SRC="${TS_SRC:?set TS_SRC to a tailscale checkout}"
TS_VER="${TS_VER:?set TS_VER e.g. 1.98.8}"
PKG_REV="${PKG_REV:-1}"
OUT="${OUT:?set OUT}"
TOOLS="$(cd "$(dirname "$0")" && pwd)"

DEPS="libc, ca-bundle, kmod-tun"
mkdir -p "$OUT/bin"

# postinst shipped in the binary ipk: after `opkg upgrade tailscale` the file is
# replaced but the old tailscaled keeps running, so the new build never starts.
# Restart the service (if the init script is present and enabled) to pick it up.
# Guarded: skip in an offline image root ($IPKG_INSTROOT), and no-op on a first
# install where gl-sdk4-tailscale (the init owner) isn't in place yet -- setup.sh
# does the enable+start there.
POSTINST="$OUT/postinst.tailscale"
cat > "$POSTINST" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] && exit 0
if [ -x /etc/init.d/tailscale ] && /etc/init.d/tailscale enabled 2>/dev/null; then
    /etc/init.d/tailscale restart
fi
exit 0
EOF

# --- compile: one binary per instruction set --------------------------------
# build_dist.sh --box => ts_include_cli (combined tailscaled+CLI, argv0 dispatch)
#
# GOFLAGS=-trimpath: strip the build-machine path prefix (the tsgo toolchain cache
# and TS_SRC checkout dir) from the embedded file table. build_dist.sh does not set
# it, so without this every source path ships absolute (verified: the file name
# table held /home/user/.cache/tsgo/<hash>/src/... and the TS_SRC path). Shaves the
# prefix off each file entry and makes the build reproducible; go merges GOFLAGS
# into every `go build`, and nothing else sets it. -s -w is already applied by
# --strip; .gopclntab can't be stripped, so this is the only non-UPX size lever left.
GOFLAGS=-trimpath
export GOFLAGS
build() { # $1=label $2=goarch $3="ENV=VAL ..." $4=extra_flags
  local label="$1" goarch="$2" goenv="$3" flags="$4"
  echo ">>> build $label ($goarch $goenv $flags)"
  ( cd "$TS_SRC"
    env CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" $goenv \
      ./build_dist.sh $flags --box --strip -o "$OUT/bin/tailscaled-$label" ./cmd/tailscaled )
}

# micro feature set: --min (drop everything, incl. RAM-heavy netstack) then add
# back exactly what the GL panel + CLI need. featuretags resolves each entry's
# Requires(), so deps come along. Learned on a GL-E750, each verified:
#   unixsocketidentity - unix-socket peer auth; without it LocalAPI returns
#                        "status/prefs access denied" to the CLI and the panel.
#   ipnbus             - the IPN bus `tailscale up` watches for login; without it
#                        up prints "not waiting for completion", no AuthURL appears,
#                        and the panel's login link times out.
#   osrouter,useroutes,advertiseroutes,useexitnode,advertiseexitnode,dns
#                      - subnet-router / exit-node / DNS the panel configures.
# ts_include_cli keeps the combined CLI. netstack stays omitted (kernel TUN routes).
MICRO_ADD="osrouter,unixsocketidentity,ipnbus,useroutes,advertiseroutes,useexitnode,advertiseexitnode,dns"
MICRO_FT="$(cd "$TS_SRC" && GOOS= GOARCH= ./tool/go run ./cmd/featuretags --min --add="$MICRO_ADD")"
build_micro() { # $1=label $2=goarch $3="ENV=VAL ..."
  echo ">>> build $1 micro ($2, tags: ts_include_cli,$MICRO_FT)"
  ( cd "$TS_SRC"
    env CGO_ENABLED=0 GOOS=linux GOARCH="$2" $3 TAGS="ts_include_cli,$MICRO_FT" \
      ./build_dist.sh --strip -o "$OUT/bin/tailscaled-$1" ./cmd/tailscaled )
}

build mips   mips   "GOMIPS=softfloat" ""
build mipsle mipsle "GOMIPS=softfloat" ""
build arm    arm    "GOARM=7"          ""
build arm64  arm64  ""                 ""
build_micro micro-mips   mips   "GOMIPS=softfloat"
build_micro micro-mipsle mipsle "GOMIPS=softfloat"
build_micro micro-arm    arm    "GOARM=7"
build_micro micro-arm64  arm64  ""

# --- package: stage installed layout then build the ipk ---------------------
pack() { # $1=archdir $2=binary_path $3=pkgname(tailscale|tailscale-micro)
  local archdir="$1" bin="$2" pkg="$3" ver deps prov conf desc s
  s="$OUT/stage/${pkg}_${archdir}"
  rm -rf "$s"; mkdir -p "$s/usr/sbin" "$s/lib/upgrade/keep.d"
  install -m0755 "$bin" "$s/usr/sbin/tailscaled"
  ln -sf tailscaled "$s/usr/sbin/tailscale"
  # Persist across firmware upgrade: without these in keep.d, sysupgrade wipes the
  # binary and the plugin's config/state, so a fw flash would silently remove Tailscale.
  printf '/etc/config/tailscale\n/etc/tailscale/\n/usr/sbin/tailscaled\n/usr/sbin/tailscale\n' > "$s/lib/upgrade/keep.d/tailscale"
  if [ "$pkg" = tailscale ]; then
    ver="${TS_VER}-${PKG_REV}"; prov="tailscaled"; conf=""
    desc="Tailscale (tailscale) for ${archdir}, current ${TS_VER} softfloat/vfp. Binary only; GUI via gl-sdk4-tailscale."
  else
    ver="${TS_VER}-micro"; prov="tailscale, tailscaled"; conf="tailscale"
    desc="Tailscale (tailscale-micro) for ${archdir}, current ${TS_VER}, size-minimized. Binary only; GUI via gl-sdk4-tailscale."
  fi
  mkdir -p "$OUT/$archdir"
  python3 "$TOOLS/mkipk.py" --name "$pkg" --version "$ver" --arch "$archdir" \
    --section net --depends "$DEPS" --provides "$prov" ${conf:+--conflicts "$conf"} \
    --desc "$desc" --data-dir "$s" --postinst "$POSTINST" \
    --out "$OUT/$archdir/${pkg}_${ver}_${archdir}.ipk"
}

# archdir  ->  which compiled binary it uses
pack mips_24kc                 "$OUT/bin/tailscaled-mips"   tailscale
pack mipsel_24kc               "$OUT/bin/tailscaled-mipsle" tailscale
pack arm_cortex-a7             "$OUT/bin/tailscaled-arm"    tailscale
pack arm_cortex-a7_neon-vfpv4  "$OUT/bin/tailscaled-arm"    tailscale
pack arm_cortex-a15_neon-vfpv4 "$OUT/bin/tailscaled-arm"    tailscale
pack arm_cortex-a9_vfpv3-d16   "$OUT/bin/tailscaled-arm"    tailscale
pack aarch64_cortex-a53        "$OUT/bin/tailscaled-arm64"  tailscale
pack aarch64_cortex-a53_neon-vfpv4 "$OUT/bin/tailscaled-arm64" tailscale
# micro for every arch: strictly smaller and lower-RAM (no netstack/gVisor). A GL
# router does subnet routing via the kernel TUN, so micro runs on every target; it
# is the safe build on low-RAM boxes (128MB e750/mango/ar750) where full+netstack
# can OOM under `tailscale up`. setup.sh auto-selects micro on <=256MB devices, and
# now finds one for every arch instead of only mips_24kc.
pack mips_24kc                 "$OUT/bin/tailscaled-micro-mips"   tailscale-micro
pack mipsel_24kc               "$OUT/bin/tailscaled-micro-mipsle" tailscale-micro
pack arm_cortex-a7             "$OUT/bin/tailscaled-micro-arm"    tailscale-micro
pack arm_cortex-a7_neon-vfpv4  "$OUT/bin/tailscaled-micro-arm"    tailscale-micro
pack arm_cortex-a15_neon-vfpv4 "$OUT/bin/tailscaled-micro-arm"    tailscale-micro
pack arm_cortex-a9_vfpv3-d16   "$OUT/bin/tailscaled-micro-arm"    tailscale-micro
pack aarch64_cortex-a53        "$OUT/bin/tailscaled-micro-arm64"  tailscale-micro
pack aarch64_cortex-a53_neon-vfpv4 "$OUT/bin/tailscaled-micro-arm64" tailscale-micro

echo ">>> done. ipks:"
find "$OUT" -name '*.ipk' -printf '  %p  %s bytes\n' | sort
