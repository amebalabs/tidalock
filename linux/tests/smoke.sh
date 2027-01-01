#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} != isolated ]]; then
  if [[ -n ${DSS_HEADLESS:-} ]]; then
    [[ -n ${DSS_REVERSE:-} ]]
    if [[ -v HYPRLAND_INSTANCE_SIGNATURE ]]; then
      [[ -n $HYPRLAND_INSTANCE_SIGNATURE ]]
      hyprctl monitors -j | jq -e 'all(.[]; .name == "FALLBACK" or .name == "TIDALOCK")' >/dev/null
    else
      # Disposable Sway only. DSS_HEADLESS alone must never opt a desktop in.
      [[ ${TIDALOCK_SWAY_HEADLESS:-} == 1 && -n ${SWAYSOCK:-} ]]
      swaymsg -s "$SWAYSOCK" -r -t get_outputs | jq -e '
        type == "array" and length == 1 and .[0].name == "HEADLESS-1" and .[0].active == true
      ' >/dev/null
    fi
  fi
  cargo build --release --locked
  XDG_STATE_HOME=$(mktemp -d "${TMPDIR:?}/dss-test.XXXXXX")
  export XDG_STATE_HOME
  trap 'rm -rf "$XDG_STATE_HOME"' EXIT
  timeout 20 unshare -Urn xvfb-run -a -s '-screen 0 1280x900x24' bash tests/smoke.sh isolated
  if [[ -n ${DSS_HEADLESS:-} && ! -v HYPRLAND_INSTANCE_SIGNATURE ]]; then
    # host.mjs checks decoded frames; also check the final compositor mode.
    swaymsg -s "$SWAYSOCK" -r -t get_outputs | jq -e '
      length == 1 and (.[0] | .name == "HEADLESS-1" and .active == true and .scale == 2
        and .current_mode.width == 6016 and .current_mode.height == 3384)
    ' >/dev/null
  fi
  exit
fi
ip link add thunderbolt0 type veth peer name mac
unshare -n sleep 25 & ns=$!
trap 'kill "$ns" ${host:-} ${viewer:-} 2>/dev/null || true' EXIT
sleep .1
ip link set mac netns "$ns"
ip addr add 169.254.10.1/16 dev thunderbolt0
ip link set thunderbolt0 up
nsenter -t "$ns" -n ip addr add 169.254.10.2/16 dev mac
nsenter -t "$ns" -n ip link set mac up
nsenter -t "$ns" -n node tests/host.mjs & host=$!
log="$XDG_STATE_HOME/log"
if [[ -n ${DSS_REVERSE:-} ]]; then
  for _ in {1..100}; do [[ -f "$XDG_STATE_HOME/tidalock/pair" ]] && break; sleep .02; done
  # The fixture closes the stream after decoding. A failure triggers systemd reconnect.
  if DSS_MODE=watch DSS_STATUS_FILE="$XDG_STATE_HOME/ready" target/release/tidalock --reverse-view-only 2>"$log"; then exit 1; fi
  wait "$host"
  grep -q "Mac acknowledged decoding the first" "$log" || { cat "$log"; exit 1; }
  exit
fi
if [[ -n ${DSS_WAYLAND_TEST:-} ]]; then
  if target/release/tidalock --windowed ${DSS_LEGACY:+--legacy} 2>"$log"; then exit 1; fi
  cat "$log"
  grep -q "wayland / .* / view only" "$log"
  grep -q "Received first" "$log"
  grep -q "DSS authentication failed" "$log"
  exit
fi
SDL_VIDEODRIVER=x11 target/release/tidalock --windowed ${DSS_LEGACY:+--legacy} 2>"$log" & viewer=$!
id=$(xdotool search --sync --onlyvisible --name 'Tidalock' | head -1)
xdotool windowfocus "$id"
for _ in {1..50}; do
  colors=$(magick import -window "$id" -depth 8 -format '%[hex:p{50,5}] %[hex:p{50,100}]' info:)
  [[ $colors == '00FF00 FF0000' ]] && break
  sleep .1
done
echo "Rendered colors: $colors"
[[ $colors == '00FF00 FF0000' ]]
[[ $(stat -c %a "$XDG_STATE_HOME/tidalock/pair") == 600 ]]
# Xvfb starts with the pointer centered: force a real move before the click
# so a tiled viewer advertises cursor support even if SDL filters no-ops.
xdotool mousemove --window "$id" 480 300 sleep .1 mousemove --window "$id" 640 360 click 1 key a
wait "$host"
if wait "$viewer"; then exit 1; fi
grep -q "DSS authentication failed" "$log"
echo "PASS: rejected tampered record"
