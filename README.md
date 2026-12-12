# HPC Tech Távsegítség – programtelepítés

The technician installs, uninstalls and updates programs and applies system settings on a customer's PC, using an **ID and a password**, like TeamViewer QuickSupport. **The customer needs neither PowerShell nor port forwarding.**

```
 Customer PC                             support.hpctech.hu                           Technician
 HPCTech-Tavsegitseg.exe  ──wss/443──▶   relay + web console (Docker)  ◀──https──  browser, LDAP login
 (ID + password on screen)               NPM + Let's Encrypt
```

- **Full remote control** stays TeamViewer QuickSupport.
- **Program installation** uses this app.
- For on-site installs, the [hpctech-installer](https://github.com/hagyopatrik/hpctech-installer) repo is used (`irm https://installer.hpctech.hu | iex`).

## Customer flow

1. On hpctech.hu: **Távsegítség → Program telepítés**. This downloads `HPCTech-Tavsegitseg.exe`.
2. The customer starts it, answers Yes at the UAC prompt, and **the ID and password appear immediately**.
3. The customer reads them out to you. The window shows every step, and closing it ends the connection.

## Technician flow

1. Open https://support.hpctech.hu and sign in with your LDAP account (`LDAP_GROUP` members only).
2. Enter the ID and password, tick the items, and press Telepítés / Eltávolítás / Frissítés / Rendszerbeállítások. The log streams back live.
3. **Gépállapot** tab → **Felmérés indítása**: a read-only health check (about a minute). **Riport nyomtatása / PDF** prints an HPC Tech branded report for the customer, with the customer's name, your own notes and the automatic recommendations.

4. **Illesztőprogramok** tab → **Keresés**: lists driver / BIOS / firmware updates; tick what you want and press **Kiválasztottak telepítése**.

**Demo mode:** after signing in, connect to ID `000 000 000` with any password. The console then runs a simulated customer (sample apps, health report and driver list) entirely in the browser: nothing is sent to the relay and nothing runs on any PC. Good for trying the UI or showing it to colleagues.

## Driver updates (Illesztőprogramok)

The scan changes no drivers; only the ticked items are installed.

| Source | Machines | List | Install (per item) |
|---|---|---|---|
| Windows Update | any | COM API, `Type='Driver'` (Windows Update, not WSUS) | COM download + install |
| Dell | Dell | Dell Command Update `/scan -report` (DCU is installed from `apps.json` if missing) | the update's DUP from downloads.dell.com, `/s` |
| Lenovo | Lenovo | `Get-LSUpdate` ([LSUClient](https://github.com/jantari/LSUClient), installed from PSGallery if missing) | `Save-LSUpdate` + `Install-LSUpdate` |
| HP | HP | HP Image Assistant `/Operation:Analyze /Action:List` (downloaded to `ProgramData\HPCTech\HPIA` if missing) | the SoftPaq from ftp.hp.com, `/s` |

Safety: BIOS / firmware items install last, are skipped when a laptop runs on battery, and BitLocker is suspended for one reboot before a BIOS update. The console asks for confirmation and warns when BIOS / firmware is selected. Other manufacturers (Asus, Acer, MSI…) get the Windows Update list only.

## QR code sign-in

The customer window shows a QR code next to the ID and password. Scanning it with the technician's phone opens `https://support.hpctech.hu/#c=<id>.<password>`: the console removes the fragment from the address bar immediately and, after the LDAP sign-in, connects automatically. The fragment is never sent to the server, so ID and password do not appear in any log. The encoder is built in (`agent/QrCode.cs`, byte mode, level M, versions 1–10), so the agent stays a single exe.

## Installed-app detection

The agent combines several sources, because `winget export` alone misses many apps: winget export + Chocolatey (choco ids mapped to catalog ids), *Programs and Features* of the machine **and of every signed-in user's hive** (`HKU\S-1-5-21-*`, needed because the agent runs elevated, possibly as another admin), and Store (Appx) packages for all users, matched against the catalog's `arp` patterns. The silent uninstall uses the same per-user lookup.

## Session history (Előzmények / munkanapló)

Every finished technician session (browser or AI assistant) is appended to `relay/data/sessions.jsonl`: PC, manufacturer / model / Windows, technician, start, minutes, commands with their items, results (ok / failed), health counts and MB freed. The console's **Előzmények** page (on the connect screen) lists them and exports CSV for invoicing. `GET /api/sessions` needs the login cookie. The file keeps the last 2000 sessions.

## Speed-up (Gépgyorsítás)

- **Startup programs:** lists Run keys (HKCU, HKLM, WOW6432Node) and Startup folders with publisher and command; each item can be switched off / on the same way Task Manager does it (`StartupApproved`), so nothing is deleted and everything is reversible.
- **Temporary files:** deletes user and Windows temp files older than a day, Windows Error Reporting files, downloaded Windows Update packages (services stopped and restarted around it) and the Delivery Optimization cache; shows MB freed and free space. Personal files and the recycle bin are never touched.

## Health report (Gépállapot)

Read-only: it changes nothing on the PC. Each item is rated *rendben / figyelmeztetés / súlyos*, with a recommendation where action is needed.

| Section | Checks |
|---|---|
| Rendszer | Windows version (Windows 10 = end of support), install date, uptime, pending reboot, activation |
| Hardver | CPU, RAM (size, modules, free slots), TPM / Secure Boot, Device Manager errors |
| Tárolók | Physical disks: health, SSD wear, temperature, power-on hours, uncorrectable errors, SMART prediction, HDD as system disk; free space per volume |
| Akkumulátor | Capacity vs. design capacity, cycle count (`powercfg /batteryreport`) |
| Biztonság | Antivirus (Defender or third-party), firewall, BitLocker, UAC |
| Frissítések | Last installed update, pending Windows / driver updates (last scan's cached result) |
| Stabilitás (30 nap) | BSODs, unexpected shutdowns, disk errors, WHEA hardware errors, app crashes |
| Teljesítmény | Startup programs, temporary files |

## Structure

| Folder | Contents |
|---|---|
| `agent/` | Customer program (C#, .NET Framework 4.8, WPF). It runs the installer's PowerShell engine **in-process** (no console, no `powershell.exe` window). |
| `tools/Build-Engine.ps1` | Uses the PowerShell parser to extract the `EngineSource` block from `hpctech-installer/Install-Apps.ps1` → `agent/Resources/engine.ps1`. **The installer stays the single source of truth.** |
| `relay/` | Node relay + technician web console, LDAP login, Docker. `test.js` = 27 automated tests. |
| `.github/workflows/build.yml` | Builds on Windows, then runs a **self-test** on a real Windows machine: XAML, engine load, app list, tweaks, relay registration. On success it publishes a GitHub Release, and `/letoltes` always serves the latest. |

To rebuild the exe after changing the installer: **Actions → build → Run workflow**.

## Security

| Risk | Protection |
|---|---|
| Arbitrary code on the customer's PC | **None exists.** Only these run: install / uninstall / update programs from `apps.json`, the built-in settings, the health check, driver updates found by the scan (by key), refresh, cancel. Both the relay and the customer program check this. |
| A stranger connects | Technicians sign in through LDAP, and only `LDAP_GROUP` members get in. The session cookie is HttpOnly, Secure, SameSite=Strict and HMAC-signed. WebSocket connections also have an Origin check. |
| Guessing | Login lockout: 10 failures / 15 minutes per IP and per user. Connect attempts are rate-limited. After 5 wrong passwords the customer program generates a new password. |
| Hidden use | The customer window is always visible and shows every step. Closing it = end of session. One technician per customer. |
| Interception | TLS (NPM + Let's Encrypt) on both sides. |

> ⚠️ The exe is **not code-signed** yet, so SmartScreen will show "Windows protected your PC" (More info → Run anyway). Fix: a code-signing certificate (for example, Certum or Azure Trusted Signing). Once there is one, signing can go into the workflow.

## Running the relay

```bash
cd relay
cp .env.example .env      # SESSION_SECRET=$(openssl rand -hex 32)
docker compose up -d --build
```

| Variable | Meaning |
|---|---|
| `SESSION_SECRET` | Session signing key (32+ characters) |
| `LDAP_URL`, `LDAP_BASE_DN` | LDAP server (e.g. LLDAP) address and base DN |
| `LDAP_GROUP` | Only members of this group can sign in as technicians |
| `TRUST_PROXY` | `1` = the real IP comes from `X-Forwarded-For` (behind NPM) |
| `DOWNLOAD_URL` | Where `/letoltes` redirects (default: latest GitHub Release) |

## Protocol (JSON over WebSocket)

- `/agent` (customer):
  - `hello` → `registered {id, resume}`
  - relay → `tech-join {password}` → agent `join-result {ok}`
  - `tech-left`
  - everything else the agent sends is forwarded to the paired technician
- `/tech` (session cookie):
  - `connect {id, password}` → `connected` / `connect-fail {reason}`
  - commands: `install|uninstall|tweaks|driverinstall|startupoff|startupon {ids}`, `update`, `refresh`, `health`, `drivers`, `startup`, `cleanup`, `cancel`, `disconnect`

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** members of the [HPC Tech](https://github.com/hagyopatrik) GitHub account
- **Approvers:** the repository owner approves every signing request
- Only builds made by this repository's GitHub Actions workflow, from the `main` branch, are signed. Code from hpctech-installer is pulled in at build time.

## Privacy

The program sends nothing anywhere, except to the HPC Tech relay server while it is open and the customer has handed over the ID and password:
- the computer name, manufacturer, model and Windows version
- the list of installed programs
- the steps of the running installs (log)
- when the technician runs a health check: hardware, disk, battery, security, update and stability data (see *Health report*), including the serial number

It sends no personal files or screen contents. Closing the window ends the connection. The program also downloads the list of available programs (`apps.json`) from GitHub.

## License

[MIT](LICENSE)
