#!/usr/bin/env bash
set -uo pipefail

################################################################################
# init_db.bash
# Initializes the MariaDB schema and default settings for M.A.D.N.E.S.S.
################################################################################

CONFIG_FILE="${CONFIG_DIR:-/config}/db.json"
MY_CNF="/tmp/.plex_dlp_my.cnf"

# Colors for logging
colorRed="\033[1;31m"
colorGreen="\033[1;32m"
colorYellow="\033[1;33m"
colorCyan="\033[1;36m"
colorReset="\033[0m"

function log_msg {
    local level="${1}"
    local msg="${2}"
    local tag
    case "${level}" in
        ERROR) tag="[${colorRed}error${colorReset}]" ;;
        WARN)  tag="[${colorYellow}warn${colorReset}] " ;;
        INFO)  tag="[${colorGreen}info${colorReset}] " ;;
        VERB)  tag="[${colorCyan}verb${colorReset}] " ;;
        *)     tag="[info] " ;;
    esac
    echo -e "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   ${tag} ${msg}"
}

function cleanup {
    rm -f "${MY_CNF}"
}
trap cleanup EXIT INT TERM

# 1. Dependency Check
for cmd in jq mariadb; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_msg "ERROR" "Missing required dependency: ${cmd}"
        exit 1
    fi
done

# 2. Validate /config/db.json
if [[ ! -f "${CONFIG_FILE}" ]]; then
    log_msg "WARN" "Database config not found at [${CONFIG_FILE}]. Creating template..."
    mkdir -p "${CONFIG_FILE%/*}"
    cat << 'EOF' > "${CONFIG_FILE}"
{
  "host": "mariadb",
  "port": 3306,
  "database": "madness",
  "user": "madness",
  "password": "CHANGE_ME"
}
EOF
    chmod 600 "${CONFIG_FILE}"
    log_msg "ERROR" "Template created at [${CONFIG_FILE}]. Please populate credentials and re-run."
    exit 1
fi

# 3. Parse credentials with jq
dbHost="$(jq -r '.host // empty' "${CONFIG_FILE}")"
dbPort="$(jq -r '.port // 3306' "${CONFIG_FILE}")"
dbName="$(jq -r '.database // empty' "${CONFIG_FILE}")"
dbUser="$(jq -r '.user // empty' "${CONFIG_FILE}")"
dbPass="$(jq -r '.password // empty' "${CONFIG_FILE}")"

if [[ -z "${dbHost}" || -z "${dbName}" || -z "${dbUser}" || -z "${dbPass}" ]]; then
    log_msg "ERROR" "Incomplete database configuration in [${CONFIG_FILE}]"
    exit 1
fi

# Validate database identifier to prevent SQL injection in CREATE DATABASE
if [[ ! "${dbName}" =~ ^[a-zA-Z0-9_]+$ ]]; then
    log_msg "ERROR" "Invalid database name [${dbName}]. Only alphanumeric and underscores allowed."
    exit 1
fi

# 4. Write temporary MariaDB client config (avoids password on CLI / process list)
[[ "${dbPort}" =~ ^[0-9]+$ ]] || dbPort=3306
_cnf_esc() {
    local v="${1:-}"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '%s' "${v}"
}
{
    printf '[client]\n'
    printf 'host="%s"\n' "$(_cnf_esc "${dbHost}")"
    printf 'port=%s\n' "${dbPort}"
    printf 'user="%s"\n' "$(_cnf_esc "${dbUser}")"
    printf 'password="%s"\n' "$(_cnf_esc "${dbPass}")"
    printf 'default-character-set=utf8mb4\n'
} > "${MY_CNF}"
chmod 600 "${MY_CNF}"

# 5. Verify Database Connectivity (retry briefly on cold host/container boot)
log_msg "INFO" "Testing connection to MariaDB at [${dbHost}:${dbPort}]..."
dbReady=0
for attempt in $(seq 1 15); do
    if mariadb --defaults-extra-file="${MY_CNF}" -e "SELECT 1;" >/dev/null 2>&1; then
        dbReady=1
        break
    fi
    if [[ "${attempt}" -lt 15 ]]; then
        log_msg "WARN" "MariaDB not ready yet (attempt ${attempt}/15) -- Retrying in 2s..."
        sleep 2
    fi
done
if [[ "${dbReady}" -ne 1 ]]; then
    log_msg "ERROR" "Unable to connect to MariaDB server at [${dbHost}:${dbPort}] with user [${dbUser}]"
    exit 1
fi
log_msg "INFO" "Connected to MariaDB successfully."

# 6. Create Database & Schema
log_msg "INFO" "Initializing database [${dbName}] and verifying tables..."

mariadb --defaults-extra-file="${MY_CNF}" << EOF
CREATE DATABASE IF NOT EXISTS \`${dbName}\`
    CHARACTER SET utf8mb4
    COLLATE utf8mb4_unicode_ci;

USE \`${dbName}\`;

-- =============================================================================
-- Table 1: settings (Global configuration & cached Plex metadata)
-- =============================================================================
CREATE TABLE IF NOT EXISTS settings (
    setting_key VARCHAR(64) PRIMARY KEY,
    setting_value TEXT NULL,
    description VARCHAR(255) NULL,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB;

-- =============================================================================
-- Table 2: channels (channel metadata & Plex rating keys)
-- =============================================================================
CREATE TABLE IF NOT EXISTS channels (
    channel_id CHAR(24) PRIMARY KEY,
    handle VARCHAR(100) NULL,
    name VARCHAR(255) NOT NULL,
    name_safe VARCHAR(255) NOT NULL,
    created_epoch BIGINT UNSIGNED NOT NULL,
    sub_count BIGINT UNSIGNED DEFAULT 0,
    vid_count INT UNSIGNED DEFAULT 0,
    view_count BIGINT UNSIGNED DEFAULT 0,
    country VARCHAR(64) NULL,
    custom_url VARCHAR(255) NULL,
    description MEDIUMTEXT NULL,
    dir_path VARCHAR(512) NOT NULL,
    image_url TEXT NULL,
    banner_url TEXT NULL,
    video_rating_key INT UNSIGNED NULL,
    audio_rating_key INT UNSIGNED NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB;

-- =============================================================================
-- Table 3: sources (Configured channels, playlists, or individual videos)
-- =============================================================================
CREATE TABLE IF NOT EXISTS sources (
    source_id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    name VARCHAR(128) NOT NULL,
    source_type ENUM('channel', 'playlist', 'video') NOT NULL,
    target_id VARCHAR(64) NOT NULL,
    source_url VARCHAR(512) NOT NULL,
    enabled TINYINT(1) NOT NULL DEFAULT 1,
    max_videos INT UNSIGNED NULL,
    reverse_playlist TINYINT(1) NOT NULL DEFAULT 0,
    -- Ordered from least permissive to most permissive for SQL MAX() evaluation
    video_resolution ENUM('none','import','144','240','360','480','720','1080','1440','2160','4320','original') NOT NULL DEFAULT 'original',
    video_audio_langs VARCHAR(255) NULL,
    mark_watched TINYINT(1) NOT NULL DEFAULT 0,
    allow_shorts TINYINT(1) NOT NULL DEFAULT 0,
    allow_live TINYINT(1) NOT NULL DEFAULT 0,
    regex_include VARCHAR(512) NULL,
    regex_exclude VARCHAR(512) NULL,
    subtitle_languages VARCHAR(255) NULL,
    subtitle_auto_fallback TINYINT(1) NULL,
    sb_video_mode ENUM('disable', 'mark', 'remove') NOT NULL DEFAULT 'disable',
    sb_video_required TINYINT(1) NOT NULL DEFAULT 0,
    sb_video_flags VARCHAR(255) DEFAULT 'all',
    audio_format ENUM('opus', 'mp3') NULL,
    sb_audio_mode ENUM('disable', 'remove') NOT NULL DEFAULT 'disable',
    sb_audio_required TINYINT(1) NOT NULL DEFAULT 0,
    sb_audio_flags VARCHAR(255) DEFAULT 'all',
    last_indexed_at DATETIME NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uq_source_target (source_type, target_id),
    INDEX idx_enabled (enabled)
) ENGINE=InnoDB;

-- Upgrade existing sources tables in place
ALTER TABLE sources
    ADD COLUMN IF NOT EXISTS video_audio_langs VARCHAR(255) NULL AFTER video_resolution,
    ADD COLUMN IF NOT EXISTS subtitle_auto_fallback TINYINT(1) NULL AFTER subtitle_languages;

-- =============================================================================
-- Table 4: media (Current active state of every indexed video/audio item)
-- =============================================================================
CREATE TABLE IF NOT EXISTS media (
    file_id CHAR(11) PRIMARY KEY,
    channel_id CHAR(24) NOT NULL,
    title VARCHAR(512) NOT NULL,
    title_safe VARCHAR(512) NOT NULL,
    description MEDIUMTEXT NULL,
    upload_epoch BIGINT UNSIGNED NOT NULL,
    upload_year SMALLINT UNSIGNED NOT NULL,
    year_index SMALLINT UNSIGNED NOT NULL,
    previous_year_index SMALLINT UNSIGNED NULL,
    thumbnail_url TEXT NULL,
    media_type ENUM('video','short','waslive','live','members_only','hidden_broadcast','normal_private','short_private','video_age_gated','short_age_gated') NOT NULL DEFAULT 'video',
    is_available TINYINT(1) NOT NULL DEFAULT 1,
    sb_available ENUM('unchecked','found','not_found') NOT NULL DEFAULT 'unchecked',
    sb_checked_at DATETIME NULL,
    video_status ENUM('queued','downloaded','failed','skipped','filtered','pruned','ignore','waiting','processing','sb_wait','import','import_failed') NOT NULL DEFAULT 'queued',
    video_error MEDIUMTEXT NULL,
    video_resolution VARCHAR(16) NULL,
    video_dimensions VARCHAR(32) NULL,
    video_ext VARCHAR(16) NULL,
    audio_status ENUM('none','queued','downloaded','failed','skipped','sb_wait','import','import_failed') NOT NULL DEFAULT 'none',
    audio_error MEDIUMTEXT NULL,
    audio_format VARCHAR(16) NULL,
    import_path_video VARCHAR(1024) NULL,
    import_path_audio VARCHAR(1024) NULL,
    video_rating_key INT UNSIGNED NULL,
    album_rating_key INT UNSIGNED NULL,
    cached_watch_status VARCHAR(32) NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    INDEX idx_season_order (channel_id, upload_year, upload_epoch),
    INDEX idx_video_status (video_status),
    INDEX idx_audio_status (audio_status),
    INDEX idx_reindex (previous_year_index),
    CONSTRAINT fk_media_channel FOREIGN KEY (channel_id) REFERENCES channels(channel_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- Upgrade existing media tables in place
ALTER TABLE media
    ADD COLUMN IF NOT EXISTS video_resolution VARCHAR(16) NULL AFTER video_error,
    ADD COLUMN IF NOT EXISTS video_dimensions VARCHAR(32) NULL AFTER video_resolution,
    ADD COLUMN IF NOT EXISTS video_ext VARCHAR(16) NULL AFTER video_dimensions,
    ADD COLUMN IF NOT EXISTS audio_format VARCHAR(16) NULL AFTER audio_error,
    MODIFY COLUMN media_type ENUM('video','short','waslive','live','members_only','hidden_broadcast','normal_private','short_private','video_age_gated','short_age_gated') NOT NULL DEFAULT 'video';

-- =============================================================================
-- Table 5: media_sources (Many-to-Many link between media items and sources)
-- =============================================================================
CREATE TABLE IF NOT EXISTS media_sources (
    file_id CHAR(11) NOT NULL,
    source_id INT UNSIGNED NOT NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (file_id, source_id),
    INDEX idx_source_id (source_id),
    CONSTRAINT fk_ms_media FOREIGN KEY (file_id) REFERENCES media(file_id) ON DELETE CASCADE,
    CONSTRAINT fk_ms_source FOREIGN KEY (source_id) REFERENCES sources(source_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- =============================================================================
-- Table 6: media_history (Audit trail of metadata & status changes)
-- =============================================================================
CREATE TABLE IF NOT EXISTS media_history (
    history_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    file_id CHAR(11) NOT NULL,
    field_name ENUM('title','description','thumbnail_url','media_type','is_available','year_index','video_status') NOT NULL,
    old_value MEDIUMTEXT NULL,
    new_value MEDIUMTEXT NULL,
    changed_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_history_file (file_id, changed_at),
    CONSTRAINT fk_history_media FOREIGN KEY (file_id) REFERENCES media(file_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- =============================================================================
-- Table 7: playlists (playlist metadata & Plex rating keys)
-- =============================================================================
CREATE TABLE IF NOT EXISTS playlists (
    playlist_id VARCHAR(64) PRIMARY KEY,
    source_id INT UNSIGNED NULL,
    visibility ENUM('public', 'private') NOT NULL DEFAULT 'public',
    title VARCHAR(255) NOT NULL,
    description MEDIUMTEXT NULL,
    image_url TEXT NULL,
    plex_rating_key INT UNSIGNED NULL,
    plex_audio_rating_key INT UNSIGNED NULL,
    needs_plex_sync TINYINT(1) NOT NULL DEFAULT 0,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_playlist_source FOREIGN KEY (source_id) REFERENCES sources(source_id) ON DELETE SET NULL
) ENGINE=InnoDB;

-- =============================================================================
-- Table 8: playlist_items (Ordering of videos inside playlists)
-- =============================================================================
CREATE TABLE IF NOT EXISTS playlist_items (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    playlist_id VARCHAR(64) NOT NULL,
    file_id CHAR(11) NOT NULL,
    playlist_index INT UNSIGNED NOT NULL,
    is_present TINYINT(1) NOT NULL DEFAULT 1,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uq_playlist_file (playlist_id, file_id),
    INDEX idx_playlist_order (playlist_id, is_present, playlist_index),
    CONSTRAINT fk_pi_playlist FOREIGN KEY (playlist_id) REFERENCES playlists(playlist_id) ON DELETE CASCADE,
    CONSTRAINT fk_pi_media FOREIGN KEY (file_id) REFERENCES media(file_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- =============================================================================
-- Table 9: subtitles (Tracks downloaded subtitle languages per video)
-- =============================================================================
CREATE TABLE IF NOT EXISTS subtitles (
    sub_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    file_id CHAR(11) NOT NULL,
    lang_code VARCHAR(32) NOT NULL,
    track_type ENUM('standard', 'asr', 'none') NOT NULL DEFAULT 'standard',
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uq_file_lang (file_id, lang_code),
    CONSTRAINT fk_sub_media FOREIGN KEY (file_id) REFERENCES media(file_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- =============================================================================
-- Table 10: jobs (Task queue & execution history)
-- =============================================================================
CREATE TABLE IF NOT EXISTS jobs (
    job_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    task_type ENUM('full_run','index_source','download_video','download_audio','sync_plex','prune_media','update_metadata','verify_media','import_media','maintenance') NOT NULL,
    target_id VARCHAR(64) NULL,
    triggered_by ENUM('scheduler', 'cli', 'webui') NOT NULL DEFAULT 'cli',
    status ENUM('pending', 'running', 'completed', 'failed', 'cancelled') NOT NULL DEFAULT 'pending',
    pid INT UNSIGNED NULL,
    started_at DATETIME NULL,
    finished_at DATETIME NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_job_status (status, created_at)
) ENGINE=InnoDB;

-- Ensure existing jobs tables support the 'maintenance' task_type
ALTER TABLE jobs
    MODIFY COLUMN task_type ENUM('full_run','index_source','download_video','download_audio','sync_plex','prune_media','update_metadata','verify_media','import_media','maintenance') NOT NULL;

-- =============================================================================
-- Table 11: job_logs (Granular log lines attached to jobs)
-- =============================================================================
CREATE TABLE IF NOT EXISTS job_logs (
    log_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    job_id BIGINT UNSIGNED NULL,
    log_level TINYINT UNSIGNED NOT NULL,
    script_name VARCHAR(64) NOT NULL,
    message MEDIUMTEXT NOT NULL,
    created_at DATETIME(3) DEFAULT CURRENT_TIMESTAMP(3),
    INDEX idx_log_job (job_id, log_level),
    INDEX idx_log_created (created_at),
    CONSTRAINT fk_log_job FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Upgrade existing job_logs tables with created_at index for fast log pruning
ALTER TABLE job_logs
    ADD INDEX IF NOT EXISTS idx_log_created (created_at);

-- =============================================================================
-- Table 12: source_catalog (Cached flat-playlist items for Web UI rule preview)
-- =============================================================================
CREATE TABLE IF NOT EXISTS source_catalog (
    source_id INT UNSIGNED NOT NULL,
    file_id CHAR(11) NOT NULL,
    feed_type ENUM('videos','shorts','streams','playlist','single') NOT NULL DEFAULT 'videos',
    position_index INT UNSIGNED NOT NULL,
    title VARCHAR(512) NOT NULL,
    is_present TINYINT(1) NOT NULL DEFAULT 1,
    discovered_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (source_id, file_id),
    INDEX idx_source_pos (source_id, is_present, position_index),
    CONSTRAINT fk_sc_source FOREIGN KEY (source_id) REFERENCES sources(source_id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- =============================================================================
-- Seed Default Settings (INSERT IGNORE preserves existing user values)
-- =============================================================================
INSERT IGNORE INTO settings (setting_key, setting_value, description) VALUES
    ('setup_completed', '0', 'Whether the initial Web UI setup wizard has been completed (0 or 1)'),
    ('auth_enabled', '0', 'Require username and password login for the Web UI and API (0 or 1)'),
    ('auth_username', NULL, 'Admin username for Web UI authentication'),
    ('auth_password_hash', NULL, 'Hashed admin password for Web UI authentication'),
    ('auth_secret_key', NULL, 'Secret key used to sign Web UI session cookies'),
    ('cookie_file', '/config/cookie.txt', 'Path inside the container to the Netscape-format cookies file'),
    ('output_verbosity', '3', 'Log verbosity level (0=Quiet, 1=Error, 2=Warn, 3=Info, 4=Verbose, 5=Debug)'),
    ('schedule_interval', '900', 'Seconds between automated pipeline runs (900 = 15m; 0 = disable)'),
    ('cron_sleep', '900', 'Maximum random sleep before scheduled runs (0 to disable)'),
    ('ytdlp_update_interval', '14400', 'Seconds between automatic yt-dlp updates (14400 = 4h; 0 = disable)'),
    ('log_retention_days', '14', 'Days to keep granular job_logs entries (0 = keep forever)'),
    ('job_retention_days', '90', 'Days to keep finished job history rows (0 = keep forever)'),
    ('throttle_min', '30', 'Minimum seconds to sleep between yt-dlp downloads'),
    ('throttle_max', '120', 'Maximum seconds to sleep between yt-dlp downloads'),
    ('default_video_audio_langs', 'original', 'Default video audio tracks to embed in MKV (original, all, or space-separated lang codes e.g. en fr)'),
    ('default_subtitle_languages', 'all', 'Default subtitles to embed in MKV (none, all, or space-separated lang codes e.g. en es)'),
    ('default_subtitle_auto_fallback', '0', 'Fallback to auto-generated captions for specific requested subtitle languages when manual subs are missing (0=Off, 1=On)'),
    ('maintenance_mode', '0', 'Manual maintenance pause toggle (1 = pause indexing and downloading)'),
    ('maintenance_interval', '604800', 'Seconds between scheduled maintenance runs (604800 = 7d; 0 = disable)'),
    ('maintenance_window_hour', '3', 'Preferred local hour (0-23) to run scheduled maintenance (blank = any hour)'),
    ('maintenance_verify_fix', '1', 'Run verifier with --fix during maintenance (1 = auto-fix, 0 = report only)'),
    ('maintenance_update_metadata', '1', 'Refresh upstream metadata and artwork during maintenance (1 = yes, 0 = no)'),
    ('maintenance_last_run', NULL, 'Unix epoch timestamp of the last completed maintenance run'),
    ('plex_scheme', 'https', 'HTTP scheme for Plex Media Server (http or https)'),
    ('plex_host', 'plex', 'Hostname or IP address of Plex Media Server'),
    ('plex_port', '32400', 'Port of Plex Media Server'),
    ('plex_token', NULL, 'Plex X-Plex-Token authentication string'),
    ('plex_machine_id', NULL, 'Cached Plex Server Machine Identifier'),
    ('plex_video_library_id', NULL, 'Cached Plex TV Show Library section ID'),
    ('plex_audio_library_id', NULL, 'Cached Plex Music Library section ID'),
    ('discord_webhook_video', NULL, 'Discord Webhook URL for video download notifications'),
    ('discord_webhook_audio', NULL, 'Discord Webhook URL for audio download notifications'),
    ('telegram_bot_id', NULL, 'Telegram Bot token for notifications'),
    ('telegram_channel_video', NULL, 'Telegram Chat/Thread ID for video notifications'),
    ('telegram_channel_audio', NULL, 'Telegram Chat/Thread ID for audio notifications'),
    ('telegram_error_enabled', '0', 'Send error notifications to Telegram (0 or 1)'),
    ('telegram_error_channel', NULL, 'Telegram Chat ID for error notifications');
EOF

if [[ "${?}" -eq 0 ]]; then
    log_msg "INFO" "Database [${dbName}] initialized and verified successfully."
else
    log_msg "ERROR" "Database initialization failed."
    exit 1
fi