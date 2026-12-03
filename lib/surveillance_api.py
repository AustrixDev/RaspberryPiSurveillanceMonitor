"""REST-API zur Steuerung des Surveillance Monitors.

Läuft als Kiosk-Benutzer innerhalb der X11-Kiosk-Sitzung (gestartet von
surveillance-session über /usr/local/bin/surveillance-api, das die Konfiguration
/etc/surveillance-monitor.env als Umgebungsvariablen übergibt).

Steuert die Anzeige über
  - die mpv-IPC-Sockets der vier Kacheln ($XDG_RUNTIME_DIR/surveillance/slotN.sock),
  - einen eigenen mpv-Prozess für Vollbild im Modus "spotlight",
  - xdotool für die Vergrößerung einer Kachel im Modus "tile",
  - cec-ctl für Ein/Aus des Fernsehers.

Die API ändert nur den Laufzeit-Zustand, nie die Konfiguration oder das System.
"""

from __future__ import annotations

import asyncio
import ipaddress
import json
import logging
import os
import re
import secrets
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Literal
from urllib.parse import quote

import uvicorn
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, Field

VERSION = "1.0.0"

log = logging.getLogger("surveillance-api")


# ---------------------------------------------------------------------------
# Konfiguration (aus den Umgebungsvariablen, die surveillance-api exportiert)
# ---------------------------------------------------------------------------

def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default).strip()


def env_int(name: str, default: int) -> int:
    try:
        return int(env(name, str(default)))
    except ValueError:
        log.warning("%s ist keine Zahl, verwende %s", name, default)
        return default


class Config:
    nvr_host = env("NVR_HOST")
    nvr_user = env("NVR_USER")
    nvr_pass = os.environ.get("NVR_PASS", "")
    nvr_port = env_int("NVR_PORT", 554)
    codec = env("CODEC", "h264")
    channels = [int(c) for c in env("CHANNELS", "1 2 3 4").split()]
    screen_w = env_int("SCREEN_W", 1920)
    screen_h = env_int("SCREEN_H", 1080)
    hwdec = env("HWDEC", "no")
    aspect = env("ASPECT", "stretch")
    debug_script = env("DEBUG_SCRIPT", "/usr/local/share/surveillance-monitor/debug-overlay.lua")

    api_bind = env("API_BIND", "0.0.0.0")
    api_port = env_int("API_PORT", 8080)
    api_token = env("API_TOKEN")
    api_allow = env("API_ALLOW", "127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 ::1/128")

    fullscreen_mode = env("FULLSCREEN_MODE", "spotlight")
    fullscreen_stream = env("FULLSCREEN_STREAM", "main")
    fullscreen_duration = env_int("FULLSCREEN_DURATION", 30)

    cec_device = env("CEC_DEVICE", "/dev/cec0")
    camera_names_raw = env("CAMERA_NAMES")

    runtime_dir = Path(os.environ.get("XDG_RUNTIME_DIR") or (Path.home() / ".cache")) / "surveillance"

    @property
    def tile_w(self) -> int:
        return self.screen_w // 2

    @property
    def tile_h(self) -> int:
        return self.screen_h // 2

    @property
    def camera_names(self) -> dict[int, str]:
        """CAMERA_NAMES="1=Hinten Mitte;3=Vorne rechts" -> {1: "Hinten Mitte", 3: "Vorne rechts"}"""
        names: dict[int, str] = {}
        for part in self.camera_names_raw.split(";"):
            if "=" in part:
                key, _, value = part.partition("=")
                if key.strip().isdigit():
                    names[int(key.strip())] = value.strip()
        return names

    @property
    def allowed_networks(self) -> list[ipaddress._BaseNetwork]:
        nets = []
        for item in self.api_allow.replace(",", " ").split():
            try:
                nets.append(ipaddress.ip_network(item, strict=False))
            except ValueError:
                log.warning("API_ALLOW: ungültiges Netz '%s' ignoriert", item)
        return nets

    def rtsp_url(self, channel: int, stream: str) -> str:
        auth = f"{quote(self.nvr_user, safe='')}:{quote(self.nvr_pass, safe='')}"
        return (f"rtsp://{auth}@{self.nvr_host}:{self.nvr_port}/"
                f"{self.codec}Preview_{channel:02d}_{stream}")

    def tile_geometry(self, slot: int) -> tuple[int, int, int, int]:
        """(x, y, w, h) der Kachel slot (0 oben-links ... 3 unten-rechts)"""
        return (slot % 2) * self.tile_w, (slot // 2) * self.tile_h, self.tile_w, self.tile_h


cfg = Config()


# ---------------------------------------------------------------------------
# Hilfsfunktionen: Prozesse, mpv-IPC, xdotool
# ---------------------------------------------------------------------------

async def run(*args: str, timeout: float = 10) -> tuple[int, str]:
    """Führt ein Programm aus und gibt (Exitcode, stdout+stderr) zurück."""
    try:
        proc = await asyncio.create_subprocess_exec(
            *args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    except FileNotFoundError:
        return 127, f"{args[0]} nicht installiert"
    try:
        out, _ = await asyncio.wait_for(proc.communicate(), timeout)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        return 124, f"{args[0]}: Zeitüberschreitung nach {timeout}s"
    return proc.returncode or 0, out.decode(errors="replace")


async def mpv_command(sock: Path, *command, timeout: float = 2):
    """Sendet einen Befehl an einen mpv-IPC-Socket; gibt 'data' zurück oder wirft OSError."""
    reader, writer = await asyncio.wait_for(asyncio.open_unix_connection(str(sock)), timeout)
    try:
        request_id = secrets.randbelow(2**31)
        writer.write(json.dumps({"command": list(command), "request_id": request_id}).encode() + b"\n")
        await writer.drain()
        while True:
            line = await asyncio.wait_for(reader.readline(), timeout)
            if not line:
                raise OSError("mpv hat die Verbindung geschlossen")
            msg = json.loads(line)
            if msg.get("request_id") == request_id:
                if msg.get("error") not in (None, "success"):
                    raise OSError(msg["error"])
                return msg.get("data")
    finally:
        writer.close()


async def mpv_get(sock: Path, prop: str):
    try:
        return await mpv_command(sock, "get_property", prop)
    except (OSError, asyncio.TimeoutError, json.JSONDecodeError):
        return None


async def stream_info(sock: Path) -> dict:
    """Zustand eines mpv-Prozesses (Kachel oder Spotlight)."""
    if not sock.exists():
        return {"state": "stopped"}
    width = await mpv_get(sock, "width")
    if width is None and await mpv_get(sock, "pid") is None:
        return {"state": "stopped"}
    data = await mpv_get(sock, "user-data/surveillance") or {}
    bitrate = await mpv_get(sock, "video-bitrate")
    fps = data.get("fps")
    return {
        "state": "playing" if width else "connecting",
        "fps": round(fps, 1) if isinstance(fps, (int, float)) else None,
        "resolution": f"{width}x{await mpv_get(sock, 'height')}" if width else None,
        "codec": await mpv_get(sock, "current-tracks/video/codec"),
        "bitrate_kbit": round(bitrate / 1000) if isinstance(bitrate, (int, float)) else None,
        "dropped_frames": await mpv_get(sock, "frame-drop-count"),
        "decoder_dropped_frames": await mpv_get(sock, "decoder-frame-drop-count"),
        "hwdec": await mpv_get(sock, "hwdec-current"),
        "connection": data.get("attempt"),
    }


async def window_ids(classname: str) -> list[str]:
    code, out = await run("xdotool", "search", "--classname", f"^{re.escape(classname)}$")
    return out.split() if code == 0 else []


async def place_window(classname: str, x: int, y: int, w: int, h: int, raise_: bool = True) -> bool:
    ids = await window_ids(classname)
    for wid in ids:
        await run("xdotool", "windowsize", wid, str(w), str(h))
        await run("xdotool", "windowmove", wid, str(x), str(y))
        if raise_:
            await run("xdotool", "windowraise", wid)
    return bool(ids)


async def raise_window(classname: str) -> None:
    for wid in await window_ids(classname):
        await run("xdotool", "windowraise", wid)


def slot_socket(slot: int) -> Path:
    return cfg.runtime_dir / f"slot{slot}.sock"


SPOTLIGHT_SOCK_NAME = "spotlight.sock"
SPOTLIGHT_CLASS = "surveillance-spotlight"


# ---------------------------------------------------------------------------
# Vollbild-Steuerung
# ---------------------------------------------------------------------------

class Fullscreen:
    """Hält den Vollbild-Zustand: Modus spotlight (eigener mpv) oder tile (Kachel vergrößert)."""

    def __init__(self) -> None:
        self.lock = asyncio.Lock()
        self.mode: str | None = None
        self.channel: int | None = None
        self.slot: int | None = None
        self.stream: str | None = None
        self.until: float | None = None       # time.time(); None = unbegrenzt
        self.proc: asyncio.subprocess.Process | None = None
        self.tasks: list[asyncio.Task] = []

    @property
    def active(self) -> bool:
        return self.mode is not None

    def describe(self) -> dict:
        if not self.active:
            return {"view": "grid"}
        remaining = None if self.until is None else max(0, round(self.until - time.time()))
        return {
            "view": "fullscreen",
            "mode": self.mode,
            "channel": self.channel,
            "slot": self.slot,
            "stream": self.stream,
            "until": None if self.until is None else time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(self.until)),
            "remaining_seconds": remaining,
        }

    async def start(self, channel: int, duration: int, mode: str, stream: str) -> dict:
        async with self.lock:
            await self._stop_locked()
            if mode == "tile":
                if channel not in cfg.channels:
                    raise HTTPException(409, f"Kanal {channel} ist nicht im Raster ({cfg.channels}); "
                                             "Modus 'tile' geht nur für Kacheln im Raster – 'spotlight' verwenden.")
                slot = cfg.channels.index(channel)
                (cfg.runtime_dir / "enlarged").write_text(str(slot))
                if not await place_window(f"surveillance-slot{slot}", 0, 0, cfg.screen_w, cfg.screen_h):
                    log.warning("Kachel %s: Fenster nicht gefunden (verbindet gerade?)", slot)
                self.slot, self.stream = slot, None
            else:
                self.slot, self.stream = None, stream
                await self._spawn_spotlight(channel, stream)
            self.mode, self.channel = mode, channel
            self.until = time.time() + duration if duration > 0 else None
            self.tasks = [asyncio.create_task(self._keep_on_top())]
            if mode == "spotlight":
                self.tasks.append(asyncio.create_task(self._watch_spotlight()))
            if duration > 0:
                self.tasks.append(asyncio.create_task(self._expire(duration)))
            return self.describe()

    async def stop(self) -> dict:
        async with self.lock:
            await self._stop_locked()
            return self.describe()

    async def _stop_locked(self) -> None:
        current = asyncio.current_task()
        for task in self.tasks:
            if task is not current:
                task.cancel()
        self.tasks = []
        if self.mode == "tile" and self.slot is not None:
            (cfg.runtime_dir / "enlarged").unlink(missing_ok=True)
            x, y, w, h = cfg.tile_geometry(self.slot)
            await place_window(f"surveillance-slot{self.slot}", x, y, w, h, raise_=False)
        await self._kill_spotlight()
        self.mode = self.channel = self.slot = self.stream = self.until = None

    async def _spawn_spotlight(self, channel: int, stream: str) -> None:
        aspect = {"stretch": ["--keepaspect=no"], "fill": ["--panscan=1.0"]}.get(cfg.aspect, [])
        debug_visible = (cfg.runtime_dir / "debug").read_text().strip() == "1" \
            if (cfg.runtime_dir / "debug").exists() else env("DEBUG", "0") == "1"
        script = []
        if Path(cfg.debug_script).is_file():
            script = [f"--script={cfg.debug_script}",
                      f"--script-opts=debugoverlay-visible={'yes' if debug_visible else 'no'},"
                      f"debugoverlay-system=yes,debugoverlay-channel={channel},"
                      f"debugoverlay-label=Vollbild Kanal {channel} ({stream})"]
        args = [
            "mpv", "--no-config", f"--title=Vollbild Kanal {channel}",
            f"--x11-name={SPOTLIGHT_CLASS}",
            f"--input-ipc-server={cfg.runtime_dir / SPOTLIGHT_SOCK_NAME}",
            f"--geometry={cfg.screen_w}x{cfg.screen_h}+0+0",
            "--no-border", "--keepaspect-window=no", *aspect,
            "--no-osc", "--osd-level=0", "--no-input-default-bindings", "--cursor-autohide=always",
            "--no-audio", "--profile=low-latency", "--cache=no", "--framedrop=vo",
            f"--hwdec={cfg.hwdec}", "--demuxer-lavf-o=rtsp_transport=tcp",
            "--network-timeout=8", "--msg-level=all=error", *script,
            cfg.rtsp_url(channel, stream),
        ]
        self.proc = await asyncio.create_subprocess_exec(
            *args, stdin=asyncio.subprocess.DEVNULL, start_new_session=True)
        self.stream = stream
        log.info("Spotlight: Kanal %s (%s) gestartet, PID %s", channel, stream, self.proc.pid)

    async def _kill_spotlight(self) -> None:
        proc, self.proc = self.proc, None
        if proc and proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), 3)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()

    async def _watch_spotlight(self) -> None:
        """Bricht der Vollbild-Stream ab: Hauptstream -> einmal auf Substream wechseln, sonst neu verbinden."""
        try:
            while self.active and self.mode == "spotlight":
                proc = self.proc
                if proc is None:
                    return
                started = time.monotonic()
                await proc.wait()
                if proc is not self.proc:      # bewusst beendet/ersetzt
                    return
                async with self.lock:
                    if proc is not self.proc or self.channel is None:
                        return
                    if self.stream == "main" and time.monotonic() - started < 20:
                        log.warning("Spotlight: Hauptstream von Kanal %s nicht verfügbar, wechsle auf Substream",
                                    self.channel)
                        await self._spawn_spotlight(self.channel, "sub")
                    else:
                        log.warning("Spotlight: Kanal %s abgebrochen, verbinde neu", self.channel)
                        await asyncio.sleep(2)
                        await self._spawn_spotlight(self.channel, self.stream or "sub")
        except asyncio.CancelledError:
            pass

    async def _keep_on_top(self) -> None:
        """Verbindet sich eine Kachel neu, landet ihr Fenster oben – Vollbild wieder nach vorn holen."""
        try:
            while self.active:
                if self.mode == "spotlight":
                    await raise_window(SPOTLIGHT_CLASS)
                elif self.slot is not None:
                    await raise_window(f"surveillance-slot{self.slot}")
                await asyncio.sleep(1)
        except asyncio.CancelledError:
            pass

    async def _expire(self, duration: int) -> None:
        try:
            await asyncio.sleep(duration)
            log.info("Vollbild abgelaufen, zurück zum Raster")
            async with self.lock:
                await self._stop_locked()
        except asyncio.CancelledError:
            pass

    async def cleanup_orphans(self) -> None:
        """Nach einem Neustart der API: übrig gebliebenes Spotlight beenden, Kacheln zurücksetzen."""
        await run("pkill", "-u", str(os.getuid()), "-f", f"x11-name={SPOTLIGHT_CLASS}")
        enlarged = cfg.runtime_dir / "enlarged"
        if enlarged.exists():
            try:
                slot = int(enlarged.read_text().strip())
                x, y, w, h = cfg.tile_geometry(slot)
                await place_window(f"surveillance-slot{slot}", x, y, w, h, raise_=False)
            except ValueError:
                pass
            enlarged.unlink(missing_ok=True)


fullscreen = Fullscreen()


# ---------------------------------------------------------------------------
# Systemwerte (CPU/Netz werden alle 2 s im Hintergrund gemessen)
# ---------------------------------------------------------------------------

class SystemStats:
    def __init__(self) -> None:
        self.cpu: float | None = None
        self.net_down: float | None = None
        self.net_up: float | None = None
        self._cpu_prev: tuple[int, int] | None = None
        self._net_prev: tuple[int, int, float] | None = None

    @staticmethod
    def _cpu_sample() -> tuple[int, int]:
        vals = [int(v) for v in Path("/proc/stat").read_text().splitlines()[0].split()[1:9]]
        return sum(vals), vals[3] + vals[4]

    @staticmethod
    def _net_sample() -> tuple[int, int]:
        rx = tx = 0
        for line in Path("/proc/net/dev").read_text().splitlines()[2:]:
            iface, _, data = line.partition(":")
            if iface.strip() == "lo":
                continue
            fields = data.split()
            rx += int(fields[0])
            tx += int(fields[8])
        return rx, tx

    async def sampler(self) -> None:
        while True:
            try:
                total, idle = self._cpu_sample()
                if self._cpu_prev and total > self._cpu_prev[0]:
                    self.cpu = round(100 * (1 - (idle - self._cpu_prev[1]) / (total - self._cpu_prev[0])), 1)
                self._cpu_prev = (total, idle)
                rx, tx = self._net_sample()
                now = time.monotonic()
                if self._net_prev:
                    dt = now - self._net_prev[2]
                    self.net_down = round((rx - self._net_prev[0]) * 8 / dt / 1e6, 2)
                    self.net_up = round((tx - self._net_prev[1]) * 8 / dt / 1e6, 2)
                self._net_prev = (rx, tx, now)
            except (OSError, ValueError, IndexError) as exc:
                log.debug("Systemwerte: %s", exc)
            await asyncio.sleep(2)

    async def snapshot(self) -> dict:
        def read(path: str) -> str | None:
            try:
                return Path(path).read_text().strip()
            except OSError:
                return None

        temp = read("/sys/class/thermal/thermal_zone0/temp")
        meminfo = read("/proc/meminfo") or ""
        mem = {k: int(v) for k, v in re.findall(r"^(MemTotal|MemAvailable):\s+(\d+)", meminfo, re.M)}
        code, out = await run("vcgencmd", "get_throttled", timeout=3)
        throttled = None
        match = re.search(r"0x([0-9a-fA-F]+)", out) if code == 0 else None
        if match:
            v = int(match.group(1), 16)
            throttled = {
                "undervoltage": bool(v & 0x1),
                "throttled": bool(v & 0x4),
                "temperature_limit": bool(v & 0x8),
                "occurred_since_boot": bool(v >> 16),
                "raw": f"0x{match.group(1)}",
            }
        return {
            "cpu_percent": self.cpu,
            "load": [float(x) for x in (read("/proc/loadavg") or "0 0 0").split()[:3]],
            "temperature_c": round(int(temp) / 1000, 1) if temp and temp.isdigit() else None,
            "memory_mb": {"used": round((mem["MemTotal"] - mem["MemAvailable"]) / 1024),
                          "total": round(mem["MemTotal"] / 1024)} if len(mem) == 2 else None,
            "network_mbit": {"down": self.net_down, "up": self.net_up},
            "power": throttled,
            "uptime_seconds": int(float((read("/proc/uptime") or "0").split()[0])),
        }


stats = SystemStats()


# ---------------------------------------------------------------------------
# HDMI und CEC
# ---------------------------------------------------------------------------

def hdmi_connectors() -> list[dict]:
    result = []
    for status in sorted(Path("/sys/class/drm").glob("card*-HDMI-A-*/status")):
        name = status.parent.name.split("-", 1)[1]
        try:
            state = status.read_text().strip()
            modes = (status.parent / "modes").read_text().split()
        except OSError:
            continue
        result.append({"connector": name, "status": state, "preferred_mode": modes[0] if modes else None})
    return result


async def current_mode() -> str | None:
    code, out = await run("xrandr", "--current", timeout=3)
    if code != 0:
        return None
    match = re.search(r"^\s+(\d+x\d+i?)\s+.*?([\d.]+)\*", out, re.M)
    return f"{match.group(1)}@{match.group(2)}" if match else None


class CecError(Exception):
    pass


class Cec:
    def __init__(self) -> None:
        self.lock = asyncio.Lock()

    async def _ctl(self, *args: str) -> str:
        if not Path(cfg.cec_device).exists():
            raise CecError(f"{cfg.cec_device} nicht vorhanden")
        code, out = await run("cec-ctl", "-d", cfg.cec_device, *args, timeout=8)
        if code == 127:
            raise CecError("cec-ctl nicht installiert (Paket v4l-utils)")
        return out

    async def _register(self) -> str:
        """Meldet den Pi als Wiedergabegerät an; gibt die physische Adresse zurück."""
        out = await self._ctl("--playback", "--osd-name", "Ueberwachung")
        match = re.search(r"Physical Address\s*:\s*([0-9a-f.]+)", out)
        if not match or match.group(1) == "f.f.f.f":
            raise CecError("keine HDMI-Verbindung zum Fernseher (physische Adresse f.f.f.f)")
        return match.group(1)

    @staticmethod
    def _check_ack(out: str) -> None:
        if "Not Acknowledged" in out or ("Tx, " in out and "Tx, OK" not in out):
            raise CecError("Fernseher antwortet nicht auf CEC – CEC (Anynet+/Bravia Sync/SimpLink …) "
                           "am Fernseher aktivieren")

    async def power_status(self) -> str | None:
        async with self.lock:
            await self._register()
            out = await self._ctl("--to", "0", "--give-device-power-status")
            self._check_ack(out)
            match = re.search(r"pwr-state:\s*([\w-]+)", out)
            return match.group(1) if match else None

    async def power(self, on: bool) -> None:
        async with self.lock:
            phys = await self._register()
            if on:
                self._check_ack(await self._ctl("--to", "0", "--image-view-on"))
                await self._ctl("--to", "15", "--active-source", f"phys-addr={phys}")
            else:
                self._check_ack(await self._ctl("--to", "0", "--standby"))


cec = Cec()


# ---------------------------------------------------------------------------
# Sicherheit: erlaubte Netze + Bearer-Token
# ---------------------------------------------------------------------------

bearer = HTTPBearer(auto_error=False)


def require_token(credentials: HTTPAuthorizationCredentials | None = Depends(bearer)) -> None:
    if not cfg.api_token:
        raise HTTPException(503, "API_TOKEN ist nicht gesetzt – API gesperrt")
    if credentials is None or not secrets.compare_digest(credentials.credentials, cfg.api_token):
        raise HTTPException(401, "Token fehlt oder ist falsch", headers={"WWW-Authenticate": "Bearer"})


def client_allowed(host: str | None) -> bool:
    if not host:
        return False
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return any(ip in net for net in cfg.allowed_networks)


# ---------------------------------------------------------------------------
# FastAPI
# ---------------------------------------------------------------------------

@asynccontextmanager
async def lifespan(_: FastAPI):
    cfg.runtime_dir.mkdir(parents=True, exist_ok=True)
    await fullscreen.cleanup_orphans()
    sampler = asyncio.create_task(stats.sampler())
    log.info("REST-API %s auf %s:%s, erlaubte Netze: %s", VERSION, cfg.api_bind, cfg.api_port, cfg.api_allow)
    try:
        yield
    finally:
        sampler.cancel()
        await fullscreen.stop()


app = FastAPI(
    title="Surveillance Monitor API",
    version=VERSION,
    description="Steuerung der Kamera-Anzeige auf dem Raspberry Pi. "
                "Alle Endpunkte außer /api/v1/health brauchen `Authorization: Bearer <API_TOKEN>`.",
    lifespan=lifespan,
)


@app.middleware("http")
async def allowlist_and_audit(request: Request, call_next):
    host = request.client.host if request.client else None
    if not client_allowed(host):
        log.warning("abgelehnt: %s %s von %s (nicht in API_ALLOW)", request.method, request.url.path, host)
        return JSONResponse({"detail": "Zugriff aus diesem Netz nicht erlaubt"}, status_code=403)
    response = await call_next(request)
    if request.method != "GET":
        log.info("API %s %s von %s -> %s", request.method, request.url.path, host, response.status_code)
    return response


@app.exception_handler(CecError)
async def cec_error_handler(_: Request, exc: CecError):
    return JSONResponse({"detail": str(exc)}, status_code=502)


class FullscreenRequest(BaseModel):
    channel: int = Field(ge=1, le=64, description="NVR-Kanal")
    duration: int | None = Field(None, ge=0, le=86400,
                                 description="Sekunden bis zur Rückkehr zum Raster; 0 = bis DELETE. "
                                             "Standard: FULLSCREEN_DURATION")
    mode: Literal["spotlight", "tile"] | None = Field(
        None, description="spotlight = eigenes Vollbild-Fenster (jeder Kanal, Hauptstream möglich); "
                          "tile = vorhandene Kachel vergrößern (sofort, nur Kanäle im Raster). "
                          "Standard: FULLSCREEN_MODE")
    stream: Literal["main", "sub"] | None = Field(
        None, description="Nur spotlight. Standard: FULLSCREEN_STREAM; fällt main aus, wird sub genommen")


class DebugRequest(BaseModel):
    enabled: bool


class PowerRequest(BaseModel):
    on: bool


v1 = "/api/v1"
auth = [Depends(require_token)]


@app.get(f"{v1}/health", tags=["Status"])
async def health():
    return {"status": "ok", "version": VERSION}


@app.get(f"{v1}/status", tags=["Status"], dependencies=auth)
async def status():
    tiles = []
    for slot, channel in enumerate(cfg.channels):
        tiles.append({"slot": slot, "channel": channel, "name": cfg.camera_names.get(channel),
                      **await stream_info(slot_socket(slot))})
    view = fullscreen.describe()
    if fullscreen.mode == "spotlight":
        view["stream_info"] = await stream_info(cfg.runtime_dir / SPOTLIGHT_SOCK_NAME)
    debug_file = cfg.runtime_dir / "debug"
    return {
        "version": VERSION,
        "view": view,
        "tiles": tiles,
        "debug_overlay": debug_file.read_text().strip() == "1" if debug_file.exists() else env("DEBUG", "0") == "1",
        "system": await stats.snapshot(),
    }


@app.get(f"{v1}/cameras", tags=["Status"], dependencies=auth)
async def cameras():
    names = cfg.camera_names
    result = []
    for channel in sorted(set(cfg.channels) | set(names)):
        slot = cfg.channels.index(channel) if channel in cfg.channels else None
        entry = {"channel": channel, "name": names.get(channel), "in_grid": slot is not None, "slot": slot}
        if slot is not None:
            info = await stream_info(slot_socket(slot))
            entry["grid_stream"] = {k: info.get(k) for k in ("state", "resolution", "codec", "fps")}
        result.append(entry)
    return result


@app.get(f"{v1}/view", tags=["Ansicht"], dependencies=auth)
async def get_view():
    return fullscreen.describe()


@app.post(f"{v1}/view/fullscreen", tags=["Ansicht"], dependencies=auth, status_code=202)
async def start_fullscreen(req: FullscreenRequest):
    duration = cfg.fullscreen_duration if req.duration is None else req.duration
    mode = req.mode or cfg.fullscreen_mode
    stream = req.stream or cfg.fullscreen_stream
    if mode not in ("spotlight", "tile"):
        mode = "spotlight"
    if stream not in ("main", "sub"):
        stream = "main"
    return await fullscreen.start(req.channel, duration, mode, stream)


@app.delete(f"{v1}/view/fullscreen", tags=["Ansicht"], dependencies=auth)
async def stop_fullscreen():
    return await fullscreen.stop()


@app.post(f"{v1}/streams/{{channel}}/reconnect", tags=["Streams"], dependencies=auth, status_code=202)
async def reconnect(channel: int):
    """Verbindet die Kachel dieses Kanals neu (mpv beendet sich, die Schleife im Monitor startet ihn neu)."""
    if channel not in cfg.channels:
        raise HTTPException(404, f"Kanal {channel} ist nicht im Raster ({cfg.channels})")
    slot = cfg.channels.index(channel)
    if not slot_socket(slot).exists():
        raise HTTPException(409, f"Kachel {slot} läuft gerade nicht")
    try:
        await mpv_command(slot_socket(slot), "quit")
    except (OSError, asyncio.TimeoutError) as exc:
        raise HTTPException(409, f"Kachel {slot} läuft gerade nicht ({exc})") from exc
    return {"channel": channel, "slot": slot, "detail": "Stream wird neu verbunden (RETRY_DELAY)"}


@app.post(f"{v1}/display/restart", tags=["Anzeige"], dependencies=auth, status_code=202)
async def restart_display():
    await fullscreen.stop()
    code, _ = await run("pkill", "-u", str(os.getuid()), "-f", "/usr/local/bin/surveillance-monitor")
    if code != 0:
        raise HTTPException(409, "Monitor läuft gerade nicht")
    return {"detail": "Anzeige wird neu gestartet (ca. 10 s)"}


@app.put(f"{v1}/debug", tags=["Anzeige"], dependencies=auth)
async def set_debug(req: DebugRequest):
    value = "yes" if req.enabled else "no"
    (cfg.runtime_dir / "debug").write_text("1" if req.enabled else "0")
    socks = [slot_socket(s) for s in range(len(cfg.channels))] + [cfg.runtime_dir / SPOTLIGHT_SOCK_NAME]
    reached = 0
    for sock in socks:
        if sock.exists():
            try:
                await mpv_command(sock, "script-message", "surveillance-debug", value)
                reached += 1
            except (OSError, asyncio.TimeoutError):
                pass
    return {"enabled": req.enabled, "players_updated": reached}


@app.get(f"{v1}/display", tags=["Anzeige"], dependencies=auth)
async def display():
    try:
        power = await cec.power_status()
        cec_info = {"available": True, "tv_power": power}
    except CecError as exc:
        cec_info = {"available": False, "error": str(exc)}
    return {"hdmi": hdmi_connectors(), "mode": await current_mode(), "cec": cec_info}


@app.post(f"{v1}/display/power", tags=["Anzeige"], dependencies=auth)
async def display_power(req: PowerRequest):
    await cec.power(req.on)
    return {"on": req.on, "detail": "Befehl vom Fernseher bestätigt"}


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s",
                        datefmt="%Y-%m-%d %H:%M:%S")
    if not cfg.api_token:
        log.error("API_TOKEN ist leer – alle geschützten Endpunkte antworten mit 503")
    uvicorn.run(app, host=cfg.api_bind, port=cfg.api_port, log_level="warning", access_log=False)


if __name__ == "__main__":
    main()
