# M.A.D.N.E.S.S.

**M**edia **A**rchival, **D**ownloading, **N**ormalization & **S**ynchronization **S**ystem

M.A.D.N.E.S.S. is a self-hosted, Dockerized solution for personal **media archiving from authorized sources**. Backed by MariaDB, a supervised background Bash worker daemon, and a lightweight Flask + Alpine.js Web UI, it indexes configured channels, playlists, and individual items via `yt-dlp`, normalizes local video and audio libraries into Plex-native folder structures, verifies file integrity with `ffprobe`, and synchronizes metadata, artwork, watch status, and playlists with Plex Media Server.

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

  * **Overview:** Live status counters, quick actions (including **Verify Disk (Fix)**), maintenance controls, `yt-dlp` version badge with one-click updates, and recent job history.

  * **Sources & Rules:** Video and audio download counts, SponsorBlock badges, **Delete** action, and the inline **Rule Simulator** (with regex error feedback and truncation notices).

  * **Media Library:** Full pagination, search, multi-filters (source, channel, media type, video/audio status), server-side sorting, error tooltips on status badges, `app.plex.tv` deep links, and per-item **Meta Refresh**, **Retry Aud**, **Re-DL**, **Delete**, and **Ignore** actions.

  * **Jobs & Logs:** Recent job switcher dropdown, active status badge, and ANSI-stripped live worker logs.

  * **History:** Searchable audit log of metadata and status transitions (preserved separately from log pruning).

  * **Settings:** Read-only cookie health/expiration inspection (supporting `#HttpOnly_` Netscape entries) with live verification, maintenance scheduling, log/job retention usage stats & on-demand pruning, MKV defaults, Plex auto-discovery, and Discord/Telegram **Test** buttons.

* **Notifications:** Sends HTML-escaped, length-capped Discord webhook and Telegram bot alerts (including thumbnails/covers when available) for completed video/audio downloads and job/cookie errors.

## Directory Layout

Archived media is organized into standard Plex TV Show and Music directory structures:

```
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

## Quick Start

### 1. Docker Compose

```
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
    build: .
    container_name: madness
    restart: unless-stopped
    depends_on:
      mariadb:
        condition: service_healthy
    environment:
      PUID: 1000
      PGID: 1000
      TZ: America/New_York
      WEB_PORT: 8080
      # Optional reverse-proxy settings:
      # URL_BASE: "/madness"
      # SESSION_COOKIE_SECURE: "1"
      # TRUSTED_PROXIES: "172.18.0.0/16"
    ports:
      - "8080:8080"
    volumes:
      - ./config:/config
      - /path/to/media/video:/media/video
      - /path/to/media/audio:/media/audio
      - /path/to/media/tmp:/media/tmp

```

### 2. Launch & Complete Setup

```
docker compose up -d --build

```

Open `http://<host>:8080` (or `http://<host>:8080/madness` if `URL_BASE` is set) to complete the **Initial Setup Wizard**. The scheduler daemon remains paused until setup finishes.

*(Alternatively, you can pre-create `/config/db.json` with mode `600` using keys `host`, `port`, `database`, `user`, and `password`; `init_db.bash` will automatically create and migrate the schema on startup.)*

## Environment Variables

| Variable | Default | Description | 
| ----- | ----- | ----- | 
| `PUID` | `1000` | User ID for the internal `madness` user and file ownership | 
| `PGID` | `1000` | Group ID for the internal `madness` group and file ownership | 
| `TZ` | `UTC` | Container timezone (used for logs, local dates, and maintenance window) | 
| `WEB_PORT` | `8080` | Internal HTTP port for Gunicorn and the Docker healthcheck | 
| `URL_BASE` | *(empty)* | Optional subpath prefix (e.g., `/madness`). Leave blank for root hosting | 
| `SESSION_COOKIE_SECURE` | `0` | Set to `1` when serving exclusively over HTTPS behind a reverse proxy | 
| `TRUSTED_PROXIES` | *(empty)* | Comma-separated proxy IPs/CIDRs (e.g., `172.18.0.0/16`) trusted for `X-Forwarded-For` | 

## Reverse Proxy (Nginx)

M.A.D.N.E.S.S. does not use a separate API key for `/api/*`. Always protect the **entire** path (including `/api/`) with either built-in authentication or an upstream auth provider, and unpublish port `8080` so clients cannot bypass the proxy. Keep `proxy_read_timeout` at `150s` or higher so synchronous `yt-dlp` updates (120s timeout) do not trigger `504` errors.

### Subpath Example (`URL_BASE=/madness`)

```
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

  proxy_pass $upstream_proto://$upstream_app:$upstream_port;
  proxy_set_header Host $host;
  proxy_set_header X-Real-IP $remote_addr;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $scheme;
  proxy_redirect off;
  proxy_read_timeout 150s;
}

```

### Subdomain Example (leave `URL_BASE` unset)

```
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
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_redirect off;
    proxy_read_timeout 150s;
  }
}

```

## Configuration

All runtime settings are stored in MariaDB and managed via the **Settings** tab or `controller.bash config`:

| Category | Key Settings | 
| ----- | ----- | 
| **Web UI Auth** | `auth_enabled`, `auth_username` (password hashes & signing keys are stored internally and redacted from CLI/API output) | 
| **Cookies** | `cookie_file` (optional path to a Netscape-format cookie file; copied to `/media/tmp` before each run so the original is never modified) | 
| **MKV Defaults** | `default_video_audio_langs` (`original`, `all`, or language codes), `default_subtitle_languages` (`none`, `all`, or language codes), `default_subtitle_auto_fallback` (`0` / `1`) | 
| **Maintenance** | `maintenance_mode`, `maintenance_interval`, `maintenance_window_hour`, `maintenance_verify_fix`, `maintenance_update_metadata` | 
| **Log Retention** | `log_retention_days` (default `14`; `0` = keep forever), `job_retention_days` (default `90`; `0` = keep forever) | 
| **Scheduling & Throttling** | `output_verbosity` (`0`–`5`), `schedule_interval`, `cron_sleep`, `ytdlp_update_interval`, `throttle_min`, `throttle_max` | 
| **Plex Media Server** | `plex_scheme`, `plex_host`, `plex_port`, `plex_token`, `plex_machine_id`, `plex_video_library_id`, `plex_audio_library_id` | 
| **Notifications** | `discord_webhook_video`, `discord_webhook_audio`, `telegram_bot_id`, `telegram_channel_video`, `telegram_channel_audio`, `telegram_error_enabled`, `telegram_error_channel` | 

## CLI Reference

All operations are accessible inside the container via `controller.bash`:

```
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
  --url "https://media.example.com/@examplechannel" \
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
docker exec -u madness madness /madness/controller.bash run plex [full|full-art|<channel_id>|<file_id>|<playlist_id>]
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

## Disclaimer

M.A.D.N.E.S.S. is an independent, personal media archival and organization tool intended for archiving media from authorized sources. It is not affiliated with, endorsed by, or connected to Plex, `yt-dlp`, or any third-party media platform. Users are solely responsible for ensuring that their use of this software complies with all applicable copyright laws, content licenses, and the Terms of Service of any platforms they interact with.

## License

This project's source code is licensed under the [MIT License](LICENSE). Third-party tools and dependencies installed inside the container environment (such as `yt-dlp`, `FFmpeg`, `ImageMagick`, `MariaDB` client libraries, `Flask`, and `Alpine.js`) remain subject to their respective licenses.