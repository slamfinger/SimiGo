#!/bin/zsh
# install_dmg.sh — 把发布 DMG 装到 /Applications，退出实例一次。
# 用法: tools/install_dmg.sh VeriCarry-v2.2.7-61-2e4b85c1.dmg [--dry-run]
#
# 为什么要这个脚本：DMG 的卷名固定是「VeriCarry 安装」，上一次装机没卸载就会
# 挂成「VeriCarry 安装 1」。按卷名找，会把旧包拷进去（2026-12-05 真发生过，
# 而且多退了一次实例，正在跑的会话因此多断一条流）。这里改成挂到唯一临时
# 挂载点，并且在退出实例之前先核对二进制 hash 与文件名里的 8 位一致。
set -e
DMG="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
[ -f "$DMG" ] || { echo "找不到 $DMG"; exit 1; }
MODE="${2:-}"

WANT="$(basename "$DMG" .dmg | awk -F- '{print $NF}')"
MNT="$(mktemp -d)/mnt"
mkdir -p "$MNT"
cleanup() { hdiutil detach "$MNT" -quiet 2>/dev/null || true; }
trap cleanup EXIT

hdiutil attach "$DMG" -nobrowse -readonly -quiet -mountpoint "$MNT"
GOT="$(shasum -a 256 "$MNT/VeriCarry.app/Contents/MacOS/VeriCarry" | cut -c1-8)"
[ "$GOT" = "$WANT" ] || { echo "拒绝：卷里的二进制 $GOT 与文件名 $WANT 不一致"; exit 1; }
VER="$(defaults read "$MNT/VeriCarry.app/Contents/Info.plist" CFBundleShortVersionString)"
BUILD="$(defaults read "$MNT/VeriCarry.app/Contents/Info.plist" CFBundleVersion)"
echo "卷内: v$VER ($BUILD) $GOT"

if [ "$MODE" = "--dry-run" ]; then
  echo "dry-run：不退出实例、不落位。"
  exit 0
fi

# Quit once. Two quits cut two streams for whoever is mid-turn.
osascript -e 'quit app "VeriCarry"' >/dev/null 2>&1 || true
for _ in {1..20}; do pgrep -f "/Applications/VeriCarry.app/Contents/MacOS/VeriCarry" >/dev/null || break; sleep 0.25; done
pkill -f "/Applications/VeriCarry.app/Contents/MacOS/VeriCarry" >/dev/null 2>&1 || true

TS="$(date +%Y%m%d-%H%M%S)"
[ -d /Applications/VeriCarry.app ] && mv /Applications/VeriCarry.app "/Applications/VeriCarry.app.bak-$TS"
ditto "$MNT/VeriCarry.app" /Applications/VeriCarry.app
[ "$(shasum -a 256 /Applications/VeriCarry.app/Contents/MacOS/VeriCarry | cut -c1-8)" = "$WANT" ] || {
  echo "落位后 hash 不符，回滚"; python3 -c "import shutil; shutil.rmtree('/Applications/VeriCarry.app')"
  mv "/Applications/VeriCarry.app.bak-$TS" /Applications/VeriCarry.app; exit 1; }
# LaunchServices refuses the first open right after a quit returns -600
# (procNotFound); a host left down is the exact failure this script exists to
# avoid, so retry before declaring the install done.
for attempt in 1 2 3; do
  open -a /Applications/VeriCarry.app >/dev/null 2>&1 || true
  for _ in {1..12}; do
    pgrep -f "/Applications/VeriCarry.app/Contents/MacOS/VeriCarry" >/dev/null && break 2
    sleep 0.5
  done
  echo "open attempt $attempt did not start the host; retrying"
done
pgrep -f "/Applications/VeriCarry.app/Contents/MacOS/VeriCarry" >/dev/null || {
  echo "装好了但没起来：/Applications/VeriCarry.app ($WANT)"; exit 1; }
echo "已装 v$VER ($BUILD) $WANT 并已启动；旧包留在 /Applications/VeriCarry.app.bak-$TS"
