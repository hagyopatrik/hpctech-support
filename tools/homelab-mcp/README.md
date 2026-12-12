# Homelab MCP – HPC Tech AI assistant tools

`support_tools.py` is appended to the homelab MCP's `server.py` (docker LXC, `/opt/homelab-mcp`).
It joins the relay's `/tech` socket with `SUPPORT_BOT_TOKEN` (same value as in `relay/.env`) and
exposes `support_connect`, `support_status`, `support_health_report`, `support_list_apps`,
`support_install`, `support_uninstall`, `support_update_all`, `support_apply_tweaks`,
`support_driver_scan`, `support_driver_install`, `support_wait`, `support_cancel`,
`support_disconnect`.

Env in `/opt/homelab-mcp/.env`: `SUPPORT_BOT_TOKEN`, `SUPPORT_RELAY_WS` (default `ws://192.168.1.46:8790/tech`).
The image needs `websockets>=13`.
