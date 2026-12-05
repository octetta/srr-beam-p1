#!/usr/bin/env bash
set -euo pipefail

SRR_SRC="${1:-../srr}"
LUX_SRC="${2:-../lux}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -f "${SRR_SRC}/include/srr/srr_sid.h" ]; then
    echo "error: srr repo not found at ${SRR_SRC}" >&2
    exit 1
fi

if [ ! -f "${LUX_SRC}/sid-emu/sid_emu.c" ]; then
    echo "error: lux repo not found at ${LUX_SRC}" >&2
    exit 1
fi

# 1. P1 Spin firmware from srr/examples/p1_spin
SPIN_DEST="${ROOT_DIR}/firmware/p1_spin"
mkdir -p "${SPIN_DEST}"
cp "${SRR_SRC}/examples/p1_spin/"*.spin "${SPIN_DEST}/"

# 2. Local miniaudio SID emulator from lux/sid-emu + vendor/miniaudio
EMU_DEST="${ROOT_DIR}/emu"
mkdir -p "${EMU_DEST}/vendor/miniaudio" "${EMU_DEST}/vendor/srr/include/srr" "${EMU_DEST}/vendor/srr/src"
cp "${LUX_SRC}/sid-emu/"*.c "${LUX_SRC}/sid-emu/"*.h "${EMU_DEST}/"
cp "${LUX_SRC}/vendor/miniaudio/miniaudio.h" "${EMU_DEST}/vendor/miniaudio/miniaudio.h"

# 3. Minimal vendored srr C sources needed by sid_emu
for hdr in srr.h srr_sid.h srr_wire.h srr_udp.h srr_serial.h; do
    cp "${SRR_SRC}/include/srr/${hdr}" "${EMU_DEST}/vendor/srr/include/srr/${hdr}"
done

for src in srr_wire.c srr_udp.c srr_serial.c; do
    cp "${SRR_SRC}/src/${src}" "${EMU_DEST}/vendor/srr/src/${src}"
done

SRR_VER="$(cat "${SRR_SRC}/VERSION" 2>/dev/null || echo "unknown")"
SRR_SHA="$(git -C "${SRR_SRC}" rev-parse HEAD 2>/dev/null || echo "unknown")"
printf "%s %s\n" "${SRR_VER}" "${SRR_SHA}" > "${EMU_DEST}/vendor/srr/SRR_REV"

echo "Synced p1_spin + srr v${SRR_VER} (${SRR_SHA:0:7}) and sid-emu"
