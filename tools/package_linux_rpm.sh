#!/usr/bin/env bash
# Build an .rpm from the staged VeriCarry Linux package (vericarry-tray,
# vericarry-server, resource bundles, private runtime libraries).
#
# Usage: tools/package_linux_rpm.sh <staged-dir> <output.rpm> <version> [architecture]
#
# The staged directory is installed verbatim as /opt/vericarry; /usr/bin holds
# symlinks so the tray resolves its sibling host through /proc/self/exe (the
# same lookup the tar.gz and .deb use). Runtime libraries shipped in the staged
# directory stay private to the package. Requires are left to RPM's own ELF
# dependency generator: it records the sonames the binaries and private
# libraries need (glibc, GTK3, OpenSSL, ...), which every RPM distribution
# provides, instead of translating Debian package names.
#
# Verified against Fedora 43 / Fedora 45 (dnf5) and CentOS Stream 10 (dnf4):
# dnf install, rpm -V, host smoke, tray without a session bus, dnf remove.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "usage: $0 <staged-dir> <output.rpm> <version> [architecture]" >&2
  exit 2
fi

stage="$1"
output="$2"
version="$3"
arch="${4:-$(uname -m)}"

case "$arch" in
  amd64|x86_64) arch=x86_64 ;;
  arm64|aarch64) arch=aarch64 ;;
  *) echo "unsupported RPM architecture: $arch" >&2; exit 2 ;;
esac

if [ ! -x "$stage/vericarry-tray" ] || [ ! -x "$stage/vericarry-server" ]; then
  echo "staged directory must hold vericarry-tray and vericarry-server: $stage" >&2
  exit 2
fi
if ! command -v rpmbuild >/dev/null 2>&1; then
  echo "rpmbuild not found (Debian/Ubuntu: apt-get install rpm)" >&2
  exit 2
fi

# RPM forbids '-' in Version; the product version is "<marketing>-<build>", so
# the trailing segment becomes Release: vericarry-2.2.8-41.x86_64.rpm.
case "$version" in
  *-*) rpm_version="${version%-*}"; rpm_release="${version##*-}" ;;
  *) rpm_version="$version"; rpm_release="1" ;;
esac
case "$rpm_version" in
  ""|*[!0-9A-Za-z.+~_]*) echo "invalid RPM version: $version" >&2; exit 2 ;;
esac
case "$rpm_release" in
  ""|*[!0-9A-Za-z.+~_]*) echo "invalid RPM release: $version" >&2; exit 2 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
top="$work/rpmbuild"
mkdir -p "$top/BUILD" "$top/RPMS" "$top/SOURCES" "$top/SPECS" "$top/SRPMS" \
  "$top/BUILDROOT"

icon="$work/vericarry.png"
python3 "$here/vericarry_icon.py" png "$icon" 64

changelog_date="$(LC_ALL=C date -u '+%a %b %e %Y' | tr -s ' ')"
spec="$top/SPECS/vericarry.spec"
cat > "$spec" <<EOF
%global debug_package %{nil}
%define _build_id_links none
# Ubuntu's libcurl exports versioned symbols (CURL_OPENSSL_4); Fedora's
# libcurl is unversioned. Keep the unversioned soname dependency, which every
# distribution provides, and drop the versioned one no Fedora package carries.
# The loader binds the versioned references to the unversioned library with
# only a "no version information available" note.
%global __requires_exclude ^libcurl\\\\.so\\\\.4\\\\(CURL_OPENSSL_4\\\\)\\\\(64bit\\\\)$

Name: vericarry
Version: $rpm_version
Release: $rpm_release
Summary: Local OpenAI-compatible host with an information space
License: Apache-2.0
URL: https://github.com/slamfinger/VeriCarry
BuildArch: $arch
AutoReqProv: yes

%description
VeriCarry ships two executables: vericarry-tray (tray icon, settings window,
start/stop of the host) and vericarry-server (the OpenAI/Anthropic compatible
host with the ES/IS information space). Models are not bundled; the host can
serve the information space with no model at all.

%install
mkdir -p %{buildroot}/opt/vericarry %{buildroot}/usr/bin \\
  %{buildroot}/usr/share/applications \\
  %{buildroot}/usr/share/icons/hicolor/64x64/apps
cp -a %{stage}/. %{buildroot}/opt/vericarry/
# A build shell may run with umask 077; keep executable bits and make the tree
# readable without inheriting whoever ran the script.
chmod -R u+rwX,go+rX %{buildroot}/opt/vericarry
find %{buildroot}/opt/vericarry -type d -exec chmod 0755 {} +
ln -s /opt/vericarry/vericarry-tray %{buildroot}/usr/bin/vericarry-tray
ln -s /opt/vericarry/vericarry-server %{buildroot}/usr/bin/vericarry-server
cat > %{buildroot}/usr/share/applications/vericarry.desktop <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=VeriCarry
Comment=Local OpenAI-compatible host with an information space
Exec=/usr/bin/vericarry-tray
Icon=vericarry
Terminal=false
Categories=Utility;Development;
StartupNotify=false
DESKTOP
install -m 0644 %{iconfile} %{buildroot}/usr/share/icons/hicolor/64x64/apps/vericarry.png

%files
%defattr(-,root,root,-)
/opt/vericarry
/usr/bin/vericarry-tray
/usr/bin/vericarry-server
/usr/share/applications/vericarry.desktop
/usr/share/icons/hicolor/64x64/apps/vericarry.png

%changelog
* $changelog_date VeriCarry <slamfinger@users.noreply.github.com> - $rpm_version-$rpm_release
- Portable package
EOF

rpmbuild -bb --target "$arch" \
  --define "_topdir $top" \
  --define "stage $stage" \
  --define "iconfile $icon" \
  "$spec" >"$work/rpmbuild.log" 2>&1 || {
    cat "$work/rpmbuild.log" >&2
    exit 1
  }

built="$(find "$top/RPMS" -type f -name '*.rpm' | head -1)"
if [ -z "$built" ]; then
  cat "$work/rpmbuild.log" >&2
  echo "rpmbuild produced no package" >&2
  exit 1
fi
mkdir -p "$(dirname "$output")"
cp "$built" "$output"

echo "RPM|$(basename "$output")|$(du -h "$output" | cut -f1)"
