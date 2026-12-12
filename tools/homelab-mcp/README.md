# Homelab MCP – HPC Tech AI assistant tools

`support_tools.py` is appended to the homelab MCP's `server.py` (docker LXC, `/opt/homelab-mcp`).
It joins the relay's `/tech` socket with `SUPPORT_BOT_TOKEN` (same value as in `relay/.env`) and
exposes `support_connect`, `support_status`, `support_health_report`, `support_list_apps`,
`support_install`, `support_uninstall`, `support_update_all`, `support_apply_tweaks`,
`support_driver_scan`, `support_driver_install`, `support_startup_list`, `support_startup_set`, `support_cleanup`, `support_wait`, `support_cancel`,
`support_disconnect`.

Env in `/opt/homelab-mcp/.env`: `SUPPORT_BOT_TOKEN`, `SUPPORT_RELAY_WS` (the relay's /tech websocket on the LAN).
The image needs `websockets>=13`.

## iCloud Mail (`mail_tools.py`)

`mail_send`, `mail_list`, `mail_read`, `mail_folders`, appended after `support_tools.py`.
Env: `ICLOUD_USER` (Apple ID e-mail), `ICLOUD_APP_PASSWORD` (app-specific password). Senders: diagnosztika@ ("Távdiagnosztika - HPC Tech") for diagnosis mail, ertesites@ ("HPC Tech - Értesítés") otherwise (`MAIL_DIAG_*`, `MAIL_NOTIFY_*` override),
`SUPPORT_RELAY_HTTP` (the relay's console URL on the LAN, for the report PDF).
The image needs Playwright + Chromium for the report PDF (`PLAYWRIGHT_BROWSERS_PATH=/ms-playwright`).
Sent mails are logged to `/data/mail-sent.log` and appended to iCloud "Sent Messages".
