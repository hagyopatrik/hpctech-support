<div align="center">

# HPC Tech Távsegítség

**Remote software installation, health checks and driver updates for Windows PCs, from any browser, with just an ID and a password.**

[![build](https://github.com/hagyopatrik/hpctech-support/actions/workflows/build.yml/badge.svg)](https://github.com/hagyopatrik/hpctech-support/actions/workflows/build.yml)
[![release](https://img.shields.io/github/v/release/hagyopatrik/hpctech-support?label=release&color=5FD4A3)](https://github.com/hagyopatrik/hpctech-support/releases/latest)
[![license](https://img.shields.io/github/license/hagyopatrik/hpctech-support?color=5FD4A3)](LICENSE)
![platform](https://img.shields.io/badge/customer-Windows%2010%20%7C%2011-0F1B1E)
![console](https://img.shields.io/badge/console-desktop%20%2B%20mobile-0F1B1E)

[**Download for customers**](https://support.hpctech.hu/letoltes) · [**Technician console**](https://support.hpctech.hu) · [hpctech.hu](https://hpctech.hu)

<img src="docs/images/overview.png" alt="How it works" width="900">

</div>

> **Magyarul:** az ügyfél letölt egy exe-t, bemondja az azonosítót és a jelszót (vagy a technikus beolvassa a QR-kódot), a technikus pedig a böngészőből – telefonról is – telepít programokat, gépállapot-riportot készít, drivereket frissít és gyorsítja a gépet. Nincs távoli képernyő, nincs porttovábbítás, és az ügyfél minden lépést lát.

---

## Contents

- [Features](#features)
- [Screenshots](#screenshots)
- [How it works](#how-it-works)
- [Customer flow](#customer-flow) · [Technician flow](#technician-flow)
- [Feature details](#feature-details)
- [AI assistant (homelab MCP)](#ai-assistant-homelab-mcp)
- [Security](#security) · [Privacy](#privacy)
- [Repository layout](#repository-layout) · [Running the relay](#running-the-relay) · [Protocol](#protocol)
- [Code signing policy](#code-signing-policy) · [License](#license)

## Features

| | |
|---|---|
| 📦 **App installation** | 25+ curated apps (browsers, Microsoft 365, PDF, media, remote tools, OEM utilities), silent install in the order you pick, winget with a Chocolatey fallback, uninstall, update all |
| 🩺 **Health report** | One-minute read-only check: Windows support status, live CPU / RAM / disk load and top processes, SMART and SSD wear, free space, battery wear, antivirus / firewall / BitLocker, updates, 30-day stability. Every item is rated and comes with advice. **HPC Tech branded PDF** for the customer |
| 🔧 **Driver updates** | Windows Update on any PC, plus Dell Command Update, Lenovo LSUClient and HP Image Assistant. You see current and new versions and **tick what gets installed**. Careful BIOS handling |
| ⚡ **Speed-up** | Startup programs on/off (exactly like Task Manager, reversible) and temp-file cleanup with MB freed |
| ⚙️ **Windows tweaks** | Built-in, reviewed settings with a restore point first |
| 📱 **QR sign-in** | Scan the code in the customer's window with your phone: the console opens and connects after login |
| 📒 **Session history** | Every session is logged (PC, technician or AI, duration, actions, results), with CSV export for invoicing |
| 🤖 **AI assistant** | Claude can join a session through the homelab MCP: diagnose a slow PC, install Office, email the report (only when asked) |
| 🎮 **Demo mode** | Connect to `000 000 000` with any password to try everything without a customer |
| 🔒 **No arbitrary code** | Only whitelisted actions exist, checked by both the relay and the customer program |

## Screenshots

<table>
<tr>
<td width="50%"><img src="docs/images/apps.png" alt="Apps"><br><sub><b>Apps</b>: tick, install in order, live status per app</sub></td>
<td width="50%"><img src="docs/images/health.png" alt="Health report"><br><sub><b>Health report</b>: rated items with advice, printable as PDF</sub></td>
</tr>
<tr>
<td><img src="docs/images/drivers.png" alt="Drivers"><br><sub><b>Drivers</b>: vendor + Windows Update, you choose what gets installed</sub></td>
<td><img src="docs/images/speed.png" alt="Speed-up"><br><sub><b>Speed-up</b>: startup programs on/off, temp cleanup</sub></td>
</tr>
<tr>
<td><img src="docs/images/history.png" alt="Session history"><br><sub><b>Session history</b>: who did what and for how long, CSV export</sub></td>
<td><img src="docs/images/qr-window.png" alt="Customer window with QR code"><br><sub><b>Customer window</b>: ID, password and QR code for the technician's phone</sub></td>
</tr>
</table>

<div align="center">
<img src="docs/images/mobile.png" alt="Console on a phone" width="760"><br>
<sub>The technician console on a phone</sub>
<br><br>
<img src="docs/images/report.png" alt="PDF health report" width="380"><br>
<sub>The PDF health report the customer gets</sub>
</div>

<sub>Screenshots use demo mode and sample data.</sub>

## How it works

```mermaid
flowchart LR
    subgraph C["Customer PC"]
        A["HPCTech-Tavsegitseg.exe<br/>WPF window + in-process PowerShell engine"]
    end
    subgraph S["support.hpctech.hu (Docker, behind NPM + Let's Encrypt)"]
        R["Relay + web console<br/>Node.js, LDAP login, session history"]
    end
    subgraph T["Technician"]
        B["Browser (desktop or phone)"]
        M["AI assistant<br/>homelab MCP"]
    end
    A -- "wss :443, outbound only" --> R
    B -- "https, LDAP login" --> R
    M -- "ws + bearer token (LAN)" --> R
    L[("LLDAP")] -.-> R
```

Both sides connect **outbound** to the relay, so it works behind any NAT or firewall without port forwarding. The relay pairs a technician with a customer only when the customer's one-time password matches, then forwards whitelisted commands one way and status/log messages the other way.

**What this is not:** full remote control. For that, HPC Tech still uses TeamViewer QuickSupport / RustDesk. For on-site installs there is [hpctech-installer](https://github.com/hagyopatrik/hpctech-installer) (`irm https://installer.hpctech.hu | iex`). Its PowerShell engine is reused here, so the two never drift apart.

## Customer flow

1. On hpctech.hu: **Távsegítség → Program telepítés**. This downloads `HPCTech-Tavsegitseg.exe`; no installation needed.
2. The customer starts it and answers Yes at the UAC prompt. **The ID, the password and a QR code appear immediately.**
3. The customer reads the ID and password out to the technician, or the technician scans the QR code. The window shows every step, and closing it ends the connection.

## Technician flow

1. Open https://support.hpctech.hu and sign in with the LDAP account (only `LDAP_GROUP` members get in), or simply **scan the QR code** in the customer's window with your phone.
2. Enter the ID and password (the QR code fills them in for you).
3. Use the tabs: **Alkalmazások**, **Rendszerbeállítások**, **Gépállapot**, **Illesztőprogramok**, **Gépgyorsítás**, **Napló**. The log streams back live.
4. **Előzmények** (on the connect screen) lists past sessions and exports CSV.

**Demo mode:** after signing in, connect to `000 000 000` with any password. A simulated Dell laptop runs entirely in your browser: nothing is sent to the relay and nothing runs on any PC. It is good for trying the UI or showing it to colleagues.

## Feature details

<details>
<summary><b>🩺 Health report (Gépállapot)</b></summary>

Read-only: it changes nothing on the PC. Each item is rated *rendben / figyelmeztetés / súlyos*, with a recommendation where action is needed. **Riport nyomtatása / PDF** turns it into a branded report with the customer's name, your notes and the automatic recommendations.

| Section | Checks |
|---|---|
| Rendszer | Windows version (Windows 10 = end of support), install date, uptime, pending reboot, activation |
| Hardver | CPU, RAM (size, modules, free slots), TPM / Secure Boot, Device Manager errors |
| Tárolók | Physical disks: health, SSD wear, temperature, power-on hours, uncorrectable errors, SMART prediction, HDD as system disk; free space per volume |
| Akkumulátor | Capacity vs. design capacity, cycle count (`powercfg /batteryreport`) |
| Biztonság | Antivirus (Defender or third-party), firewall, BitLocker, UAC |
| Frissítések | Last installed update, pending Windows / driver updates (last scan's cached result) |
| Stabilitás (30 nap) | BSODs, unexpected shutdowns, disk errors, WHEA hardware errors, app crashes |
| Teljesítmény | Live CPU load, memory use, disk activity, top CPU / RAM processes (locale-independent perf classes), startup programs, temporary files |

</details>

<details>
<summary><b>🔧 Driver updates (Illesztőprogramok)</b></summary>

The scan changes no drivers; only the ticked items are installed.

| Source | Machines | List | Install (per item) |
|---|---|---|---|
| Windows Update | any | COM API, `Type='Driver'` (Windows Update, not WSUS) | COM download + install |
| Dell | Dell | Dell Command Update `/scan -report` (DCU is installed from `apps.json` if missing) | the update's DUP from downloads.dell.com, `/s` |
| Lenovo | Lenovo | `Get-LSUpdate` ([LSUClient](https://github.com/jantari/LSUClient), installed from PSGallery if missing) | `Save-LSUpdate` + `Install-LSUpdate` |
| HP | HP | HP Image Assistant `/Operation:Analyze /Action:List` (downloaded to `ProgramData\HPCTech\HPIA` if missing) | the SoftPaq from ftp.hp.com, `/s` |

Safety: BIOS / firmware items install last, are skipped when a laptop runs on battery, and BitLocker is suspended for one reboot before a BIOS update. The console asks for confirmation and warns when BIOS / firmware is selected. Other manufacturers (Asus, Acer, MSI…) get the Windows Update list only.

</details>

<details>
<summary><b>⚡ Speed-up (Gépgyorsítás)</b></summary>

- **Startup programs:** lists Run keys (HKCU, HKLM, WOW6432Node) and Startup folders with publisher and command. Each item can be switched off / on the same way Task Manager does it (`StartupApproved`), so nothing is deleted and everything is reversible.
- **Temporary files:** deletes user and Windows temp files older than a day, Windows Error Reporting files, downloaded Windows Update packages (the services are stopped and restarted around it) and the Delivery Optimization cache, then shows the MB freed and the free space. Personal files and the recycle bin are never touched.

</details>

<details>
<summary><b>📦 Installed-app detection</b></summary>

`winget export` alone misses many apps, so the agent combines several sources: winget export + Chocolatey (choco ids mapped to catalog ids), *Programs and Features* of the machine **and of every signed-in user's hive** (`HKU\S-1-5-21-*`, needed because the agent runs elevated, possibly as another admin), and Store (Appx) packages for all users, matched against the catalog's `arp` patterns. The silent uninstall uses the same per-user lookup.

</details>

<details>
<summary><b>📱 QR code sign-in</b></summary>

The customer window shows a QR code next to the ID and password. Scanning it with the technician's phone opens `https://support.hpctech.hu/#c=<id>.<password>`. The console removes the fragment from the address bar immediately and connects automatically after the LDAP sign-in. The fragment is never sent to the server, so the ID and password do not appear in any log. The encoder is built in (`agent/QrCode.cs`: byte mode, level M, versions 1–10, verified by decoding with OpenCV), so the agent stays a single exe.

</details>

<details>
<summary><b>📒 Session history (Előzmények / munkanapló)</b></summary>

Every finished technician session (browser or AI assistant) is appended to `relay/data/sessions.jsonl`: PC, manufacturer / model / Windows, technician, start, minutes, commands with their items, results (ok / failed), health counts and MB freed. The console's **Előzmények** page lists them and exports CSV for invoicing. `GET /api/sessions` needs the login cookie. The file keeps the last 2000 sessions.

</details>

## AI assistant (homelab MCP)

[`tools/homelab-mcp/`](tools/homelab-mcp) holds the tools that let Claude act as a technician through the HPC Tech homelab MCP. The assistant joins the relay with `SUPPORT_BOT_TOKEN` (bearer, LAN only) instead of an LDAP login. The customer's window then says *"A HPC Tech AI asszisztense csatlakozott (Patrik megbízásából)"* and labels every step.

| Tool | What it does |
|---|---|
| `support_connect` | Connect with ID + password, or with the QR link |
| `support_health_report` | Health check, returns rated items |
| `support_list_apps`, `support_install`, `support_uninstall`, `support_update_all`, `support_apply_tweaks` | Same catalog and tweaks as the console |
| `support_driver_scan`, `support_driver_install` | Driver list and install of the chosen keys |
| `support_startup_list`, `support_startup_set`, `support_cleanup` | Speed-up |
| `support_status`, `support_wait`, `support_cancel`, `support_disconnect` | Job control |
| `mail_send`, `mail_list`, `mail_read` | iCloud Mail (hpctech.hu): the report PDF goes out from diagnosztika@, anything else from ertesites@; never without Patrik's explicit approval |

[`tools/report/make_report.py`](tools/report/make_report.py) renders the same PDF report outside the browser.

## Security

| Risk | Protection |
|---|---|
| Arbitrary code on the customer's PC | **None exists.** Only these run: install / uninstall / update programs from `apps.json`, the built-in settings, the health check, driver updates found by the scan (by key), startup on/off for listed items, temp cleanup, refresh, cancel. Both the relay and the customer program check this. |
| A stranger connects | Technicians sign in through LDAP, and only `LDAP_GROUP` members get in. The session cookie is HttpOnly, Secure, SameSite=Strict and HMAC-signed. WebSocket connections also have an Origin check. The AI assistant uses a 64-character bearer token, compared in constant time. |
| Guessing | Login lockout: 10 failures / 15 minutes per IP and per user. Connect attempts are rate-limited. After 5 wrong passwords the customer program generates a new password. |
| Hidden use | The customer window is always visible and shows every step, including whether a person or the AI assistant connected. Closing it ends the session. One technician per customer. |
| Credentials in links | The QR code's ID and password live in the URL fragment, which browsers never send to the server. The console strips it from the address bar right away. |
| Interception | TLS (NPM + Let's Encrypt) on both sides. |

> ⚠️ The exe is **not code-signed yet**, so SmartScreen shows "Windows protected your PC" (More info → Run anyway). Signing is planned through the SignPath Foundation (see the [code signing policy](#code-signing-policy)).

## Privacy

The program sends nothing anywhere, except to the HPC Tech relay server while it is open and the customer has handed over the ID and password:

- the computer name, manufacturer, model and Windows version
- the list of installed programs
- the steps of the running jobs (log)
- when the technician runs a health check: hardware, disk, battery, security, update, stability and current load data (including the serial number and the names of the busiest processes)
- when the technician opens Speed-up: the names and commands of the startup programs

It sends no personal files or screen contents. Closing the window ends the connection. The program also downloads the list of available programs (`apps.json`) from GitHub. The relay keeps a session log (see *Session history*) for the technician's records.

## Repository layout

| Path | Contents |
|---|---|
| `agent/` | Customer program (C#, .NET Framework 4.8, WPF). It runs the installer's PowerShell engine **in-process** (no console, no `powershell.exe` window). `QrCode.cs` is the built-in QR encoder. |
| `agent/Resources/jobs.ps1` | The jobs (install, health, drivers, speed-up, …) on top of the engine |
| `tools/Build-Engine.ps1` | Uses the PowerShell parser to extract the `EngineSource` block from `hpctech-installer/Install-Apps.ps1` → `agent/Resources/engine.ps1`. **The installer stays the single source of truth.** |
| `relay/` | Node relay + technician web console (single `console.html`), LDAP login, session history, Docker. `test.js` = automated tests. |
| `tools/homelab-mcp/` | AI assistant tools for the homelab MCP |
| `tools/report/` | PDF report renderer |
| `.github/workflows/build.yml` | Builds on Windows, then runs a **self-test** on a real Windows machine: XAML, engine load, app list, tweaks, health check, app detection, startup list, relay registration. On `main` it publishes a GitHub Release, and `/letoltes` always serves the latest. |

To rebuild the exe after changing the installer: **Actions → build → Run workflow**.

## Running the relay

```bash
cd relay
cp .env.example .env      # SESSION_SECRET=$(openssl rand -hex 32)
mkdir -p data && chown 1000:1000 data
docker compose up -d --build
```

| Variable | Meaning |
|---|---|
| `SESSION_SECRET` | Session signing key (32+ characters) |
| `LDAP_URL`, `LDAP_BASE_DN` | LDAP server (e.g. LLDAP) address and base DN |
| `LDAP_GROUP` | Only members of this group can sign in as technicians |
| `TRUST_PROXY` | `1` = the real IP comes from `X-Forwarded-For` (behind NPM) |
| `DOWNLOAD_URL` | Where `/letoltes` redirects (default: latest GitHub Release) |
| `SUPPORT_BOT_TOKEN` | Optional, 32+ characters: lets the AI assistant join as a technician. Leave empty to disable. |
| `HISTORY_FILE` | Session log path (default `/data/sessions.jsonl`, bind-mounted from `relay/data`) |

Update on the server: `git pull`, then `docker compose up -d --build` in `relay/`.

## Protocol

JSON over WebSocket.

- `/agent` (customer):
  - `hello` → `registered {id, resume}`
  - relay → `tech-join {password, by: tech|ai}` → agent `join-result {ok}`
  - `tech-left`
  - everything else the agent sends is forwarded to the paired technician
- `/tech` (session cookie, or `Authorization: Bearer <SUPPORT_BOT_TOKEN>`):
  - `connect {id, password}` → `connected` / `connect-fail {reason}`
  - commands: `install|uninstall|tweaks|driverinstall|startupoff|startupon {ids}`, `update`, `refresh`, `health`, `drivers`, `startup`, `cleanup`, `cancel`, `disconnect`

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** members of the [HPC Tech](https://github.com/hagyopatrik) GitHub account
- **Approvers:** the repository owner approves every signing request
- Only builds made by this repository's GitHub Actions workflow, from the `main` branch, are signed. Code from hpctech-installer is pulled in at build time.

## License

[MIT](LICENSE) © HPC Tech
