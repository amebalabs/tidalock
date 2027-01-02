#!/bin/bash
# Exercise the CLI and installed controller without touching the user's units.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=$PWD/target/release/tidalock
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME=$sandbox XDG_RUNTIME_DIR=$sandbox PATH="$sandbox:$PATH"
ctl=$HOME/.local/lib/tidalock/tidalockctl
install -Dm755 desktop/tidalockctl "$ctl"
cat > "$sandbox/systemctl" <<'EOF'
#!/bin/bash
set -eu
[[ $1 == --user ]]
case $2 in
    show) echo "${PHASE:-inactive}" ;;
    start|stop) echo "$2 $3" >> "$HOME/operations" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$sandbox/systemctl"
[[ $("$bin" status) == 'idle · menu offline' ]]
echo 'reverse live' > "$sandbox/tidalock.state"
echo linked > "$sandbox/tidalock.link"
"$bin" status --json | jq -e '.mode == "control" and .phase == "live" and .link == "linked"' >/dev/null
for phase in active activating deactivating; do
    if PHASE=$phase "$bin" connect view; then exit 1; else [[ $? == 75 ]]; fi
done
if "$bin" switch forget || "$bin" connect control extra || "$ctl" remote connect; then exit 1; fi
[[ ! -e $sandbox/operations ]]
echo 'reverse unpaired' > "$sandbox/tidalock.state"
"$bin" connect control
[[ $(<"$sandbox/tidalock.state") == idle ]]
"$bin" switch view
"$bin" disconnect
diff -u - "$sandbox/operations" <<'EOF'
start tidalock-reverse.service
stop tidalock-reverse.service
start tidalock-desktop@watch.service
stop tidalock-reverse.service
EOF
echo 'PASS: status, guarded connect, explicit switch, disconnect and rejection of unsupported commands'
