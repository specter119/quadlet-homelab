#!/bin/bash
set -euo pipefail

# Post-deploy hook: reload systemd user services after dotter deploy.
systemctl --user daemon-reload

# The drop-in waits for the next timers.target start; apply the switch now.
{{#if dotter.packages.[podman-auto-update]}}
systemctl --user start podman-auto-update.timer
{{else}}
if [[ "$(systemctl --user show -p LoadState --value podman-auto-update.timer)" != "not-found" ]]; then
    systemctl --user stop podman-auto-update.timer
fi
{{/if}}
