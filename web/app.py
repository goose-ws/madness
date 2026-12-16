#!/usr/bin/env python3
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
import fcntl
import ipaddress
import json
import os
import re
import secrets
import shutil
import ssl
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

from flask import Flask, g, jsonify, redirect, render_template, request, session
from flask.sessions import SecureCookieSessionInterface
import pymysql
import pymysql.cursors
from werkzeug.security import check_password_hash, generate_password_hash

def _normalize_url_base(raw_val):
    s = str(raw_val or "").strip()
    if not s or s == "/":
        return ""
    s = "/" + s.strip("/")
    s = re.sub(r"/+", "/", s)
    if s == "/":
        return ""
    if not re.fullmatch(r"(?:/[A-Za-z0-9._~-]+)+", s):
        raise ValueError(f"Invalid URL_BASE '{raw_val}'. Use path segments like '/madness'.")
    return s


URL_BASE = _normalize_url_base(os.environ.get("URL_BASE", ""))


def _app_url(path="/"):
    p = str(path or "/")
    if not p.startswith("/"):
        p = "/" + p
    if URL_BASE:
        if p == URL_BASE or p.startswith(URL_BASE + "/"):
            return p
        return URL_BASE + p
    return p


class PrefixMiddleware:
    """Mounts Flask under URL_BASE while keeping /health reachable at root."""

    def __init__(self, wsgi_app, prefix):
        self.wsgi_app = wsgi_app
        self.prefix = prefix

    def __call__(self, environ, start_response):
        if not self.prefix:
            return self.wsgi_app(environ, start_response)
        path = environ.get("PATH_INFO") or ""
        if path == "/health":
            return self.wsgi_app(environ, start_response)
        if path == self.prefix or path == "/":
            qs = environ.get("QUERY_STRING") or ""
            loc = self.prefix + "/" + (f"?{qs}" if qs else "")
            start_response("302 Found", [("Location", loc), ("Content-Length", "0")])
            return [b""]
        if path.startswith(self.prefix + "/"):
            environ["SCRIPT_NAME"] = (environ.get("SCRIPT_NAME") or "") + self.prefix
            environ["PATH_INFO"] = path[len(self.prefix):]
            return self.wsgi_app(environ, start_response)
        start_response("404 Not Found", [("Content-Type", "text/plain; charset=utf-8"), ("Content-Length", "9")])
        return [b"Not Found"]


app = Flask(__name__)
app.config["SESSION_COOKIE_HTTPONLY"] = True
app.config["SESSION_COOKIE_SAMESITE"] = "Lax"
app.config["SESSION_COOKIE_SECURE"] = str(os.environ.get("SESSION_COOKIE_SECURE", "0")).strip().lower() in ("1", "true", "yes", "on")
app.config["PERMANENT_SESSION_LIFETIME"] = timedelta(days=30)
app.secret_key = secrets.token_hex(32)
if URL_BASE:
    app.config["SESSION_COOKIE_PATH"] = URL_BASE
    app.wsgi_app = PrefixMiddleware(app.wsgi_app, URL_BASE)


_APP_VERSION_RE = re.compile(
    r'^(?:(?:export|readonly)\s+)?appVersion\s*=\s*(?:"([^"\r\n]+)"|\x27([^\x27\r\n]+)\x27|([^\s#\x27"\r\n]+))'
)
_APP_VERSION_CACHE = (None, "")


def _get_app_version():
    global _APP_VERSION_CACHE
    try:
        mtime = os.stat(CONTROLLER_PATH).st_mtime_ns
    except OSError:
        return ""
    cached_mtime, cached_ver = _APP_VERSION_CACHE
    if cached_mtime == mtime:
        return cached_ver
    ver = ""
    try:
        with open(CONTROLLER_PATH, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                m = _APP_VERSION_RE.match(line.lstrip())
                if m:
                    raw = next((g for g in m.groups() if g is not None), "").strip()
                    ver = raw[1:] if len(raw) > 1 and raw[0] in ("v", "V") and raw[1].isdigit() else raw
                    break
    except OSError:
        return ""
    _APP_VERSION_CACHE = (mtime, ver)
    return ver


@app.context_processor
def inject_url_base():
    return {"url_base": URL_BASE, "app_version": _get_app_version()}

CONFIG_DIR = os.environ.get("CONFIG_DIR", "/config")
VIDEO_DIR = os.environ.get("VIDEO_DIR", "/media/video")
AUDIO_DIR = os.environ.get("AUDIO_DIR", "/media/audio")
DEFAULT_COOKIE_FILE = os.environ.get("COOKIE_FILE", os.path.join(CONFIG_DIR, "cookie.txt"))
DB_CONFIG_PATH = os.path.join(CONFIG_DIR, "db.json")
CONTROLLER_PATH = "/madness/controller.bash"
INIT_DB_PATH = "/madness/init_db.bash"

DB_NAME_RE = re.compile(r"^[A-Za-z0-9_]+$")
YT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{11}$")
FILE_ID_TAG_RE = re.compile(r"\[_?([A-Za-z0-9_-]{11})\](?:\.[A-Za-z0-9]{2,4})?$")
AUDIO_LANG_TOKEN_RE = re.compile(r"^[a-z]{2,3}(?:-[a-z0-9]{2,4})?$")
SUB_LANG_TOKEN_RE = re.compile(r"^[a-z]{2,3}(?:[-_][a-z0-9]{2,4})?(?:\.\*)?$")
SB_FLAG_TOKEN_RE = re.compile(r"^-?[a-z_]+$")
NETSCAPE_HEADER_RE = re.compile(r"^# (Netscape )?HTTP Cookie File")
VIDEO_EXTS = {".mp4", ".mkv", ".webm", ".mov", ".m4v", ".avi", ".ts"}
AUDIO_EXTS = {".opus", ".mp3", ".m4a", ".flac", ".ogg", ".aac", ".wav", ".wma"}
AUTH_COOKIE_NAMES = {
    "SID", "HSID", "SSID", "APISID", "SAPISID",
    "__Secure-1PSID", "__Secure-3PSID", "LOGIN_INFO",
}
READONLY_SETTINGS = {
    "cookie_status", "cookie_expiry_warn_last", "pruner_rules_hash",
    "maintenance_last_run", "maintenance_auto_lock",
    "setup_completed", "auth_enabled", "auth_username",
    "auth_password_hash", "auth_secret_key",
}
INTERNAL_SETTINGS = {
    "cookie_expiry_warn_last", "pruner_rules_hash",
    "maintenance_auto_lock", "setup_completed", "auth_enabled",
    "auth_username", "auth_password_hash", "auth_secret_key",
}
VALID_VIDEO_STATUSES = {
    "queued", "downloaded", "failed", "skipped", "filtered", "pruned",
    "ignore", "waiting", "processing", "sb_wait", "import", "import_failed",
}
VALID_AUDIO_STATUSES = {
    "none", "queued", "downloaded", "failed", "skipped", "sb_wait",
    "import", "import_failed",
}
BOOL_SETTINGS = {
    "telegram_error_enabled", "maintenance_mode",
    "maintenance_verify_fix", "maintenance_update_metadata",
    "default_subtitle_auto_fallback",
}
INT_SETTINGS = {
    "schedule_interval", "cron_sleep", "ytdlp_update_interval",
    "log_retention_days", "job_retention_days",
    "throttle_min", "throttle_max", "plex_port",
    "maintenance_interval", "maintenance_window_hour",
}
PAUSED_DURING_MAINTENANCE = {"full_run", "index_source", "download_video", "download_audio"}

DEFAULT_SETTINGS = [
    ("setup_completed", "0", "Whether the initial Web UI setup wizard has been completed (0 or 1)"),
    ("auth_enabled", "0", "Require username and password login for the Web UI and API (0 or 1)"),
    ("auth_username", None, "Admin username for Web UI authentication"),
    ("auth_password_hash", None, "Hashed admin password for Web UI authentication"),
    ("auth_secret_key", None, "Secret key used to sign Web UI session cookies"),
    ("cookie_file", "/config/cookie.txt", "Path inside the container to the Netscape-format cookies file"),
    ("output_verbosity", "3", "Log verbosity level (0=Quiet, 1=Error, 2=Warn, 3=Info, 4=Verbose, 5=Debug)"),
    ("schedule_interval", "900", "Seconds between automated pipeline runs (900 = 15m; 0 = disable)"),
    ("cron_sleep", "900", "Maximum random sleep jitter before scheduled runs in seconds (0 = disable)"),
    ("ytdlp_update_interval", "14400", "Seconds between automatic yt-dlp updates (14400 = 4h; 0 = disable)"),
    ("log_retention_days", "14", "Days to keep granular job_logs entries (0 = keep forever)"),
    ("job_retention_days", "90", "Days to keep finished job history rows (0 = keep forever)"),
    ("throttle_min", "30", "Minimum random pause (seconds) between yt-dlp requests (0 with max=0 disables)"),
    ("throttle_max", "120", "Maximum random pause (seconds) between yt-dlp requests"),
    ("default_video_audio_langs", "original", "Default video audio tracks to embed in MKV (original, all, or space-separated lang codes e.g. en fr)"),
    ("default_subtitle_languages", "all", "Default subtitles to embed in MKV (none, all, or space-separated lang codes e.g. en es)"),
    ("default_subtitle_auto_fallback", "0", "Fallback to auto-generated captions for specific requested subtitle languages when manual subs are missing (0=Off, 1=On)"),
    ("maintenance_mode", "0", "Manual maintenance pause toggle (1 = pause indexing and downloading)"),
    ("maintenance_interval", "604800", "Seconds between scheduled maintenance runs (604800 = 7d; 0 = disable)"),
    ("maintenance_window_hour", "3", "Preferred local hour (0-23) to run scheduled maintenance (blank = any hour)"),
    ("maintenance_verify_fix", "1", "Run verifier with --fix during maintenance (1 = auto-fix, 0 = report only)"),
    ("maintenance_update_metadata", "1", "Refresh upstream metadata and artwork during maintenance (1 = yes, 0 = no)"),
    ("maintenance_last_run", None, "Unix epoch timestamp of the last completed maintenance run"),
    ("plex_scheme", "https", "HTTP protocol used to connect to Plex Media Server (http or https)"),
    ("plex_host", "plex", "Hostname or IP address of Plex Media Server"),
    ("plex_port", "32400", "Port of Plex Media Server (default: 32400)"),
    ("plex_token", None, "Plex X-Plex-Token authentication string"),
    ("plex_machine_id", None, "Plex server Machine Identifier (auto-populated on connection test)"),
    ("plex_video_library_id", None, "Plex TV Show library section ID for archived videos"),
    ("plex_audio_library_id", None, "Plex Music library section ID for archived audio albums"),
    ("discord_webhook_video", None, "Discord Webhook URL for completed video download alerts"),
    ("discord_webhook_audio", None, "Discord Webhook URL for completed audio download alerts"),
    ("telegram_bot_id", None, "Telegram Bot API token from @BotFather"),
    ("telegram_channel_video", None, "Telegram Chat ID (and optional &message_thread_id=N) for video alerts"),
    ("telegram_channel_audio", None, "Telegram Chat ID (and optional &message_thread_id=N) for audio alerts"),
    ("telegram_error_enabled", "0", "Send job and cookie error alerts to Telegram (0=Off, 1=On)"),
    ("telegram_error_channel", None, "Telegram Chat ID for error notifications"),
]

_YTDLP_VER_CACHE = {"mtime": None, "version": "unknown"}
_SCHEMA_LOCK = threading.Lock()
_DB_SCHEMA_READY = False
_LOGIN_ATTEMPTS = {}
_LOGIN_LOCK = threading.Lock()
LOGIN_MAX_ATTEMPTS = 10
LOGIN_WINDOW_SECS = 300


def _normalize_lang_spec(raw_val, kind="audio", empty_default=None):
    """Validate and normalize space/comma-separated audio or subtitle language specs."""
    s = "" if raw_val is None else str(raw_val).strip().lower()
    if not s:
        return empty_default

    raw_tokens = [tok for tok in re.split(r"[\s,]+", s) if tok]
    if not raw_tokens:
        return empty_default

    tokens = []
    seen = set()
    for tok in raw_tokens:
        if tok not in seen:
            seen.add(tok)
            tokens.append(tok)

    if kind == "audio":
        for tok in tokens:
            if tok not in ("original", "all") and not AUDIO_LANG_TOKEN_RE.fullmatch(tok):
                raise ValueError(
                    f"Invalid audio track language token '{tok}'. Use 'original', 'all', or language codes like 'en fr'."
                )
        if "all" in seen:
            return "all"
        return " ".join(tokens)

    if kind == "subs":
        if "none" in seen:
            if len(tokens) > 1:
                raise ValueError("Subtitle languages cannot combine 'none' with other language codes.")
            return "none"
        for tok in tokens:
            if tok != "all" and not SUB_LANG_TOKEN_RE.fullmatch(tok):
                raise ValueError(
                    f"Invalid subtitle language token '{tok}'. Use 'none', 'all', or language codes like 'en es'."
                )
        if "all" in seen:
            return "all"
        return " ".join(tokens)

    raise ValueError(f"Unsupported language spec kind: {kind}")


def _as_bool(val):
    if val is None:
        return False
    if isinstance(val, bool):
        return val
    return str(val).strip().lower() in ("1", "true", "yes", "on")


def _normalize_sb_flags(raw_val, label="SponsorBlock categories"):
    """Validate and normalize comma/space-separated SponsorBlock category flags."""
    s = "" if raw_val is None else str(raw_val).strip().lower()
    if not s:
        return "all"

    tokens = []
    seen = set()
    for tok in re.split(r"[\s,]+", s):
        if not tok:
            continue
        if not SB_FLAG_TOKEN_RE.fullmatch(tok):
            raise ValueError(
                f"Invalid {label} token '{tok}'. Use comma-separated categories like 'all', 'default', or 'sponsor,selfpromo'."
            )
        if tok not in seen:
            seen.add(tok)
            tokens.append(tok)

    if not tokens:
        return "all"
    result = ",".join(tokens)
    if len(result) > 255:
        raise ValueError(f"{label} exceeds maximum length of 255 characters.")
    return result


def read_db_config():
    if not os.path.isfile(DB_CONFIG_PATH):
        return None
    with open(DB_CONFIG_PATH, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    if not isinstance(cfg, dict):
        raise ValueError("db.json must contain a JSON object")
    return cfg


def get_db():
    cfg = read_db_config()
    if not cfg:
        raise FileNotFoundError(f"Database config not found at {DB_CONFIG_PATH}")
    return pymysql.connect(
        host=cfg.get("host", "mariadb"),
        port=int(cfg.get("port", 3306)),
        user=cfg["user"],
        password=cfg["password"],
        database=cfg["database"],
        charset="utf8mb4",
        cursorclass=pymysql.cursors.DictCursor,
        autocommit=True,
        connect_timeout=5,
    )


def ensure_default_settings(cur):
    cur.executemany(
        "INSERT IGNORE INTO settings (setting_key, setting_value, description) VALUES (%s, %s, %s)",
        DEFAULT_SETTINGS,
    )


def ensure_db_schema(cur):
    global _DB_SCHEMA_READY
    if _DB_SCHEMA_READY:
        return
    with _SCHEMA_LOCK:
        if _DB_SCHEMA_READY:
            return
        cur.execute("""
            ALTER TABLE media
                ADD COLUMN IF NOT EXISTS video_resolution VARCHAR(16) NULL AFTER video_error,
                ADD COLUMN IF NOT EXISTS video_dimensions VARCHAR(32) NULL AFTER video_resolution,
                ADD COLUMN IF NOT EXISTS video_ext VARCHAR(16) NULL AFTER video_dimensions,
                ADD COLUMN IF NOT EXISTS audio_format VARCHAR(16) NULL AFTER audio_error,
                MODIFY COLUMN media_type ENUM(
                    'video','short','waslive','live','members_only','hidden_broadcast',
                    'normal_private','short_private','video_age_gated','short_age_gated'
                ) NOT NULL DEFAULT 'video'
        """)
        cur.execute("""
            ALTER TABLE sources
                ADD COLUMN IF NOT EXISTS video_audio_langs VARCHAR(255) NULL AFTER video_resolution,
                ADD COLUMN IF NOT EXISTS subtitle_auto_fallback TINYINT(1) NULL AFTER subtitle_languages
        """)
        cur.execute("""
            ALTER TABLE jobs
                MODIFY COLUMN task_type ENUM(
                    'full_run','index_source','download_video','download_audio',
                    'sync_plex','prune_media','update_metadata','verify_media',
                    'import_media','maintenance'
                ) NOT NULL
        """)
        cur.execute("ALTER TABLE job_logs ADD INDEX IF NOT EXISTS idx_log_created (created_at)")
        _DB_SCHEMA_READY = True


def _ensure_auth_secret_key(cur, current_key=None):
    if current_key and str(current_key).strip():
        return str(current_key).strip()
    candidate = secrets.token_hex(32)
    cur.execute(
        """
        INSERT INTO settings (setting_key, setting_value, description)
        VALUES ('auth_secret_key', %s, 'Secret key used to sign Web UI session cookies')
        ON DUPLICATE KEY UPDATE
            setting_value = COALESCE(NULLIF(setting_value, ''), VALUES(setting_value))
        """,
        (candidate,),
    )
    cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'auth_secret_key' LIMIT 1")
    row = cur.fetchone()
    return (row["setting_value"] or candidate).strip() if row else candidate


def get_runtime_state(force=False):
    if not force and hasattr(g, "_runtime_state"):
        return g._runtime_state

    state = {
        "db_exists": os.path.isfile(DB_CONFIG_PATH),
        "db_ready": False,
        "db_error": None,
        "setup_completed": False,
        "auth_enabled": False,
        "auth_username": None,
        "auth_has_password": False,
        "secret_key": None,
    }

    if state["db_exists"]:
        conn = None
        try:
            conn = get_db()
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT setting_key, setting_value
                    FROM settings
                    WHERE setting_key IN (
                        'setup_completed', 'auth_enabled', 'auth_username',
                        'auth_password_hash', 'auth_secret_key'
                    )
                """)
                rows = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
                secret_key = _ensure_auth_secret_key(cur, rows.get("auth_secret_key"))
                state["db_ready"] = True
                state["setup_completed"] = str(rows.get("setup_completed") or "0") == "1"
                state["auth_enabled"] = str(rows.get("auth_enabled") or "0") == "1"
                state["auth_username"] = (rows.get("auth_username") or "").strip() or None
                state["auth_has_password"] = bool((rows.get("auth_password_hash") or "").strip())
                state["secret_key"] = secret_key
        except Exception as err:
            state["db_error"] = str(err)
        finally:
            if conn:
                try:
                    conn.close()
                except Exception:
                    pass

    g._runtime_state = state
    return state


def clear_runtime_state_cache():
    if hasattr(g, "_runtime_state"):
        delattr(g, "_runtime_state")


class DynamicSecretSessionInterface(SecureCookieSessionInterface):
    def get_signing_serializer(self, flask_app):
        if request.path.startswith("/static/"):
            return None
        state = get_runtime_state()
        if state.get("secret_key"):
            flask_app.secret_key = state["secret_key"]
        return super().get_signing_serializer(flask_app)


app.session_interface = DynamicSecretSessionInterface()


def _is_safe_next_url(url_val):
    if not url_val or not isinstance(url_val, str):
        return False
    return url_val.startswith("/") and not url_val.startswith("//") and "\\" not in url_val


def _safe_next_url(url_val):
    if not _is_safe_next_url(url_val):
        return _app_url("/")
    if URL_BASE:
        if url_val == "/":
            return _app_url("/")
        if url_val == URL_BASE or url_val.startswith(URL_BASE + "/"):
            return url_val
        if url_val.startswith(URL_BASE + "?"):
            return URL_BASE + "/" + url_val[len(URL_BASE):]
        return _app_url("/")
    return url_val


LOGIN_ATTEMPTS_PATH = "/tmp/.madness_login_attempts.json"


def _parse_trusted_proxies(raw):
    nets = []
    trust_all = False
    for tok in re.split(r"[\s,]+", str(raw or "").strip()):
        if not tok:
            continue
        if tok == "*":
            trust_all = True
            continue
        try:
            nets.append(ipaddress.ip_network(tok, strict=False))
        except ValueError:
            pass
    return trust_all, nets


_TRUST_ALL_PROXIES, _TRUSTED_PROXY_NETS = _parse_trusted_proxies(os.environ.get("TRUSTED_PROXIES", ""))


def _is_trusted_proxy(addr):
    if _TRUST_ALL_PROXIES:
        return True
    if not _TRUSTED_PROXY_NETS or not addr:
        return False
    try:
        ip_obj = ipaddress.ip_address(addr.strip())
    except ValueError:
        return False
    return any(ip_obj in net for net in _TRUSTED_PROXY_NETS)


def _client_ip():
    remote = (request.remote_addr or "").strip()
    if not remote:
        return "unknown"
    if _is_trusted_proxy(remote):
        raw_xff = request.headers.get("X-Forwarded-For") or ""
        hops = [h.strip() for h in raw_xff.split(",") if h.strip()]
        for hop in reversed(hops):
            if not _is_trusted_proxy(hop):
                return hop
        if hops:
            return hops[0]
    return remote


def _with_login_attempts(mutator):
    now = time.time()
    with _LOGIN_LOCK:
        fd = -1
        try:
            fd = os.open(LOGIN_ATTEMPTS_PATH, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            with os.fdopen(fd, "r+", encoding="utf-8") as f:
                fd = -1
                raw = f.read().strip()
                try:
                    data = json.loads(raw) if raw else {}
                    if not isinstance(data, dict):
                        data = {}
                except (json.JSONDecodeError, ValueError):
                    data = {}
                cleaned = {}
                for k, vals in data.items():
                    if isinstance(vals, list):
                        recent = [float(ts) for ts in vals if isinstance(ts, (int, float)) and now - float(ts) < LOGIN_WINDOW_SECS]
                        if recent:
                            cleaned[str(k)] = recent
                result, dirty = mutator(cleaned, now)
                if dirty or len(cleaned) != len(data):
                    f.seek(0)
                    f.truncate()
                    json.dump(cleaned, f)
                    f.flush()
                return result
        except OSError:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
            for k in list(_LOGIN_ATTEMPTS.keys()):
                recent = [ts for ts in _LOGIN_ATTEMPTS[k] if now - ts < LOGIN_WINDOW_SECS]
                if recent:
                    _LOGIN_ATTEMPTS[k] = recent
                else:
                    _LOGIN_ATTEMPTS.pop(k, None)
            result, _ = mutator(_LOGIN_ATTEMPTS, now)
            return result


def _is_login_rate_limited(ip):
    return _with_login_attempts(lambda d, _now: (len(d.get(ip, [])) >= LOGIN_MAX_ATTEMPTS, False))


def _record_login_failure(ip):
    def _add(d, now):
        d.setdefault(ip, []).append(now)
        return None, True
    _with_login_attempts(_add)


def _clear_login_failures(ip):
    def _clr(d, _now):
        return None, d.pop(ip, None) is not None
    _with_login_attempts(_clr)


def _is_authenticated(state):
    if not state.get("auth_enabled"):
        return True
    return (
        session.get("authenticated") is True
        and bool(state.get("auth_username"))
        and session.get("username") == state.get("auth_username")
    )


@app.before_request
def enforce_setup_and_auth():
    path = request.path or "/"
    if path.startswith("/static/") or path == "/health":
        return None

    state = get_runtime_state()

    # 1. Setup Mode Gate (db.json missing, DB unreachable, or setup_completed != 1)
    if not state["db_ready"] or not state["setup_completed"]:
        setup_allowed = (
            path == "/setup"
            or path.startswith("/api/setup/")
            or path in ("/api/cookie/check", "/api/plex/discover", "/api/notifications/test")
        )
        if setup_allowed:
            return None
        if path.startswith("/api/"):
            return jsonify({
                "ok": False,
                "error": "Initial setup required.",
                "setup_required": True,
            }), 503
        return redirect(_app_url("/setup"))

    # 2. Block setup endpoints once setup is already completed
    if path == "/setup" or path.startswith("/api/setup/"):
        if path.startswith("/api/"):
            return jsonify({"ok": False, "error": "Initial setup is already completed."}), 403
        return redirect(_app_url("/"))

    # 3. Authentication Gate (when auth_enabled = 1)
    if state["auth_enabled"] and not _is_authenticated(state):
        if path in ("/login", "/logout", "/api/auth/login", "/api/auth/logout", "/api/auth/status"):
            return None
        if path.startswith("/api/"):
            return jsonify({
                "ok": False,
                "error": "Authentication required.",
                "auth_required": True,
            }), 401
        raw_next = request.full_path.rstrip("?")
        if _is_safe_next_url(raw_next) and raw_next != "/":
            next_param = _app_url(raw_next)
            return redirect(_app_url("/login") + "?next=" + urllib.parse.quote(next_param, safe="/?=&"))
        return redirect(_app_url("/login"))

    return None


def _format_epoch(raw_val):
    s = "" if raw_val is None else str(raw_val).strip()
    if s.isdigit() and int(s) > 0:
        return int(s), datetime.fromtimestamp(int(s)).strftime("%Y-%m-%d %H:%M:%S")
    return None, None


def get_ytdlp_version(force=False):
    bin_path = "/opt/yt-dlp/yt-dlp" if os.path.exists("/opt/yt-dlp/yt-dlp") else (shutil.which("yt-dlp") or "yt-dlp")
    try:
        mtime = os.path.getmtime(bin_path) if os.path.exists(bin_path) else None
    except OSError:
        mtime = None
    if not force and _YTDLP_VER_CACHE["version"] != "unknown" and _YTDLP_VER_CACHE["mtime"] == mtime:
        return _YTDLP_VER_CACHE["version"]
    try:
        proc = subprocess.run(["yt-dlp", "--version"], capture_output=True, text=True, timeout=10)
        ver = proc.stdout.strip() if proc.returncode == 0 and proc.stdout.strip() else "unknown"
    except Exception:
        ver = "unknown"
    _YTDLP_VER_CACHE["mtime"] = mtime
    _YTDLP_VER_CACHE["version"] = ver
    return ver


def _format_resolution(width, height):
    if width <= 0 or height <= 0:
        return None
    if height > width:
        for tier in (4320, 2160, 1440, 1080, 720, 480, 360, 240, 144):
            if width >= tier:
                return f"{tier}p"
        return f"{width}p"
    tiers = (
        (7680, 4320, "4320p"),
        (3840, 2160, "2160p"),
        (2560, 1440, "1440p"),
        (1920, 1080, "1080p"),
        (1280, 720, "720p"),
        (854, 480, "480p"),
        (640, 360, "360p"),
        (426, 240, "240p"),
        (256, 144, "144p"),
    )
    for min_w, min_h, label in tiers:
        if width >= min_w or height >= min_h:
            return label
    return f"{height}p"


def _probe_video_file(file_path):
    ext = os.path.splitext(file_path)[1].lstrip(".").lower() or None
    try:
        proc = subprocess.run(
            [
                "ffprobe", "-v", "error",
                "-select_streams", "v:0",
                "-show_entries", "stream=width,height",
                "-of", "csv=p=0:s=x",
                file_path,
            ],
            capture_output=True, text=True, timeout=10,
        )
    except Exception:
        return None, None, ext
    if proc.returncode != 0:
        return None, None, ext
    for line in proc.stdout.splitlines():
        parts = line.strip().split("x")
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            w, h = int(parts[0]), int(parts[1])
            return _format_resolution(w, h), f"{w}x{h}", ext
    return None, None, ext


def _scan_video_files_in_dir(dir_path, file_map):
    if not os.path.isdir(dir_path):
        return
    try:
        with os.scandir(dir_path) as it:
            for entry in it:
                if not entry.is_file():
                    continue
                ext = os.path.splitext(entry.name)[1].lower()
                if ext not in VIDEO_EXTS:
                    continue
                match = FILE_ID_TAG_RE.search(entry.name)
                if match and match.group(1) not in file_map:
                    file_map[match.group(1)] = entry.path
    except OSError:
        pass


def _backfill_downloaded_media_info(items, max_vid_probes=25, max_aud_probes=100):
    """Probe disk only for downloaded rows missing video_resolution or audio_format, capped per request."""
    vid_missing = [it for it in items if it.get("video_status") == "downloaded" and not it.get("video_resolution")][:max_vid_probes]
    aud_missing = [it for it in items if it.get("audio_status") == "downloaded" and not it.get("audio_format")][:max_aud_probes]

    vid_updates = []
    aud_updates = []

    if vid_missing:
        chan_dirs_cache = {}
        scanned_dirs = {}
        to_probe = []

        for it in vid_missing:
            cid = it["channel_id"]
            dpath = it.get("dir_path")
            year = it.get("upload_year")
            if cid not in chan_dirs_cache:
                chan_dirs_cache[cid] = _safe_child_dirs(VIDEO_DIR, cid, dpath)

            found_path = None
            for cdir in chan_dirs_cache[cid]:
                season_dir = os.path.join(cdir, f"Season {year}")
                if season_dir not in scanned_dirs:
                    fmap = {}
                    _scan_video_files_in_dir(season_dir, fmap)
                    scanned_dirs[season_dir] = fmap
                found_path = scanned_dirs[season_dir].get(it["file_id"])
                if found_path:
                    break

            if not found_path:
                for cdir in chan_dirs_cache[cid]:
                    all_key = ("__all__", cdir)
                    if all_key not in scanned_dirs:
                        fmap = {}
                        _scan_video_files_in_dir(cdir, fmap)
                        try:
                            with os.scandir(cdir) as sit:
                                for sub in sit:
                                    if sub.is_dir() and not sub.name.startswith("."):
                                        _scan_video_files_in_dir(sub.path, fmap)
                        except OSError:
                            pass
                        scanned_dirs[all_key] = fmap
                    found_path = scanned_dirs[all_key].get(it["file_id"])
                    if found_path:
                        break

            if found_path:
                to_probe.append((it, found_path))

        if to_probe:
            with ThreadPoolExecutor(max_workers=6) as pool:
                futures = [(it, pool.submit(_probe_video_file, fpath)) for it, fpath in to_probe]
                for it, fut in futures:
                    res, dims, ext = fut.result()
                    if res or dims or ext:
                        it["video_resolution"] = res
                        it["video_dimensions"] = dims
                        it["video_ext"] = ext
                        vid_updates.append((res, dims, ext, it["file_id"]))

    if aud_missing:
        aud_map_by_chan = {}
        for it in aud_missing:
            cid = it["channel_id"]
            if cid not in aud_map_by_chan:
                album_map = {}
                for adir in _safe_child_dirs(AUDIO_DIR, cid, it.get("dir_path")):
                    try:
                        with os.scandir(adir) as ait:
                            for entry in ait:
                                if not entry.is_dir() or entry.name.startswith("."):
                                    continue
                                match = FILE_ID_TAG_RE.search(entry.name)
                                if match and match.group(1) not in album_map:
                                    album_map[match.group(1)] = entry.path
                    except OSError:
                        pass
                aud_map_by_chan[cid] = album_map

            alb_dir = aud_map_by_chan[cid].get(it["file_id"])
            if not alb_dir:
                continue
            try:
                with os.scandir(alb_dir) as fit:
                    for fentry in fit:
                        if not fentry.is_file():
                            continue
                        ext = os.path.splitext(fentry.name)[1].lower()
                        if ext in AUDIO_EXTS:
                            fmt = ext.lstrip(".")
                            it["audio_format"] = fmt
                            aud_updates.append((fmt, it["file_id"]))
                            break
            except OSError:
                pass

    return vid_updates, aud_updates


def inspect_cookie_file(cookie_path, live_check=False, db_status=None):
    path = str(cookie_path or "").strip() or DEFAULT_COOKIE_FILE
    info = {
        "path": path,
        "exists": False,
        "readable": False,
        "status": "missing",
        "live_checked": bool(live_check),
        "file_size": None,
        "modified_at": None,
        "auth_count": 0,
        "expired_count": 0,
        "earliest_expiry": None,
        "earliest_expiry_at": None,
        "days_left": None,
        "message": f"No cookie file found at {path} — running in public-only mode.",
    }

    if not os.path.isfile(path):
        return info

    info["exists"] = True
    try:
        st = os.stat(path)
        info["file_size"] = st.st_size
        info["modified_at"] = datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
    except OSError as err:
        info["status"] = "unreadable"
        info["message"] = f"Cannot read cookie file: {err.strerror or err}"
        return info

    info["readable"] = True
    if not lines or not any(NETSCAPE_HEADER_RE.match(ln) for ln in lines[:5]):
        info["status"] = "invalid_format"
        info["message"] = "File is empty or not in valid Netscape HTTP Cookie File format."
        return info

    now_epoch = int(datetime.now().timestamp())
    auth_count = 0
    expired_count = 0
    earliest_valid = None
    earliest_expired = None

    for raw in lines:
        line = raw.rstrip("\r\n")
        if line.startswith("#HttpOnly_"):
            line = line[len("#HttpOnly_"):]
        elif not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 7:
            continue
        domain, _, _, _, expiry_s, name, _ = parts[:7]
        if ("youtube.com" in domain or "google.com" in domain) and name in AUTH_COOKIE_NAMES:
            auth_count += 1
            if expiry_s.isdigit():
                exp = int(expiry_s)
                if exp > 0:
                    if exp <= now_epoch:
                        expired_count += 1
                        if earliest_expired is None or exp < earliest_expired:
                            earliest_expired = exp
                    else:
                        if earliest_valid is None or exp < earliest_valid:
                            earliest_valid = exp

    info["auth_count"] = auth_count
    info["expired_count"] = expired_count

    chosen_exp = earliest_expired if expired_count > 0 else earliest_valid
    if chosen_exp is not None:
        info["earliest_expiry"] = chosen_exp
        info["earliest_expiry_at"] = datetime.fromtimestamp(chosen_exp).strftime("%Y-%m-%d %H:%M:%S")
        info["days_left"] = (chosen_exp - now_epoch) // 86400

    if auth_count == 0:
        info["status"] = "unauthenticated"
        info["message"] = "No required authentication cookies found (SID / __Secure-1PSID missing)."
        return info

    if expired_count > 0:
        info["status"] = "expired"
        info["message"] = f"{expired_count} of {auth_count} auth cookie(s) have expired."
        return info

    if live_check:
        try:
            proc = subprocess.run(
                [
                    "curl", "-sL", "-m", "15", "-b", path,
                    "-A", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                    "https://www.youtube.com/feed/playlists",
                ],
                capture_output=True, text=True, timeout=20,
            )
        except subprocess.TimeoutExpired:
            info["status"] = "unknown"
            info["message"] = "Timed out contacting upstream service for live session verification."
            return info
        except OSError as err:
            info["status"] = "unknown"
            info["message"] = f"Live check failed to run curl: {err}"
            return info

        if '"LOGGED_IN":true' not in proc.stdout:
            info["status"] = "revoked"
            info["message"] = "Upstream service rejected the session (LOGGED_IN:false) — re-export cookies."
            return info

        info["status"] = "valid"
        exp_note = f" (earliest token expires in {info['days_left']}d)" if info["days_left"] is not None else ""
        info["message"] = f"Live check passed — authenticated session active{exp_note}."
        return info

    if db_status == "revoked":
        info["status"] = "revoked"
        info["message"] = "Last live check was rejected upstream (revoked). Click Verify Cookie to re-test."
        return info

    info["status"] = "valid"
    if info["days_left"] is not None:
        if info["days_left"] <= 7:
            info["message"] = f"Valid format, expiring soon ({info['days_left']}d left)."
        else:
            info["message"] = f"Authenticated tokens present (earliest expires in {info['days_left']}d)."
    else:
        info["message"] = "Authenticated tokens present (session cookies without fixed expiry)."
    return info


def _safe_child_dirs(root_dir, channel_id, dir_path):
    if not os.path.isdir(root_dir):
        return []
    root_real = os.path.realpath(root_dir)
    candidates = []
    if dir_path:
        candidates.append(os.path.join(root_dir, dir_path))
    suffix = f"[{channel_id}]"
    try:
        with os.scandir(root_dir) as it:
            for entry in it:
                if entry.is_dir() and entry.name.endswith(suffix):
                    candidates.append(entry.path)
    except OSError:
        pass
    found, seen = [], set()
    for c in candidates:
        if not os.path.isdir(c):
            continue
        real = os.path.realpath(c)
        if real.startswith(root_real + os.sep) and real not in seen:
            seen.add(real)
            found.append(real)
    return found


def _delete_media_files_on_disk(file_id, channel_id, dir_path, delete_video, delete_audio):
    if not YT_ID_RE.fullmatch(file_id or ""):
        raise ValueError("Invalid media file_id")
    tags = (f"[{file_id}]", f"[_{file_id}]")
    removed_vid = 0
    removed_aud = 0

    if delete_video:
        for cdir in _safe_child_dirs(VIDEO_DIR, channel_id, dir_path):
            for cur_root, dirs, files in os.walk(cdir):
                rel = os.path.relpath(cur_root, cdir)
                depth = 0 if rel == "." else rel.count(os.sep) + 1
                if depth >= 2:
                    dirs[:] = []
                else:
                    dirs[:] = [d for d in dirs if not d.startswith(".")]
                for fname in files:
                    if any(t in fname for t in tags):
                        os.remove(os.path.join(cur_root, fname))
                        removed_vid += 1

    if delete_audio:
        for adir in _safe_child_dirs(AUDIO_DIR, channel_id, dir_path):
            with os.scandir(adir) as it:
                for entry in it:
                    if entry.is_dir() and not entry.name.startswith(".") and any(t in entry.name for t in tags):
                        shutil.rmtree(entry.path)
                        removed_aud += 1

    return removed_vid, removed_aud


def _plex_get(url, token, timeout=12):
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "X-Plex-Token": token,
            "X-Plex-Client-Identifier": "madness-webui",
            "X-Plex-Product": "M.A.D.N.E.S.S.",
        },
        method="GET",
    )
    ctx = ssl._create_unverified_context() if url.startswith("https://") else None
    with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
        body = resp.read().decode("utf-8", errors="replace")
        ctype = (resp.headers.get("Content-Type") or "").lower()
    if "json" in ctype or body.lstrip().startswith("{"):
        return "json", json.loads(body)
    return "xml", ET.fromstring(body)


def _get_maintenance_state(cur, settings_map):
    cur.execute("SELECT status, COUNT(*) AS cnt FROM jobs WHERE task_type = 'maintenance' AND status IN ('running', 'pending') GROUP BY status")
    m_jobs = {r["status"]: r["cnt"] for r in cur.fetchall()}
    last_epoch, last_str = _format_epoch(settings_map.get("maintenance_last_run"))
    raw_interval = settings_map.get("maintenance_interval")
    interval_val = int(raw_interval) if raw_interval is not None and str(raw_interval).isdigit() else 604800
    return {
        "maintenance_mode": str(settings_map.get("maintenance_mode") or "0") == "1",
        "maintenance_auto_lock": str(settings_map.get("maintenance_auto_lock") or "0") == "1",
        "maintenance_running": m_jobs.get("running", 0) > 0,
        "maintenance_pending": m_jobs.get("pending", 0) > 0,
        "maintenance_interval": interval_val,
        "maintenance_window_hour": settings_map.get("maintenance_window_hour"),
        "maintenance_last_run": last_epoch,
        "maintenance_last_run_at": last_str,
    }


def _get_log_stats(cur):
    cur.execute("SELECT COUNT(*) AS cnt FROM job_logs")
    logs_cnt = cur.fetchone()["cnt"]
    cur.execute("SELECT COUNT(*) AS cnt FROM jobs")
    jobs_cnt = cur.fetchone()["cnt"]
    sizes = {}
    try:
        cur.execute("""
            SELECT table_name,
                   ROUND((data_length + index_length) / 1048576, 2) AS size_mb
            FROM information_schema.TABLES
            WHERE table_schema = DATABASE()
              AND table_name IN ('job_logs', 'jobs')
        """)
        for row in cur.fetchall():
            tname = row.get("table_name") or row.get("TABLE_NAME")
            smb = row.get("size_mb")
            if tname:
                sizes[tname] = float(smb) if smb is not None else 0.0
    except Exception:
        pass
    return {
        "job_logs_count": int(logs_cnt or 0),
        "jobs_count": int(jobs_cnt or 0),
        "job_logs_mb": sizes.get("job_logs", 0.0),
        "jobs_mb": sizes.get("jobs", 0.0),
    }


def _apply_settings_updates(cur, updates):
    """Validate and apply non-auth global settings. Returns (cookie_info, maint_state, log_stats) or raises ValueError."""
    cur.execute("SELECT setting_key, setting_value FROM settings")
    existing = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}

    cleaned = {}
    for k, v in (updates or {}).items():
        if k in READONLY_SETTINGS or not isinstance(k, str) or len(k) > 64:
            continue
        if k in BOOL_SETTINGS:
            val = "1" if str(v).strip().lower() in ("1", "true", "yes", "on") else "0"
        elif k == "output_verbosity":
            s = str(v if v is not None else "3").strip()
            if s not in {"0", "1", "2", "3", "4", "5"}:
                raise ValueError("output_verbosity must be between 0 and 5")
            val = s
        elif k == "plex_scheme":
            s = str(v or "https").strip().lower()
            if s not in ("http", "https"):
                raise ValueError("plex_scheme must be http or https")
            val = s
        elif k == "default_video_audio_langs":
            val = _normalize_lang_spec(v, kind="audio", empty_default="original")
        elif k == "default_subtitle_languages":
            val = _normalize_lang_spec(v, kind="subs", empty_default="none")
        elif k in INT_SETTINGS:
            s = "" if v is None else str(v).strip()
            if s == "":
                val = None
            elif not s.isdigit():
                raise ValueError(f"{k} must be a non-negative integer")
            else:
                if k == "plex_port" and not (1 <= int(s) <= 65535):
                    raise ValueError("plex_port must be between 1 and 65535")
                if k == "maintenance_window_hour" and not (0 <= int(s) <= 23):
                    raise ValueError("maintenance_window_hour must be between 0 and 23 (or blank for any hour)")
                val = s
        elif k == "cookie_file":
            s = "" if v is None else str(v).strip()
            val = s or DEFAULT_COOKIE_FILE
        else:
            val = None if (v is None or str(v).strip() == "") else str(v).strip()
        cleaned[k] = val

    tmin = cleaned.get("throttle_min", existing.get("throttle_min"))
    tmax = cleaned.get("throttle_max", existing.get("throttle_max"))
    if tmin is not None and tmax is not None and str(tmin).isdigit() and str(tmax).isdigit():
        if int(tmin) > int(tmax):
            raise ValueError("throttle_min cannot be greater than throttle_max")

    for k, val in cleaned.items():
        cur.execute(
            """
            INSERT INTO settings (setting_key, setting_value)
            VALUES (%s, %s)
            ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
            """,
            (k, val),
        )

    if "maintenance_mode" in cleaned and cleaned["maintenance_mode"] != existing.get("maintenance_mode"):
        cur.execute("DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock'")

    new_cookie_path = cleaned.get("cookie_file", existing.get("cookie_file")) or DEFAULT_COOKIE_FILE
    old_cookie_path = existing.get("cookie_file") or DEFAULT_COOKIE_FILE
    db_cstat = None if new_cookie_path != old_cookie_path else existing.get("cookie_status")
    cookie_info = inspect_cookie_file(new_cookie_path, live_check=False, db_status=db_cstat)
    if new_cookie_path != old_cookie_path or cookie_info["status"] != existing.get("cookie_status"):
        cur.execute(
            """
            INSERT INTO settings (setting_key, setting_value, description)
            VALUES ('cookie_status', %s, 'Read-only health status of the configured cookie file')
            ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
            """,
            (cookie_info["status"],),
        )

    cur.execute("SELECT setting_key, setting_value FROM settings WHERE setting_key LIKE 'maintenance_%'")
    m_map = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
    maint_state = _get_maintenance_state(cur, m_map)
    log_stats = _get_log_stats(cur)
    return cookie_info, maint_state, log_stats


def _test_db_params(host, port, database, user, password):
    if not host:
        raise ValueError("Database host is required.")
    if not str(port).isdigit() or not (1 <= int(port) <= 65535):
        raise ValueError("Database port must be between 1 and 65535.")
    if not database or not DB_NAME_RE.fullmatch(database):
        raise ValueError("Database name must contain only letters, numbers, and underscores.")
    if not user:
        raise ValueError("Database user is required.")
    if not password:
        raise ValueError("Database password is required.")

    port_int = int(port)
    database_exists = True
    conn = None
    try:
        try:
            conn = pymysql.connect(
                host=host, port=port_int, user=user, password=password,
                database=database, charset="utf8mb4", connect_timeout=6,
                cursorclass=pymysql.cursors.DictCursor,
            )
        except pymysql.err.OperationalError as err:
            # 1049 = Unknown database; verify server credentials without selecting a DB
            if err.args and err.args[0] == 1049:
                database_exists = False
                conn = pymysql.connect(
                    host=host, port=port_int, user=user, password=password,
                    charset="utf8mb4", connect_timeout=6,
                    cursorclass=pymysql.cursors.DictCursor,
                )
            else:
                raise

        with conn.cursor() as cur:
            cur.execute("SELECT VERSION() AS ver")
            row = cur.fetchone()
            ver = row["ver"] if row else "MariaDB"
        return {"server_version": ver, "database_exists": database_exists}
    finally:
        if conn:
            try:
                conn.close()
            except Exception:
                pass


def _build_setup_state_payload():
    state = get_runtime_state(force=True)
    db_cfg = None
    try:
        db_cfg = read_db_config()
    except Exception:
        db_cfg = None

    safe_db_cfg = {
        "host": (db_cfg or {}).get("host") or "mariadb",
        "port": str((db_cfg or {}).get("port") or 3306),
        "database": (db_cfg or {}).get("database") or "madness",
        "user": (db_cfg or {}).get("user") or "madness",
        "has_password": bool((db_cfg or {}).get("password")),
    }

    values = {}
    cookie_info = inspect_cookie_file(DEFAULT_COOKIE_FILE, live_check=False)
    auth_info = {
        "enabled": False,
        "username": "",
        "has_password": False,
    }
    is_upgrade = False

    if state["db_ready"]:
        conn = get_db()
        try:
            with conn.cursor() as cur:
                ensure_db_schema(cur)
                ensure_default_settings(cur)
                cur.execute("SELECT setting_key, setting_value FROM settings")
                raw_vals = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}

                for k, v in raw_vals.items():
                    if k not in INTERNAL_SETTINGS:
                        values[k] = v

                auth_info = {
                    "enabled": str(raw_vals.get("auth_enabled") or "0") == "1",
                    "username": (raw_vals.get("auth_username") or "").strip(),
                    "has_password": bool((raw_vals.get("auth_password_hash") or "").strip()),
                }
                cookie_info = inspect_cookie_file(
                    raw_vals.get("cookie_file"),
                    live_check=False,
                    db_status=raw_vals.get("cookie_status"),
                )
                cur.execute("SELECT COUNT(*) AS cnt FROM sources")
                src_cnt = cur.fetchone()["cnt"]
                cur.execute("SELECT COUNT(*) AS cnt FROM media")
                med_cnt = cur.fetchone()["cnt"]
                is_upgrade = bool(src_cnt or med_cnt or raw_vals.get("plex_token"))
        finally:
            conn.close()

    return {
        "ok": True,
        "db_exists": state["db_exists"],
        "db_ready": state["db_ready"],
        "db_error": state["db_error"],
        "db_config": safe_db_cfg,
        "is_upgrade": is_upgrade,
        "auth": auth_info,
        "values": values,
        "cookie_info": cookie_info,
    }


@app.route("/health", methods=["GET"])
def health():
    state = get_runtime_state()
    return jsonify({
        "ok": True,
        "db_ready": state["db_ready"],
        "setup_completed": state["setup_completed"],
    })


@app.route("/setup", methods=["GET"])
def setup_page():
    return render_template("setup.html")


@app.route("/api/setup/state", methods=["GET"])
def api_setup_state():
    return jsonify(_build_setup_state_payload())


@app.route("/api/setup/db/test", methods=["POST"])
def api_setup_db_test():
    data = request.json or {}
    use_existing = bool(data.get("use_existing"))
    if use_existing:
        try:
            cfg = read_db_config()
            if not cfg:
                return jsonify({"ok": False, "error": "No existing /config/db.json found."}), 400
            host = str(cfg.get("host") or "").strip()
            port = str(cfg.get("port") or 3306).strip()
            database = str(cfg.get("database") or "").strip()
            user = str(cfg.get("user") or "").strip()
            password = str(cfg.get("password") or "")
        except Exception as err:
            return jsonify({"ok": False, "error": f"Failed to read db.json: {err}"}), 400
    else:
        host = str(data.get("host") or "").strip()
        port = str(data.get("port") or 3306).strip()
        database = str(data.get("database") or "").strip()
        user = str(data.get("user") or "").strip()
        password = str(data.get("password") or "")
        if not password and data.get("keep_existing_password"):
            try:
                cfg = read_db_config() or {}
                password = str(cfg.get("password") or "")
            except Exception:
                password = ""

    try:
        res = _test_db_params(host, port, database, user, password)
        note = (
            f"Connected to {res['server_version']} (database '{database}' found)."
            if res["database_exists"]
            else f"Connected to {res['server_version']} (database '{database}' will be created during initialization)."
        )
        return jsonify({"ok": True, "message": note, **res})
    except ValueError as err:
        return jsonify({"ok": False, "error": str(err)}), 400
    except Exception as err:
        return jsonify({"ok": False, "error": f"Database connection failed: {err}"}), 400


@app.route("/api/setup/db/save", methods=["POST"])
def api_setup_db_save():
    global _DB_SCHEMA_READY
    data = request.json or {}
    use_existing = bool(data.get("use_existing"))

    if use_existing:
        try:
            cfg = read_db_config()
            if not cfg:
                return jsonify({"ok": False, "error": "No existing /config/db.json found."}), 400
            host = str(cfg.get("host") or "").strip()
            port = str(cfg.get("port") or 3306).strip()
            database = str(cfg.get("database") or "").strip()
            user = str(cfg.get("user") or "").strip()
            password = str(cfg.get("password") or "")
        except Exception as err:
            return jsonify({"ok": False, "error": f"Failed to read db.json: {err}"}), 400
    else:
        host = str(data.get("host") or "").strip()
        port = str(data.get("port") or 3306).strip()
        database = str(data.get("database") or "").strip()
        user = str(data.get("user") or "").strip()
        password = str(data.get("password") or "")
        if not password and data.get("keep_existing_password"):
            try:
                cfg = read_db_config() or {}
                password = str(cfg.get("password") or "")
            except Exception:
                password = ""

    try:
        _test_db_params(host, port, database, user, password)
    except ValueError as err:
        return jsonify({"ok": False, "error": str(err)}), 400
    except Exception as err:
        return jsonify({"ok": False, "error": f"Database connection failed: {err}"}), 400

    if not use_existing:
        os.makedirs(CONFIG_DIR, exist_ok=True)
        payload = {
            "host": host,
            "port": int(port),
            "database": database,
            "user": user,
            "password": password,
        }
        tmp_path = os.path.join(CONFIG_DIR, f".db.json.tmp.{os.getpid()}")
        try:
            with open(tmp_path, "w", encoding="utf-8") as f:
                json.dump(payload, f, indent=2)
                f.write("\n")
            os.chmod(tmp_path, 0o600)
            os.replace(tmp_path, DB_CONFIG_PATH)
            os.chmod(DB_CONFIG_PATH, 0o600)
        except OSError as err:
            try:
                if os.path.exists(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass
            return jsonify({"ok": False, "error": f"Failed to write {DB_CONFIG_PATH}: {err}"}), 500

    # Initialize / migrate database schema via init_db.bash
    try:
        proc = subprocess.run(
            ["bash", INIT_DB_PATH],
            capture_output=True, text=True, timeout=60,
        )
    except subprocess.TimeoutExpired:
        return jsonify({"ok": False, "error": "Database initialization timed out (60s)."}), 504
    except OSError as err:
        return jsonify({"ok": False, "error": f"Failed to execute init_db.bash: {err}"}), 500

    if proc.returncode != 0:
        err_text = (proc.stdout + "\n" + proc.stderr).strip() or f"init_db.bash exited with code {proc.returncode}"
        return jsonify({"ok": False, "error": err_text}), 500

    _DB_SCHEMA_READY = False
    clear_runtime_state_cache()
    state_payload = _build_setup_state_payload()
    if not state_payload["db_ready"]:
        return jsonify({
            "ok": False,
            "error": state_payload.get("db_error") or "Database saved, but verification failed.",
        }), 500

    return jsonify(state_payload)


@app.route("/api/setup/complete", methods=["POST"])
def api_setup_complete():
    state = get_runtime_state(force=True)
    if not state["db_ready"]:
        return jsonify({"ok": False, "error": "Please connect and initialize the database first."}), 400

    data = request.json or {}
    auth_enabled = bool(data.get("auth_enabled"))
    auth_username = str(data.get("auth_username") or "").strip()
    auth_password = str(data.get("auth_password") or "")
    auth_password_confirm = str(data.get("auth_password_confirm") or "")
    settings_payload = data.get("settings") or {}

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            ensure_default_settings(cur)

            cur.execute("""
                SELECT setting_key, setting_value FROM settings
                WHERE setting_key IN ('auth_username', 'auth_password_hash', 'auth_secret_key')
            """)
            cur_auth = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
            secret_key = _ensure_auth_secret_key(cur, cur_auth.get("auth_secret_key"))

            if auth_enabled:
                if not auth_username or len(auth_username) < 2 or len(auth_username) > 64:
                    return jsonify({"ok": False, "error": "Admin username must be between 2 and 64 characters."}), 400
                existing_hash = (cur_auth.get("auth_password_hash") or "").strip()
                if auth_password:
                    if len(auth_password) < 8:
                        return jsonify({"ok": False, "error": "Password must be at least 8 characters."}), 400
                    if auth_password_confirm and auth_password != auth_password_confirm:
                        return jsonify({"ok": False, "error": "Passwords do not match."}), 400
                    pw_hash = generate_password_hash(auth_password)
                elif existing_hash:
                    pw_hash = existing_hash
                else:
                    return jsonify({"ok": False, "error": "Please enter an admin password (at least 8 characters)."}), 400

                cur.executemany(
                    """
                    INSERT INTO settings (setting_key, setting_value)
                    VALUES (%s, %s)
                    ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                    """,
                    [
                        ("auth_enabled", "1"),
                        ("auth_username", auth_username),
                        ("auth_password_hash", pw_hash),
                    ],
                )
            else:
                cur.execute(
                    """
                    INSERT INTO settings (setting_key, setting_value)
                    VALUES ('auth_enabled', '0')
                    ON DUPLICATE KEY UPDATE setting_value = '0'
                    """
                )

            try:
                _apply_settings_updates(cur, settings_payload)
            except ValueError as err:
                return jsonify({"ok": False, "error": str(err)}), 400

            cur.execute(
                """
                INSERT INTO settings (setting_key, setting_value)
                VALUES ('setup_completed', '1')
                ON DUPLICATE KEY UPDATE setting_value = '1'
                """
            )
    finally:
        conn.close()

    app.secret_key = secret_key
    clear_runtime_state_cache()
    if auth_enabled:
        session.clear()
        session.permanent = True
        session["authenticated"] = True
        session["username"] = auth_username
    else:
        session.clear()

    return jsonify({"ok": True, "auth_enabled": auth_enabled, "redirect": _app_url("/")})


@app.route("/login", methods=["GET"])
def login_page():
    state = get_runtime_state()
    if not state["auth_enabled"] or _is_authenticated(state):
        return redirect(_app_url("/"))
    next_url = _safe_next_url(request.args.get("next"))
    return render_template("login.html", next_url=next_url)


@app.route("/logout", methods=["GET", "POST"])
def logout_page():
    session.clear()
    state = get_runtime_state()
    dest = _app_url("/login" if state["auth_enabled"] else "/")
    if request.method == "POST":
        return jsonify({"ok": True, "redirect": dest})
    return redirect(dest)


@app.route("/api/auth/status", methods=["GET"])
def api_auth_status():
    state = get_runtime_state()
    return jsonify({
        "auth_enabled": state["auth_enabled"],
        "authenticated": _is_authenticated(state),
        "username": state["auth_username"] if _is_authenticated(state) and state["auth_enabled"] else None,
    })


@app.route("/api/auth/login", methods=["POST"])
def api_auth_login():
    state = get_runtime_state()
    if not state["auth_enabled"]:
        return jsonify({"ok": True, "redirect": _app_url("/")})

    ip = _client_ip()
    if _is_login_rate_limited(ip):
        return jsonify({
            "ok": False,
            "error": "Too many failed login attempts. Please wait a few minutes and try again.",
        }), 429

    data = request.json or {}
    username = str(data.get("username") or "").strip()
    password = str(data.get("password") or "")
    remember = bool(data.get("remember", True))
    next_url = _safe_next_url(data.get("next"))

    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT setting_key, setting_value FROM settings
                WHERE setting_key IN ('auth_username', 'auth_password_hash')
            """)
            rows = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
    finally:
        conn.close()

    stored_user = (rows.get("auth_username") or "").strip()
    stored_hash = (rows.get("auth_password_hash") or "").strip()

    if not stored_user or not stored_hash or username != stored_user or not check_password_hash(stored_hash, password):
        _record_login_failure(ip)
        return jsonify({"ok": False, "error": "Invalid username or password."}), 401

    _clear_login_failures(ip)
    session.clear()
    session.permanent = remember
    session["authenticated"] = True
    session["username"] = stored_user
    return jsonify({"ok": True, "username": stored_user, "redirect": next_url})


@app.route("/api/auth/logout", methods=["POST"])
def api_auth_logout():
    session.clear()
    return jsonify({"ok": True, "redirect": _app_url("/login")})


@app.route("/api/auth/update", methods=["POST"])
def api_auth_update():
    data = request.json or {}
    want_enabled = bool(data.get("auth_enabled"))
    new_username = str(data.get("username") or "").strip()
    current_password = str(data.get("current_password") or "")
    new_password = str(data.get("new_password") or "")
    confirm_password = str(data.get("confirm_password") or "")

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_default_settings(cur)
            cur.execute("""
                SELECT setting_key, setting_value FROM settings
                WHERE setting_key IN ('auth_enabled', 'auth_username', 'auth_password_hash', 'auth_secret_key')
            """)
            cur_auth = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
            was_enabled = str(cur_auth.get("auth_enabled") or "0") == "1"
            stored_user = (cur_auth.get("auth_username") or "").strip()
            stored_hash = (cur_auth.get("auth_password_hash") or "").strip()
            secret_key = _ensure_auth_secret_key(cur, cur_auth.get("auth_secret_key"))

            # Verify current password when modifying an active auth configuration
            if was_enabled and stored_hash:
                changing_creds = (
                    (not want_enabled)
                    or bool(new_password)
                    or (new_username and new_username != stored_user)
                )
                if changing_creds:
                    if not current_password or not check_password_hash(stored_hash, current_password):
                        return jsonify({"ok": False, "error": "Current password is required and must be correct."}), 400

            rotated_key = False
            if want_enabled:
                final_user = new_username or stored_user
                if not final_user or len(final_user) < 2 or len(final_user) > 64:
                    return jsonify({"ok": False, "error": "Username must be between 2 and 64 characters."}), 400

                final_hash = stored_hash
                if new_password:
                    if len(new_password) < 8:
                        return jsonify({"ok": False, "error": "New password must be at least 8 characters."}), 400
                    if confirm_password and new_password != confirm_password:
                        return jsonify({"ok": False, "error": "New passwords do not match."}), 400
                    final_hash = generate_password_hash(new_password)
                    secret_key = secrets.token_hex(32)
                    rotated_key = True
                elif not final_hash:
                    return jsonify({"ok": False, "error": "Please set a password (at least 8 characters) to enable authentication."}), 400

                updates = [
                    ("auth_enabled", "1"),
                    ("auth_username", final_user),
                    ("auth_password_hash", final_hash),
                ]
                if rotated_key:
                    updates.append(("auth_secret_key", secret_key))
                cur.executemany(
                    """
                    INSERT INTO settings (setting_key, setting_value)
                    VALUES (%s, %s)
                    ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                    """,
                    updates,
                )
            else:
                cur.execute(
                    """
                    INSERT INTO settings (setting_key, setting_value)
                    VALUES ('auth_enabled', '0')
                    ON DUPLICATE KEY UPDATE setting_value = '0'
                    """
                )
                final_user = stored_user
                final_hash = stored_hash
    finally:
        conn.close()

    app.secret_key = secret_key
    clear_runtime_state_cache()
    if want_enabled:
        session.clear()
        session.permanent = True
        session["authenticated"] = True
        session["username"] = final_user
    else:
        session.clear()

    return jsonify({
        "ok": True,
        "auth_info": {
            "enabled": want_enabled,
            "username": final_user,
            "has_password": bool(final_hash),
        },
        "message": (
            "Authentication updated and other sessions signed out."
            if rotated_key
            else ("Authentication enabled." if want_enabled else "Authentication disabled.")
        ),
    })


@app.route("/")
def index():
    return render_template("index.html")


@app.route("/api/overview", methods=["GET"])
def api_overview():
    state = get_runtime_state()
    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            cur.execute("SELECT video_status, COUNT(*) AS cnt FROM media GROUP BY video_status")
            vid_counts = {r["video_status"]: r["cnt"] for r in cur.fetchall()}

            cur.execute("SELECT audio_status, COUNT(*) AS cnt FROM media GROUP BY audio_status")
            aud_counts = {r["audio_status"]: r["cnt"] for r in cur.fetchall()}

            cur.execute("SELECT COUNT(*) AS cnt FROM channels")
            total_channels = cur.fetchone()["cnt"]

            cur.execute("SELECT COUNT(*) AS total, SUM(enabled) AS active FROM sources")
            src_row = cur.fetchone()

            cur.execute("SELECT setting_key, setting_value FROM settings")
            settings_map = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}

            maint_state = _get_maintenance_state(cur, settings_map)

            cur.execute("""
                SELECT job_id, task_type, COALESCE(target_id, 'ALL') AS target_id,
                       triggered_by, status, pid,
                       CAST(started_at AS CHAR) AS started_at,
                       CAST(finished_at AS CHAR) AS finished_at,
                       CAST(created_at AS CHAR) AS created_at
                FROM jobs
                ORDER BY job_id DESC LIMIT 15
            """)
            recent_jobs = cur.fetchall()

        cookie_info = inspect_cookie_file(
            settings_map.get("cookie_file"),
            live_check=False,
            db_status=settings_map.get("cookie_status"),
        )

        payload = {
            "video_counts": vid_counts,
            "audio_counts": aud_counts,
            "total_channels": total_channels,
            "sources_total": src_row["total"] or 0,
            "sources_active": int(src_row["active"] or 0),
            "cookie_status": cookie_info["status"],
            "cookie_days_left": cookie_info["days_left"],
            "cookie_expires_at": cookie_info["earliest_expiry_at"],
            "plex_host": f"{settings_map.get('plex_scheme', 'http')}://{settings_map.get('plex_host', 'plex')}:{settings_map.get('plex_port', '32400')}",
            "plex_configured": bool(settings_map.get("plex_token")),
            "ytdlp_version": get_ytdlp_version(),
            "auth_enabled": state["auth_enabled"],
            "auth_username": state["auth_username"] if state["auth_enabled"] else None,
            "recent_jobs": recent_jobs,
        }
        payload.update(maint_state)
        return jsonify(payload)
    finally:
        conn.close()


@app.route("/api/maintenance/toggle", methods=["POST"])
def api_maintenance_toggle():
    data = request.json or {}
    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_default_settings(cur)
            if "enabled" in data and data["enabled"] is not None:
                new_state = "1" if str(data["enabled"]).strip().lower() in ("1", "true", "yes", "on") else "0"
            else:
                cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'maintenance_mode' LIMIT 1")
                row = cur.fetchone()
                cur_val = str(row["setting_value"]) if row and row["setting_value"] is not None else "0"
                new_state = "0" if cur_val == "1" else "1"

            cur.execute(
                """
                INSERT INTO settings (setting_key, setting_value)
                VALUES ('maintenance_mode', %s)
                ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                """,
                (new_state,),
            )
            cur.execute("DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock'")

            cur.execute("SELECT setting_key, setting_value FROM settings WHERE setting_key LIKE 'maintenance_%'")
            settings_map = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
            maint_state = _get_maintenance_state(cur, settings_map)

        return jsonify({"ok": True, **maint_state})
    finally:
        conn.close()


@app.route("/api/logs/prune", methods=["POST"])
def api_logs_prune():
    data = request.json or {}
    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            ensure_default_settings(cur)
            cur.execute(
                "SELECT setting_key, setting_value FROM settings WHERE setting_key IN ('log_retention_days', 'job_retention_days')"
            )
            saved = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}

            raw_log_days = data.get("log_retention_days", saved.get("log_retention_days", "14"))
            raw_job_days = data.get("job_retention_days", saved.get("job_retention_days", "90"))
            s_log = "" if raw_log_days is None else str(raw_log_days).strip()
            s_job = "" if raw_job_days is None else str(raw_job_days).strip()

            if not s_log.isdigit() or not s_job.isdigit():
                return jsonify({"ok": False, "error": "Retention days must be non-negative integers."}), 400

            log_days = int(s_log)
            job_days = int(s_job)

            pruned_logs = 0
            pruned_jobs = 0

            if log_days > 0:
                for _ in range(500):
                    cur.execute(
                        """
                        DELETE FROM job_logs
                        WHERE created_at < NOW() - INTERVAL %s DAY
                          AND (job_id IS NULL OR NOT EXISTS (
                              SELECT 1 FROM jobs j
                              WHERE j.job_id = job_logs.job_id
                                AND j.status IN ('pending', 'running')
                          ))
                        LIMIT 5000
                        """,
                        (log_days,),
                    )
                    if cur.rowcount <= 0:
                        break
                    pruned_logs += cur.rowcount

            if job_days > 0:
                for _ in range(500):
                    cur.execute(
                        """
                        DELETE FROM jobs
                        WHERE status IN ('completed', 'failed', 'cancelled')
                          AND COALESCE(finished_at, created_at) < NOW() - INTERVAL %s DAY
                        LIMIT 1000
                        """,
                        (job_days,),
                    )
                    if cur.rowcount <= 0:
                        break
                    pruned_jobs += cur.rowcount

            log_stats = _get_log_stats(cur)

        return jsonify({
            "ok": True,
            "disabled": log_days == 0 and job_days == 0,
            "log_retention_days": log_days,
            "job_retention_days": job_days,
            "pruned_logs": pruned_logs,
            "pruned_jobs": pruned_jobs,
            "log_stats": log_stats,
        })
    finally:
        conn.close()


@app.route("/api/ytdlp/update", methods=["POST"])
def api_ytdlp_update():
    before = get_ytdlp_version(force=True)
    try:
        proc = subprocess.run(
            ["bash", CONTROLLER_PATH, "run", "update-ytdlp"],
            capture_output=True, text=True, timeout=120,
        )
    except subprocess.TimeoutExpired:
        return jsonify({"ok": False, "error": "yt-dlp update timed out (120s)."}), 504
    after = get_ytdlp_version(force=True)
    if proc.returncode != 0:
        err = (proc.stdout + "\n" + proc.stderr).strip() or f"Exit code {proc.returncode}"
        return jsonify({"ok": False, "before": before, "after": after, "error": err}), 500
    return jsonify({
        "ok": True,
        "before": before,
        "after": after,
        "updated": before != after,
        "output": proc.stdout.strip(),
    })


@app.route("/api/sources", methods=["GET"])
def api_sources_list():
    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            cur.execute("""
                SELECT s.*,
                       CAST(s.last_indexed_at AS CHAR) AS last_indexed_str,
                       (SELECT COUNT(*) FROM source_catalog sc WHERE sc.source_id = s.source_id AND sc.is_present = 1) AS catalog_count,
                       (SELECT COUNT(*) FROM media_sources ms JOIN media m ON ms.file_id = m.file_id WHERE ms.source_id = s.source_id AND m.video_status = 'downloaded') AS downloaded_videos,
                       (SELECT COUNT(*) FROM media_sources ms JOIN media m ON ms.file_id = m.file_id WHERE ms.source_id = s.source_id AND m.audio_status = 'downloaded') AS downloaded_audio
                FROM sources s
                ORDER BY s.source_id ASC
            """)
            rows = cur.fetchall()
            for r in rows:
                r.pop("last_indexed_at", None)
                r.pop("created_at", None)
                r.pop("updated_at", None)
        return jsonify({"sources": rows})
    finally:
        conn.close()


@app.route("/api/sources", methods=["POST"])
def api_sources_save():
    data = request.json or {}
    try:
        audio_langs = _normalize_lang_spec(data.get("video_audio_langs"), kind="audio", empty_default=None)
        sub_langs = _normalize_lang_spec(data.get("subtitle_languages"), kind="subs", empty_default=None)
        sb_vid_flags = _normalize_sb_flags(data.get("sb_video_flags"), label="sb_video_flags")
        sb_aud_flags = _normalize_sb_flags(data.get("sb_audio_flags"), label="sb_audio_flags")
    except ValueError as err:
        return jsonify({"ok": False, "error": str(err)}), 400

    raw_sub_auto = data.get("subtitle_auto_fallback")
    sub_auto_flag = None
    if raw_sub_auto is not None and str(raw_sub_auto).strip() != "" and str(raw_sub_auto).strip().lower() != "inherit":
        s_auto = str(raw_sub_auto).strip().lower()
        if s_auto in ("1", "true", "yes", "on"):
            sub_auto_flag = "1"
        elif s_auto in ("0", "false", "no", "off"):
            sub_auto_flag = "0"
        else:
            return jsonify({"ok": False, "error": "Invalid subtitle_auto_fallback value."}), 400

    sb_vid_mode = str(data.get("sb_video_mode") or "disable").strip().lower()
    if sb_vid_mode not in ("disable", "mark", "remove"):
        return jsonify({"ok": False, "error": "Invalid sb_video_mode. Use 'disable', 'mark', or 'remove'."}), 400

    sb_aud_mode = str(data.get("sb_audio_mode") or "disable").strip().lower()
    if sb_aud_mode not in ("disable", "remove"):
        return jsonify({"ok": False, "error": "Invalid sb_audio_mode. Use 'disable' or 'remove'."}), 400

    sb_vid_req = _as_bool(data.get("sb_video_required")) if sb_vid_mode != "disable" else False
    sb_aud_req = _as_bool(data.get("sb_audio_required")) if sb_aud_mode != "disable" else False

    inc_regex = str(data.get("regex_include") or "").strip()
    exc_regex = str(data.get("regex_exclude") or "").strip()
    try:
        if inc_regex:
            re.compile(inc_regex)
    except re.error as err:
        return jsonify({"ok": False, "error": f"Invalid Include Regex: {err}"}), 400
    try:
        if exc_regex:
            re.compile(exc_regex)
    except re.error as err:
        return jsonify({"ok": False, "error": f"Invalid Exclude Regex: {err}"}), 400

    raw_sid = data.get("source_id")
    edit_sid = None
    if raw_sid is not None and str(raw_sid).strip() != "":
        sid_s = str(raw_sid).strip()
        if not sid_s.isdigit() or int(sid_s) <= 0:
            return jsonify({"ok": False, "error": "Invalid source_id."}), 400
        edit_sid = sid_s

    max_v = str(data.get("max_videos") if data.get("max_videos") is not None else "").strip()
    if max_v and not max_v.isdigit():
        return jsonify({"ok": False, "error": "Max Videos must be a non-negative integer (or blank for unlimited)."}), 400

    cmd = ["bash", CONTROLLER_PATH, "source", "add"]
    if edit_sid:
        cmd.extend(["--source-id", edit_sid])
    cmd.extend([
        "--name", str(data.get("name") or "").strip(),
        "--url", str(data.get("source_url") or "").strip(),
        "--res", str(data.get("video_resolution") or "original"),
    ])
    if max_v:
        cmd.extend(["--max-videos", max_v])
    if data.get("reverse_playlist"):
        cmd.append("--reverse")
    if data.get("allow_shorts"):
        cmd.append("--shorts")
    if data.get("allow_live"):
        cmd.append("--live")
    if data.get("mark_watched"):
        cmd.append("--mark-watched")
    if inc_regex:
        cmd.extend(["--include-regex", inc_regex])
    if exc_regex:
        cmd.extend(["--exclude-regex", exc_regex])
    if audio_langs:
        cmd.extend(["--video-audio-langs", audio_langs])
    if sub_langs:
        cmd.extend(["--subs", sub_langs])
    if sub_auto_flag is not None:
        cmd.extend(["--subs-auto", sub_auto_flag])
    if data.get("audio_format") in ("opus", "mp3"):
        cmd.extend(["--audio", str(data["audio_format"])])
    cmd.extend(["--sb-video", sb_vid_mode, "--sb-video-flags", sb_vid_flags])
    if sb_vid_req:
        cmd.append("--sb-video-req")
    cmd.extend(["--sb-audio", sb_aud_mode, "--sb-audio-flags", sb_aud_flags])
    if sb_aud_req:
        cmd.append("--sb-audio-req")

    sub_env = os.environ.copy()
    sub_env["MADNESS_SKIP_SB_RELEASE"] = "1"
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60, env=sub_env)
    except subprocess.TimeoutExpired:
        return jsonify({"ok": False, "error": "Timed out resolving source URL (60s)."}), 504
    if proc.returncode != 0:
        return jsonify({"ok": False, "error": proc.stdout + proc.stderr}), 400
    released_v, released_a = _release_unrequired_sb_wait()
    return jsonify({
        "ok": True,
        "output": proc.stdout,
        "released_sb_wait_video": released_v,
        "released_sb_wait_audio": released_a,
    })


def _release_unrequired_sb_wait(cur=None):
    """Promote sb_wait items when no remaining enabled source requires SponsorBlock."""
    own_conn = None
    if cur is None:
        own_conn = get_db()
        cur = own_conn.cursor()
    try:
        cur.execute("""
            SELECT m.file_id,
                   MAX(CASE WHEN s.video_resolution != 'none' THEN 1 ELSE 0 END) AS has_vid
            FROM media m
            JOIN media_sources ms ON m.file_id = ms.file_id
            JOIN sources s ON ms.source_id = s.source_id AND s.enabled = 1
            WHERE m.video_status = 'sb_wait'
            GROUP BY m.file_id
            HAVING MAX(CASE WHEN s.sb_video_mode != 'disable' AND s.sb_video_required = 1 THEN 1 ELSE 0 END) = 0
        """)
        vid_rows = cur.fetchall()
        to_queue = [r["file_id"] for r in vid_rows if r["has_vid"]]
        to_skip = [r["file_id"] for r in vid_rows if not r["has_vid"]]
        if to_queue:
            cur.executemany(
                "INSERT INTO media_history (file_id, field_name, old_value, new_value) VALUES (%s, 'video_status', 'sb_wait', 'queued')",
                [(fid,) for fid in to_queue],
            )
            cur.executemany(
                "UPDATE media SET video_status = 'queued', video_error = NULL WHERE file_id = %s AND video_status = 'sb_wait'",
                [(fid,) for fid in to_queue],
            )
        if to_skip:
            cur.executemany(
                "INSERT INTO media_history (file_id, field_name, old_value, new_value) VALUES (%s, 'video_status', 'sb_wait', 'skipped')",
                [(fid,) for fid in to_skip],
            )
            cur.executemany(
                "UPDATE media SET video_status = 'skipped', video_error = 'Video resolution set to none' WHERE file_id = %s AND video_status = 'sb_wait'",
                [(fid,) for fid in to_skip],
            )

        cur.execute("""
            SELECT m.file_id,
                   MAX(CASE WHEN s.audio_format IS NOT NULL THEN 1 ELSE 0 END) AS has_aud
            FROM media m
            JOIN media_sources ms ON m.file_id = ms.file_id
            JOIN sources s ON ms.source_id = s.source_id AND s.enabled = 1
            WHERE m.audio_status = 'sb_wait'
            GROUP BY m.file_id
            HAVING MAX(CASE WHEN s.sb_audio_mode = 'remove' AND s.sb_audio_required = 1 THEN 1 ELSE 0 END) = 0
        """)
        aud_rows = cur.fetchall()
        aud_queue = [r["file_id"] for r in aud_rows if r["has_aud"]]
        aud_none = [r["file_id"] for r in aud_rows if not r["has_aud"]]
        if aud_queue:
            cur.executemany(
                "UPDATE media SET audio_status = 'queued', audio_error = NULL WHERE file_id = %s AND audio_status = 'sb_wait'",
                [(fid,) for fid in aud_queue],
            )
        if aud_none:
            cur.executemany(
                "UPDATE media SET audio_status = 'none', audio_error = NULL WHERE file_id = %s AND audio_status = 'sb_wait'",
                [(fid,) for fid in aud_none],
            )
        return len(to_queue), len(aud_queue)
    finally:
        if own_conn is not None:
            cur.close()
            own_conn.close()


@app.route("/api/sources/<int:source_id>/toggle", methods=["POST"])
def api_sources_toggle(source_id):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("UPDATE sources SET enabled = IF(enabled=1, 0, 1) WHERE source_id = %s", (source_id,))
            released_v, released_a = _release_unrequired_sb_wait(cur)
        return jsonify({"ok": True, "released_sb_wait_video": released_v, "released_sb_wait_audio": released_a})
    finally:
        conn.close()


@app.route("/api/sources/<int:source_id>", methods=["DELETE"])
def api_sources_delete(source_id):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("DELETE FROM sources WHERE source_id = %s", (source_id,))
            released_v, released_a = _release_unrequired_sb_wait(cur)
        return jsonify({"ok": True, "released_sb_wait_video": released_v, "released_sb_wait_audio": released_a})
    finally:
        conn.close()


@app.route("/api/sources/<int:source_id>/refresh-metadata", methods=["POST"])
def api_source_refresh_metadata(source_id):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT source_id, name, source_type, target_id FROM sources WHERE source_id = %s", (source_id,))
            src = cur.fetchone()
            if not src:
                return jsonify({"ok": False, "error": "Source not found"}), 404

            target = f"source:{source_id}"
            cur.execute(
                """
                SELECT job_id, status FROM jobs
                WHERE task_type = 'update_metadata' AND target_id = %s AND status IN ('pending', 'running')
                ORDER BY job_id DESC LIMIT 1
                """,
                (target,),
            )
            existing = cur.fetchone()
            if existing:
                return jsonify({
                    "ok": True,
                    "job_id": existing["job_id"],
                    "already_queued": True,
                    "status": existing["status"],
                    "source_name": src["name"],
                })

            cur.execute(
                "INSERT INTO jobs (task_type, target_id, triggered_by, status) VALUES ('update_metadata', %s, 'webui', 'pending')",
                (target,),
            )
            job_id = cur.lastrowid
        return jsonify({
            "ok": True,
            "job_id": job_id,
            "already_queued": False,
            "source_name": src["name"],
        })
    finally:
        conn.close()


@app.route("/api/sources/<int:source_id>/preview", methods=["POST"])
def api_sources_preview(source_id):
    data = request.json or {}
    inc_pattern = str(data.get("regex_include") or "").strip()
    exc_pattern = str(data.get("regex_exclude") or "").strip()
    try:
        max_vids = int(data.get("max_videos") or 0)
    except (TypeError, ValueError):
        max_vids = 0
    only_keep = bool(data.get("only_keep", False))

    try:
        inc_re = re.compile(inc_pattern) if inc_pattern else None
        exc_re = re.compile(exc_pattern) if exc_pattern else None
    except re.error as err:
        return jsonify({"ok": False, "error": f"Invalid regex: {err}"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT allow_shorts, allow_live FROM sources WHERE source_id = %s LIMIT 1",
                (source_id,),
            )
            src_row = cur.fetchone()
            if not src_row:
                return jsonify({"ok": False, "error": "Source not found"}), 404
            allow_shorts = 1 if src_row.get("allow_shorts") else 0
            allow_live = 1 if src_row.get("allow_live") else 0
            cur.execute("""
                SELECT position_index, file_id, feed_type, title
                FROM source_catalog
                WHERE source_id = %s AND is_present = 1
                  AND (
                    feed_type NOT IN ('shorts', 'streams')
                    OR (feed_type = 'shorts' AND %s = 1)
                    OR (feed_type = 'streams' AND %s = 1)
                  )
                ORDER BY position_index ASC
            """, (source_id, allow_shorts, allow_live))
            catalog = cur.fetchall()

        results = []
        kept_count = 0
        for item in catalog:
            title = item["title"]
            if inc_re and not inc_re.search(title):
                action = "FILTER_INC"
            elif exc_re and exc_re.search(title):
                action = "FILTER_EXC"
            else:
                kept_count += 1
                if max_vids > 0 and kept_count > max_vids:
                    action = "PRUNE"
                else:
                    action = f"KEEP (#{kept_count})"

            if only_keep and not action.startswith("KEEP"):
                continue

            results.append({
                "position_index": item["position_index"],
                "file_id": item["file_id"],
                "feed_type": item["feed_type"],
                "title": title,
                "action": action,
            })

        total_keep = min(kept_count, max_vids) if max_vids > 0 else kept_count
        return jsonify({
            "ok": True,
            "total_catalog": len(catalog),
            "total_keep": total_keep,
            "total_matched": len(results),
            "truncated": len(results) > 250,
            "items": results[:250],
        })
    finally:
        conn.close()


@app.route("/api/media", methods=["GET"])
def api_media_list():
    q = (request.args.get("q") or "").strip()
    vstat = (request.args.get("video_status") or "").strip()
    astat = (request.args.get("audio_status") or "").strip()
    mtype = (request.args.get("media_type") or "").strip()
    chan_id = (request.args.get("channel_id") or "").strip()
    source_id_raw = (request.args.get("source_id") or "").strip()
    source_id = int(source_id_raw) if source_id_raw.isdigit() else None
    try:
        limit = max(1, min(int(request.args.get("limit") or 100), 500))
    except (TypeError, ValueError):
        limit = 100
    try:
        page = max(1, int(request.args.get("page") or 1))
    except (TypeError, ValueError):
        page = 1

    sort_key = (request.args.get("sort") or "published").strip().lower()
    sort_dir = "ASC" if (request.args.get("dir") or "desc").strip().lower() == "asc" else "DESC"
    sort_map = {
        "file_id": f"m.file_id {sort_dir}",
        "channel": f"c.name {sort_dir}, m.upload_epoch DESC",
        "episode": f"m.upload_year {sort_dir}, m.year_index {sort_dir}, m.upload_epoch {sort_dir}",
        "published": f"m.upload_epoch {sort_dir}, m.file_id ASC",
        "title": f"m.title {sort_dir}, m.upload_epoch DESC",
        "video_status": f"m.video_status {sort_dir}, m.upload_epoch DESC",
        "audio_status": f"m.audio_status {sort_dir}, m.upload_epoch DESC",
        "plex_rk": f"COALESCE(m.video_rating_key, 0) {sort_dir}, COALESCE(m.album_rating_key, 0) {sort_dir}",
    }
    order_by = sort_map.get(sort_key, sort_map["published"])

    where_clauses = ["1=1"]
    params = []

    if q:
        where_clauses.append("(m.title LIKE %s OR m.file_id LIKE %s OR c.name LIKE %s)")
        params.extend([f"%{q}%", f"%{q}%", f"%{q}%"])
    if vstat:
        where_clauses.append("m.video_status = %s")
        params.append(vstat)
    if astat:
        where_clauses.append("m.audio_status = %s")
        params.append(astat)
    if mtype:
        where_clauses.append("m.media_type = %s")
        params.append(mtype)
    if chan_id:
        where_clauses.append("m.channel_id = %s")
        params.append(chan_id)
    if source_id is not None:
        where_clauses.append("EXISTS (SELECT 1 FROM media_sources ms WHERE ms.file_id = m.file_id AND ms.source_id = %s)")
        params.append(source_id)

    where_sql = " AND ".join(where_clauses)
    count_sql = f"""
        SELECT COUNT(*) AS cnt
        FROM media m
        JOIN channels c ON m.channel_id = c.channel_id
        WHERE {where_sql}
    """
    sql = f"""
        SELECT m.file_id, m.channel_id, c.name AS channel_name, c.dir_path, m.title,
               m.upload_epoch, m.upload_year, m.year_index, m.media_type, m.is_available,
               m.video_status, LEFT(m.video_error, 500) AS video_error,
               m.video_resolution, m.video_dimensions, m.video_ext,
               m.audio_status, LEFT(m.audio_error, 500) AS audio_error,
               m.audio_format, m.video_rating_key, m.album_rating_key,
               m.cached_watch_status, CAST(m.updated_at AS CHAR) AS updated_at
        FROM media m
        JOIN channels c ON m.channel_id = c.channel_id
        WHERE {where_sql}
        ORDER BY {order_by}
        LIMIT %s OFFSET %s
    """

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            cur.execute(count_sql, tuple(params))
            total = int(cur.fetchone()["cnt"] or 0)
            pages = max(1, (total + limit - 1) // limit)
            if page > pages:
                page = pages
            offset = (page - 1) * limit
            cur.execute(sql, tuple(params + [limit, offset]))
            items = cur.fetchall()
            cur.execute("SELECT channel_id, name FROM channels ORDER BY name ASC")
            channels = cur.fetchall()
            cur.execute("SELECT source_id, name, source_type FROM sources ORDER BY name ASC")
            sources = cur.fetchall()
            cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'plex_machine_id' LIMIT 1")
            mid_row = cur.fetchone()
            plex_machine_id = (mid_row["setting_value"] or "").strip() if mid_row else ""
    finally:
        conn.close()

    vid_updates, aud_updates = _backfill_downloaded_media_info(items)
    if vid_updates or aud_updates:
        conn = get_db()
        try:
            with conn.cursor() as cur:
                if vid_updates:
                    cur.executemany(
                        "UPDATE media SET video_resolution = %s, video_dimensions = %s, video_ext = %s WHERE file_id = %s",
                        vid_updates,
                    )
                if aud_updates:
                    cur.executemany(
                        "UPDATE media SET audio_format = %s WHERE file_id = %s",
                        aud_updates,
                    )
        finally:
            conn.close()

    for it in items:
        ep = it.get("upload_epoch")
        it["published_at"] = (
            datetime.fromtimestamp(int(ep)).strftime("%Y-%m-%d %H:%M:%S")
            if ep and int(ep) > 0 else None
        )
        it.pop("dir_path", None)

    return jsonify({
        "items": items,
        "total": total,
        "page": page,
        "limit": limit,
        "pages": pages,
        "channels": channels,
        "sources": sources,
        "plex_machine_id": plex_machine_id,
    })


@app.route("/api/media/<file_id>/refresh-metadata", methods=["POST"])
def api_media_refresh_metadata(file_id):
    if not YT_ID_RE.fullmatch(file_id or ""):
        return jsonify({"ok": False, "error": "Invalid file_id"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT file_id, title FROM media WHERE file_id = %s", (file_id,))
            row = cur.fetchone()
            if not row:
                return jsonify({"ok": False, "error": "Media item not found"}), 404

            cur.execute(
                """
                SELECT job_id, status FROM jobs
                WHERE task_type = 'update_metadata' AND target_id = %s AND status IN ('pending', 'running')
                ORDER BY job_id DESC LIMIT 1
                """,
                (file_id,),
            )
            existing = cur.fetchone()
            if existing:
                return jsonify({
                    "ok": True,
                    "job_id": existing["job_id"],
                    "already_queued": True,
                    "status": existing["status"],
                    "title": row["title"],
                })

            cur.execute(
                "INSERT INTO jobs (task_type, target_id, triggered_by, status) VALUES ('update_metadata', %s, 'webui', 'pending')",
                (file_id,),
            )
            job_id = cur.lastrowid
        return jsonify({
            "ok": True,
            "job_id": job_id,
            "already_queued": False,
            "title": row["title"],
        })
    finally:
        conn.close()


@app.route("/api/media/<file_id>/status", methods=["POST"])
def api_media_update_status(file_id):
    if not YT_ID_RE.fullmatch(file_id or ""):
        return jsonify({"ok": False, "error": "Invalid file_id"}), 400
    data = request.json or {}
    new_vstat = data.get("video_status")
    new_astat = data.get("audio_status")
    new_vstat = (str(new_vstat).strip() or None) if new_vstat is not None else None
    new_astat = (str(new_astat).strip() or None) if new_astat is not None else None

    if new_vstat and new_vstat not in VALID_VIDEO_STATUSES:
        return jsonify({"ok": False, "error": f"Invalid video_status: {new_vstat}"}), 400
    if new_astat and new_astat not in VALID_AUDIO_STATUSES:
        return jsonify({"ok": False, "error": f"Invalid audio_status: {new_astat}"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            if new_vstat:
                cur.execute("SELECT video_status FROM media WHERE file_id = %s", (file_id,))
                row = cur.fetchone()
                if row and row["video_status"] != new_vstat:
                    cur.execute(
                        "INSERT INTO media_history (file_id, field_name, old_value, new_value) VALUES (%s, 'video_status', %s, %s)",
                        (file_id, row["video_status"], new_vstat),
                    )
                    if new_vstat == "queued":
                        cur.execute(
                            "UPDATE media SET video_status = %s, video_error = NULL, video_resolution = NULL, video_dimensions = NULL, video_ext = NULL WHERE file_id = %s",
                            (new_vstat, file_id),
                        )
                    else:
                        cur.execute("UPDATE media SET video_status = %s WHERE file_id = %s", (new_vstat, file_id))
            if new_astat:
                if new_astat == "queued":
                    cur.execute("UPDATE media SET audio_status = %s, audio_error = NULL, audio_format = NULL WHERE file_id = %s", (new_astat, file_id))
                else:
                    cur.execute("UPDATE media SET audio_status = %s WHERE file_id = %s", (new_astat, file_id))
        return jsonify({"ok": True})
    finally:
        conn.close()


@app.route("/api/media/<file_id>/delete", methods=["POST"])
def api_media_delete(file_id):
    if not YT_ID_RE.fullmatch(file_id or ""):
        return jsonify({"ok": False, "error": "Invalid file_id"}), 400
    data = request.json or {}
    target = str(data.get("target") or "both").strip().lower()
    if target not in ("video", "audio", "both"):
        return jsonify({"ok": False, "error": "Invalid target"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            cur.execute("""
                SELECT m.channel_id, m.video_status, m.audio_status, c.dir_path
                FROM media m
                JOIN channels c ON m.channel_id = c.channel_id
                WHERE m.file_id = %s
            """, (file_id,))
            row = cur.fetchone()
            if not row:
                return jsonify({"ok": False, "error": "Media item not found"}), 404

            try:
                rm_vid, rm_aud = _delete_media_files_on_disk(
                    file_id, row["channel_id"], row["dir_path"],
                    target in ("video", "both"), target in ("audio", "both"),
                )
            except OSError as err:
                return jsonify({"ok": False, "error": f"Filesystem error: {err}"}), 500

            changed_any = False
            if target in ("video", "both") and (row["video_status"] == "downloaded" or rm_vid > 0):
                changed_any = True
                if row["video_status"] != "ignore":
                    cur.execute(
                        "INSERT INTO media_history (file_id, field_name, old_value, new_value) VALUES (%s, 'video_status', %s, 'ignore')",
                        (file_id, row["video_status"]),
                    )
                cur.execute(
                    """
                    UPDATE media
                    SET video_status = 'ignore',
                        video_error = 'Deleted via Web UI',
                        video_rating_key = NULL,
                        video_resolution = NULL,
                        video_dimensions = NULL,
                        video_ext = NULL
                    WHERE file_id = %s
                    """,
                    (file_id,),
                )

            if target in ("audio", "both") and (row["audio_status"] == "downloaded" or rm_aud > 0):
                changed_any = True
                cur.execute(
                    """
                    UPDATE media
                    SET audio_status = 'skipped',
                        audio_error = 'Deleted via Web UI',
                        album_rating_key = NULL,
                        audio_format = NULL
                    WHERE file_id = %s
                    """,
                    (file_id,),
                )

            if changed_any:
                cur.execute(
                    """
                    UPDATE playlists p
                    JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                    SET p.needs_plex_sync = 1
                    WHERE pi.file_id = %s AND pi.is_present = 1
                    """,
                    (file_id,),
                )

        return jsonify({"ok": True, "removed_video_files": rm_vid, "removed_audio_dirs": rm_aud})
    finally:
        conn.close()


@app.route("/api/media/<file_id>/redownload", methods=["POST"])
def api_media_redownload(file_id):
    if not YT_ID_RE.fullmatch(file_id or ""):
        return jsonify({"ok": False, "error": "Invalid file_id"}), 400
    data = request.json or {}
    target = str(data.get("target") or "auto").strip().lower()
    if target not in ("auto", "video", "audio", "both"):
        return jsonify({"ok": False, "error": "Invalid target"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            cur.execute("""
                SELECT m.channel_id, m.video_status, m.audio_status, c.dir_path
                FROM media m
                JOIN channels c ON m.channel_id = c.channel_id
                WHERE m.file_id = %s
            """, (file_id,))
            row = cur.fetchone()
            if not row:
                return jsonify({"ok": False, "error": "Media item not found"}), 404

            cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'maintenance_mode' LIMIT 1")
            m_row = cur.fetchone()
            maint_active = bool(m_row and str(m_row["setting_value"]) == "1")

            if target == "auto":
                do_vid = row["video_status"] == "downloaded"
                do_aud = row["audio_status"] == "downloaded"
                if not do_vid and not do_aud:
                    do_vid = True
            else:
                do_vid = target in ("video", "both")
                do_aud = target in ("audio", "both")

            try:
                rm_vid, rm_aud = _delete_media_files_on_disk(
                    file_id, row["channel_id"], row["dir_path"], do_vid, do_aud,
                )
            except OSError as err:
                return jsonify({"ok": False, "error": f"Filesystem error: {err}"}), 500

            job_ids = []
            if do_vid:
                if row["video_status"] != "queued":
                    cur.execute(
                        "INSERT INTO media_history (file_id, field_name, old_value, new_value) VALUES (%s, 'video_status', %s, 'queued')",
                        (file_id, row["video_status"]),
                    )
                cur.execute(
                    """
                    UPDATE media
                    SET video_status = 'queued',
                        video_error = NULL,
                        video_rating_key = NULL,
                        video_resolution = NULL,
                        video_dimensions = NULL,
                        video_ext = NULL
                    WHERE file_id = %s
                    """,
                    (file_id,),
                )
                cur.execute(
                    "INSERT INTO jobs (task_type, target_id, triggered_by, status) VALUES ('download_video', %s, 'webui', 'pending')",
                    (file_id,),
                )
                job_ids.append(cur.lastrowid)

            if do_aud:
                cur.execute(
                    """
                    UPDATE media
                    SET audio_status = 'queued',
                        audio_error = NULL,
                        album_rating_key = NULL,
                        audio_format = NULL
                    WHERE file_id = %s
                    """,
                    (file_id,),
                )
                cur.execute(
                    "INSERT INTO jobs (task_type, target_id, triggered_by, status) VALUES ('download_audio', %s, 'webui', 'pending')",
                    (file_id,),
                )
                job_ids.append(cur.lastrowid)

        return jsonify({
            "ok": True,
            "removed_video_files": rm_vid,
            "removed_audio_dirs": rm_aud,
            "job_ids": job_ids,
            "paused_for_maintenance": maint_active,
        })
    finally:
        conn.close()


@app.route("/api/history", methods=["GET"])
def api_history():
    file_id = (request.args.get("file_id") or "").strip()
    field_name = (request.args.get("field") or "").strip()
    try:
        limit = max(1, min(int(request.args.get("limit") or 100), 500))
    except (TypeError, ValueError):
        limit = 100

    clauses = ["1=1"]
    params = []
    if file_id:
        clauses.append("h.file_id LIKE %s")
        params.append(f"%{file_id}%")
    if field_name:
        clauses.append("h.field_name = %s")
        params.append(field_name)

    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute(
                f"""
                SELECT h.history_id, h.file_id, m.title, h.field_name,
                       LEFT(COALESCE(h.old_value, ''), 200) AS old_value,
                       LEFT(COALESCE(h.new_value, ''), 200) AS new_value,
                       CAST(h.changed_at AS CHAR) AS changed_at
                FROM media_history h
                LEFT JOIN media m ON h.file_id = m.file_id
                WHERE {' AND '.join(clauses)}
                ORDER BY h.history_id DESC LIMIT %s
                """,
                tuple(params + [limit]),
            )
            return jsonify({"history": cur.fetchall()})
    finally:
        conn.close()


@app.route("/api/jobs", methods=["GET", "POST"])
def api_jobs_queue():
    if request.method == "GET":
        try:
            limit = max(1, min(int(request.args.get("limit") or 50), 200))
        except (TypeError, ValueError):
            limit = 50
        conn = get_db()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    SELECT job_id, task_type, COALESCE(target_id, 'ALL') AS target_id,
                           triggered_by, status, pid,
                           CAST(started_at AS CHAR) AS started_at,
                           CAST(finished_at AS CHAR) AS finished_at,
                           CAST(created_at AS CHAR) AS created_at
                    FROM jobs
                    ORDER BY job_id DESC LIMIT %s
                    """,
                    (limit,),
                )
                return jsonify({"jobs": cur.fetchall()})
        finally:
            conn.close()

    data = request.json or {}
    task_type = data.get("task_type", "full_run")
    target_id = str(data.get("target_id") if data.get("target_id") is not None else "").strip() or None

    valid_tasks = {
        "full_run", "index_source", "download_video", "download_audio",
        "sync_plex", "prune_media", "update_metadata", "verify_media",
        "import_media", "maintenance",
    }
    if task_type not in valid_tasks:
        return jsonify({"ok": False, "error": "Invalid task_type"}), 400

    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)

            if task_type == "maintenance":
                cur.execute(
                    "SELECT job_id, status FROM jobs WHERE task_type = 'maintenance' AND status IN ('pending', 'running') ORDER BY job_id DESC LIMIT 1"
                )
                active_m = cur.fetchone()
                if active_m:
                    return jsonify({
                        "ok": False,
                        "error": f"Maintenance Job #{active_m['job_id']} is already {active_m['status']}.",
                    }), 409

            cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'maintenance_mode' LIMIT 1")
            m_row = cur.fetchone()
            maint_active = bool(m_row and str(m_row["setting_value"]) == "1")

            cur.execute(
                "INSERT INTO jobs (task_type, target_id, triggered_by, status) VALUES (%s, %s, 'webui', 'pending')",
                (task_type, target_id),
            )
            job_id = cur.lastrowid

        return jsonify({
            "ok": True,
            "job_id": job_id,
            "paused_for_maintenance": maint_active and task_type in PAUSED_DURING_MAINTENANCE,
        })
    finally:
        conn.close()


@app.route("/api/jobs/<int:job_id>/logs", methods=["GET"])
def api_job_logs(job_id):
    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT job_id, task_type, status, CAST(started_at AS CHAR) AS started_at,
                       CAST(finished_at AS CHAR) AS finished_at
                FROM jobs WHERE job_id = %s
            """, (job_id,))
            job = cur.fetchone()
            cur.execute("""
                SELECT log_id, CAST(created_at AS CHAR) AS created_at, log_level, script_name, message
                FROM job_logs WHERE job_id = %s ORDER BY log_id ASC
            """, (job_id,))
            logs = cur.fetchall()
        return jsonify({"job": job, "logs": logs})
    finally:
        conn.close()


@app.route("/api/settings", methods=["GET", "POST"])
def api_settings():
    conn = get_db()
    try:
        with conn.cursor() as cur:
            ensure_db_schema(cur)
            ensure_default_settings(cur)

            if request.method == "POST":
                try:
                    cookie_info, maint_state, log_stats = _apply_settings_updates(cur, request.json or {})
                except ValueError as err:
                    return jsonify({"ok": False, "error": str(err)}), 400
                return jsonify({
                    "ok": True,
                    "cookie_info": cookie_info,
                    "maintenance_info": maint_state,
                    "log_stats": log_stats,
                })

            cur.execute("""
                SELECT setting_key, setting_value, description, CAST(updated_at AS CHAR) AS updated_at
                FROM settings ORDER BY setting_key ASC
            """)
            all_rows = cur.fetchall()
            raw_values = {r["setting_key"]: r["setting_value"] for r in all_rows}
            rows = [r for r in all_rows if r["setting_key"] not in INTERNAL_SETTINGS]
            values = {k: v for k, v in raw_values.items() if k not in INTERNAL_SETTINGS}
            cookie_info = inspect_cookie_file(
                raw_values.get("cookie_file"),
                live_check=False,
                db_status=raw_values.get("cookie_status"),
            )
            maint_state = _get_maintenance_state(cur, raw_values)
            log_stats = _get_log_stats(cur)
            auth_info = {
                "enabled": str(raw_values.get("auth_enabled") or "0") == "1",
                "username": (raw_values.get("auth_username") or "").strip(),
                "has_password": bool((raw_values.get("auth_password_hash") or "").strip()),
            }
            return jsonify({
                "settings": rows,
                "values": values,
                "cookie_info": cookie_info,
                "maintenance_info": maint_state,
                "log_stats": log_stats,
                "auth_info": auth_info,
            })
    finally:
        conn.close()


@app.route("/api/cookie/check", methods=["POST"])
def api_cookie_check():
    data = request.json or {}
    state = get_runtime_state()
    if not state["db_ready"]:
        target_path = str(data.get("cookie_file") or DEFAULT_COOKIE_FILE).strip() or DEFAULT_COOKIE_FILE
        info = inspect_cookie_file(target_path, live_check=True)
        return jsonify({"ok": True, "cookie_info": info, "matches_saved": False})

    conn = get_db()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT setting_value FROM settings WHERE setting_key = 'cookie_file' LIMIT 1")
            row = cur.fetchone()
            saved_path = (row["setting_value"] if row and row["setting_value"] else DEFAULT_COOKIE_FILE).strip()
            target_path = str(data.get("cookie_file") or saved_path).strip() or DEFAULT_COOKIE_FILE

            info = inspect_cookie_file(target_path, live_check=True)
            if target_path == saved_path:
                cur.execute(
                    """
                    INSERT INTO settings (setting_key, setting_value, description)
                    VALUES ('cookie_status', %s, 'Read-only health status of the configured cookie file')
                    ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                    """,
                    (info["status"],),
                )
        return jsonify({"ok": True, "cookie_info": info, "matches_saved": target_path == saved_path})
    finally:
        conn.close()


@app.route("/api/plex/discover", methods=["POST"])
def api_plex_discover():
    data = request.json or {}
    saved = {}
    if get_runtime_state()["db_ready"]:
        conn = get_db()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    "SELECT setting_key, setting_value FROM settings WHERE setting_key IN ('plex_scheme','plex_host','plex_port','plex_token')"
                )
                saved = {r["setting_key"]: r["setting_value"] for r in cur.fetchall()}
        finally:
            conn.close()

    scheme = str(data.get("plex_scheme") or saved.get("plex_scheme") or "https").strip().lower()
    host = str(data.get("plex_host") or saved.get("plex_host") or "").strip()
    port = str(data.get("plex_port") or saved.get("plex_port") or "32400").strip()
    token = str(data.get("plex_token") if data.get("plex_token") is not None else (saved.get("plex_token") or "")).strip()

    if scheme not in ("http", "https"):
        return jsonify({"ok": False, "error": "Scheme must be http or https."}), 400
    if not host:
        return jsonify({"ok": False, "error": "Plex host is required."}), 400
    if not port.isdigit() or not (1 <= int(port) <= 65535):
        return jsonify({"ok": False, "error": "Plex port must be between 1 and 65535."}), 400
    if not token:
        return jsonify({"ok": False, "error": "Plex token is required to authenticate and fetch libraries."}), 400

    base_url = f"{scheme}://{host}:{port}"
    try:
        kind, root_data = _plex_get(f"{base_url}/", token)
        if kind == "json":
            mc = root_data.get("MediaContainer", {})
            machine_id = mc.get("machineIdentifier", "")
            server_name = mc.get("friendlyName", "")
            version = mc.get("version", "")
        else:
            machine_id = root_data.attrib.get("machineIdentifier", "")
            server_name = root_data.attrib.get("friendlyName", "")
            version = root_data.attrib.get("version", "")

        lkind, lib_data = _plex_get(f"{base_url}/library/sections", token)
        libraries = []
        if lkind == "json":
            dirs = lib_data.get("MediaContainer", {}).get("Directory", []) or []
            for d in dirs:
                libraries.append({
                    "key": str(d.get("key", "")),
                    "title": d.get("title", "Untitled"),
                    "type": d.get("type", "unknown"),
                })
        else:
            for el in lib_data.findall("Directory"):
                libraries.append({
                    "key": str(el.attrib.get("key", "")),
                    "title": el.attrib.get("title", "Untitled"),
                    "type": el.attrib.get("type", "unknown"),
                })
        libraries.sort(key=lambda x: (x["type"], x["title"].lower()))
        return jsonify({
            "ok": True,
            "machine_id": machine_id,
            "server_name": server_name,
            "version": version,
            "libraries": libraries,
        })
    except urllib.error.HTTPError as err:
        if err.code == 401:
            return jsonify({"ok": False, "error": "Unauthorized (HTTP 401) — verify your X-Plex-Token."}), 401
        return jsonify({"ok": False, "error": f"Plex returned HTTP {err.code}: {err.reason}"}), 502
    except urllib.error.URLError as err:
        return jsonify({"ok": False, "error": f"Could not connect to {base_url}: {err.reason}"}), 502
    except Exception as err:
        return jsonify({"ok": False, "error": f"Failed to parse Plex response: {err}"}), 502


@app.route("/api/notifications/test", methods=["POST"])
def api_notifications_test():
    data = request.json or {}
    provider = str(data.get("provider") or "").strip().lower()
    channel = str(data.get("channel") or "general").strip().lower()
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    label = {"video": "Video Downloads", "audio": "Audio Downloads", "error": "Error Alerts"}.get(channel, channel.title())

    if provider == "discord":
        webhook = str(data.get("webhook") or "").strip()
        if not webhook.startswith(("https://", "http://")):
            return jsonify({"ok": False, "error": "Enter a valid Discord Webhook URL first."}), 400
        payload = json.dumps({
            "content": f"**M.A.D.N.E.S.S. Test Notification ({label})**\nDiscord webhook verified at `{ts}`."
        }).encode("utf-8")
        req = urllib.request.Request(
            webhook,
            data=payload,
            headers={
                "Content-Type": "application/json",
                "User-Agent": "MADNESS/2.0 (https://github.com/goose-ws)",
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                if resp.status in (200, 204):
                    return jsonify({"ok": True, "message": f"Test message sent to Discord ({label})."})
                return jsonify({"ok": False, "error": f"Discord returned HTTP {resp.status}"}), 502
        except urllib.error.HTTPError as err:
            body = err.read().decode("utf-8", errors="replace")[:200]
            return jsonify({"ok": False, "error": f"Discord HTTP {err.code}: {body or err.reason}"}), 400
        except urllib.error.URLError as err:
            return jsonify({"ok": False, "error": f"Network error: {err.reason}"}), 502

    if provider == "telegram":
        bot_id = str(data.get("bot_id") or "").strip()
        raw_chat = str(data.get("chat_id") or "").strip()
        if not bot_id:
            return jsonify({"ok": False, "error": "Enter your Telegram Bot Token first."}), 400
        if not raw_chat:
            return jsonify({"ok": False, "error": f"Enter a Telegram Chat ID for {label} first."}), 400

        params = {
            "parse_mode": "HTML",
            "text": f"<b>M.A.D.N.E.S.S. Test Notification ({label})</b>\n\nTelegram connection verified at <code>{ts}</code>.",
        }
        if "&" in raw_chat:
            base_chat, extra = raw_chat.split("&", 1)
            params["chat_id"] = base_chat.strip()
            for k, vals in urllib.parse.parse_qs(extra).items():
                if vals:
                    params[k] = vals[0]
        else:
            params["chat_id"] = raw_chat

        encoded = urllib.parse.urlencode(params).encode("utf-8")
        url = f"https://api.telegram.org/bot{bot_id}/sendMessage"
        req = urllib.request.Request(
            url,
            data=encoded,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                res_data = json.loads(resp.read().decode("utf-8", errors="replace"))
            if res_data.get("ok"):
                return jsonify({"ok": True, "message": f"Test message sent to Telegram ({label})."})
            return jsonify({"ok": False, "error": res_data.get("description", "Telegram API error")}), 400
        except urllib.error.HTTPError as err:
            body = err.read().decode("utf-8", errors="replace")
            try:
                desc = json.loads(body).get("description") or body[:200]
            except Exception:
                desc = body[:200] or str(err.reason)
            return jsonify({"ok": False, "error": f"Telegram HTTP {err.code}: {desc}"}), 400
        except urllib.error.URLError as err:
            return jsonify({"ok": False, "error": f"Network error: {err.reason}"}), 502

    return jsonify({"ok": False, "error": "Unsupported notification provider."}), 400


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080, debug=True)