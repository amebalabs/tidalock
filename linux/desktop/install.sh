#!/usr/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
plugin=melonamin.tidalock
cargo install --locked --root "$HOME/.cargo" --path ..
install -Dm755 tidalockctl "$HOME/.local/lib/tidalock/tidalockctl"
install -Dm644 -t "$HOME/.config/systemd/user" ./*.service ./*.path
systemctl --user daemon-reload
systemctl --user enable --now tidalock-menu.path
systemctl --user enable tidalock-menu.service
systemctl --user restart tidalock-menu.service
install -Dm644 -t "$HOME/.config/omarchy/plugins/$plugin/i18n" "$plugin/i18n/en.json"
install -Dm644 -t "$HOME/.config/omarchy/plugins/$plugin" "$plugin/BarWidget.qml" "$plugin/manifest.json"
omarchy-shell shell reloadPlugins
for _ in {1..20}; do
    if omarchy plugin list | grep -F "$plugin " >/dev/null; then break; fi
    sleep 0.15
done
omarchy bar put "$plugin" --before omarchy.network
