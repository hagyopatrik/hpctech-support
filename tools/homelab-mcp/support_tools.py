

# ---------------------------------------------------------------- HPC Tech távsegítség (AI asszisztens)
# Joins the hpctech-support relay as a technician with a bearer token and drives
# the customer agent: same whitelisted commands as the web console, nothing else.
import json as _json
import websockets

SUPPORT_RELAY_WS = os.environ.get("SUPPORT_RELAY_WS", "")
SUPPORT_BOT_TOKEN = os.environ.get("SUPPORT_BOT_TOKEN", "")


class SupportSession:
    def __init__(self) -> None:
        self.ws = None
        self.reader: asyncio.Task | None = None
        self.customer_id = ""
        self.connected = False
        self.ended_reason = ""
        self.info: dict = {}
        self.installed: set[str] = set()
        self.ready = asyncio.Event()
        self.busy = False
        self.mode = ""
        self.progress: dict = {}
        self.logs: list[str] = []
        self.statuses: dict[str, str] = {}
        self.results: list | None = None
        self.finished = asyncio.Event()
        self.health: dict | None = None
        self.drivers: dict | None = None
        self.startup: list | None = None
        self.cleanup: dict | None = None
        self.errors: list[str] = []
        self.events: asyncio.Queue = asyncio.Queue()

    def _log(self, text: str) -> None:
        self.logs.append(text)
        del self.logs[:-300]

    async def _read(self) -> None:
        try:
            async for raw in self.ws:
                try:
                    m = _json.loads(raw)
                except Exception:
                    continue
                t = m.get("t")
                T = m.get("T")
                if t:
                    if t == "agent-left":
                        self.connected = False
                        self.ended_reason = "Az ügyfél bezárta a programot vagy megszakadt a kapcsolata."
                    elif t == "disconnected":
                        self.connected = False
                    await self.events.put(m)
                    continue
                if T == "info":
                    self.info = {k: m.get(k) for k in ("Pc", "Manufacturer", "Model", "Os", "Catalog", "Tweaks", "DefaultPack")}
                    if m.get("Busy"):
                        self.busy = True
                elif T == "ready":
                    self.installed = set(m.get("Installed") or [])
                    self.info["Version"] = m.get("Version")
                    self.ready.set()
                elif T == "log":
                    if m.get("Text"):
                        self._log(str(m.get("Text")))
                elif T == "busy":
                    self.busy = bool(m.get("Busy"))
                    self.mode = m.get("Mode") or self.mode
                elif T == "progress":
                    self.progress = {"done": m.get("Done"), "total": m.get("Total"), "name": m.get("Name")}
                elif T in ("status", "tweak", "driver"):
                    key = str(m.get("Num") or m.get("Id") or m.get("Key"))
                    self.statuses[key] = m.get("Status")
                elif T == "done":
                    self.results = m.get("Results") or []
                elif T == "finished":
                    self.busy = False
                    self.finished.set()
                elif T == "health":
                    self.health = m.get("Report")
                elif T == "startup":
                    self.startup = m.get("Items") or []
                elif T == "cleanup":
                    self.cleanup = {k: m.get(k) for k in ("FreedMB", "FreeGB", "Details")}
                elif T == "drivers":
                    self.drivers = {"items": m.get("Items") or [], "notes": m.get("Notes") or []}
                elif T in ("error", "fatal"):
                    self.errors.append(str(m.get("Text")))
                    self._log("[hiba] " + str(m.get("Text")))
        except Exception:
            pass
        finally:
            if self.connected:
                self.connected = False
                self.ended_reason = self.ended_reason or "A kapcsolat a relayjel megszakadt."

    async def _next_event(self, timeout: float) -> dict | None:
        try:
            return await asyncio.wait_for(self.events.get(), timeout)
        except asyncio.TimeoutError:
            return None

    async def send(self, obj: dict) -> None:
        if not self.ws or not self.connected:
            raise RuntimeError("Nincs aktív ügyfélkapcsolat. Előbb support_connect.")
        await self.ws.send(_json.dumps(obj))

    async def close(self) -> None:
        try:
            if self.ws and self.connected:
                await self.ws.send(_json.dumps({"t": "disconnect"}))
                await asyncio.sleep(0.3)
        except Exception:
            pass
        self.connected = False
        try:
            if self.ws:
                await self.ws.close()
        except Exception:
            pass
        if self.reader:
            self.reader.cancel()

    def catalog(self) -> list[dict]:
        return self.info.get("Catalog") or []

    def app_name(self, key: str) -> str:
        for a in self.catalog():
            if str(a.get("Num")) == key or a.get("Id") == key:
                return a.get("Name")
        return key


SUPPORT: SupportSession | None = None


def _need() -> SupportSession:
    if not SUPPORT or not SUPPORT.connected:
        reason = SUPPORT.ended_reason if SUPPORT and SUPPORT.ended_reason else "Nincs aktív ügyfélkapcsolat."
        raise RuntimeError(reason + " Csatlakozz újra a support_connect eszközzel.")
    return SUPPORT


async def _start_job(s: SupportSession, cmd: dict) -> None:
    if s.busy:
        raise RuntimeError(f"Már fut egy művelet ({s.mode}). Várd meg (support_wait) vagy szakítsd meg (support_cancel).")
    s.finished.clear()
    s.results = None
    s.statuses = {}
    s.progress = {}
    s.busy = True
    s.mode = cmd["t"]
    await s.send(cmd)


async def _wait_finished(s: SupportSession, seconds: float) -> bool:
    try:
        await asyncio.wait_for(s.finished.wait(), seconds)
        return True
    except asyncio.TimeoutError:
        return False


def _job_summary(s: SupportSession, log_lines: int = 25) -> dict:
    out: dict[str, Any] = {
        "connected": s.connected,
        "busy": s.busy,
        "mode": s.mode,
        "progress": s.progress,
        "recent_log": s.logs[-log_lines:],
    }
    if s.statuses:
        out["item_status"] = {s.app_name(k) if k.isdigit() else k: v for k, v in s.statuses.items()}
    if s.results is not None:
        out["results"] = s.results
    if not s.connected and s.ended_reason:
        out["ended"] = s.ended_reason
    return out


CONNECT_FAIL = {
    "offline": "Nincs ilyen azonosító, vagy az ügyfél programja nem fut.",
    "password": "Hibás jelszó.",
    "busy": "Az ügyfélhez már csatlakozott valaki (pl. a webes konzolból).",
    "locked": "Túl sok sikertelen próbálkozás, a relay ideiglenesen tilt.",
    "already": "Már van aktív kapcsolat.",
}


@mcp.tool()
async def support_connect(customer_id: str, password: str) -> dict:
    """Connect to a HPC Tech Távsegítség customer PC with the 9-digit ID and the password
    shown in the customer's window (the customer reads them out to Patrik). customer_id may
    also be the QR link from that window (https://…/#c=<id>.<password>); then password is ignored. Replaces any
    previous session. The customer's window shows that the HPC Tech AI assistant joined.
    Returns the PC's manufacturer/model/Windows and how many catalog apps are installed."""
    global SUPPORT
    if len(SUPPORT_BOT_TOKEN) < 32 or not SUPPORT_RELAY_WS:
        return {"error": "SUPPORT_BOT_TOKEN / SUPPORT_RELAY_WS nincs beállítva a homelab MCP-ben."}
    if SUPPORT:
        await SUPPORT.close()
    s = SupportSession()
    SUPPORT = s
    qr = re.search(r"#c=(\d{9})\.([A-Za-z0-9]{3,32})", customer_id)   # pasted QR link from the customer's window
    if qr:
        customer_id, password = qr.group(1), qr.group(2)
    s.customer_id = re.sub(r"\D", "", customer_id)
    try:
        s.ws = await websockets.connect(SUPPORT_RELAY_WS, additional_headers={"Authorization": f"Bearer {SUPPORT_BOT_TOKEN}"},
                                        open_timeout=10, ping_interval=20, max_size=4 * 1024 * 1024)
    except Exception as e:
        return {"error": f"A relay nem érhető el: {e}"}
    s.reader = asyncio.create_task(s._read())
    m = await s._next_event(10)
    if not m or m.get("t") != "auth-ok":
        await s.close()
        return {"error": "A relay elutasította az asszisztens tokenjét."}
    await s.ws.send(_json.dumps({"t": "connect", "id": s.customer_id, "password": password.strip()}))
    m = await s._next_event(20)
    if not m or m.get("t") != "connected":
        reason = (m or {}).get("reason", "timeout")
        await s.close()
        return {"error": CONNECT_FAIL.get(reason, f"Csatlakozás sikertelen ({reason}).")}
    s.connected = True
    try:
        await asyncio.wait_for(s.ready.wait(), 90)
    except asyncio.TimeoutError:
        pass
    inst = [a.get("Name") for a in s.catalog() if a.get("Id") in s.installed]
    return {
        "connected": True,
        "customer_id": s.customer_id,
        "pc": s.info.get("Pc"),
        "manufacturer": s.info.get("Manufacturer"),
        "model": s.info.get("Model"),
        "windows": s.info.get("Os"),
        "winget": s.info.get("Version"),
        "busy": s.busy,
        "installed_catalog_apps": inst,
        "next": "Diagnózishoz: support_health_report. Programokhoz: support_list_apps.",
    }


@mcp.tool()
async def support_status() -> dict:
    """Current state of the customer session: connected, running job, progress, per-item
    status, last results and the recent log lines (the same log the customer sees)."""
    if not SUPPORT:
        return {"connected": False}
    return _job_summary(SUPPORT, 40)


@mcp.tool()
async def support_health_report(only_problems: bool = False) -> dict:
    """Run the read-only health check on the customer PC (about 1 minute; nothing changes).
    Returns rated items (ok / warn / bad / info) with advice: Windows version and support,
    uptime, activation, CPU/RAM, live CPU and memory load, top processes, disks (SMART,
    SSD wear, free space), battery, antivirus, firewall, BitLocker, updates, 30-day
    stability (BSOD, crashes, disk errors), startup programs, temp files.
    Use this first when the customer says the PC is slow or misbehaving."""
    s = _need()
    s.health = None
    await _start_job(s, {"t": "health"})
    await _wait_finished(s, 240)
    if s.health is None:
        return {"error": "A felmérés nem fejeződött be időben.", **_job_summary(s)}
    r = s.health
    globals()["LAST_REPORT"] = r   # used by mail_send(attach_health_report=True)
    items = r.get("Items") or []
    if only_problems:
        items = [i for i in items if i.get("Level") in ("bad", "warn")]
    return {"generated": r.get("Generated"), "machine": r.get("Machine"), "items": items,
            "pending_updates": r.get("Pending") or [],
            "counts": {l: sum(1 for i in (r.get("Items") or []) if i.get("Level") == l) for l in ("bad", "warn", "ok")}}


@mcp.tool()
async def support_list_apps(filter: str = "") -> dict:
    """The installable app catalog on the customer PC (Id, name, category, installed?) and
    the available Windows tweaks. Use the Ids with support_install / support_uninstall."""
    s = _need()
    f = filter.lower().strip()
    apps = [{"id": a.get("Id"), "name": a.get("Name"), "category": a.get("Category"), "installed": a.get("Id") in s.installed}
            for a in s.catalog()
            if a.get("OemOk", True) and (not f or f in (a.get("Name") or "").lower() or f in (a.get("Id") or "").lower())]
    tweaks = [{"id": t.get("Id"), "name": t.get("Name"), "desc": t.get("Desc"), "recommended": t.get("Recommended")}
              for t in (s.info.get("Tweaks") or [])]
    return {"apps": apps, "default_pack": s.info.get("DefaultPack"), "tweaks": tweaks}


def _resolve_apps(s: SupportSession, ids: list[str]) -> tuple[list[str], list[str]]:
    by_id = {a.get("Id", "").lower(): a.get("Id") for a in s.catalog()}
    by_name = {(a.get("Name") or "").lower(): a.get("Id") for a in s.catalog()}
    ok, bad = [], []
    for x in ids:
        k = x.strip().lower()
        hit = by_id.get(k) or by_name.get(k)
        (ok if hit else bad).append(hit or x)
    return ok, bad


async def _run_and_wait(s: SupportSession, cmd: dict, wait_seconds: int) -> dict:
    await _start_job(s, cmd)
    done = await _wait_finished(s, max(5, min(wait_seconds, 280)))
    out = _job_summary(s)
    if not done:
        out["note"] = "Még fut. A folytatáshoz support_wait, megszakításhoz support_cancel."
    return out


@mcp.tool()
async def support_install(app_ids: list[str], wait_seconds: int = 240) -> dict:
    """Install catalog apps on the customer PC (silent, in the given order). app_ids are
    catalog Ids or exact names from support_list_apps (e.g. "Microsoft.Office").
    Only do this when Patrik asked for it. Waits up to wait_seconds (max 280), then returns
    progress; long installs (Office) continue — check with support_wait."""
    s = _need()
    ok, bad = _resolve_apps(s, app_ids)
    if bad:
        return {"error": "Nincs ilyen app a katalógusban: " + ", ".join(bad), "hint": "support_list_apps"}
    return await _run_and_wait(s, {"t": "install", "ids": ok}, wait_seconds)


@mcp.tool()
async def support_uninstall(app_ids: list[str], wait_seconds: int = 240) -> dict:
    """Uninstall catalog apps from the customer PC (silent). Only when Patrik asked for it."""
    s = _need()
    ok, bad = _resolve_apps(s, app_ids)
    if bad:
        return {"error": "Nincs ilyen app a katalógusban: " + ", ".join(bad)}
    return await _run_and_wait(s, {"t": "uninstall", "ids": ok}, wait_seconds)


@mcp.tool()
async def support_update_all(wait_seconds: int = 240) -> dict:
    """Update all installed programs on the customer PC (winget upgrade --all). Only when asked."""
    return await _run_and_wait(_need(), {"t": "update"}, wait_seconds)


@mcp.tool()
async def support_apply_tweaks(tweak_ids: list[str], wait_seconds: int = 240) -> dict:
    """Apply built-in Windows tweaks (ids from support_list_apps -> tweaks). A restore
    point is created first. Only when Patrik asked for it."""
    s = _need()
    known = {t.get("Id") for t in (s.info.get("Tweaks") or [])}
    bad = [t for t in tweak_ids if t not in known]
    if bad:
        return {"error": "Ismeretlen beállítás: " + ", ".join(bad)}
    return await _run_and_wait(s, {"t": "tweaks", "ids": tweak_ids}, wait_seconds)


@mcp.tool()
async def support_driver_scan() -> dict:
    """List available driver / BIOS / firmware updates on the customer PC (Windows Update on
    any PC + Dell Command Update / Lenovo LSUClient / HP Image Assistant). Read-only scan,
    may take a few minutes. Returns items with keys for support_driver_install."""
    s = _need()
    s.drivers = None
    await _start_job(s, {"t": "drivers"})
    await _wait_finished(s, 280)
    if s.drivers is None:
        return {"error": "A keresés még fut vagy nem sikerült.", **_job_summary(s)}
    return s.drivers


@mcp.tool()
async def support_driver_install(keys: list[str], wait_seconds: int = 240) -> dict:
    """Install the selected driver updates by key (from support_driver_scan). Only when
    Patrik asked. BIOS/firmware items: only with Patrik's explicit OK for that item; they
    install last, are skipped on battery, and BitLocker is suspended for one reboot."""
    s = _need()
    known = {i.get("Key") for i in ((s.drivers or {}).get("items") or [])}
    bad = [k for k in keys if k not in known]
    if bad:
        return {"error": "Ismeretlen kulcs (előbb support_driver_scan): " + ", ".join(bad)}
    return await _run_and_wait(s, {"t": "driverinstall", "ids": keys}, wait_seconds)


@mcp.tool()
async def support_startup_list() -> dict:
    """List the programs that start automatically with Windows on the customer PC (name,
    publisher, scope, command, enabled). Read-only. Many enabled items slow down boot."""
    s = _need()
    s.startup = None
    await _start_job(s, {"t": "startup"})
    await _wait_finished(s, 90)
    if s.startup is None:
        return {"error": "A lista nem érkezett meg.", **_job_summary(s)}
    return {"items": s.startup, "enabled": sum(1 for i in s.startup if i.get("Enabled"))}


@mcp.tool()
async def support_startup_set(keys: list[str], enabled: bool) -> dict:
    """Turn automatic startup on/off for items (keys from support_startup_list). Same mechanism
    as Task Manager (StartupApproved), fully reversible; nothing is uninstalled. Only when
    Patrik asked. Never disable security software (antivirus, SecurityHealth) or drivers'
    helpers like audio/touchpad services unless he explicitly says so."""
    s = _need()
    known = {i.get("Key") for i in (s.startup or [])}
    bad = [k for k in keys if k not in known]
    if bad:
        return {"error": "Ismeretlen kulcs (előbb support_startup_list): " + ", ".join(bad)}
    s.startup = None
    out = await _run_and_wait(s, {"t": "startupon" if enabled else "startupoff", "ids": keys}, 90)
    if s.startup is not None:
        out["startup_now"] = [{"name": i.get("Name"), "enabled": i.get("Enabled")} for i in s.startup]
    return out


@mcp.tool()
async def support_cleanup() -> dict:
    """Delete temporary files on the customer PC: user and Windows temp (older than 1 day),
    Windows Error Reporting files, downloaded Windows Update packages, Delivery Optimization
    cache. Never touches personal files or the recycle bin. Returns MB freed and free space.
    Only when Patrik asked (or approved it after a diagnosis)."""
    s = _need()
    s.cleanup = None
    out = await _run_and_wait(s, {"t": "cleanup"}, 280)
    if s.cleanup:
        out["cleanup"] = s.cleanup
    return out


@mcp.tool()
async def support_wait(seconds: int = 120) -> dict:
    """Wait for the running job on the customer PC to finish (max 280 s per call), then
    return its status, per-item results and recent log."""
    s = SUPPORT
    if not s:
        return {"connected": False}
    if s.busy and s.connected:
        await _wait_finished(s, max(1, min(seconds, 280)))
    out = _job_summary(s)
    if s.busy:
        out["note"] = "Még fut."
    return out


@mcp.tool()
async def support_cancel() -> dict:
    """Cancel the running job after its current step."""
    s = _need()
    await s.send({"t": "cancel"})
    return {"ok": True, "note": "A megszakítás az aktuális lépés végén érvényesül."}


@mcp.tool()
async def support_disconnect() -> dict:
    """Disconnect from the customer PC (the customer's window shows the assistant left)."""
    global SUPPORT
    if SUPPORT:
        await SUPPORT.close()
        SUPPORT = None
    return {"disconnected": True}

