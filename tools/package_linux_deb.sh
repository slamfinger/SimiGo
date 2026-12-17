#!/usr/bin/env bash
# Build a .deb from the staged VeriCarry Linux package (vericarry-tray,
# vericarry-server, resource bundles, private runtime libraries).
#
# Usage: tools/package_linux_deb.sh <staged-dir> <output.deb> <version> [architecture]
#
# The staged directory is installed verbatim as /opt/vericarry; /usr/bin holds
# symlinks so the tray resolves its sibling host through /proc/self/exe (the
# same lookup the tar.gz uses). Runtime libraries shipped in the staged
# directory stay private to the package; the Debian packages that own the
# system libraries ldd resolves outside it become `Depends`.

set -euo pipefail

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "usage: $0 <staged-dir> <output.deb> <version> [architecture]" >&2
  exit 2
fi

stage="$1"
output="$2"
version="$3"
arch="${4:-$(dpkg --print-architecture)}"

if [ ! -x "$stage/vericarry-tray" ] || [ ! -x "$stage/vericarry-server" ]; then
  echo "staged directory must hold vericarry-tray and vericarry-server: $stage" >&2
  exit 2
fi
case "$version" in
  *[!0-9A-Za-z.+~-]*) echo "invalid Debian version: $version" >&2; exit 2 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
root="$work/root"
mkdir -p "$root/DEBIAN" "$root/opt/vericarry" \
  "$root/usr/bin" "$root/usr/share/applications" \
  "$root/usr/share/icons/hicolor/64x64/apps"

cp -a "$stage"/. "$root/opt/vericarry/"
ln -sf /opt/vericarry/vericarry-tray "$root/usr/bin/vericarry-tray"
ln -sf /opt/vericarry/vericarry-server "$root/usr/bin/vericarry-server"

cat > "$root/usr/share/applications/vericarry.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=VeriCarry
Comment=Local OpenAI-compatible host with an information space
Exec=/usr/bin/vericarry-tray
Icon=vericarry
Terminal=false
Categories=Utility;Development;
StartupNotify=false
EOF

python3 - "$root/usr/share/icons/hicolor/64x64/apps/vericarry.png" <<'PY'
import struct
import sys
import zlib

# The same circle-and-"S" glyph the tray publishes through StatusNotifier,
# rasterised at 64 px for desktop launchers.
size = 64
glyph = [
    [0, 1, 1, 1, 0],
    [1, 0, 0, 0, 1],
    [1, 0, 0, 0, 0],
    [0, 1, 1, 1, 0],
    [0, 0, 0, 0, 1],
    [1, 0, 0, 0, 1],
    [0, 1, 1, 1, 0],
]
scale = max(1, size // 11)
glyph_width, glyph_height = 5 * scale, 7 * scale
glyph_x, glyph_y = (size - glyph_width) // 2, (size - glyph_height) // 2
center = (size - 1) / 2.0
radius = size / 2.0 - 0.5

rows = []
for y in range(size):
    row = bytearray([0])
    for x in range(size):
        dx, dy = x - center, y - center
        if dx * dx + dy * dy <= radius * radius:
            red, green, blue, alpha = 31, 78, 121, 255
        else:
            red, green, blue, alpha = 0, 0, 0, 0
        if glyph_x <= x < glyph_x + glyph_width and glyph_y <= y < glyph_y + glyph_height:
            if glyph[(y - glyph_y) // scale][(x - glyph_x) // scale]:
                red, green, blue, alpha = 255, 255, 255, 255
        row += bytes((red, green, blue, alpha))
    rows.append(bytes(row))

def chunk(tag, data):
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))

png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
png += chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
PY

# Packages owning the system libraries that the executables and the private
# libraries beside them link against. Looking at both matters: the executables
# no longer name libcurl directly, libFoundationNetworking beside them does.
: > "$work/ldd.txt"
for exe in vericarry-tray vericarry-server; do
  ldd "$stage/$exe" >> "$work/ldd.txt"
done
if grep -q "not found" "$work/ldd.txt"; then
  echo "unresolved library in the staged package:" >&2
  grep "not found" "$work/ldd.txt" >&2
  exit 1
fi
: > "$work/deps.txt"
for file in "$stage/vericarry-tray" "$stage/vericarry-server" "$stage"/*.so*; do
  [ -f "$file" ] || continue
  while IFS= read -r needed; do
    [ -n "$needed" ] || continue
    lib="$(awk -v n="$needed" '$1 == n && $2 == "=>" { print $3; exit }' "$work/ldd.txt")"
    [ -n "$lib" ] || continue
    case "$lib" in
      "$stage"/*) continue ;;
    esac
    real="$(readlink -f "$lib" 2>/dev/null || true)"
    [ -n "$real" ] || continue
    case "$real" in
      /lib/*|/usr/lib/*)
        pkg="$(dpkg -S "$real" 2>/dev/null | head -1 | cut -d: -f1 || true)"
        [ -n "$pkg" ] && printf '%s\n' "$pkg" >> "$work/deps.txt"
        ;;
    esac
  done < <(readelf -d "$file" | awk '/\(NEEDED\)/ { gsub(/\[|\]/, "", $NF); print $NF }')
done
deps="$(sort -u "$work/deps.txt" | paste -sd, - | sed 's/,/, /g')"

# A build shell may run with umask 077; dpkg-deb refuses a private control
# directory and would otherwise ship unreadable desktop files. Normalise the
# tree explicitly instead of inheriting whoever ran the script.
chmod 0755 "$root" "$root/DEBIAN"
chmod -R a+rX "$root/opt" "$root/usr"

installed_kb="$(du -sk "$root" | cut -f1)"
cat > "$root/DEBIAN/control" <<EOF
Package: vericarry
Version: $version
Section: utils
Priority: optional
Architecture: $arch
Installed-Size: $installed_kb
Depends: ${deps:-libc6}
Recommends: libgtk-3-0, libsecret-1-0
Maintainer: VeriCarry <slamfinger@users.noreply.github.com>
Description: Local OpenAI-compatible host with an information space
 VeriCarry ships two executables: vericarry-tray (tray icon, settings window,
 start/stop of the host) and vericarry-server (the OpenAI/Anthropic compatible
 host with the ES/IS information space). Models are not bundled; the host can
 serve the information space with no model at all.
EOF

chmod 0644 "$root/DEBIAN/control"
dpkg-deb --root-owner-group -Zxz --build "$root" "$output" >/dev/null
echo "DEB|$(basename "$output")|$(du -h "$output" | cut -f1)|Depends: ${deps:-libc6}"
