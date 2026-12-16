#!/usr/bin/env bash
set -uo pipefail

################################################################################
# controller.bash
# Master CLI, Config Manager, & Job/Daemon Runner for M.A.D.N.E.S.S.
################################################################################

appVersion="1.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

function show_help {
    cat << 'EOF'
M.A.D.N.E.S.S. Controller CLI

Usage:
  ./controller.bash config list
  ./controller.bash config set <setting_key> <value>

  ./controller.bash auth status                     # Shows Web UI authentication status
  ./controller.bash auth enable                     # Re-enables Web UI authentication (requires existing credentials)
  ./controller.bash auth disable                    # Disables Web UI authentication (lockout recovery)
  ./controller.bash auth reset [username] [pass]    # Sets/resets admin username & password and rotates session key
  ./controller.bash setup [status|reset|complete]   # Checks, re-triggers, or completes the Web UI setup wizard

  ./controller.bash source add --name "Name" --url "URL" [options]
  ./controller.bash source update <source_id> [options]   # Partial update (omitted options preserved)
      Options: [--source-id <ID>] --res <R> --video-audio-langs <original|all|langs>
               --subs <none|all|langs> --subs-auto <0|1|inherit> --max-videos <N>
               --[no-]reverse --[no-]shorts --[no-]live --[no-]mark-watched
               --include-regex <R> --exclude-regex <R> --audio <opus|mp3|none>
               --sb-video <disable|mark|remove> --[no-]sb-video-req --sb-video-flags <cats>
               --sb-audio <disable|remove> --[no-]sb-audio-req --sb-audio-flags <cats>
  ./controller.bash source list
  ./controller.bash source enable <source_id>
  ./controller.bash source disable <source_id>
  ./controller.bash source delete <source_id>

  ./controller.bash preview <source_id> [--max-videos N] [--include-regex "R"] [--exclude-regex "R"] [--limit N]
  ./controller.bash cookie [check]                  # Validates /config/cookie.txt format, expiry & live auth
  ./controller.bash ignore <file_id>
  ./controller.bash maintenance [on|off|status|run] # Controls maintenance mode or runs full maintenance cycle

  ./controller.bash run all
  ./controller.bash run index [source_id]
  ./controller.bash run index-cache [source_id]
  ./controller.bash run reindex
  ./controller.bash run download-video [file_id]
  ./controller.bash run download-audio [file_id]
  ./controller.bash run prune [source_id]
  ./controller.bash run prune-logs                  # Prunes old job_logs & finished jobs per retention settings
  ./controller.bash run plex [full|full-art|id]     # Syncs metadata, artwork, watch status & playlists with Plex
  ./controller.bash run verify [--fix]
  ./controller.bash run update-metadata [id|all]    # Refreshes channel or video metadata, renames & artwork
  ./controller.bash run update-ytdlp                # Updates yt-dlp binary to latest release
  ./controller.bash run maintenance                 # Runs full maintenance (verify, metadata, Plex full sync, log prune)
  ./controller.bash run import </path/to/dir>

  ./controller.bash queue <task_type> [target_id]   # Queues a pending job for the daemon
  ./controller.bash daemon                          # Starts the background scheduler & job worker loop

  ./controller.bash status
  ./controller.bash history [file_id]
  ./controller.bash jobs [limit]
  ./controller.bash logs <job_id>
EOF
}

function resolve_source_url {
    local input_url="${1:-}"
    input_url="${input_url#"${input_url%%[![:space:]]*}"}"
    input_url="${input_url%"${input_url##*[![:space:]]}"}"
    input_url="${input_url%%#*}"

    local stripped="${input_url#http://}"
    stripped="${stripped#https://}"
    stripped="${stripped#www.}"
    stripped="${stripped#m.}"
    stripped="${stripped#music.}"

    local cookieOpts=()
    if [[ -f "${COOKIE_FILE}" && -r "${COOKIE_FILE}" ]]; then
        cp "${COOKIE_FILE}" "${tmpDir}/.resolve_cookie.txt"
        chmod 600 "${tmpDir}/.resolve_cookie.txt"
        cookieOpts=(--cookies "${tmpDir}/.resolve_cookie.txt")
    fi

    local lookupUrl="" lookupLabel=""
    if [[ "${stripped}" =~ ^youtu\.be/([A-Za-z0-9_-]{11})([/?&]|$) ]]; then
        RESOLVED_TYPE="video"
        RESOLVED_ID="${BASH_REMATCH[1]}"
        RESOLVED_URL="https://www.youtube.com/watch?v=${RESOLVED_ID}"
        return 0
    elif [[ "${stripped}" =~ ^youtube\.com/(shorts|live|embed)/([A-Za-z0-9_-]{11})([/?&]|$) ]]; then
        RESOLVED_TYPE="video"
        RESOLVED_ID="${BASH_REMATCH[2]}"
        RESOLVED_URL="https://www.youtube.com/watch?v=${RESOLVED_ID}"
        return 0
    elif [[ "${stripped}" =~ ^youtube\.com/watch\?([^#]*&)?v=([A-Za-z0-9_-]{11})(&|$) ]]; then
        RESOLVED_TYPE="video"
        RESOLVED_ID="${BASH_REMATCH[2]}"
        RESOLVED_URL="https://www.youtube.com/watch?v=${RESOLVED_ID}"
        return 0
    elif [[ "${stripped}" =~ ^youtube\.com/playlist\?([^#]*&)?list=([A-Za-z0-9_-]+)(&|$) ]]; then
        RESOLVED_TYPE="playlist"
        RESOLVED_ID="${BASH_REMATCH[2]}"
        RESOLVED_URL="https://www.youtube.com/playlist?list=${RESOLVED_ID}"
        return 0
    elif [[ "${stripped}" =~ ^youtube\.com/channel/(UC[A-Za-z0-9_-]{22})([/?&]|$) ]]; then
        RESOLVED_TYPE="channel"
        RESOLVED_ID="${BASH_REMATCH[1]}"
        RESOLVED_URL="https://www.youtube.com/channel/${RESOLVED_ID}"
        return 0
    elif [[ "${stripped}" =~ ^youtube\.com/@([^/?&#]+) ]]; then
        lookupLabel="@${BASH_REMATCH[1]}"
        lookupUrl="https://www.youtube.com/@${BASH_REMATCH[1]}"
    elif [[ "${stripped}" =~ ^youtube\.com/(c|user)/([^/?&#]+) ]]; then
        lookupLabel="/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
        lookupUrl="https://www.youtube.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    else
        printOutput "1" "Unrecognized source URL format: ${input_url}"
        return 1
    fi

    printOutput "3" "Resolving [${lookupLabel}] to canonical Channel ID via yt-dlp..."
    local chanId
    chanId="$(yt-dlp "${cookieOpts[@]}" --no-warnings -J --playlist-items 0 "${lookupUrl}" 2>/dev/null | jq -r '.channel_id // .uploader_id // empty')"
    if is_valid_channel_id "${chanId}"; then
        RESOLVED_TYPE="channel"
        RESOLVED_ID="${chanId}"
        RESOLVED_URL="https://www.youtube.com/channel/${RESOLVED_ID}"
        printOutput "3" "Resolved [${lookupLabel}] -> [${RESOLVED_ID}]"
        return 0
    else
        printOutput "1" "Failed to resolve [${lookupLabel}] to a valid Channel ID"
        return 1
    fi
}

function cmd_config {
    local subcmd="${1:-list}"
    shift || true

    case "${subcmd}" in
        list)
            mariadb --defaults-extra-file="${MY_CNF}" -t -e "
                SELECT setting_key AS Setting_Key,
                       CASE
                           WHEN setting_key IN ('auth_password_hash', 'auth_secret_key') AND setting_value IS NOT NULL THEN '<REDACTED>'
                           ELSE COALESCE(LEFT(setting_value, 45), '<NULL>')
                       END AS Value,
                       description AS Description
                FROM settings ORDER BY setting_key ASC;"
            ;;
        set)
            local k="${1:-}"
            local v="${2:-}"
            if [[ -z "${k}" ]]; then
                printOutput "1" "Usage: ./controller.bash config set <setting_key> <value>"
                exit 1
            fi
            if [[ -z "${v}" || "${v}" == "NULL" || "${v}" == "null" ]]; then
                db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('$(sql_esc "${k}")', NULL)
                          ON DUPLICATE KEY UPDATE setting_value = NULL;"
                printOutput "3" "Cleared setting [${k}] -> NULL"
            else
                case "${k}" in
                    default_video_audio_langs)
                        if ! v="$(normalize_lang_spec "audio" "${v}" "original")"; then
                            printOutput "1" "Invalid value for default_video_audio_langs. Use 'original', 'all', or language codes like 'en fr'."
                            exit 1
                        fi
                        ;;
                    default_subtitle_languages)
                        if ! v="$(normalize_lang_spec "subs" "${v}" "none")"; then
                            printOutput "1" "Invalid value for default_subtitle_languages. Use 'none', 'all', or language codes like 'en es'."
                            exit 1
                        fi
                        ;;
                    default_subtitle_auto_fallback)
                        case "${v,,}" in
                            1|true|yes|on)  v="1" ;;
                            0|false|no|off) v="0" ;;
                            *)
                                printOutput "1" "Invalid value for default_subtitle_auto_fallback. Use '0' or '1'."
                                exit 1
                                ;;
                        esac
                        ;;
                esac
                db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('$(sql_esc "${k}")', '$(sql_esc "${v}")')
                          ON DUPLICATE KEY UPDATE setting_value = '$(sql_esc "${v}")';"
                printOutput "3" "Updated setting [${k}] -> [${v}]"
            fi
            ;;
        *)
            printOutput "1" "Unknown config subcommand: ${subcmd}"
            exit 1
            ;;
    esac
}

function _detect_web_python {
    local pyBin="python3"
    local gunPath
    gunPath="$(command -v gunicorn 2>/dev/null || true)"
    if [[ -n "${gunPath}" && -r "${gunPath}" ]]; then
        local shebang
        shebang="$(head -n 1 "${gunPath}" 2>/dev/null || true)"
        if [[ "${shebang}" == "#!"* ]]; then
            local cand="${shebang#\#!}"
            cand="${cand%% *}"
            [[ -x "${cand}" && "${cand}" != "/usr/bin/env" ]] && pyBin="${cand}"
        fi
    fi
    printf "%s" "${pyBin}"
}

function cmd_auth {
    local subcmd="${1:-status}"
    shift || true

    case "${subcmd}" in
        status)
            local aEn aUser aHasPw sDone
            aEn="$(get_setting "auth_enabled" "0")"
            aUser="$(get_setting "auth_username" "")"
            aHasPw="$(db_query "SELECT IF(setting_value IS NOT NULL AND setting_value != '', 'set', 'unset') FROM settings WHERE setting_key = 'auth_password_hash' LIMIT 1;")"
            sDone="$(get_setting "setup_completed" "0")"
            echo "=== Web UI Authentication Status ==="
            echo "  Setup Completed : ${sDone}"
            echo "  Auth Enabled    : ${aEn}"
            echo "  Username        : ${aUser:-<not set>}"
            echo "  Password Hash   : ${aHasPw:-unset}"
            ;;
        disable)
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('auth_enabled', '0')
                      ON DUPLICATE KEY UPDATE setting_value = '0';"
            printOutput "3" "Web UI authentication DISABLED. Anyone who can reach the Web UI has full access."
            ;;
        enable)
            local aUser aHash
            aUser="$(get_setting "auth_username" "")"
            aHash="$(get_setting "auth_password_hash" "")"
            if [[ -z "${aUser}" || -z "${aHash}" ]]; then
                printOutput "1" "Cannot enable auth: username/password not configured. Run: ./controller.bash auth reset"
                exit 1
            fi
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('auth_enabled', '1')
                      ON DUPLICATE KEY UPDATE setting_value = '1';"
            printOutput "3" "Web UI authentication ENABLED for user [${aUser}]."
            ;;
        reset)
            local newUser="${1:-}"
            local newPass="${2:-}"
            local curUser
            curUser="$(get_setting "auth_username" "admin")"
            [[ -z "${curUser}" ]] && curUser="admin"

            if [[ -z "${newUser}" ]]; then
                read -rp "Admin username [${curUser}]: " newUser
                [[ -z "${newUser}" ]] && newUser="${curUser}"
            fi
            if [[ -z "${newPass}" ]]; then
                read -rsp "New password (min 8 chars): " newPass
                echo ""
                local confirmPass=""
                read -rsp "Confirm password: " confirmPass
                echo ""
                if [[ "${newPass}" != "${confirmPass}" ]]; then
                    printOutput "1" "Passwords do not match."
                    exit 1
                fi
            fi

            if [[ "${#newPass}" -lt 8 ]]; then
                printOutput "1" "Password must be at least 8 characters."
                exit 1
            fi

            local pyBin hashAndKey pwHash newSecret
            pyBin="$(_detect_web_python)"
            hashAndKey="$(MADNESS_NEW_PW="${newPass}" "${pyBin}" -c '
import os, secrets
from werkzeug.security import generate_password_hash
print(generate_password_hash(os.environ["MADNESS_NEW_PW"]))
print(secrets.token_hex(32))
' 2>/dev/null || true)"

            pwHash="$(sed -n '1p' <<<"${hashAndKey}")"
            newSecret="$(sed -n '2p' <<<"${hashAndKey}")"
            if [[ -z "${pwHash}" || -z "${newSecret}" ]]; then
                printOutput "1" "Failed to generate password hash via ${pyBin} (is werkzeug installed?)."
                exit 1
            fi

            db_query "INSERT INTO settings (setting_key, setting_value) VALUES
                        ('auth_username', '$(sql_esc "${newUser}")'),
                        ('auth_password_hash', '$(sql_esc "${pwHash}")'),
                        ('auth_secret_key', '$(sql_esc "${newSecret}")'),
                        ('auth_enabled', '1')
                      ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value);"
            printOutput "3" "Updated credentials for [${newUser}], enabled Web UI auth, and invalidated prior sessions."
            ;;
        *)
            printOutput "1" "Usage: ./controller.bash auth [status|enable|disable|reset [username] [password]]"
            exit 1
            ;;
    esac
}

function cmd_setup {
    local subcmd="${1:-status}"
    shift || true

    case "${subcmd}" in
        status)
            local sDone
            sDone="$(get_setting "setup_completed" "0")"
            echo "=== Initial Setup Status ==="
            echo "  db.json exists  : $([[ -f "${CONFIG_DIR:-/config}/db.json" ]] && echo 'yes' || echo 'no')"
            echo "  setup_completed : ${sDone}"
            ;;
        reset)
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('setup_completed', '0')
                      ON DUPLICATE KEY UPDATE setting_value = '0';"
            printOutput "3" "Marked setup_completed = 0. Visit the Web UI to re-run the setup wizard (existing settings preserved)."
            ;;
        complete)
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('setup_completed', '1')
                      ON DUPLICATE KEY UPDATE setting_value = '1';"
            printOutput "3" "Marked setup_completed = 1."
            ;;
        *)
            printOutput "1" "Usage: ./controller.bash setup [status|reset|complete]"
            exit 1
            ;;
    esac
}

function _require_opt_val {
    local opt="${1}" argc="${2}"
    if (( argc < 2 )); then
        printOutput "1" "Option [${opt}] requires a value."
        exit 1
    fi
}

function _normalize_sb_flags_cli {
    local raw="${1:-}"
    local optName="${2:-sb-flags}"
    local norm
    norm="$(printf "%s" "${raw}" | tr '[:upper:]' '[:lower:]' | tr ' \t,' ',' | tr -s ',' | sed 's/^,//; s/,$//')"
    [[ -z "${norm}" ]] && norm="all"
    if ! [[ "${norm}" =~ ^-?[a-z_]+(,-?[a-z_]+)*$ ]] || (( ${#norm} > 255 )); then
        printOutput "1" "Invalid ${optName} value [${raw}]. Use comma-separated SponsorBlock categories (<=255 chars, e.g. all, default, sponsor,selfpromo)."
        return 1
    fi
    printf "%s" "${norm}"
}

function release_unrequired_sb_wait {
    local -a vidRows=() audRows=()
    local row fId hasVid hasAud relV=0 relA=0

    readarray -t vidRows < <(db_query "
        SELECT m.file_id,
               MAX(CASE WHEN s.video_resolution != 'none' THEN 1 ELSE 0 END)
        FROM media m
        JOIN media_sources ms ON m.file_id = ms.file_id
        JOIN sources s ON ms.source_id = s.source_id AND s.enabled = 1
        WHERE m.video_status = 'sb_wait'
        GROUP BY m.file_id
        HAVING MAX(CASE WHEN s.sb_video_mode != 'disable' AND s.sb_video_required = 1 THEN 1 ELSE 0 END) = 0;")
    for row in "${vidRows[@]}"; do
        [[ -z "${row}" ]] && continue
        IFS=$'\t' read -r fId hasVid <<<"${row}"
        if [[ "${hasVid}" == "1" ]]; then
            log_media_history "${fId}" "video_status" "sb_wait" "queued"
            db_query "UPDATE media SET video_status = 'queued', video_error = NULL WHERE file_id = '$(sql_esc "${fId}")' AND video_status = 'sb_wait';"
            (( ++relV ))
        else
            log_media_history "${fId}" "video_status" "sb_wait" "skipped"
            db_query "UPDATE media SET video_status = 'skipped', video_error = 'Video resolution set to none' WHERE file_id = '$(sql_esc "${fId}")' AND video_status = 'sb_wait';"
        fi
    done

    readarray -t audRows < <(db_query "
        SELECT m.file_id,
               MAX(CASE WHEN s.audio_format IS NOT NULL THEN 1 ELSE 0 END)
        FROM media m
        JOIN media_sources ms ON m.file_id = ms.file_id
        JOIN sources s ON ms.source_id = s.source_id AND s.enabled = 1
        WHERE m.audio_status = 'sb_wait'
        GROUP BY m.file_id
        HAVING MAX(CASE WHEN s.sb_audio_mode = 'remove' AND s.sb_audio_required = 1 THEN 1 ELSE 0 END) = 0;")
    for row in "${audRows[@]}"; do
        [[ -z "${row}" ]] && continue
        IFS=$'\t' read -r fId hasAud <<<"${row}"
        if [[ "${hasAud}" == "1" ]]; then
            db_query "UPDATE media SET audio_status = 'queued', audio_error = NULL WHERE file_id = '$(sql_esc "${fId}")' AND audio_status = 'sb_wait';"
            (( ++relA ))
        else
            db_query "UPDATE media SET audio_status = 'none', audio_error = NULL WHERE file_id = '$(sql_esc "${fId}")' AND audio_status = 'sb_wait';"
        fi
    done

    if (( relV > 0 || relA > 0 )); then
        printOutput "3" "Released unrequired sb_wait items -> queued (video: ${relV}, audio: ${relA})."
    fi
}

function cmd_source {
    local subcmd="${1:-list}"
    shift || true

    case "${subcmd}" in
        add)
            local edit_id="" name="" url="" res="original" vid_audio="" max_vids=""
            local shorts=0 live=0 watched=0 reverse=0
            local inc_regex="" exc_regex="" subs="" subs_auto=""
            local sb_vid="disable" sb_vid_req=0 sb_vid_flags="all"
            local audio_fmt="" sb_aud="disable" sb_aud_req=0 sb_aud_flags="all"

            while [[ $# -gt 0 ]]; do
                case "${1}" in
                    --source-id)         _require_opt_val "${1}" "$#"; edit_id="${2}"; shift 2 ;;
                    --name)              _require_opt_val "${1}" "$#"; name="${2}"; shift 2 ;;
                    --url)               _require_opt_val "${1}" "$#"; url="${2}"; shift 2 ;;
                    --res)               _require_opt_val "${1}" "$#"; res="${2%p}"; shift 2 ;;
                    --video-audio-langs) _require_opt_val "${1}" "$#"; vid_audio="${2}"; shift 2 ;;
                    --max-videos)        _require_opt_val "${1}" "$#"; max_vids="${2}"; shift 2 ;;
                    --shorts)            shorts=1; shift ;;
                    --no-shorts)         shorts=0; shift ;;
                    --live)              live=1; shift ;;
                    --no-live)           live=0; shift ;;
                    --mark-watched)      watched=1; shift ;;
                    --no-mark-watched)   watched=0; shift ;;
                    --reverse)           reverse=1; shift ;;
                    --no-reverse)        reverse=0; shift ;;
                    --include-regex)     _require_opt_val "${1}" "$#"; inc_regex="${2}"; shift 2 ;;
                    --exclude-regex)     _require_opt_val "${1}" "$#"; exc_regex="${2}"; shift 2 ;;
                    --subs)              _require_opt_val "${1}" "$#"; subs="${2}"; shift 2 ;;
                    --subs-auto)         _require_opt_val "${1}" "$#"; subs_auto="${2}"; shift 2 ;;
                    --sb-video)          _require_opt_val "${1}" "$#"; sb_vid="${2}"; shift 2 ;;
                    --sb-video-req)      sb_vid_req=1; shift ;;
                    --no-sb-video-req)   sb_vid_req=0; shift ;;
                    --sb-video-flags)    _require_opt_val "${1}" "$#"; sb_vid_flags="${2}"; shift 2 ;;
                    --audio)             _require_opt_val "${1}" "$#"; audio_fmt="${2}"; shift 2 ;;
                    --sb-audio)          _require_opt_val "${1}" "$#"; sb_aud="${2}"; shift 2 ;;
                    --sb-audio-req)      sb_aud_req=1; shift ;;
                    --no-sb-audio-req)   sb_aud_req=0; shift ;;
                    --sb-audio-flags)    _require_opt_val "${1}" "$#"; sb_aud_flags="${2}"; shift 2 ;;
                    *) printOutput "1" "Unknown option: ${1}"; exit 1 ;;
                esac
            done

            if [[ -z "${name}" || -z "${url}" ]]; then
                printOutput "1" "Both --name and --url are required to add a source."
                exit 1
            fi

            res="${res,,}"
            if ! is_valid_enum "${res}" "none" "import" "144" "240" "360" "480" "720" "1080" "1440" "2160" "4320" "original"; then
                printOutput "1" "Invalid --res value [${res}]. Use none, import, 144..4320, or original."
                exit 1
            fi

            audio_fmt="${audio_fmt,,}"
            if [[ -n "${audio_fmt}" && "${audio_fmt}" != "none" && "${audio_fmt}" != "disable" ]]; then
                if ! is_valid_enum "${audio_fmt}" "opus" "mp3"; then
                    printOutput "1" "Invalid --audio value [${audio_fmt}]. Use opus, mp3, or none."
                    exit 1
                fi
            else
                audio_fmt=""
            fi

            if ! is_valid_enum "${sb_vid}" "disable" "mark" "remove"; then
                printOutput "1" "Invalid --sb-video value [${sb_vid}]. Use 'disable', 'mark', or 'remove'."
                exit 1
            fi
            if ! is_valid_enum "${sb_aud}" "disable" "remove"; then
                printOutput "1" "Invalid --sb-audio value [${sb_aud}]. Use 'disable' or 'remove'."
                exit 1
            fi
            [[ "${sb_vid}" == "disable" ]] && sb_vid_req=0
            [[ "${sb_aud}" == "disable" ]] && sb_aud_req=0

            sb_vid_flags="$(_normalize_sb_flags_cli "${sb_vid_flags}" "--sb-video-flags")" || exit 1
            sb_aud_flags="$(_normalize_sb_flags_cli "${sb_aud_flags}" "--sb-audio-flags")" || exit 1

            local regexErr=""
            if [[ -n "${inc_regex}" ]] && ! regexErr="$(validate_regex_pattern "${inc_regex}" 2>&1)"; then
                printOutput "1" "Invalid --include-regex [${inc_regex}]: ${regexErr}"
                exit 1
            fi
            if [[ -n "${exc_regex}" ]] && ! regexErr="$(validate_regex_pattern "${exc_regex}" 2>&1)"; then
                printOutput "1" "Invalid --exclude-regex [${exc_regex}]: ${regexErr}"
                exit 1
            fi

            local sqlMax="NULL"
            if [[ -n "${max_vids}" && "${max_vids,,}" != "null" && "${max_vids,,}" != "none" && "${max_vids,,}" != "unlimited" ]]; then
                if [[ "${max_vids}" =~ ^[0-9]+$ ]]; then
                    sqlMax="${max_vids}"
                else
                    printOutput "1" "Invalid --max-videos value [${max_vids}] (must be a non-negative integer or blank)."
                    exit 1
                fi
            fi

            resolve_source_url "${url}" || exit 1

            local sqlInc="NULL"
            [[ -n "${inc_regex}" ]] && sqlInc="'$(sql_esc "${inc_regex}")'"
            local sqlExc="NULL"
            [[ -n "${exc_regex}" ]] && sqlExc="'$(sql_esc "${exc_regex}")'"

            local sqlVidAudio="NULL"
            if [[ -n "${vid_audio}" && "${vid_audio,,}" != "inherit" ]]; then
                local normVidAudio
                if ! normVidAudio="$(normalize_lang_spec "audio" "${vid_audio}" "")"; then
                    printOutput "1" "Invalid --video-audio-langs value [${vid_audio}]. Use 'original', 'all', or language codes like 'en fr'."
                    exit 1
                fi
                [[ -n "${normVidAudio}" ]] && sqlVidAudio="'$(sql_esc "${normVidAudio}")'"
            fi

            local sqlSubs="NULL"
            if [[ -n "${subs}" && "${subs,,}" != "inherit" ]]; then
                local normSubs
                if ! normSubs="$(normalize_lang_spec "subs" "${subs}" "none")"; then
                    printOutput "1" "Invalid --subs value [${subs}]. Use 'none', 'all', or language codes like 'en es'."
                    exit 1
                fi
                [[ -n "${normSubs}" ]] && sqlSubs="'$(sql_esc "${normSubs}")'"
            fi

            local sqlSubAuto="NULL"
            if [[ -n "${subs_auto}" && "${subs_auto,,}" != "inherit" ]]; then
                case "${subs_auto,,}" in
                    1|true|yes|on)  sqlSubAuto="1" ;;
                    0|false|no|off) sqlSubAuto="0" ;;
                    *)
                        printOutput "1" "Invalid --subs-auto value [${subs_auto}]. Use '0', '1', or 'inherit'."
                        exit 1
                        ;;
                esac
            fi

            local sqlAudio="NULL"
            [[ -n "${audio_fmt}" ]] && sqlAudio="'$(sql_esc "${audio_fmt}")'"

            if [[ -n "${edit_id}" ]]; then
                assert_valid uint "${edit_id}" "source_id" || exit 1
                local curSrcRow
                curSrcRow="$(db_query "SELECT source_type, target_id FROM sources WHERE source_id = ${edit_id} LIMIT 1;")"
                if [[ -z "${curSrcRow}" ]]; then
                    printOutput "1" "Source #${edit_id} not found."
                    exit 1
                fi
                local curSType curSTarget dupId sqlCatalogReset=""
                IFS=$'\t' read -r curSType curSTarget <<<"${curSrcRow}"
                dupId="$(db_query "SELECT source_id FROM sources WHERE source_type = '${RESOLVED_TYPE}' AND target_id = '$(sql_esc "${RESOLVED_ID}")' AND source_id != ${edit_id} LIMIT 1;")"
                if [[ -n "${dupId}" ]]; then
                    printOutput "1" "Another source (#${dupId}) already tracks ${RESOLVED_TYPE}: ${RESOLVED_ID}."
                    exit 1
                fi
                if [[ "${curSType}" != "${RESOLVED_TYPE}" || "${curSTarget}" != "${RESOLVED_ID}" ]]; then
                    sqlCatalogReset=", last_indexed_at = NULL"
                fi
                db_query "UPDATE sources SET
                    name = '$(sql_esc "${name}")',
                    source_type = '${RESOLVED_TYPE}',
                    target_id = '$(sql_esc "${RESOLVED_ID}")',
                    source_url = '$(sql_esc "${RESOLVED_URL}")',
                    max_videos = ${sqlMax},
                    reverse_playlist = ${reverse},
                    video_resolution = '$(sql_esc "${res}")',
                    video_audio_langs = ${sqlVidAudio},
                    mark_watched = ${watched},
                    allow_shorts = ${shorts},
                    allow_live = ${live},
                    regex_include = ${sqlInc},
                    regex_exclude = ${sqlExc},
                    subtitle_languages = ${sqlSubs},
                    subtitle_auto_fallback = ${sqlSubAuto},
                    sb_video_mode = '$(sql_esc "${sb_vid}")',
                    sb_video_required = ${sb_vid_req},
                    sb_video_flags = '$(sql_esc "${sb_vid_flags}")',
                    audio_format = ${sqlAudio},
                    sb_audio_mode = '$(sql_esc "${sb_aud}")',
                    sb_audio_required = ${sb_aud_req},
                    sb_audio_flags = '$(sql_esc "${sb_aud_flags}")'
                    ${sqlCatalogReset}
                WHERE source_id = ${edit_id};"
                if [[ -n "${sqlCatalogReset}" ]]; then
                    db_query "DELETE FROM source_catalog WHERE source_id = ${edit_id};"
                    printOutput "3" "Source #${edit_id} target changed (${curSType}:${curSTarget} -> ${RESOLVED_TYPE}:${RESOLVED_ID}) -- Cleared stale source_catalog."
                fi
                printOutput "3" "Source #${edit_id} [${name}] (${RESOLVED_TYPE}: ${RESOLVED_ID}) updated successfully."
            else
                db_query "INSERT INTO sources (
                    name, source_type, target_id, source_url, enabled, max_videos,
                    reverse_playlist, video_resolution, video_audio_langs, mark_watched, allow_shorts, allow_live,
                    regex_include, regex_exclude, subtitle_languages, subtitle_auto_fallback,
                    sb_video_mode, sb_video_required, sb_video_flags,
                    audio_format, sb_audio_mode, sb_audio_required, sb_audio_flags
                ) VALUES (
                    '$(sql_esc "${name}")', '${RESOLVED_TYPE}', '$(sql_esc "${RESOLVED_ID}")', '$(sql_esc "${RESOLVED_URL}")',
                    1, ${sqlMax}, ${reverse}, '$(sql_esc "${res}")', ${sqlVidAudio}, ${watched}, ${shorts}, ${live},
                    ${sqlInc}, ${sqlExc}, ${sqlSubs}, ${sqlSubAuto},
                    '$(sql_esc "${sb_vid}")', ${sb_vid_req}, '$(sql_esc "${sb_vid_flags}")',
                    ${sqlAudio}, '$(sql_esc "${sb_aud}")', ${sb_aud_req}, '$(sql_esc "${sb_aud_flags}")'
                ) ON DUPLICATE KEY UPDATE
                    name = VALUES(name),
                    max_videos = VALUES(max_videos),
                    reverse_playlist = VALUES(reverse_playlist),
                    video_resolution = VALUES(video_resolution),
                    video_audio_langs = VALUES(video_audio_langs),
                    mark_watched = VALUES(mark_watched),
                    allow_shorts = VALUES(allow_shorts),
                    allow_live = VALUES(allow_live),
                    regex_include = VALUES(regex_include),
                    regex_exclude = VALUES(regex_exclude),
                    subtitle_languages = VALUES(subtitle_languages),
                    subtitle_auto_fallback = VALUES(subtitle_auto_fallback),
                    sb_video_mode = VALUES(sb_video_mode),
                    sb_video_required = VALUES(sb_video_required),
                    sb_video_flags = VALUES(sb_video_flags),
                    audio_format = VALUES(audio_format),
                    sb_audio_mode = VALUES(sb_audio_mode),
                    sb_audio_required = VALUES(sb_audio_required),
                    sb_audio_flags = VALUES(sb_audio_flags);"
                printOutput "3" "Source [${name}] (${RESOLVED_TYPE}: ${RESOLVED_ID}) saved successfully."
            fi

            [[ "${MADNESS_SKIP_SB_RELEASE:-0}" -ne 1 ]] && release_unrequired_sb_wait
            ;;

        update)
            local edit_id="${1:-}"
            shift || true
            assert_valid uint "${edit_id}" "source_id" || exit 1

            local curRow
            curRow="$(db_query "SELECT name, source_type, target_id, sb_video_mode, sb_audio_mode FROM sources WHERE source_id = ${edit_id} LIMIT 1;")"
            if [[ -z "${curRow}" ]]; then
                printOutput "1" "Source #${edit_id} not found."
                exit 1
            fi
            local curName curSType curSTarget curSbVidMode curSbAudMode
            IFS=$'\t' read -r curName curSType curSTarget curSbVidMode curSbAudMode <<<"${curRow}"
            [[ "${curName}" == *'\'* ]] && curName="$(unescape_db_text "${curName}")"

            local -a setClauses=()
            local updName="${curName}" newUrl=""
            local setSbVidMode="" sbVidReqArg="" setSbAudMode="" sbAudReqArg=""
            local regexErr="" val="" normVal=""

            while [[ $# -gt 0 ]]; do
                case "${1}" in
                    --name)
                        _require_opt_val "${1}" "$#"
                        [[ -n "${2}" ]] || { printOutput "1" "--name cannot be empty."; exit 1; }
                        updName="${2}"
                        setClauses+=("name = '$(sql_esc "${2}")'")
                        shift 2
                        ;;
                    --url)
                        _require_opt_val "${1}" "$#"
                        [[ -n "${2}" ]] || { printOutput "1" "--url cannot be empty."; exit 1; }
                        newUrl="${2}"
                        shift 2
                        ;;
                    --res)
                        _require_opt_val "${1}" "$#"
                        val="${2%p}"; val="${val,,}"
                        is_valid_enum "${val}" "none" "import" "144" "240" "360" "480" "720" "1080" "1440" "2160" "4320" "original" \
                            || { printOutput "1" "Invalid --res value [${2}]."; exit 1; }
                        setClauses+=("video_resolution = '$(sql_esc "${val}")'")
                        shift 2
                        ;;
                    --video-audio-langs)
                        _require_opt_val "${1}" "$#"
                        if [[ -z "${2}" || "${2,,}" == "inherit" || "${2,,}" == "null" ]]; then
                            setClauses+=("video_audio_langs = NULL")
                        else
                            normVal="$(normalize_lang_spec "audio" "${2}" "")" \
                                || { printOutput "1" "Invalid --video-audio-langs value [${2}]."; exit 1; }
                            setClauses+=("video_audio_langs = NULLIF('$(sql_esc "${normVal}")', '')")
                        fi
                        shift 2
                        ;;
                    --max-videos)
                        _require_opt_val "${1}" "$#"
                        if [[ -z "${2}" || "${2,,}" == "null" || "${2,,}" == "none" || "${2,,}" == "unlimited" ]]; then
                            setClauses+=("max_videos = NULL")
                        elif [[ "${2}" =~ ^[0-9]+$ ]]; then
                            setClauses+=("max_videos = ${2}")
                        else
                            printOutput "1" "Invalid --max-videos value [${2}] (must be a non-negative integer or blank)."
                            exit 1
                        fi
                        shift 2
                        ;;
                    --shorts)          setClauses+=("allow_shorts = 1"); shift ;;
                    --no-shorts)       setClauses+=("allow_shorts = 0"); shift ;;
                    --live)            setClauses+=("allow_live = 1"); shift ;;
                    --no-live)         setClauses+=("allow_live = 0"); shift ;;
                    --mark-watched)    setClauses+=("mark_watched = 1"); shift ;;
                    --no-mark-watched) setClauses+=("mark_watched = 0"); shift ;;
                    --reverse)         setClauses+=("reverse_playlist = 1"); shift ;;
                    --no-reverse)      setClauses+=("reverse_playlist = 0"); shift ;;
                    --enable)          setClauses+=("enabled = 1"); shift ;;
                    --disable)         setClauses+=("enabled = 0"); shift ;;
                    --include-regex)
                        _require_opt_val "${1}" "$#"
                        if [[ -n "${2}" ]]; then
                            regexErr="$(validate_regex_pattern "${2}" 2>&1)" \
                                || { printOutput "1" "Invalid --include-regex [${2}]: ${regexErr}"; exit 1; }
                            setClauses+=("regex_include = '$(sql_esc "${2}")'")
                        else
                            setClauses+=("regex_include = NULL")
                        fi
                        shift 2
                        ;;
                    --exclude-regex)
                        _require_opt_val "${1}" "$#"
                        if [[ -n "${2}" ]]; then
                            regexErr="$(validate_regex_pattern "${2}" 2>&1)" \
                                || { printOutput "1" "Invalid --exclude-regex [${2}]: ${regexErr}"; exit 1; }
                            setClauses+=("regex_exclude = '$(sql_esc "${2}")'")
                        else
                            setClauses+=("regex_exclude = NULL")
                        fi
                        shift 2
                        ;;
                    --subs)
                        _require_opt_val "${1}" "$#"
                        if [[ -z "${2}" || "${2,,}" == "inherit" || "${2,,}" == "null" ]]; then
                            setClauses+=("subtitle_languages = NULL")
                        else
                            normVal="$(normalize_lang_spec "subs" "${2}" "none")" \
                                || { printOutput "1" "Invalid --subs value [${2}]."; exit 1; }
                            setClauses+=("subtitle_languages = NULLIF('$(sql_esc "${normVal}")', '')")
                        fi
                        shift 2
                        ;;
                    --subs-auto)
                        _require_opt_val "${1}" "$#"
                        case "${2,,}" in
                            ""|inherit|null) setClauses+=("subtitle_auto_fallback = NULL") ;;
                            1|true|yes|on)   setClauses+=("subtitle_auto_fallback = 1") ;;
                            0|false|no|off)  setClauses+=("subtitle_auto_fallback = 0") ;;
                            *) printOutput "1" "Invalid --subs-auto value [${2}]. Use '0', '1', or 'inherit'."; exit 1 ;;
                        esac
                        shift 2
                        ;;
                    --sb-video)
                        _require_opt_val "${1}" "$#"
                        is_valid_enum "${2}" "disable" "mark" "remove" \
                            || { printOutput "1" "Invalid --sb-video value [${2}]. Use 'disable', 'mark', or 'remove'."; exit 1; }
                        setSbVidMode="${2}"
                        shift 2
                        ;;
                    --sb-video-req)    sbVidReqArg="1"; shift ;;
                    --no-sb-video-req) sbVidReqArg="0"; shift ;;
                    --sb-video-flags)
                        _require_opt_val "${1}" "$#"
                        normVal="$(_normalize_sb_flags_cli "${2}" "--sb-video-flags")" || exit 1
                        setClauses+=("sb_video_flags = '$(sql_esc "${normVal}")'")
                        shift 2
                        ;;
                    --audio)
                        _require_opt_val "${1}" "$#"
                        val="${2,,}"
                        if [[ -z "${val}" || "${val}" == "none" || "${val}" == "disable" || "${val}" == "null" ]]; then
                            setClauses+=("audio_format = NULL")
                        elif is_valid_enum "${val}" "opus" "mp3"; then
                            setClauses+=("audio_format = '$(sql_esc "${val}")'")
                        else
                            printOutput "1" "Invalid --audio value [${2}]. Use opus, mp3, or none."
                            exit 1
                        fi
                        shift 2
                        ;;
                    --sb-audio)
                        _require_opt_val "${1}" "$#"
                        is_valid_enum "${2}" "disable" "remove" \
                            || { printOutput "1" "Invalid --sb-audio value [${2}]. Use 'disable' or 'remove'."; exit 1; }
                        setSbAudMode="${2}"
                        shift 2
                        ;;
                    --sb-audio-req)    sbAudReqArg="1"; shift ;;
                    --no-sb-audio-req) sbAudReqArg="0"; shift ;;
                    --sb-audio-flags)
                        _require_opt_val "${1}" "$#"
                        normVal="$(_normalize_sb_flags_cli "${2}" "--sb-audio-flags")" || exit 1
                        setClauses+=("sb_audio_flags = '$(sql_esc "${normVal}")'")
                        shift 2
                        ;;
                    *) printOutput "1" "Unknown option: ${1}"; exit 1 ;;
                esac
            done

            local effSbVidMode="${setSbVidMode:-${curSbVidMode}}"
            if [[ -n "${setSbVidMode}" ]]; then
                setClauses+=("sb_video_mode = '$(sql_esc "${setSbVidMode}")'")
            fi
            if [[ "${effSbVidMode}" == "disable" ]]; then
                if [[ "${sbVidReqArg}" == "1" ]]; then
                    printOutput "1" "Cannot enable --sb-video-req while sb_video_mode is 'disable'."
                    exit 1
                fi
                if [[ -n "${setSbVidMode}" || "${sbVidReqArg}" == "0" ]]; then
                    setClauses+=("sb_video_required = 0")
                fi
            elif [[ -n "${sbVidReqArg}" ]]; then
                setClauses+=("sb_video_required = ${sbVidReqArg}")
            fi

            local effSbAudMode="${setSbAudMode:-${curSbAudMode}}"
            if [[ -n "${setSbAudMode}" ]]; then
                setClauses+=("sb_audio_mode = '$(sql_esc "${setSbAudMode}")'")
            fi
            if [[ "${effSbAudMode}" == "disable" ]]; then
                if [[ "${sbAudReqArg}" == "1" ]]; then
                    printOutput "1" "Cannot enable --sb-audio-req while sb_audio_mode is 'disable'."
                    exit 1
                fi
                if [[ -n "${setSbAudMode}" || "${sbAudReqArg}" == "0" ]]; then
                    setClauses+=("sb_audio_required = 0")
                fi
            elif [[ -n "${sbAudReqArg}" ]]; then
                setClauses+=("sb_audio_required = ${sbAudReqArg}")
            fi

            local targetChanged=0
            if [[ -n "${newUrl}" ]]; then
                resolve_source_url "${newUrl}" || exit 1
                local dupId
                dupId="$(db_query "SELECT source_id FROM sources WHERE source_type = '${RESOLVED_TYPE}' AND target_id = '$(sql_esc "${RESOLVED_ID}")' AND source_id != ${edit_id} LIMIT 1;")"
                if [[ -n "${dupId}" ]]; then
                    printOutput "1" "Another source (#${dupId}) already tracks ${RESOLVED_TYPE}: ${RESOLVED_ID}."
                    exit 1
                fi
                setClauses+=(
                    "source_type = '${RESOLVED_TYPE}'"
                    "target_id = '$(sql_esc "${RESOLVED_ID}")'"
                    "source_url = '$(sql_esc "${RESOLVED_URL}")'"
                )
                if [[ "${curSType}" != "${RESOLVED_TYPE}" || "${curSTarget}" != "${RESOLVED_ID}" ]]; then
                    targetChanged=1
                    setClauses+=("last_indexed_at = NULL")
                fi
            fi

            if [[ "${#setClauses[@]}" -eq 0 ]]; then
                printOutput "1" "No options provided to update for source #${edit_id}."
                exit 1
            fi

            local setSql=""
            printf -v setSql '%s, ' "${setClauses[@]}"
            setSql="${setSql%, }"
            db_query "UPDATE sources SET ${setSql} WHERE source_id = ${edit_id};"

            if (( targetChanged == 1 )); then
                db_query "DELETE FROM source_catalog WHERE source_id = ${edit_id};"
                printOutput "3" "Source #${edit_id} target changed (${curSType}:${curSTarget} -> ${RESOLVED_TYPE}:${RESOLVED_ID}) -- Cleared stale source_catalog."
            fi

            printOutput "3" "Source #${edit_id} [${updName}] updated successfully."
            [[ "${MADNESS_SKIP_SB_RELEASE:-0}" -ne 1 ]] && release_unrequired_sb_wait
            ;;

        list)
            mariadb --defaults-extra-file="${MY_CNF}" -t -e "
                SELECT source_id AS ID, enabled AS Active, source_type AS Type, name AS Name,
                       target_id AS Target_ID, video_resolution AS Res,
                       COALESCE(video_audio_langs, 'default') AS Vid_Audio,
                       COALESCE(subtitle_languages, 'default') AS Subs,
                       CONCAT(sb_video_mode, IF(sb_video_required=1, '*', '')) AS SB_Vid,
                       COALESCE(CAST(max_videos AS CHAR), 'inf') AS Max,
                       COALESCE(audio_format, '-') AS Audio,
                       CONCAT(sb_audio_mode, IF(sb_audio_required=1, '*', '')) AS SB_Aud,
                       COALESCE(CAST(last_indexed_at AS CHAR), 'Never') AS Last_Indexed
                FROM sources ORDER BY source_id ASC;"
            ;;

        enable)
            local sId="${1:-}"
            assert_valid uint "${sId}" "source_id" || exit 1
            db_query "UPDATE sources SET enabled = 1 WHERE source_id = ${sId};"
            printOutput "3" "Enabled source ID [${sId}]"
            ;;

        disable)
            local sId="${1:-}"
            assert_valid uint "${sId}" "source_id" || exit 1
            db_query "UPDATE sources SET enabled = 0 WHERE source_id = ${sId};"
            printOutput "3" "Disabled source ID [${sId}]"
            [[ "${MADNESS_SKIP_SB_RELEASE:-0}" -ne 1 ]] && release_unrequired_sb_wait
            ;;

        delete)
            local sId="${1:-}"
            assert_valid uint "${sId}" "source_id" || exit 1
            db_query "DELETE FROM sources WHERE source_id = ${sId};"
            printOutput "3" "Deleted source ID [${sId}]"
            [[ "${MADNESS_SKIP_SB_RELEASE:-0}" -ne 1 ]] && release_unrequired_sb_wait
            ;;

        *)
            printOutput "1" "Usage: ./controller.bash source [add|update|list|enable|disable|delete]"
            exit 1
            ;;
    esac
}

function cmd_preview {
    local sId="${1:-1}"
    shift || true
    assert_valid uint "${sId}" "source_id" || exit 1

    local sRow
    sRow="$(db_query "SELECT name, COALESCE(max_videos, 0),
                             COALESCE(NULLIF(regex_include, ''), 'none'),
                             COALESCE(NULLIF(regex_exclude, ''), 'none'),
                             allow_shorts, allow_live
                      FROM sources WHERE source_id = ${sId} LIMIT 1;")"
    if [[ -z "${sRow}" ]]; then
        printOutput "1" "Source #${sId} not found."
        exit 1
    fi

    local sName maxVids incRegex excRegex allowShorts allowLive
    IFS=$'\t' read -r sName maxVids incRegex excRegex allowShorts allowLive <<<"${sRow}"
    [[ "${incRegex}" == "none" ]] && incRegex=""
    [[ "${excRegex}" == "none" ]] && excRegex=""
    [[ "${incRegex}" == *'\'* ]] && incRegex="$(unescape_db_text "${incRegex}")"
    [[ "${excRegex}" == *'\'* ]] && excRegex="$(unescape_db_text "${excRegex}")"

    local limitRows=30 onlyKeep=0
    while [[ $# -gt 0 ]]; do
        case "${1}" in
            --max-videos)    maxVids="${2}"; shift 2 ;;
            --include-regex) incRegex="${2}"; shift 2 ;;
            --exclude-regex) excRegex="${2}"; shift 2 ;;
            --limit)         limitRows="${2}"; shift 2 ;;
            --only-keep)     onlyKeep=1; shift ;;
            *) shift ;;
        esac
    done

    echo -e "${colorBlue}=== Rule Preview for Source #${sId} [${sName}] ===${colorReset}"
    echo "  Include Regex : ${incRegex:-<none>}"
    echo "  Exclude Regex : ${excRegex:-<none>}"
    echo "  Max Videos    : ${maxVids} (0 = unlimited)"
    echo "--------------------------------------------------------------------------------"
    printf "%-5s | %-11s | %-14s | %-45s\n" "Pos" "File_ID" "Simulated_Act" "Title"
    echo "--------------------------------------------------------------------------------"

    local rxErrMsg=""
    if ! is_valid_uint "${maxVids}"; then
        printOutput "1" "Invalid --max-videos value [${maxVids}] (must be a non-negative integer)."
        exit 1
    fi
    if ! is_valid_uint "${limitRows}"; then
        printOutput "1" "Invalid --limit value [${limitRows}] (must be a non-negative integer)."
        exit 1
    fi
    if [[ -n "${incRegex}" ]] && ! rxErrMsg="$(validate_regex_pattern "${incRegex}" 2>&1)"; then
        printOutput "1" "Invalid include regex [${incRegex}]: ${rxErrMsg}"
        exit 1
    fi
    if [[ -n "${excRegex}" ]] && ! rxErrMsg="$(validate_regex_pattern "${excRegex}" 2>&1)"; then
        printOutput "1" "Invalid exclude regex [${excRegex}]: ${rxErrMsg}"
        exit 1
    fi

    local items=()
    readarray -t items < <(db_query "SELECT position_index, file_id, title
                                     FROM source_catalog
                                     WHERE source_id = ${sId} AND is_present = 1
                                       AND (
                                         feed_type NOT IN ('shorts', 'streams')
                                         OR (feed_type = 'shorts' AND ${allowShorts} = 1)
                                         OR (feed_type = 'streams' AND ${allowLive} = 1)
                                       )
                                     ORDER BY position_index ASC;")

    local -a pPos=() pIds=() pTitles=()
    local item pos fId title
    for item in "${items[@]}"; do
        [[ -z "${item}" ]] && continue
        IFS=$'\t' read -r pos fId title <<<"${item}"
        pPos+=("${pos}")
        pIds+=("${fId}")
        pTitles+=("${title}")
    done

    local kept=0 shown=0
    if [[ "${#pIds[@]}" -gt 0 ]]; then
        local rxIn="${tmpDir}/prev_rx_in_${sId}.tsv"
        local rxOut="${tmpDir}/prev_rx_out_${sId}.tsv"
        local rxErr="${tmpDir}/prev_rx_err_${sId}.log"
        local rI rxRc=0
        {
            for (( rI=0; rI<${#pIds[@]}; rI++ )); do
                printf '%d\t%s\n' "${rI}" "${pTitles[rI]}"
            done
        } > "${rxIn}"

        eval_regex_catalog "${incRegex}" "${excRegex}" "${maxVids}" 1 < "${rxIn}" > "${rxOut}" 2>"${rxErr}" || rxRc=$?
        if (( rxRc != 0 )); then
            printOutput "1" "Invalid regex in preview: $(tr '\r\n' '  ' < "${rxErr}" 2>/dev/null || true)"
            rm -f "${rxIn}" "${rxOut}" "${rxErr}"
            exit 1
        fi

        local rAction rRank action isKept dispTitle
        while IFS=$'\t' read -r rI rAction rRank; do
            [[ -z "${rI}" ]] && continue
            isKept=0
            case "${rAction}" in
                FILTER_INC) action="${colorYellow}FILTER_INC${colorReset}" ;;
                FILTER_EXC) action="${colorYellow}FILTER_EXC${colorReset}" ;;
                PRUNE)      action="${colorPurple}PRUNE (>max)${colorReset}" ;;
                KEEP)
                    action="${colorGreen}KEEP (#${rRank})${colorReset}"
                    isKept=1
                    (( ++kept ))
                    ;;
            esac

            if [[ "${onlyKeep}" -eq 1 && "${isKept}" -eq 0 ]]; then
                continue
            fi

            if (( shown < limitRows )); then
                dispTitle="${pTitles[rI]}"
                [[ "${dispTitle}" == *'\'* ]] && dispTitle="$(unescape_db_text "${dispTitle}")"
                printf "%-5s | %-11s | %-25b | %-45s\n" "${pPos[rI]}" "${pIds[rI]}" "${action}" "${dispTitle:0:45}"
                (( ++shown ))
            fi
        done < "${rxOut}"
        rm -f "${rxIn}" "${rxOut}" "${rxErr}"
    fi
    echo "--------------------------------------------------------------------------------"
    echo "Total Catalog Items: ${#pIds[@]} | Total Matching Keep: ${kept}"
}

function cmd_ignore {
    local ytId="${1:-}"
    assert_valid yt_id "${ytId}" "ignore_file_id" || exit 1

    local exists
    exists="$(db_query "SELECT COUNT(1) FROM media WHERE file_id = '$(sql_esc "${ytId}")';")"
    if [[ "${exists}" -eq 1 ]]; then
        local oldStat
        oldStat="$(db_query "SELECT video_status FROM media WHERE file_id = '$(sql_esc "${ytId}")';")"
        log_media_history "${ytId}" "video_status" "${oldStat}" "ignore"
        db_query "UPDATE media SET video_status = 'ignore', audio_status = 'skipped', video_error = 'Manually ignored via CLI' WHERE file_id = '$(sql_esc "${ytId}")';"
        printOutput "3" "Marked existing file ID [${ytId}] as 'ignore'."
    else
        printOutput "2" "File ID [${ytId}] is not in the media table yet. Indexing metadata first..."
        local vidJson chanId chanName
        vidJson="$(yt-dlp --no-warnings --skip-download --dump-json "https://www.youtube.com/watch?v=${ytId}" 2>/dev/null || true)"
        chanId="$(jq -r '.channel_id // "UC0000000000000000000000"' <<<"${vidJson}")"
        chanName="$(jq -r '.channel // "Ignored Channel"' <<<"${vidJson}")"
        db_query "INSERT IGNORE INTO channels (channel_id, name, name_safe, created_epoch, dir_path)
                  VALUES ('$(sql_esc "${chanId}")', '$(sql_esc "${chanName}")', '$(sql_esc "$(makeSafe "${chanName}")")', $(date +%s), 'Ignored');"
        db_query "INSERT INTO media (file_id, channel_id, title, title_safe, upload_epoch, upload_year, year_index, video_status, audio_status)
                  VALUES ('$(sql_esc "${ytId}")', '$(sql_esc "${chanId}")', 'Ignored Video', 'Ignored Video', $(date +%s), $(date +%Y), 1, 'ignore', 'skipped');"
        printOutput "3" "Inserted file ID [${ytId}] with status 'ignore'."
    fi
}

function is_maintenance_active {
    [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]
}

function cmd_maintenance {
    local subcmd="${1:-status}"
    shift || true

    case "${subcmd}" in
        on|enable)
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('maintenance_mode', '1')
                      ON DUPLICATE KEY UPDATE setting_value = '1';"
            db_query "DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock';"
            printOutput "3" "Maintenance mode ENABLED (indexing and downloading paused)."
            ;;
        off|disable)
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('maintenance_mode', '0')
                      ON DUPLICATE KEY UPDATE setting_value = '0';"
            db_query "DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock';"
            printOutput "3" "Maintenance mode DISABLED (indexing and downloading resumed)."
            ;;
        run)
            cmd_run "maintenance" "$@"
            ;;
        status)
            local mMode mInt mWin mFix mMeta mLast mLastStr mAuto
            mMode="$(get_setting "maintenance_mode" "0")"
            mAuto="$(get_setting "maintenance_auto_lock" "0")"
            mInt="$(get_setting "maintenance_interval" "604800")"
            mWin="$(get_setting "maintenance_window_hour" "3")"
            mFix="$(get_setting "maintenance_verify_fix" "1")"
            mMeta="$(get_setting "maintenance_update_metadata" "1")"
            mLast="$(get_setting "maintenance_last_run" "")"
            if [[ -n "${mLast}" && "${mLast}" =~ ^[0-9]+$ && "${mLast}" -gt 0 ]]; then
                mLastStr="$(date -d "@${mLast}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "${mLast}")"
            else
                mLastStr="Never"
            fi
            echo "=== Maintenance Mode Status ==="
            echo "  Paused (maintenance_mode) : ${mMode}$([[ "${mAuto}" == "1" ]] && echo ' (auto-engaged by active run)')"
            echo "  Schedule Interval         : ${mInt}s (0 = disabled)"
            echo "  Preferred Window Hour     : ${mWin:-any}"
            echo "  Verifier Auto-Fix         : ${mFix}"
            echo "  Metadata Refresh          : ${mMeta}"
            echo "  Last Completed Run        : ${mLastStr}"
            ;;
        *)
            printOutput "1" "Usage: ./controller.bash maintenance [on|off|status|run]"
            exit 1
            ;;
    esac
}

function prune_logs {
    local quietIfEmpty="${1:-0}"
    local logDays jobDays
    logDays="$(get_setting "log_retention_days" "14")"
    jobDays="$(get_setting "job_retention_days" "90")"
    is_valid_uint "${logDays}" || logDays=14
    is_valid_uint "${jobDays}" || jobDays=90

    if (( logDays == 0 && jobDays == 0 )); then
        [[ "${quietIfEmpty}" -eq 0 ]] && printOutput "3" "Log and job pruning disabled (log_retention_days=0, job_retention_days=0)."
        return 0
    fi

    local totalLogsPruned=0 totalJobsPruned=0 deleted=0 loops=0

    # 1. Chunked delete of granular job_logs rows (never touches pending/running jobs)
    if (( logDays > 0 )); then
        loops=0
        while (( loops < 500 )); do
            deleted="$(db_query "DELETE FROM job_logs
                                 WHERE created_at < NOW() - INTERVAL ${logDays} DAY
                                   AND (job_id IS NULL OR NOT EXISTS (
                                       SELECT 1 FROM jobs j
                                       WHERE j.job_id = job_logs.job_id
                                         AND j.status IN ('pending', 'running')
                                   ))
                                 LIMIT 5000;
                                 SELECT ROW_COUNT();" || echo "0")"
            deleted="${deleted##*$'\n'}"
            is_valid_uint "${deleted}" || deleted=0
            (( deleted == 0 )) && break
            (( totalLogsPruned += deleted ))
            (( loops++ ))
        done
    fi

    # 2. Chunked delete of finished jobs (cascades any remaining job_logs via FK)
    if (( jobDays > 0 )); then
        loops=0
        while (( loops < 500 )); do
            deleted="$(db_query "DELETE FROM jobs
                                 WHERE status IN ('completed', 'failed', 'cancelled')
                                   AND COALESCE(finished_at, created_at) < NOW() - INTERVAL ${jobDays} DAY
                                 LIMIT 1000;
                                 SELECT ROW_COUNT();" || echo "0")"
            deleted="${deleted##*$'\n'}"
            is_valid_uint "${deleted}" || deleted=0
            (( deleted == 0 )) && break
            (( totalJobsPruned += deleted ))
            (( loops++ ))
        done
    fi

    if (( totalLogsPruned > 0 || totalJobsPruned > 0 || quietIfEmpty == 0 )); then
        printOutput "3" "Log pruning complete: removed [${totalLogsPruned}] job_logs row(s) (>${logDays}d) and [${totalJobsPruned}] finished job(s) (>${jobDays}d)."
    else
        printOutput "4" "Log pruning check: no expired job_logs (>${logDays}d) or jobs (>${jobDays}d) found."
    fi
    return 0
}

function is_controller_pid_alive {
    local pid="${1:-}"
    is_valid_uint "${pid}" && (( pid > 0 )) || return 1
    [[ "${pid}" == "${$}" ]] && return 0
    kill -0 "${pid}" 2>/dev/null || return 1
    if [[ -r "/proc/${pid}/cmdline" ]]; then
        local cmd
        cmd="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        [[ "${cmd}" == *"controller.bash"* ]] && return 0
        return 1
    fi
    return 0
}

function is_task_running {
    local task_type="${1}"
    local rJobId rPid
    while IFS=$'\t' read -r rJobId rPid; do
        [[ -z "${rJobId}" ]] && continue
        if [[ "${rPid}" != "${$}" ]] && is_controller_pid_alive "${rPid}"; then
            printOutput "2" "Task [${task_type}] is already running (Job ID: ${rJobId}, PID: ${rPid}). Refusing to start duplicate."
            return 0
        else
            printOutput "2" "Marking stale running job [${rJobId}] (dead/reused PID ${rPid}) as failed."
            db_query "UPDATE jobs SET status = 'failed', finished_at = NOW() WHERE job_id = ${rJobId};"
        fi
    done < <(db_query "SELECT job_id, COALESCE(pid, 0) FROM jobs WHERE task_type = '$(sql_esc "${task_type}")' AND status = 'running';")
    return 1
}

function reap_stale_running_jobs {
    local ownIsStale="${1:-0}"
    local reaped=0 live=0 rJobId rTask rTrig rPid
    while IFS=$'\t' read -r rJobId rTask rTrig rPid; do
        [[ -z "${rJobId}" ]] && continue
        if [[ "${rPid}" == "${$}" && "${ownIsStale}" -eq 0 ]]; then
            (( ++live ))
            continue
        fi
        if [[ "${rPid}" != "${$}" ]] && is_controller_pid_alive "${rPid}"; then
            (( ++live ))
            printOutput "4" "Keeping active running job #${rJobId} [${rTask}] (${rTrig}, PID ${rPid})."
        else
            printOutput "2" "Marking orphaned running job #${rJobId} [${rTask}] (${rTrig}, dead/reused PID ${rPid}) as failed."
            db_query "UPDATE jobs SET status = 'failed', finished_at = NOW() WHERE job_id = ${rJobId};"
            (( ++reaped ))
        fi
    done < <(db_query "SELECT job_id, task_type, triggered_by, COALESCE(pid, 0) FROM jobs WHERE status = 'running' ORDER BY job_id ASC;")
    if (( reaped > 0 )); then
        printOutput "3" "Reaped [${reaped}] orphaned running job(s)$( (( live > 0 )) && printf ' (%d live job(s) preserved)' "${live}" )."
    fi
}

function _plex_is_configured {
    local tok
    tok="$(get_setting "plex_token" "")"
    [[ -n "${tok}" && "${tok}" != "NULL" ]]
}

function _compute_pruner_rules_hash {
    local out
    out="$(db_query "SET SESSION group_concat_max_len = 1048576;
        SELECT COALESCE(SHA2(GROUP_CONCAT(
            CONCAT_WS('|', source_id, enabled, video_resolution, allow_shorts, allow_live,
                      COALESCE(max_videos, 0), COALESCE(regex_include, ''), COALESCE(regex_exclude, ''))
            ORDER BY source_id ASC SEPARATOR '\n'
        ), 256), 'none')
        FROM sources;" || true)"
    printf "%s" "${out##*$'\n'}"
}

function _save_pruner_rules_hash {
    local h
    h="$(_compute_pruner_rules_hash)"
    [[ -n "${h}" ]] || return 0
    db_query "INSERT INTO settings (setting_key, setting_value, description)
              VALUES ('pruner_rules_hash', '$(sql_esc "${h}")', 'Internal SHA-256 fingerprint of source retention/regex rules')
              ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value);"
}

function _sync_dirty_playlists_for_video {
    local ytId="${1}"
    local -a dirtyPls=()
    local plId
    readarray -t dirtyPls < <(db_query "SELECT DISTINCT p.playlist_id
                                        FROM playlists p
                                        JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                                        WHERE pi.file_id = '$(sql_esc "${ytId}")'
                                          AND p.needs_plex_sync = 1;")
    for plId in "${dirtyPls[@]}"; do
        [[ -z "${plId}" ]] && continue
        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${plId}" || true
    done
}

function _sync_dirty_playlists_for_channel {
    local chanId="${1}"
    local -a dirtyPls=()
    local plId
    readarray -t dirtyPls < <(db_query "SELECT DISTINCT p.playlist_id
                                        FROM playlists p
                                        JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                                        JOIN media m ON pi.file_id = m.file_id
                                        WHERE m.channel_id = '$(sql_esc "${chanId}")'
                                          AND p.needs_plex_sync = 1;")
    for plId in "${dirtyPls[@]}"; do
        [[ -z "${plId}" ]] && continue
        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${plId}" || true
    done
}

function sync_plex_after_metadata_update {
    local target="${1:-}"
    if [[ -z "${target}" || "${target}" == "all" ]]; then
        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "full" || true
    elif is_valid_channel_id "${target}"; then
        local hasDl
        hasDl="$(db_query "SELECT COUNT(1) FROM media WHERE channel_id = '$(sql_esc "${target}")' AND (video_status = 'downloaded' OR audio_status = 'downloaded');")"
        if [[ "${hasDl:-0}" -gt 0 ]]; then
            run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" || true
            _sync_dirty_playlists_for_channel "${target}"
        fi
    elif is_valid_yt_id "${target}"; then
        local hasDl
        hasDl="$(db_query "SELECT COUNT(1) FROM media WHERE file_id = '$(sql_esc "${target}")' AND (video_status = 'downloaded' OR audio_status = 'downloaded');")"
        if [[ "${hasDl:-0}" -gt 0 ]]; then
            run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" || true
            _sync_dirty_playlists_for_video "${target}"
        fi
    elif is_valid_playlist_id "${target}"; then
        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" || true
    elif [[ "${target}" =~ ^source:([0-9]+)$ ]]; then
        local sId="${BASH_REMATCH[1]}"
        local sRow
        sRow="$(db_query "SELECT source_type, target_id FROM sources WHERE source_id = ${sId} LIMIT 1;")"
        if [[ -n "${sRow}" ]]; then
            local sType sTarget
            IFS=$'\t' read -r sType sTarget <<<"${sRow}"
            case "${sType}" in
                channel|video)
                    sync_plex_after_metadata_update "${sTarget}"
                    ;;
                playlist)
                    local -a plChans=()
                    local c
                    readarray -t plChans < <(db_query "SELECT DISTINCT m.channel_id
                                                       FROM media_sources ms
                                                       JOIN media m ON ms.file_id = m.file_id
                                                       WHERE ms.source_id = ${sId}
                                                         AND (m.video_status = 'downloaded' OR m.audio_status = 'downloaded')
                                                       ORDER BY m.channel_id ASC;")
                    if (( ${#plChans[@]} > 0 )) && [[ -n "${plChans[0]:-}" ]]; then
                        printOutput "3" "Syncing [${#plChans[@]}] playlist channel(s) to Plex before updating playlist [${sTarget}]..."
                        for c in "${plChans[@]}"; do
                            [[ -z "${c}" ]] && continue
                            bash "${SCRIPT_DIR}/scripts/plex_sync.bash" "${c}" || true
                        done
                    fi
                    run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${sTarget}" || true
                    ;;
            esac
        fi
    fi
}

function run_worker_job {
    local task_type="${1}"
    local script_path="${2}"
    local target_id="${3:-}"
    local trigger="${TRIGGERED_BY:-cli}"
    local existing_job_id="${4:-}"
    local extra_arg="${5:-}"

    if is_task_running "${task_type}"; then
        return 1
    fi

    local jobId="${existing_job_id}"
    if [[ -z "${jobId}" ]]; then
        local sqlTarget="NULL"
        [[ -n "${target_id}" ]] && sqlTarget="'$(sql_esc "${target_id}")'"
        jobId="$(db_query "INSERT INTO jobs (task_type, target_id, triggered_by, status, pid, started_at)
                           VALUES ('${task_type}', ${sqlTarget}, '${trigger}', 'running', ${$}, NOW());
                           SELECT LAST_INSERT_ID();")"
    else
        db_query "UPDATE jobs SET status = 'running', pid = ${$}, started_at = NOW() WHERE job_id = ${jobId};"
    fi

    local prevJobId="${CURRENT_JOB_ID:-}"
    export CURRENT_JOB_ID="${jobId}"
    printOutput "3" "Starting Job #${jobId} [${task_type}]..."

    local exitCode=0
    if [[ -n "${target_id}" && -n "${extra_arg}" ]]; then
        bash "${script_path}" "${target_id}" "${extra_arg}" || exitCode=$?
    elif [[ -n "${target_id}" ]]; then
        bash "${script_path}" "${target_id}" || exitCode=$?
    elif [[ -n "${extra_arg}" ]]; then
        bash "${script_path}" "${extra_arg}" || exitCode=$?
    else
        bash "${script_path}" || exitCode=$?
    fi

    if [[ "${exitCode}" -eq 0 ]]; then
        db_query "UPDATE jobs SET status = 'completed', finished_at = NOW() WHERE job_id = ${jobId};"
        printOutput "3" "Job #${jobId} [${task_type}] completed successfully."
    else
        db_query "UPDATE jobs SET status = 'failed', finished_at = NOW() WHERE job_id = ${jobId};"
        printOutput "1" "Job #${jobId} [${task_type}] failed with exit code ${exitCode}."
        notify_error "Job #${jobId} [${task_type}] failed with exit code ${exitCode}."
    fi

    if [[ -n "${prevJobId}" ]]; then
        export CURRENT_JOB_ID="${prevJobId}"
    else
        unset CURRENT_JOB_ID
    fi
    return "${exitCode}"
}

function run_maintenance_cycle {
    local target="${1:-}"
    local existing_job="${2:-}"
    local trigger="${TRIGGERED_BY:-cli}"

    if is_task_running "maintenance"; then
        return 1
    fi

    local jobId="${existing_job}"
    if [[ -z "${jobId}" ]]; then
        local sqlTarget="NULL"
        [[ -n "${target}" ]] && sqlTarget="'$(sql_esc "${target}")'"
        jobId="$(db_query "INSERT INTO jobs (task_type, target_id, triggered_by, status, pid, started_at)
                           VALUES ('maintenance', ${sqlTarget}, '${trigger}', 'running', ${$}, NOW());
                           SELECT LAST_INSERT_ID();")"
    else
        db_query "UPDATE jobs SET status = 'running', pid = ${$}, started_at = NOW() WHERE job_id = ${jobId};"
    fi

    export CURRENT_JOB_ID="${jobId}"
    printOutput "3" "${colorBlue}############### Starting Job #${jobId} [maintenance] ###############${colorReset}"

    local prevMaintMode autoEngaged=0
    prevMaintMode="$(get_setting "maintenance_mode" "0")"
    if [[ "${prevMaintMode}" != "1" ]]; then
        autoEngaged=1
        db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('maintenance_mode', '1')
                  ON DUPLICATE KEY UPDATE setting_value = '1';"
        db_query "INSERT INTO settings (setting_key, setting_value, description)
                  VALUES ('maintenance_auto_lock', '1', 'Internal flag indicating maintenance_mode was auto-engaged by a running maintenance job')
                  ON DUPLICATE KEY UPDATE setting_value = '1';"
        printOutput "3" "Maintenance mode auto-engaged: indexing and downloading paused for duration of run."
    else
        printOutput "3" "Maintenance mode already active (manual pause preserved after run)."
    fi

    # Reap any dead workers first, then wait briefly if an active worker is finishing
    reap_stale_running_jobs 0
    local waited=0 activeWorkers=0
    while (( waited < 120 )); do
        activeWorkers="$(db_query "SELECT COUNT(1) FROM jobs WHERE status = 'running' AND task_type IN ('index_source','download_video','download_audio');")"
        [[ "${activeWorkers:-0}" -eq 0 ]] && break
        [[ "${waited}" -eq 0 ]] && printOutput "3" "Waiting for [${activeWorkers}] active index/download worker(s) to finish current item..."
        sleep 5
        (( waited += 5 ))
    done
    if [[ "${activeWorkers:-0}" -gt 0 ]]; then
        printOutput "2" "Proceeding with maintenance while [${activeWorkers}] worker job(s) are still marked running."
    fi

    local overallRc=0

    # 1. Cookie health check
    check_cookie_file 1 || true

    # 2. Align any shifted episode numbers on disk before verifying
    local preReindexCount
    preReindexCount="$(db_query "SELECT COUNT(1) FROM media WHERE previous_year_index IS NOT NULL AND video_status = 'downloaded';")"
    if [[ "${preReindexCount:-0}" -gt 0 && -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]]; then
        printOutput "3" "Maintenance step: Reindexing [${preReindexCount}] shifted episode(s)..."
        bash "${SCRIPT_DIR}/scripts/reindexer.bash" || overallRc=1
    fi

    # 3. Verify all media files on disk & reconcile DB state/specs
    local verifyFix verifyArg=""
    verifyFix="$(get_setting "maintenance_verify_fix" "1")"
    [[ "${verifyFix}" == "1" ]] && verifyArg="--fix"
    printOutput "3" "Maintenance step: Verifying media files on disk (${verifyArg:-report-only})..."
    run_worker_job "verify_media" "${SCRIPT_DIR}/scripts/verifier.bash" "${verifyArg}" || overallRc=1

    # 4. Refresh upstream metadata, channel renames & artwork
    local doMeta
    doMeta="$(get_setting "maintenance_update_metadata" "1")"
    if [[ "${doMeta}" == "1" ]]; then
        printOutput "3" "Maintenance step: Refreshing upstream metadata & artwork..."
        run_worker_job "update_metadata" "${SCRIPT_DIR}/scripts/updater.bash" "all" || overallRc=1

        local postReindexCount
        postReindexCount="$(db_query "SELECT COUNT(1) FROM media WHERE previous_year_index IS NOT NULL AND video_status = 'downloaded';")"
        if [[ "${postReindexCount:-0}" -gt 0 && -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]]; then
            bash "${SCRIPT_DIR}/scripts/reindexer.bash" || overallRc=1
        fi
    else
        printOutput "3" "Maintenance step: Skipping upstream metadata refresh (maintenance_update_metadata=0)."
    fi

    # 5. Full Plex reconciliation (libraries, metadata, rating keys, watch status, playlists)
    local plexToken
    plexToken="$(get_setting "plex_token" "")"
    if [[ -n "${plexToken}" && "${plexToken}" != "NULL" ]]; then
        printOutput "3" "Maintenance step: Running full Plex reconciliation..."
        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "full" || overallRc=1
    else
        printOutput "3" "Maintenance step: Skipping Plex sync (plex_token not configured)."
    fi

    # 6. Prune expired job_logs & finished job history
    printOutput "3" "Maintenance step: Pruning expired job logs & job history..."
    prune_logs 0 || true

    # 7. Restore maintenance_mode if we auto-engaged it (unless user manually cleared auto_lock)
    if [[ "${autoEngaged}" -eq 1 ]]; then
        if [[ "$(get_setting "maintenance_auto_lock" "0")" == "1" ]]; then
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('maintenance_mode', '0')
                      ON DUPLICATE KEY UPDATE setting_value = '0';"
            db_query "DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock';"
            printOutput "3" "Maintenance mode auto-released: indexing and downloading resumed."
        fi
    fi

    local doneEpoch
    doneEpoch="$(date +%s)"
    db_query "INSERT INTO settings (setting_key, setting_value, description)
              VALUES ('maintenance_last_run', '${doneEpoch}', 'Unix epoch timestamp of the last completed maintenance run')
              ON DUPLICATE KEY UPDATE setting_value = '${doneEpoch}';"

    if [[ "${overallRc}" -eq 0 ]]; then
        db_query "UPDATE jobs SET status = 'completed', finished_at = NOW() WHERE job_id = ${jobId};"
        printOutput "3" "Job #${jobId} [maintenance] completed successfully."
    else
        db_query "UPDATE jobs SET status = 'failed', finished_at = NOW() WHERE job_id = ${jobId};"
        printOutput "1" "Job #${jobId} [maintenance] completed with errors."
        notify_error "Job #${jobId} [maintenance] completed with errors."
    fi

    unset CURRENT_JOB_ID
    return "${overallRc}"
}

function update_ytdlp {
    local beforeVer afterVer out rc=0
    beforeVer="$(yt-dlp --version 2>/dev/null || echo 'unknown')"
    printOutput "3" "Checking for yt-dlp updates (current: ${beforeVer})..."
    out="$(yt-dlp -U 2>&1)" || rc=$?
    afterVer="$(yt-dlp --version 2>/dev/null || echo 'unknown')"
    if [[ "${rc}" -ne 0 ]]; then
        printOutput "2" "yt-dlp update check failed (exit ${rc}): $(tr '\n' ' ' <<<"${out}" | sed 's/  */ /g')"
        return "${rc}"
    fi
    if [[ "${beforeVer}" != "${afterVer}" ]]; then
        printOutput "3" "Updated yt-dlp: ${beforeVer} -> ${afterVer}"
    else
        printOutput "3" "yt-dlp is already up to date (${afterVer})."
    fi
    return 0
}

function cmd_run {
    local task="${1:-all}"
    local target="${2:-}"
    local existing_job="${3:-}"

    case "${task}" in
        index|index_source)
            if is_maintenance_active; then
                printOutput "2" "Maintenance mode is active -- Refusing to run [${task}]."
                return 1
            fi
            run_worker_job "index_source" "${SCRIPT_DIR}/scripts/indexer.bash" "${target}" "${existing_job}"
            [[ -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]] && bash "${SCRIPT_DIR}/scripts/reindexer.bash"
            ;;
        index-cache)
            if is_maintenance_active; then
                printOutput "2" "Maintenance mode is active -- Refusing to run [${task}]."
                return 1
            fi
            INDEX_USE_CACHE=1 run_worker_job "index_source" "${SCRIPT_DIR}/scripts/indexer.bash" "${target}" "${existing_job}"
            [[ -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]] && bash "${SCRIPT_DIR}/scripts/reindexer.bash"
            ;;
        reindex)
            bash "${SCRIPT_DIR}/scripts/reindexer.bash"
            ;;
        download-video|download_video)
            if is_maintenance_active; then
                printOutput "2" "Maintenance mode is active -- Refusing to run [${task}]."
                return 1
            fi
            local preVidDl=0 preStat="" preRk=0 preUpd="" dlRc=0
            if is_valid_yt_id "${target}"; then
                IFS=$'\t' read -r preStat preRk preUpd < <(db_query "SELECT video_status, COALESCE(video_rating_key, 0), COALESCE(CAST(updated_at AS CHAR), '') FROM media WHERE file_id = '$(sql_esc "${target}")' LIMIT 1;") || true
            else
                preVidDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
            fi
            run_worker_job "download_video" "${SCRIPT_DIR}/scripts/downloader_video.bash" "${target}" "${existing_job}" || dlRc=$?
            if _plex_is_configured; then
                if is_valid_yt_id "${target}"; then
                    local postStat="" postRk=0 postUpd=""
                    IFS=$'\t' read -r postStat postRk postUpd < <(db_query "SELECT video_status, COALESCE(video_rating_key, 0), COALESCE(CAST(updated_at AS CHAR), '') FROM media WHERE file_id = '$(sql_esc "${target}")' LIMIT 1;") || true
                    if [[ "${postStat}" == "downloaded" ]] && [[ "${preStat}" != "downloaded" || "${postRk:-0}" -eq 0 || "${postUpd}" != "${preUpd}" ]]; then
                        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" || true
                        _sync_dirty_playlists_for_video "${target}"
                    fi
                else
                    local postVidDl
                    postVidDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                    if [[ "${postVidDl:-0}" -gt "${preVidDl:-0}" ]]; then
                        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" || true
                    fi
                fi
            fi
            return "${dlRc}"
            ;;
        download-audio|download_audio)
            if is_maintenance_active; then
                printOutput "2" "Maintenance mode is active -- Refusing to run [${task}]."
                return 1
            fi
            local preAudDl=0 preAStat="" preARk=0 preAUpd="" dlRc=0
            if is_valid_yt_id "${target}"; then
                IFS=$'\t' read -r preAStat preARk preAUpd < <(db_query "SELECT audio_status, COALESCE(album_rating_key, 0), COALESCE(CAST(updated_at AS CHAR), '') FROM media WHERE file_id = '$(sql_esc "${target}")' LIMIT 1;") || true
            else
                preAudDl="$(db_query "SELECT COUNT(1) FROM media WHERE audio_status = 'downloaded';")"
            fi
            run_worker_job "download_audio" "${SCRIPT_DIR}/scripts/downloader_audio.bash" "${target}" "${existing_job}" || dlRc=$?
            if _plex_is_configured; then
                if is_valid_yt_id "${target}"; then
                    local postAStat="" postARk=0 postAUpd=""
                    IFS=$'\t' read -r postAStat postARk postAUpd < <(db_query "SELECT audio_status, COALESCE(album_rating_key, 0), COALESCE(CAST(updated_at AS CHAR), '') FROM media WHERE file_id = '$(sql_esc "${target}")' LIMIT 1;") || true
                    if [[ "${postAStat}" == "downloaded" ]] && [[ "${preAStat}" != "downloaded" || "${postARk:-0}" -eq 0 || "${postAUpd}" != "${preAUpd}" ]]; then
                        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" || true
                        _sync_dirty_playlists_for_video "${target}"
                    fi
                else
                    local postAudDl
                    postAudDl="$(db_query "SELECT COUNT(1) FROM media WHERE audio_status = 'downloaded';")"
                    if [[ "${postAudDl:-0}" -gt "${preAudDl:-0}" ]]; then
                        run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" || true
                    fi
                fi
            fi
            return "${dlRc}"
            ;;
        plex|sync_plex)
            local plexJob="${existing_job}" plexExtra=""
            if [[ -n "${plexJob}" ]] && ! is_valid_uint "${plexJob}"; then
                plexExtra="${plexJob}"
                plexJob=""
            fi
            run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" "${target}" "${plexJob}" "${plexExtra}"
            ;;
        prune|prune_media)
            local prePruneDl postPruneDl dirtyPls prRc=0
            prePruneDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
            run_worker_job "prune_media" "${SCRIPT_DIR}/scripts/pruner.bash" "${target}" "${existing_job}" || prRc=$?
            if (( prRc == 0 )) && [[ -z "${target}" ]]; then
                _save_pruner_rules_hash
            fi
            if _plex_is_configured; then
                postPruneDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                dirtyPls="$(db_query "SELECT COUNT(1) FROM playlists WHERE needs_plex_sync = 1;")"
                if [[ "${postPruneDl:-0}" -lt "${prePruneDl:-0}" || "${dirtyPls:-0}" -gt 0 ]]; then
                    run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" || true
                fi
            fi
            return "${prRc}"
            ;;
        prune-logs|prune_logs)
            prune_logs 0
            ;;
        update-metadata|update_metadata)
            local updRc=0
            run_worker_job "update_metadata" "${SCRIPT_DIR}/scripts/updater.bash" "${target}" "${existing_job}" || updRc=$?
            if (( updRc == 0 )) && _plex_is_configured; then
                sync_plex_after_metadata_update "${target}"
            fi
            return "${updRc}"
            ;;
        update-ytdlp|update_ytdlp)
            update_ytdlp
            ;;
        verify|verify_media)
            run_worker_job "verify_media" "${SCRIPT_DIR}/scripts/verifier.bash" "${target}" "${existing_job}"
            ;;
        maintenance)
            run_maintenance_cycle "${target}" "${existing_job}"
            ;;
        import|import_media)
            run_worker_job "import_media" "${SCRIPT_DIR}/scripts/importer.bash" "${target}" "${existing_job}"
            ;;
        all|full_run)
            if is_maintenance_active; then
                printOutput "2" "Maintenance mode is active -- Refusing to run [${task}]."
                return 1
            fi

            if is_task_running "full_run"; then
                return 1
            fi

            local prevJobId="${CURRENT_JOB_ID:-}"
            if [[ -n "${existing_job}" ]]; then
                db_query "UPDATE jobs SET status = 'running', pid = ${$}, started_at = NOW() WHERE job_id = ${existing_job};"
                export CURRENT_JOB_ID="${existing_job}"
                printOutput "3" "Starting Job #${existing_job} [full_run]..."
            fi

            local fullRc=0
            check_cookie_file 1 || true

            local preMediaCount postMediaCount preHistId postHistId prePlHash postPlHash
            preMediaCount="$(db_query "SELECT COUNT(1) FROM media;")"
            preHistId="$(db_query "SELECT COALESCE(MAX(history_id), 0) FROM media_history;")"
            prePlHash="$(db_query "SELECT CONCAT(COUNT(1), ':', COALESCE(SUM(CRC32(CONCAT_WS(':', playlist_id, file_id, playlist_index))), 0), ':', COALESCE(BIT_XOR(CRC32(CONCAT_WS(':', playlist_id, file_id, playlist_index))), 0)) FROM playlist_items WHERE is_present = 1;")"

            run_worker_job "index_source" "${SCRIPT_DIR}/scripts/indexer.bash" || fullRc=1

            postMediaCount="$(db_query "SELECT COUNT(1) FROM media;")"
            postHistId="$(db_query "SELECT COALESCE(MAX(history_id), 0) FROM media_history;")"
            postPlHash="$(db_query "SELECT CONCAT(COUNT(1), ':', COALESCE(SUM(CRC32(CONCAT_WS(':', playlist_id, file_id, playlist_index))), 0), ':', COALESCE(BIT_XOR(CRC32(CONCAT_WS(':', playlist_id, file_id, playlist_index))), 0)) FROM playlist_items WHERE is_present = 1;")"

            local indexChanged=0 plexNeeded=0
            local skippedSteps=()

            if [[ "${preMediaCount:-0}" != "${postMediaCount:-0}" || "${preHistId:-0}" != "${postHistId:-0}" ]]; then
                indexChanged=1
            fi
            if [[ "${prePlHash:-0:0:0}" != "${postPlHash:-0:0:0}" ]]; then
                indexChanged=1
                plexNeeded=1
            fi
            if [[ "${preHistId:-0}" != "${postHistId:-0}" ]]; then
                local dlMetaChanges
                dlMetaChanges="$(db_query "SELECT COUNT(1) FROM media_history mh
                                           JOIN media m ON mh.file_id = m.file_id
                                           WHERE mh.history_id > ${preHistId:-0}
                                             AND (m.video_status = 'downloaded' OR m.audio_status = 'downloaded')
                                             AND mh.field_name IN ('title','description','thumbnail_url','year_index','is_available');")"
                [[ "${dlMetaChanges:-0}" -gt 0 ]] && plexNeeded=1
            fi

            # 1. Reindex only if downloaded videos have shifted episode numbers
            local reindexCount staleReindexCount
            reindexCount="$(db_query "SELECT COUNT(1) FROM media WHERE previous_year_index IS NOT NULL AND video_status = 'downloaded';")"
            if [[ "${reindexCount:-0}" -gt 0 && -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]]; then
                bash "${SCRIPT_DIR}/scripts/reindexer.bash" || fullRc=1
                plexNeeded=1
            else
                staleReindexCount="$(db_query "SELECT COUNT(1) FROM media WHERE previous_year_index IS NOT NULL AND video_status != 'downloaded';")"
                if [[ "${staleReindexCount:-0}" -gt 0 ]]; then
                    db_query "UPDATE media SET previous_year_index = NULL WHERE previous_year_index IS NOT NULL AND video_status != 'downloaded';"
                fi
                skippedSteps+=("reindex")
            fi

            # 2. Download queued videos (indexer already promotes eligible sb_wait -> queued)
            local vidQueued preVidDl postVidDl vidDlRan=0
            vidQueued="$(db_query "SELECT COUNT(1) FROM media m WHERE m.video_status = 'queued' AND EXISTS (SELECT 1 FROM media_sources ms JOIN sources s ON ms.source_id = s.source_id WHERE ms.file_id = m.file_id AND s.enabled = 1);")"
            if ! is_maintenance_active && [[ "${vidQueued:-0}" -gt 0 ]]; then
                preVidDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                run_worker_job "download_video" "${SCRIPT_DIR}/scripts/downloader_video.bash" || fullRc=1
                postVidDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                vidDlRan=1
                [[ "${postVidDl:-0}" -gt "${preVidDl:-0}" ]] && plexNeeded=1
            else
                skippedSteps+=("download_video")
            fi

            # 3. Download queued audio (indexer already promotes eligible sb_wait -> queued)
            local audQueued preAudDl postAudDl
            audQueued="$(db_query "SELECT COUNT(1) FROM media m WHERE m.audio_status = 'queued' AND EXISTS (SELECT 1 FROM media_sources ms JOIN sources s ON ms.source_id = s.source_id WHERE ms.file_id = m.file_id AND s.enabled = 1);")"
            if ! is_maintenance_active && [[ "${audQueued:-0}" -gt 0 ]]; then
                preAudDl="$(db_query "SELECT COUNT(1) FROM media WHERE audio_status = 'downloaded';")"
                run_worker_job "download_audio" "${SCRIPT_DIR}/scripts/downloader_audio.bash" || fullRc=1
                postAudDl="$(db_query "SELECT COUNT(1) FROM media WHERE audio_status = 'downloaded';")"
                [[ "${postAudDl:-0}" -gt "${preAudDl:-0}" ]] && plexNeeded=1
            else
                skippedSteps+=("download_audio")
            fi

            # 4. Prune only if enabled video sources have rules AND something changed, rules changed, or never completed
            local curRulesHash savedRulesHash rulesChanged=0
            curRulesHash="$(_compute_pruner_rules_hash)"
            savedRulesHash="$(get_setting "pruner_rules_hash" "")"
            [[ -n "${curRulesHash}" && "${curRulesHash}" != "${savedRulesHash}" ]] && rulesChanged=1

            local prunableSources prevPruneRuns prePruneDl postPruneDl
            prunableSources="$(db_query "SELECT COUNT(1) FROM sources
                                         WHERE enabled = 1
                                           AND video_resolution != 'none'
                                           AND ((max_videos IS NOT NULL AND max_videos > 0)
                                             OR (regex_include IS NOT NULL AND regex_include != '')
                                             OR (regex_exclude IS NOT NULL AND regex_exclude != ''));")"
            if [[ "${prunableSources:-0}" -gt 0 ]]; then
                prevPruneRuns="$(db_query "SELECT COUNT(1) FROM jobs WHERE task_type = 'prune_media' AND status = 'completed';")"
                if [[ "${indexChanged}" -eq 1 || "${vidDlRan}" -eq 1 || "${rulesChanged}" -eq 1 || "${prevPruneRuns:-0}" -eq 0 ]]; then
                    prePruneDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                    if run_worker_job "prune_media" "${SCRIPT_DIR}/scripts/pruner.bash"; then
                        _save_pruner_rules_hash
                    else
                        fullRc=1
                    fi
                    postPruneDl="$(db_query "SELECT COUNT(1) FROM media WHERE video_status = 'downloaded';")"
                    [[ "${postPruneDl:-0}" -lt "${prePruneDl:-0}" ]] && plexNeeded=1
                else
                    skippedSteps+=("prune_media")
                fi
            else
                (( rulesChanged == 1 )) && _save_pruner_rules_hash
                skippedSteps+=("prune_media")
            fi

            # 5. Sync Plex only if configured AND something changed or a playlist is flagged
            local dirtyPlaylists
            dirtyPlaylists="$(db_query "SELECT COUNT(1) FROM playlists WHERE needs_plex_sync = 1;")"
            if _plex_is_configured && [[ "${plexNeeded}" -eq 1 || "${dirtyPlaylists:-0}" -gt 0 ]]; then
                run_worker_job "sync_plex" "${SCRIPT_DIR}/scripts/plex_sync.bash" || fullRc=1
            else
                skippedSteps+=("sync_plex")
            fi

            if [[ "${#skippedSteps[@]}" -gt 0 ]]; then
                printOutput "3" "Skipped idle pipeline steps: ${skippedSteps[*]}"
            fi

            if [[ -n "${existing_job}" ]]; then
                if (( fullRc == 0 )); then
                    db_query "UPDATE jobs SET status = 'completed', finished_at = NOW() WHERE job_id = ${existing_job};"
                    printOutput "3" "Job #${existing_job} [full_run] completed successfully."
                else
                    db_query "UPDATE jobs SET status = 'failed', finished_at = NOW() WHERE job_id = ${existing_job};"
                    printOutput "1" "Job #${existing_job} [full_run] completed with errors."
                fi
                if [[ -n "${prevJobId}" ]]; then
                    export CURRENT_JOB_ID="${prevJobId}"
                else
                    unset CURRENT_JOB_ID
                fi
            fi
            return "${fullRc}"
            ;;
        *)
            printOutput "1" "Unknown run target: ${task}"
            show_help
            exit 1
            ;;
    esac
}

# Background scheduler & job queue consumer loop
function cmd_daemon {
    printOutput "3" "${colorBlue}############### Starting M.A.D.N.E.S.S. Scheduler Daemon (PID: ${$}) ###############${colorReset}"
    reap_stale_running_jobs 1

    # Recover if a previous container restart interrupted an auto-engaged maintenance run
    if [[ "$(get_setting "maintenance_auto_lock" "0")" == "1" ]]; then
        printOutput "2" "Clearing stale auto-engaged maintenance lock from previous container run."
        db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('maintenance_mode', '0')
                  ON DUPLICATE KEY UPDATE setting_value = '0';"
        db_query "DELETE FROM settings WHERE setting_key = 'maintenance_auto_lock';"
    fi

    db_query "INSERT IGNORE INTO settings (setting_key, setting_value, description) VALUES
              ('ytdlp_update_interval', '14400', 'Seconds between automatic yt-dlp updates (14400 = 4h; 0 = disable)'),
              ('log_retention_days', '14', 'Days to keep granular job_logs entries (0 = keep forever)'),
              ('job_retention_days', '90', 'Days to keep finished job history rows (0 = keep forever)'),
              ('default_video_audio_langs', 'original', 'Default video audio tracks to embed in MKV (original, all, or space-separated lang codes e.g. en fr)'),
              ('default_subtitle_languages', 'all', 'Default subtitles to embed in MKV (none, all, or space-separated lang codes e.g. en es)'),
              ('default_subtitle_auto_fallback', '0', 'Fallback to auto-generated captions for specific requested subtitle languages when manual subs are missing (0=Off, 1=On)'),
              ('maintenance_mode', '0', 'Manual maintenance pause toggle (1 = pause indexing and downloading)'),
              ('maintenance_interval', '604800', 'Seconds between scheduled maintenance runs (604800 = 7d; 0 = disable)'),
              ('maintenance_window_hour', '3', 'Preferred local hour (0-23) to run scheduled maintenance (blank = any hour)'),
              ('maintenance_verify_fix', '1', 'Run verifier with --fix during maintenance (1 = auto-fix, 0 = report only)'),
              ('maintenance_update_metadata', '1', 'Refresh upstream metadata and artwork during maintenance (1 = yes, 0 = no)'),
              ('maintenance_last_run', NULL, 'Unix epoch timestamp of the last completed maintenance run');"

    local lastScheduledRun=0
    local scheduledDueAt=0
    local lastYtdlpUpdate=0
    local lastLogPrune=0
    local loggedMaintPause=0
    [[ "${YTDLP_UPDATED_ON_START:-0}" -eq 1 ]] && lastYtdlpUpdate="$(date +%s)"

    while true; do
        local maintPaused=0
        if is_maintenance_active; then
            maintPaused=1
            if [[ "${loggedMaintPause}" -eq 0 ]]; then
                printOutput "2" "Maintenance mode is active -- Scheduled pipeline and pending index/download jobs are paused."
                loggedMaintPause=1
            fi
        elif [[ "${loggedMaintPause}" -eq 1 ]]; then
            printOutput "3" "Maintenance mode cleared -- Resuming normal pipeline and job processing."
            loggedMaintPause=0
        fi

        # 1. Poll for any 'pending' jobs in the database (queued by Web UI or CLI)
        #    When maintenance mode is active, keep index/download/full_run jobs queued until resumed
        local pendingFilter=""
        if [[ "${maintPaused}" -eq 1 ]]; then
            pendingFilter="AND task_type NOT IN ('full_run','index_source','download_video','download_audio')"
        fi
        local pendingRow
        pendingRow="$(db_query "SELECT job_id, task_type, COALESCE(target_id, '')
                                FROM jobs WHERE status = 'pending' ${pendingFilter}
                                ORDER BY created_at ASC, job_id ASC LIMIT 1;")"
        if [[ -n "${pendingRow}" ]]; then
            local pJobId pTask pTarget
            IFS=$'\t' read -r pJobId pTask pTarget <<<"${pendingRow}"
            printOutput "3" "Daemon picked up pending Job #${pJobId} [${pTask}] (target: ${pTarget:-ALL})"
            if ! TRIGGERED_BY="webui" cmd_run "${pTask}" "${pTarget}" "${pJobId}"; then
                sleep 5
            fi
            continue
        fi

        local nowEpoch
        nowEpoch="$(date +%s)"

        # 2. Check if yt-dlp update interval has elapsed (default: 14400s = 4 hours; 0 = disable)
        local ytdlpInterval
        ytdlpInterval="$(get_setting "ytdlp_update_interval" "14400")"
        is_valid_uint "${ytdlpInterval}" || ytdlpInterval=14400
        if [[ "${ytdlpInterval}" -gt 0 ]] && (( nowEpoch - lastYtdlpUpdate >= ytdlpInterval )); then
            update_ytdlp || true
            lastYtdlpUpdate="$(date +%s)"
            nowEpoch="${lastYtdlpUpdate}"
        fi

        # 2b. Prune expired job_logs & finished jobs once every 24 hours
        if (( nowEpoch - lastLogPrune >= 86400 )); then
            prune_logs 1 || true
            lastLogPrune="$(date +%s)"
            nowEpoch="${lastLogPrune}"
        fi

        # 3. Check if scheduled maintenance is due (skipped if user manually paused maintenance_mode=1)
        if [[ "${maintPaused}" -eq 0 ]]; then
            local maintInterval maintWin maintLast dueMaint=0
            maintInterval="$(get_setting "maintenance_interval" "604800")"
            is_valid_uint "${maintInterval}" || maintInterval=604800

            if [[ "${maintInterval}" -gt 0 ]]; then
                maintWin="$(get_setting "maintenance_window_hour" "")"
                maintLast="$(get_setting "maintenance_last_run" "")"
                is_valid_uint "${maintLast}" || maintLast=0

                if [[ -n "${maintWin}" ]] && is_valid_uint "${maintWin}" && (( 10#${maintWin} >= 0 && 10#${maintWin} <= 23 )); then
                    local curHour="$(( 10#$(date +%H) ))"
                    local targetHour="$(( 10#${maintWin} ))"
                    local effInterval="${maintInterval}"
                    (( maintInterval > 3600 )) && effInterval="$(( maintInterval - 3600 ))"
                    if (( curHour == targetHour )); then
                        if (( maintLast == 0 )) || (( nowEpoch - maintLast >= effInterval && nowEpoch - maintLast >= 3600 )); then
                            dueMaint=1
                        fi
                    fi
                else
                    if (( maintLast == 0 )); then
                        # No preferred hour & never run: seed anchor to now so boot isn't hijacked
                        db_query "INSERT INTO settings (setting_key, setting_value)
                                  VALUES ('maintenance_last_run', '${nowEpoch}')
                                  ON DUPLICATE KEY UPDATE setting_value = '${nowEpoch}';"
                    elif (( nowEpoch - maintLast >= maintInterval )); then
                        dueMaint=1
                    fi
                fi

                if [[ "${dueMaint}" -eq 1 ]]; then
                    printOutput "3" "Scheduled maintenance window reached -- Starting automated maintenance run..."
                    TRIGGERED_BY="scheduler" cmd_run "maintenance" || true
                    nowEpoch="$(date +%s)"
                    lastLogPrune="${nowEpoch}"
                    continue
                fi
            fi
        fi

        # 4. Check if scheduled pipeline interval has elapsed (default: 900s = 15 minutes; 0 = disable)
        if [[ "${maintPaused}" -eq 0 ]]; then
            local interval
            interval="$(get_setting "schedule_interval" "900")"
            is_valid_uint "${interval}" || interval=900
            if [[ "${interval}" -eq 0 ]]; then
                scheduledDueAt=0
            else
                if (( scheduledDueAt == 0 && nowEpoch - lastScheduledRun >= interval )); then
                    local activeSources
                    activeSources="$(db_query "SELECT COUNT(1) FROM sources WHERE enabled = 1;")"
                    if [[ "${activeSources:-0}" -gt 0 ]]; then
                        local maxJitter
                        maxJitter="$(get_setting "cron_sleep" "0")"
                        if is_valid_uint "${maxJitter}" && (( maxJitter > 0 )) && (( lastScheduledRun > 0 )); then
                            local jitter=$(( RANDOM % (maxJitter + 1) ))
                            scheduledDueAt=$(( nowEpoch + jitter ))
                            printOutput "3" "Scheduled interval (${interval}s) reached -- Delaying automated run by ${jitter}s jitter (Web UI queue stays active)..."
                        else
                            scheduledDueAt="${nowEpoch}"
                            printOutput "3" "Scheduled interval (${interval}s) reached -- Starting automated pipeline run..."
                        fi
                    else
                        lastScheduledRun="${nowEpoch}"
                    fi
                fi
                if (( scheduledDueAt > 0 && nowEpoch >= scheduledDueAt )); then
                    if ! is_maintenance_active; then
                        local activeSources
                        activeSources="$(db_query "SELECT COUNT(1) FROM sources WHERE enabled = 1;")"
                        if [[ "${activeSources:-0}" -gt 0 ]]; then
                            TRIGGERED_BY="scheduler" cmd_run "all" || true
                        fi
                    fi
                    lastScheduledRun="$(date +%s)"
                    scheduledDueAt=0
                fi
            fi
        fi

        sleep 5
    done
}

case "${1:-help}" in
    cookie)
        check_cookie_file 1 || true
        ;;
    auth)
        shift
        cmd_auth "$@"
        ;;
    setup)
        shift
        cmd_setup "$@"
        ;;
    maintenance)
        shift
        cmd_maintenance "$@"
        ;;
    config)
        shift
        cmd_config "$@"
        ;;
    source)
        shift
        cmd_source "$@"
        ;;
    preview)
        shift
        cmd_preview "$@"
        ;;
    ignore)
        shift
        cmd_ignore "$@"
        ;;
    run)
        shift
        cmd_run "$@"
        ;;
    queue)
        shift
        qTask="${1:-full_run}"
        qTarget="${2:-}"
        if ! is_valid_enum "${qTask}" "full_run" "index_source" "download_video" "download_audio" "sync_plex" "prune_media" "update_metadata" "verify_media" "import_media" "maintenance"; then
            printOutput "1" "Invalid task_type [${qTask}]."
            exit 1
        fi
        sqlTarget="NULL"
        [[ -n "${qTarget}" ]] && sqlTarget="'$(sql_esc "${qTarget}")'"
        qId="$(db_query "INSERT INTO jobs (task_type, target_id, triggered_by, status)
                         VALUES ('$(sql_esc "${qTask}")', ${sqlTarget}, 'cli', 'pending');
                         SELECT LAST_INSERT_ID();")"
        printOutput "3" "Queued pending Job #${qId} [${qTask}] for daemon execution."
        ;;
    daemon)
        cmd_daemon
        ;;
    status)
        echo "=== Media Status Summary ==="
        mariadb --defaults-extra-file="${MY_CNF}" -t -e "
            SELECT video_status AS Video_Status, COUNT(*) AS Count FROM media GROUP BY video_status;"
        echo "=== Audio Status Summary ==="
        mariadb --defaults-extra-file="${MY_CNF}" -t -e "
            SELECT audio_status AS Audio_Status, COUNT(*) AS Count FROM media GROUP BY audio_status;"
        ;;
    history)
        fId="${2:-}"
        whereHist=""
        [[ -n "${fId}" ]] && whereHist="WHERE file_id = '$(sql_esc "${fId}")'"
        mariadb --defaults-extra-file="${MY_CNF}" -t -e "
            SELECT history_id AS ID, file_id AS File_ID, field_name AS Field,
                   LEFT(COALESCE(old_value, ''), 30) AS Old_Val,
                   LEFT(COALESCE(new_value, ''), 30) AS New_Val,
                   changed_at AS Changed_At
            FROM media_history ${whereHist} ORDER BY history_id DESC LIMIT 30;"
        ;;
    jobs)
        limit="${2:-20}"
        assert_valid uint "${limit}" "limit" || exit 1
        mariadb --defaults-extra-file="${MY_CNF}" -t -e "
            SELECT job_id AS ID, task_type AS Task, COALESCE(target_id, 'ALL') AS Target,
                   triggered_by AS Trigger_Src, status AS Status, pid AS PID,
                   started_at AS Started, finished_at AS Finished
            FROM jobs ORDER BY job_id DESC LIMIT ${limit};"
        ;;
    logs)
        job_id="${2:-}"
        if [[ -z "${job_id}" ]]; then
            printOutput "1" "Please specify a job_id: ./controller.bash logs <job_id>"
            exit 1
        fi
        assert_valid uint "${job_id}" "job_id" || exit 1
        mariadb --defaults-extra-file="${MY_CNF}" -t -e "
            SELECT created_at AS Time, log_level AS Lvl, script_name AS Script, message AS Message
            FROM job_logs WHERE job_id = ${job_id} ORDER BY log_id ASC;"
        ;;
    *)
        show_help
        ;;
esac