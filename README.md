<p align="center">
  <img src="Madness.png" alt="M.A.D.N.E.S.S. Logo" width="160" />
</p>

<h1 align="center">M.A.D.N.E.S.S.</h1>

<p align="center">
  <strong>M</strong>edia <strong>A</strong>rchiving/<strong>D</strong>ownloading by <strong>N</strong>ightmarishly <strong>E</strong>ngineered <strong>S</strong>hell <strong>S</strong>cript
</p>

<p align="center">
  <a href="https://github.com/goose-ws/madness/actions/workflows/docker-image.yml"><img src="https://github.com/goose-ws/madness/actions/workflows/docker-image.yml/badge.svg" alt="Publish Docker Image" /></a>
  <a href="https://github.com/goose-ws/madness/tags"><img src="https://img.shields.io/github/v/tag/goose-ws/madness?label=version&style=flat-square" alt="Latest Tag" /></a>
  <a href="https://github.com/goose-ws/madness/pkgs/container/madness"><img src="https://img.shields.io/badge/ghcr.io-goose--ws%2Fmadness-blue?logo=docker&logoColor=white&style=flat-square" alt="GHCR Image" /></a>
  <img src="https://img.shields.io/badge/platform-linux%2Famd64-lightgrey?style=flat-square" alt="Platform: linux/amd64" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="License: MIT" /></a>
</p>

M.A.D.N.E.S.S. is a self-hosted, Dockerized solution for personal **media archiving from authorized sources**. Backed by MariaDB, a supervised background Bash worker daemon, and a lightweight Flask + Alpine.js Web UI, it indexes configured channels, playlists, and individual items via `yt-dlp`, normalizes local video and audio libraries into Plex-native folder structures, verifies file integrity with `ffprobe`, and synchronizes metadata, artwork, watch status, and playlists with Plex Media Server.

---

## Table of Contents

* [Features](#features)
  * [Source Management & Filtering](#source-management--filtering)
  * [Video & Audio Archiving](#video--audio-archiving)
  * [Plex Synchronization](#plex-synchronization)
  * [Integrity, Maintenance & Automation](#integrity-maintenance--automation)
  * [Web Control Center & Security](#web-control-center--security)
* [Docker Image & Tags](#docker-image--tags)
* [Quick Start](#quick-start)
* [Docker Compose Options](#docker-compose-options)
  * [Volume Mounts](#volume-mounts)
  * [Environment Variables](#environment-variables)
  * [Ports, Networking & Runtime Options](#ports-networking--runtime-options)
  * [Building from Source](#building-from-source)
  * [Using an Existing MariaDB Instance](#using-an-existing-mariadb-instance)
  * [Running Multiple Instances (Prod / Test)](#running-multiple-instances-prod--test)
* [Directory Layout](#directory-layout)
* [Reverse Proxy (Nginx)](#reverse-proxy-nginx)
* [Configuration](#configuration)
* [CLI Reference](#cli-reference)
* [Updating](#updating)
* [Disclaimer](#disclaimer)
* [License](#license)

---

## Features

### Source Management & Filtering

* **Flexible Sources:** Track channels (`@handle`, `/c/`, `/user/`, or canonical channel URLs), playlists, or individual media URLs (including live/embed links) with independent enable/disable toggles.
* **Per-Source Rules:** Configure maximum video resolution (`144p`–`4320p`, `original`, `import`, or `none`), standalone audio extraction (`opus` / `mp3`), retention caps (`max_videos`), playlist reversal, short-form and livestream inclusion, MKV audio track & subtitle overrides, and include/exclude regex filters.
* **Unified Regex Engine & Live Simulator:** Flat-scraped catalogs are cached in MariaDB so you can test patterns and retention limits in the Web UI (or CLI `preview`) before downloading or pruning. The Web UI, CLI, indexer, and pruner all share the same Python `re` engine with save-time validation; if a regex ever fails to compile, pruning is skipped and all media for that source is protected.
* **Multi-Tab Chronological Merging:** When a channel tracks multiple feeds (standard videos, short-form, livestreams), tabs are merged newest-first so `max_videos` never buries newer short-form or live uploads behind older entries.
* **SponsorBlock Integration:** Configure per-source video (`disable`, `mark`, `remove`) and audio (`disable`, `remove`) modes with custom comma-separated category lists (supporting `all`, `default`, and `-exclusions`) and an optional **Require segments** hold (`sb_wait`, up to 14 days). API checks are category-aware, resilient to transient errors, and automatically release `sb_wait` items when rules are relaxed or sources are toggled/deleted.
* **In-Place & Partial Updates:** Edit sources in place by ID (including URL changes without creating duplicates) from the Web UI or CLI, or apply partial CLI updates via `source update` without overwriting omitted options.

### Video & Audio Archiving

* **TV Show Structure (Video):** Downloads and remuxes videos into `.mkv` containers organized into year-based seasons (`Season YYYY`) with chronological episode numbering (`SYYYYENNN`). Embeds metadata, chapters, thumbnails, selected audio tracks (avoiding duplicate original tracks), and creator-uploaded SRT subtitles—with optional auto-generated caption fallback for specifically requested language codes.
* **Music / Plexamp Structure (Audio):** Extracts audio directly from already-downloaded local videos when SponsorBlock rules match (preventing unwanted cuts when audio filtering is disabled). Writes clean, format-aware lossless tags (Opus stream-level Vorbis comments or MP3 ID3v2.3) including `ALBUMARTIST`, `DATE`, and `, Version N` disambiguation for duplicate titles within the same year. Generates 1:1 square center-cropped `cover.jpg` artwork and splits multi-track albums automatically when timestamps appear in the description.
* **Media Classification & Spec Tracking:** Classifies standard, short-form, live, archived live, members-only, private, and age-gated items. Probes downloaded media with `ffprobe` to record resolution, exact dimensions, container extension, and audio format in MariaDB.
* **Local Importer (`importer.bash`):** Recursively scans a staging directory for tagged media files (`.mp4`, `.mkv`, `.webm`, `.opus`, `.mp3`, case-insensitive), fetches missing metadata, preserves original container extensions, moves sidecars, tags audio, crops cover art, and organizes everything into the library.

### Plex Synchronization

* **Targeted & Full Syncs:** Supports `incremental`, `full`, `full-art` (`--force-art`), or single-target `<channel_id>`, `<file_id>`, and `<playlist_id>` modes. Targeted runs trigger Plex library scans and load bulk indexes only when needed, and follow-up syncs run automatically after metadata updates, standalone downloads/re-downloads, and prunes.
* **Automated Artwork Uploads:** Uploads local `show.jpg`, `background.jpg`, `SeasonYYYY.jpg`, episode thumbnails, `artist.jpg`, and album `cover.jpg` directly to Plex whenever artwork is missing, newly matched, forced, or newer than Plex's `updatedAt`.
* **Rich Channel Metadata:** Populates and locks formatted channel biographies and statistics (handle, canonical URL, counts, UTC join date, and country) on both TV Shows and Music Artists, while protecting against HTTP `414` URI length limits on long descriptions.
* **Fast Audio Matching & Merge Guard:** Uses a bulk track index for instant album matching and skips locking metadata if multiple items are merged inside a single Plex album.
* **Order-Preserving Playlist Diff-Sync:** Syncs both video and audio playlists by skipping unchanged playlists, appending only new tail items on prefix matches, rebuilding when order changes, and clearing existing Plex playlists when zero downloaded items remain.

### Integrity, Maintenance & Automation

* **Manual & Scheduled Maintenance:** Pause indexing and downloading on demand or on a recurring schedule (with an optional preferred local hour). Maintenance runs engage a crash-safe auto-lock, wait for active workers, run verification, refresh metadata, run a full Plex reconciliation, prune expired logs, and automatically resume normal operations.
* **Library Verifier (`verifier.bash`):** Runs read-only by default; pass `--fix` to adopt untracked video and audio-only albums, sync out-of-date media specs, quarantine corrupt files to `.corrupt/` (with timestamp disambiguation), and execute two-pass collision-proof renames for misnamed files. Skips re-queueing unavailable items, logs duplicates, and re-tags audio tracks when an artist folder is renamed.
* **Safe Re-indexing (`reindexer.bash`):** Handles shifted episode numbers using two-pass staging renames that preserve all sidecar files, snapshot live Plex watch status, and clear vacated Plex slots only after the rename succeeds.
* **Metadata Updater (`updater.bash`):** Refreshes channel, playlist, and video metadata on demand or during maintenance. Snapshots watch status before renaming, archives replaced artwork into `.archive/`, updates embedded audio tags on rename, only marks items unavailable on confirmed permanent errors, and includes 60-second backoff plus a consecutive rate-limit circuit breaker for bulk runs.
* **Retention Pruner (`pruner.bash`):** Evaluates `max_videos` and regex filters against enabled video sources (audio is never pruned by video rules). Disabled sources, unlimited sources, and sources with invalid regexes are strictly protect-only. A rule-hash fingerprint automatically triggers pruning whenever source retention rules change.
* **Supervised Container & Healthcheck:** Runs a PID 1 supervisor that forwards `SIGTERM`/`SIGINT` cleanly to both Gunicorn and the scheduler daemon, automatically restarts the daemon on unexpected exit, reaps orphaned running jobs on startup, and exposes a Docker `HEALTHCHECK` against `/health`.

### Web Control Center & Security

* **Guided Initial Setup Wizard (`/setup`):** A 7-step first-run wizard covering MariaDB connection (`/config/db.json`), authentication, cookies, scheduling/throttling & default MKV track/subtitle settings, maintenance & log retention, Plex discovery, and notifications.
* **Optional Authentication & Hardening:** Single-user admin login with salted password hashing, signed HTTP-only session cookies, cross-worker `flock`-backed login rate limiting, configurable `SESSION_COOKIE_SECURE`, and `TRUSTED_PROXIES` CIDR filtering for `X-Forwarded-For`—or disable local auth when protected by an upstream reverse proxy.
* **Reverse Proxy & `URL_BASE` Support:** Host at the root of a domain/subdomain or under a subpath (e.g., `/madness`) by setting `URL_BASE`, with `/health` kept reachable at root for container healthchecks.
* **Dashboard & Browsers:**
  * **Overview:** App version badge, live status counters, quick actions (including **Verify Disk (Fix)**), maintenance controls, `yt-dlp` version badge with one-click updates, and recent job history.
  * **Sources & Rules:** Video and audio download counts, SponsorBlock badges, **Delete** action, and the inline **Rule Simulator** (with regex error feedback and truncation notices).
  * **Media Library:** Full pagination, search, multi-filters (source, channel, media type, video/audio status), server-side sorting, error tooltips on status badges, `app.plex.tv` deep links, and per-item **Meta Refresh**, **Retry Aud**, **Re-DL**, **Delete**, and **Ignore** actions.
  * **Jobs & Logs:** Recent job switcher dropdown, active status badge, and ANSI-stripped live worker logs.
  * **History:** Searchable audit log of metadata and status transitions (preserved separately from log pruning).
  * **Settings:** Read-only cookie health/expiration inspection (supporting `#HttpOnly_` Netscape entries) with live verification, maintenance scheduling, log/job retention usage stats & on-demand pruning, MKV defaults, Plex auto-discovery, and Discord/Telegram **Test** buttons.
* **Notifications:** Sends HTML-escaped, length-capped Discord webhook and Telegram bot alerts (including thumbnails/covers when available) for completed video/audio downloads and job/cookie errors.

---

## Docker Image & Tags

Pre-built, self-contained images are published automatically to GitHub Container Registry:

```text
ghcr.io/goose-ws/madness
```

| Tag | Description |
| --- | --- |
| `latest` | Most recent stable tagged release. Pre-release tags do not overwrite `latest`. |
| `v1.0` *(or `vX.Y.Z`)* | Pinned release matching a specific Git tag (recommended if you want deterministic upgrades). |
| `vX.Y-beta.1` *(etc.)* | Pre-release tags containing a hyphen (`-`). Never move `latest`. |

> **Architecture:** Currently **`linux/amd64` only** (the image includes a `glibc` compatibility layer required by Deno on Alpine).

---

## Quick Start

### 1. Create `compose.yaml`

This standalone stack runs both MariaDB and M.A.D.N.E.S.S. using the published GHCR image:

```yaml
services:
  mariadb:
    image: mariadb:11
    container_name: mariadb
    restart: unless-stopped
    environment:
      MARIADB_ROOT_PASSWORD: CHANGE_ME_ROOT
      MARIADB_DATABASE: madness
      MARIADB_USER: madness
      MARIADB_PASSWORD: CHANGE_ME
    volumes:
      - ./mariadb:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 5

  madness:
    image: ghcr.io/goose-ws/madness:latest
    container_name: madness
    hostname: madness
    restart: unless-stopped
    depends_on:
      mariadb:
        condition: service_healthy
    environment:
      PUID: "1000"
      PGID: "1000"
      TZ: "America/New_York"
      # WEB_PORT: "8080"
      # Optional reverse-proxy settings (see "Environment Variables" below):
      # URL_BASE: "/madness"
      # SESSION_COOKIE_SECURE: "1"
      # TRUSTED_PROXIES: "172.16.0.0/12"
    ports:
      # Remove (or bind to 127.0.0.1:8080:8080) when exposing only behind a reverse proxy
      - "8080:8080"
    volumes:
      - ./config:/config
      - /path/to/media/video:/media/video
      - /path/to/media/audio:/media/audio
      - /path/to/media/tmp:/media/tmp
      # Optional host timezone sync:
      # - /etc/timezone:/etc/timezone:ro
      # - /etc/localtime:/etc/localtime:ro
      # Optional read-only cookie file mount (or place cookie.txt directly inside ./config):
      # - /path/to/cookie.txt:/config/cookie.txt:ro
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
```

### 2. Launch & Complete Setup

```bash
docker compose up -d
```

Open `http://<host>:8080` (or `http://<host>:8080/madness` if `URL_BASE` is set) to complete the **Initial Setup Wizard**. The scheduler daemon stays paused until setup finishes.

*(Alternatively, pre-create `/config/db.json` with mode `600` containing `host`, `port`, `database`, `user`, and `password`; `init_db.bash` creates and migrates the schema automatically on startup.)*

---

## Docker Compose Options

### Volume Mounts

| Container Path | Required | Purpose & Notes |
| --- | --- | --- |
| `/config` | Yes | Persistent application config: `db.json` (database credentials), `.indexer_unavailable_cache.tsv`, and optionally `cookie.txt`. Should be writable by `PUID:PGID`. |
| `/media/video` | Yes | Archived video library (TV Show layout: `Channel [ID]/Season YYYY/...`). |
| `/media/audio` | Yes | Archived audio library (Music/Plexamp layout: `Channel [ID]/Title (YYYY) [ID]/...`). |
| `/media/tmp` | Yes | Scratch/staging directory for active downloads, remuxing, and temporary cookie copies. **Place on the same filesystem as `/media/video` and `/media/audio`** so completed files move atomically instead of copying across disks. |
| `/config/cookie.txt` | No | Netscape-format cookie file for authenticated access. Either copy `cookie.txt` directly into your `/config` host directory (owned by `PUID:PGID`, mode `600`) or bind-mount an existing file with `:ro`. M.A.D.N.E.S.S. copies it to `/media/tmp` before each run and never modifies the original. |
| `/etc/timezone`, `/etc/localtime` | No | Mount read-only (`:ro`) to mirror host timezone settings alongside or instead of `TZ`. |

### Environment Variables

| Variable | Default | Required | Description |
| --- | --- | --- | --- |
| `PUID` | `1000` | No | User ID assigned to the internal `madness` user and created media/config files. Match the owner of your host media folders (`id -u`). |
| `PGID` | `1000` | No | Group ID assigned to the internal `madness` group (`id -g`). |
| `TZ` | `UTC` | No | IANA timezone (e.g., `America/New_York`) used for log timestamps, local episode release years, and the scheduled maintenance window hour. |
| `WEB_PORT` | `8080` | No | Internal HTTP port for Gunicorn and the built-in Docker healthcheck. Update `ports:` and your reverse proxy upstream port if changed. |
| `URL_BASE` | *(empty)* | No | Subpath prefix for reverse-proxy hosting (e.g., `/madness`). Leading/trailing slashes are normalized automatically; must contain only URL-safe path segments (`A–Z`, `a–z`, `0–9`, `.`, `_`, `~`, `-`). Leave blank for root/subdomain hosting. |
| `SESSION_COOKIE_SECURE` | `0` | No | Set to `1` when serving exclusively over HTTPS behind a reverse proxy. *(Note: browsers will not send session cookies over plain HTTP while enabled, so direct `http://<ip>:8080` logins will not persist.)* |
| `TRUSTED_PROXIES` | *(empty)* | No | Comma- or space-separated reverse-proxy IPs or CIDRs (e.g., `172.16.0.0/12` or `127.0.0.1`) trusted to supply `X-Forwarded-For` for login rate limiting. Narrow this to your proxy's IP or Docker bridge subnet when possible. |

### Ports, Networking & Runtime Options

* **`ports`:** Expose `"8080:8080"` for direct LAN access. When placing M.A.D.N.E.S.S. behind a reverse proxy on the same Docker network, **remove `ports:`** (or bind `"127.0.0.1:8080:8080"`) so clients cannot bypass the proxy or its authentication gate.
* **`depends_on`:** Wait for MariaDB with `condition: service_healthy` so `init_db.bash` does not fail while the database is still booting. If your reverse proxy also defines a healthcheck in the same compose file, you may optionally add it here too.
* **`restart: unless-stopped`:** Recommended so the container starts on host boot and recovers if the Web UI exits unexpectedly. (The internal PID 1 supervisor automatically restarts the scheduler daemon without restarting the whole container.)
* **Built-in `HEALTHCHECK`:** Already baked into the image—polls `http://127.0.0.1:${WEB_PORT:-8080}/health` every `30s` (`timeout: 5s`, `start-period: 20s`, `retries: 3`). `/health` stays accessible at root even when `URL_BASE` is set, so no compose `healthcheck:` block is needed unless overriding timings.
* **`logging`:** Optional `json-file` rotation (`max-size` / `max-file`) prevents console output from growing unbounded on disk; detailed worker logs are stored in MariaDB and pruned according to your retention settings.

### Building from Source

To build locally instead of pulling from GHCR (e.g., for testing local edits), replace `image:` with `build:` and set `pull_policy: never`. Optionally bind-mount the repository checkout onto `/madness` to iterate on scripts and templates without rebuilding:

```yaml
  madness:
    build:
      context: .
      dockerfile: Dockerfile
    image: madness:local
    pull_policy: never
    volumes:
      # Optional: overlay baked-in code with your live working tree
      - .:/madness
      - ./config:/config
      - /path/to/media/video:/media/video
      - /path/to/media/audio:/media/audio
      - /path/to/media/tmp:/media/tmp
```

```bash
docker compose up -d --build
```

### Using an Existing MariaDB Instance

If you already run MariaDB on your host or Docker network, omit the `mariadb` service and `depends_on` block from `compose.yaml`, connect `madness` to the same Docker network, and create a dedicated database and user before running `/setup`:

```sql
CREATE DATABASE IF NOT EXISTS madness CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'madness'@'%' IDENTIFIED BY 'CHANGE_ME';
GRANT ALL PRIVILEGES ON madness.* TO 'madness'@'%';
FLUSH PRIVILEGES;
```

### Running Multiple Instances (Prod / Test)

Never point two M.A.D.N.E.S.S. containers at the same MariaDB database or media directories. Each instance's job reaper verifies running PIDs against `/proc/<pid>/cmdline` inside its own PID namespace—two containers sharing one database will treat each other's active jobs as dead and spawn duplicates. Give any secondary/test instance:

1. Its own MariaDB database and user (e.g., `madness_test`).
2. Separate `/config`, `/media/video`, `/media/audio`, and `/media/tmp` host mounts.
3. A distinct `URL_BASE` (e.g., `/madness-test`) if served behind the same domain—session cookies are automatically scoped to `URL_BASE`.
4. Blank Plex and Discord/Telegram settings (unless targeting a separate test server/channel).

*(A read-only `cookie.txt`—or separate copy—is safe to share across instances.)*

---

## Directory Layout

Archived media is organized into standard Plex TV Show and Music directory structures:

```text
/media
├── video/
│   └── Example Channel [CHAN00000000000000000000]/
│       ├── show.jpg
│       ├── background.jpg
│       ├── .archive/
│       └── Season 2026/
│           ├── Season2026.jpg
│           ├── Example Channel - S2026E001 - Example Title [EXAMPLEID01].mkv
│           ├── Example Channel - S2026E001 - Example Title [EXAMPLEID01].jpg
│           └── .corrupt/
├── audio/
│   └── Example Channel [CHAN00000000000000000000]/
│       ├── artist.jpg
│       ├── .archive/
│       └── Example Title (2026) [EXAMPLEID01]/
│           ├── cover.jpg
│           └── 01 - Example Title.opus
└── tmp/
```

---

## Reverse Proxy (Nginx)

M.A.D.N.E.S.S. does not use a separate API key for `/api/*`. Always protect the **entire** path (including `/api/`) with either built-in authentication or an upstream auth provider, and unpublish port `8080` so clients cannot bypass the proxy. Keep `proxy_read_timeout` at `150s` or higher so synchronous `yt-dlp` updates (120s timeout) do not trigger `504` errors.

When serving over HTTPS, set `SESSION_COOKIE_SECURE: "1"` and `TRUSTED_PROXIES` to your Nginx container's IP or Docker subnet.

### Subpath Example (`URL_BASE=/madness`)

```nginx
location = /madness {
  return 301 $scheme://$http_host/madness/;
}

location ^~ /madness/ {
  # Example upstream auth gate (if enabled, you may disable built-in auth in Settings)
  # auth_request /auth-0;

  resolver 127.0.0.11 valid=30s;
  set $upstream_app madness;
  set $upstream_port 8080;
  set $upstream_proto http;

  # Do not append a trailing slash when proxy_pass uses a variable;
  # the app strips URL_BASE itself.
  proxy_pass $upstream_proto://$upstream_app:$upstream_port;
  proxy_http_version 1.1;
  proxy_set_header Host $host;
  proxy_set_header X-Real-IP $remote_addr;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $scheme;
  proxy_redirect off;
  proxy_read_timeout 150s;
}
```

### Subdomain Example (leave `URL_BASE` unset)

```nginx
server {
  listen 443 ssl;
  listen [::]:443 ssl;
  server_name madness.example.com;

  ssl_certificate /path/to/fullchain.pem;
  ssl_certificate_key /path/to/privkey.pem;

  location / {
    resolver 127.0.0.11 valid=30s;
    set $upstream_app madness;
    set $upstream_port 8080;
    set $upstream_proto http;

    proxy_pass $upstream_proto://$upstream_app:$upstream_port;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_redirect off;
    proxy_read_timeout 150s;
  }
}
```

---

## Configuration

All runtime settings are stored in MariaDB and managed via the **Settings** tab or `controller.bash config`:

| Category | Key Settings |
| --- | --- |
| **Web UI Auth** | `auth_enabled`, `auth_username` (password hashes & signing keys are stored internally and redacted from CLI/API output) |
| **Cookies** | `cookie_file` (optional path to a Netscape-format cookie file; copied to `/media/tmp` before each run so the original is never modified) |
| **MKV Defaults** | `default_video_audio_langs` (`original`, `all`, or language codes), `default_subtitle_languages` (`none`, `all`, or language codes), `default_subtitle_auto_fallback` (`0` / `1`) |
| **Maintenance** | `maintenance_mode`, `maintenance_interval`, `maintenance_window_hour`, `maintenance_verify_fix`, `maintenance_update_metadata` |
| **Log Retention** | `log_retention_days` (default `14`; `0` = keep forever), `job_retention_days` (default `90`; `0` = keep forever) |
| **Scheduling & Throttling** | `output_verbosity` (`0`–`5`), `schedule_interval`, `cron_sleep`, `ytdlp_update_interval`, `throttle_min`, `throttle_max` |
| **Plex Media Server** | `plex_scheme`, `plex_host`, `plex_port`, `plex_token`, `plex_machine_id`, `plex_video_library_id`, `plex_audio_library_id` |
| **Notifications** | `discord_webhook_video`, `discord_webhook_audio`, `telegram_bot_id`, `telegram_channel_video`, `telegram_channel_audio`, `telegram_error_enabled`, `telegram_error_channel` |

---

## CLI Reference

All operations are accessible inside the container via `controller.bash`:

```bash
# Configuration & Auth
docker exec -u madness madness /madness/controller.bash config list
docker exec -u madness madness /madness/controller.bash config set schedule_interval 1800
docker exec -u madness madness /madness/controller.bash auth status
docker exec -it -u madness madness /madness/controller.bash auth reset
docker exec -u madness madness /madness/controller.bash auth disable
docker exec -u madness madness /madness/controller.bash setup [status|reset|complete]

# Sources
docker exec -u madness madness /madness/controller.bash source add \
  --name "Example Channel" \
  --url "[https://media.example.com/@examplechannel](https://media.example.com/@examplechannel)" \
  --res 1080 \
  --max-videos 25 \
  --sb-video mark --sb-video-flags "default"
docker exec -u madness madness /madness/controller.bash source update 1 --max-videos 50 --no-shorts
docker exec -u madness madness /madness/controller.bash source list
docker exec -u madness madness /madness/controller.bash source [enable|disable|delete] <source_id>
docker exec -u madness madness /madness/controller.bash preview 1 [--include-regex "R"] [--exclude-regex "R"] [--max-videos N]
docker exec -u madness madness /madness/controller.bash ignore <file_id>

# Pipeline & Workers
docker exec -u madness madness /madness/controller.bash run all
docker exec -u madness madness /madness/controller.bash run index [source_id]
docker exec -u madness madness /madness/controller.bash run index-cache [source_id]
docker exec -u madness madness /madness/controller.bash run reindex
docker exec -u madness madness /madness/controller.bash run download-video [file_id]
docker exec -u madness madness /madness/controller.bash run download-audio [file_id]
docker exec -u madness madness /madness/controller.bash run prune [source_id]
docker exec -u madness madness /madness/controller.bash run prune-logs
docker exec -u madness madness /madness/controller.bash run plex [incremental|full|full-art|<channel_id>|<file_id>|<playlist_id>] [--force-art]
docker exec -u madness madness /madness/controller.bash run verify [--fix]
docker exec -u madness madness /madness/controller.bash run update-metadata [<channel_id>|<file_id>|<playlist_id>|source:<id>|all]
docker exec -u madness madness /madness/controller.bash run import </path/to/dir>
docker exec -u madness madness /madness/controller.bash run update-ytdlp
docker exec -u madness madness /madness/controller.bash queue <task_type> [target_id]

# Maintenance Mode
docker exec -u madness madness /madness/controller.bash maintenance [status|on|off|run]

# Diagnostics
docker exec -u madness madness /madness/controller.bash cookie check
docker exec -u madness madness /madness/controller.bash status
docker exec -u madness madness /madness/controller.bash history [file_id]
docker exec -u madness madness /madness/controller.bash jobs [limit]
docker exec -u madness madness /madness/controller.bash logs <job_id>
```

---

## Updating

To pull a newer release (or after changing a pinned tag in `compose.yaml`):

```bash
docker compose pull madness
docker compose up -d madness
```

Schema migrations run automatically on startup via `init_db.bash`. You can also update `yt-dlp` between image releases from **Overview → Update yt-dlp**, via `controller.bash run update-ytdlp`, or automatically using `ytdlp_update_interval`.

---

## Disclaimer

M.A.D.N.E.S.S. is an independent, personal media archival and organization tool intended for archiving media from authorized sources. It is not affiliated with, endorsed by, or connected to Plex, `yt-dlp`, or any third-party media platform. Users are solely responsible for ensuring that their use of this software complies with all applicable copyright laws, content licenses, and the Terms of Service of any platforms they interact with.

---

## License

This project's source code is licensed under the [MIT License](LICENSE). Third-party tools and dependencies installed inside the container environment (such as `yt-dlp`, `FFmpeg`, `ImageMagick`, `MariaDB` client libraries, `Flask`, and `Alpine.js`) remain subject to their respective licenses.
