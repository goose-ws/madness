#!/usr/bin/env bash
################################################################################
# lib/common.bash
# Shared functions, database wrapper, validation suite, and logging for M.A.D.N.E.S.S.
################################################################################

if [[ -z "${BASH_VERSINFO[0]}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script requires Bash version 4 or greater" >&2
    exit 255
fi

# Directory defaults aligned with docker-compose volume mounts
CONFIG_DIR="${CONFIG_DIR:-/config}"
VIDEO_DIR="${VIDEO_DIR:-/media/video}"
AUDIO_DIR="${AUDIO_DIR:-/media/audio}"
TMP_BASE_DIR="${TMP_BASE_DIR:-/media/tmp}"
COOKIE_FILE="${COOKIE_FILE:-${CONFIG_DIR}/cookie.txt}"
DB_CONFIG_FILE="${CONFIG_DIR}/db.json"

# Per-process MariaDB config & temp folder
MY_CNF="/tmp/.madness_my_${$}.cnf"
tmpDir=""

# Cached global defaults populated once per script in init_env
CACHED_DEFAULTS_LOADED=0
CACHED_DEF_VID_AUDIO="original"
CACHED_DEF_SUBS="all"
CACHED_DEF_SUB_AUTO="0"

# Terminal colors
lineBreak=$'\n\n'
colorRed=$'\033[1;31m'
colorGreen=$'\033[1;32m'
colorYellow=$'\033[1;33m'
colorBlue=$'\033[1;34m'
colorPurple=$'\033[1;35m'
colorCyan=$'\033[1;36m'
colorReset=$'\033[0m'
scriptStart="$(($(date +%s%N)/1000000))"
errorArr=()

################################################################################
# Database & Environment Initialization
################################################################################
function init_env {
    if [[ ! -f "${DB_CONFIG_FILE}" ]]; then
        echo "ERROR: Database config file not found at [${DB_CONFIG_FILE}]" >&2
        exit 1
    fi

    local dbHost dbPort dbUser dbPass
    dbHost="$(jq -r '.host // empty' "${DB_CONFIG_FILE}")"
    dbPort="$(jq -r '.port // 3306' "${DB_CONFIG_FILE}")"
    DB_NAME="$(jq -r '.database // empty' "${DB_CONFIG_FILE}")"
    dbUser="$(jq -r '.user // empty' "${DB_CONFIG_FILE}")"
    dbPass="$(jq -r '.password // empty' "${DB_CONFIG_FILE}")"

    [[ "${dbPort}" =~ ^[0-9]+$ ]] || dbPort=3306
    local escHost="${dbHost//\\/\\\\}" escUser="${dbUser//\\/\\\\}" escPass="${dbPass//\\/\\\\}" escDb="${DB_NAME//\\/\\\\}"
    escHost="${escHost//\"/\\\"}"
    escUser="${escUser//\"/\\\"}"
    escPass="${escPass//\"/\\\"}"
    escDb="${escDb//\"/\\\"}"
    {
        printf '[client]\n'
        printf 'host="%s"\n' "${escHost}"
        printf 'port=%s\n' "${dbPort}"
        printf 'user="%s"\n' "${escUser}"
        printf 'password="%s"\n' "${escPass}"
        printf 'database="%s"\n' "${escDb}"
        printf 'default-character-set=utf8mb4\n'
    } > "${MY_CNF}"
    chmod 600 "${MY_CNF}"

    mkdir -p "${TMP_BASE_DIR}" "${VIDEO_DIR}" "${AUDIO_DIR}"
    tmpDir="$(mktemp -d -p "${TMP_BASE_DIR}" "madness_${$}_XXXXXX")"

    outputVerbosity="3"
    throttleMin="30"
    throttleMax="120"
    ytApiKey=""
    CACHED_DEF_VID_AUDIO="original"
    CACHED_DEF_SUBS="all"
    CACHED_DEF_SUB_AUTO="0"

    local sKey sVal
    while IFS=$'\t' read -r sKey sVal; do
        [[ -z "${sKey}" ]] && continue
        case "${sKey}" in
            output_verbosity)               [[ -n "${sVal}" ]] && outputVerbosity="${sVal}" ;;
            throttle_min)                   [[ -n "${sVal}" ]] && throttleMin="${sVal}" ;;
            throttle_max)                   [[ -n "${sVal}" ]] && throttleMax="${sVal}" ;;
            yt_api_key)                     ytApiKey="${sVal}" ;;
            cookie_file)                    [[ -n "${sVal}" ]] && COOKIE_FILE="${sVal}" ;;
            default_video_audio_langs)      [[ -n "${sVal}" ]] && CACHED_DEF_VID_AUDIO="${sVal}" ;;
            default_subtitle_languages)     [[ -n "${sVal}" ]] && CACHED_DEF_SUBS="${sVal}" ;;
            default_subtitle_auto_fallback) [[ "${sVal}" == "1" ]] && CACHED_DEF_SUB_AUTO="1" || CACHED_DEF_SUB_AUTO="0" ;;
        esac
    done < <(db_query "SELECT setting_key, COALESCE(setting_value, '')
                       FROM settings
                       WHERE setting_key IN (
                           'output_verbosity', 'throttle_min', 'throttle_max', 'yt_api_key', 'cookie_file',
                           'default_video_audio_langs', 'default_subtitle_languages', 'default_subtitle_auto_fallback'
                       );" || true)

    CACHED_DEF_VID_AUDIO="$(normalize_lang_spec "audio" "${CACHED_DEF_VID_AUDIO}" "original" || printf "original")"
    CACHED_DEF_SUBS="$(normalize_lang_spec "subs" "${CACHED_DEF_SUBS}" "none" || printf "all")"
    CACHED_DEFAULTS_LOADED=1
}

function cleanup_env {
    rm -f "${MY_CNF}"
    if [[ -n "${tmpDir}" && -d "${tmpDir}" ]]; then
        rm -rf "${tmpDir}"
    fi
}
trap cleanup_env EXIT INT TERM

################################################################################
# Validation & Sanity Check Suite
################################################################################
function is_valid_yt_id {
    [[ "${1:-}" =~ ^[A-Za-z0-9_-]{11}$ ]]
}

function is_valid_channel_id {
    [[ "${1:-}" =~ ^UC[A-Za-z0-9_-]{22}$ ]]
}

function is_valid_playlist_id {
    [[ "${1:-}" =~ ^(PL|RD|UU|OL|FL)[A-Za-z0-9_-]+$ || "${1:-}" =~ ^(LL|WL)$ ]]
}

function is_valid_uint {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

function is_valid_epoch {
    local val="${1:-}"
    if ! [[ "${val}" =~ ^[0-9]{9,11}$ ]]; then
        return 1
    fi
    # Must be between 2005-01-01 (1104537600) and 1 year in the future (scheduled premieres)
    local maxEpoch="$(( $(date +%s) + 31622400 ))"
    (( val >= 1104537600 && val <= maxEpoch ))
}

function is_valid_year {
    local val="${1:-}"
    if ! [[ "${val}" =~ ^20[0-9]{2}$ ]]; then
        return 1
    fi
    local maxYear="$(( $(date +%Y) + 1 ))"
    (( val >= 2005 && val <= maxYear ))
}

function is_valid_episode_index {
    local val="${1:-}"
    [[ "${val}" =~ ^[1-9][0-9]{0,3}$ ]]
}

function is_valid_nonempty {
    [[ -n "${1:-}" && "${1:-}" != "null" && "${1:-}" != "NA" ]]
}

function is_valid_url {
    [[ "${1:-}" =~ ^https?://[^[:space:]]+$ ]]
}

function is_valid_enum {
    local val="${1:-}"
    shift
    local allowed
    for allowed in "$@"; do
        if [[ "${val}" == "${allowed}" ]]; then
            return 0
        fi
    done
    return 1
}

function is_valid_image_file {
    local file="${1:-}"
    [[ -f "${file}" && -s "${file}" ]] || return 1
    identify "${file}" >/dev/null 2>&1
}

function is_valid_media_file {
    local file="${1:-}"
    [[ -f "${file}" && -s "${file}" ]] || return 1
    local dur
    dur="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "${file}" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
    [[ -n "${dur}" && "${dur}" != "N/A" && "${dur}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    awk -v d="${dur}" 'BEGIN { exit !(d > 0) }'
}

# Normalizes & validates space/comma-separated audio or subtitle language specs.
# Usage: normalize_lang_spec <audio|subs> <raw_value> [empty_default]
function normalize_lang_spec {
    local kind="${1}"
    local raw="${2:-}"
    local emptyDefault="${3:-}"

    raw="${raw//,/ }"
    raw="${raw,,}"

    local -a rawToks=()
    read -ra rawToks <<<"${raw}"
    if [[ "${#rawToks[@]}" -eq 0 ]]; then
        printf "%s" "${emptyDefault}"
        return 0
    fi

    local -A seen=()
    local -a out=()
    local tok hasAll=0
    for tok in "${rawToks[@]}"; do
        [[ -z "${tok}" ]] && continue
        if [[ "${kind}" == "audio" ]]; then
            if [[ "${tok}" == "all" ]]; then
                hasAll=1
                continue
            elif [[ "${tok}" != "original" ]] && ! [[ "${tok}" =~ ^[a-z]{2,3}(-[a-z0-9]{2,4})?$ ]]; then
                return 1
            fi
        elif [[ "${kind}" == "subs" ]]; then
            if [[ "${tok}" == "all" ]]; then
                hasAll=1
                continue
            elif [[ "${tok}" == "none" ]]; then
                continue
            elif ! [[ "${tok}" =~ ^[a-z]{2,3}([-_][a-z0-9]{2,4})?(\.\*)?$ ]]; then
                return 1
            fi
        else
            return 1
        fi

        if [[ -z "${seen[${tok}]:-}" ]]; then
            seen["${tok}"]=1
            out+=("${tok}")
        fi
    done

    if [[ "${hasAll}" -eq 1 ]]; then
        printf "all"
    elif [[ "${#out[@]}" -eq 0 ]]; then
        printf "%s" "${emptyDefault}"
    else
        local IFS=' '
        printf "%s" "${out[*]}"
    fi
    return 0
}

# Master assertion wrapper: logs exact caller file, line number, variable name, and bad value
# Usage: assert_valid <type> <value> <var_name> [enum_values...]
function assert_valid {
    local vType="${1}"
    local vVal="${2:-}"
    local vName="${3:-unknown_var}"
    shift 3 || true

    local ok=0
    case "${vType}" in
        yt_id)         is_valid_yt_id "${vVal}" && ok=1 ;;
        channel_id)    is_valid_channel_id "${vVal}" && ok=1 ;;
        playlist_id)   is_valid_playlist_id "${vVal}" && ok=1 ;;
        uint)          is_valid_uint "${vVal}" && ok=1 ;;
        epoch)         is_valid_epoch "${vVal}" && ok=1 ;;
        year)          is_valid_year "${vVal}" && ok=1 ;;
        episode_index) is_valid_episode_index "${vVal}" && ok=1 ;;
        nonempty)      is_valid_nonempty "${vVal}" && ok=1 ;;
        url)           is_valid_url "${vVal}" && ok=1 ;;
        enum)          is_valid_enum "${vVal}" "$@" && ok=1 ;;
        image_file)    is_valid_image_file "${vVal}" && ok=1 ;;
        media_file)    is_valid_media_file "${vVal}" && ok=1 ;;
        *)
            printOutput "1" "[${BASH_SOURCE[1]##*/}:${BASH_LINENO[0]}] Unknown validation type [${vType}] for variable [${vName}]"
            return 1
            ;;
    esac

    if [[ "${ok}" -eq 1 ]]; then
        return 0
    else
        printOutput "1" "[${BASH_SOURCE[1]##*/}:${BASH_LINENO[0]}] Sanity check failed for [${vName}] (type: ${vType}) -- Got value: [${vVal}]"
        return 1
    fi
}

################################################################################
# SQL Helpers (MariaDB)
################################################################################
function sql_esc {
    local val="${1:-}"
    val="${val//\\/\\\\}"
    val="${val//\'/\'\'}"
    printf "%s" "${val}"
}

function db_query {
    local query="${1}"
    local output
    if output="$(mariadb --defaults-extra-file="${MY_CNF}" -N -B -e "${query}" 2>&1)"; then
        if [[ -n "${output}" ]]; then
            printf "%s\n" "${output}"
        fi
        return 0
    else
        echo -e "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [${colorRed}db_err${colorReset}] Query failed: ${query}" >&2
        echo -e "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [${colorRed}db_err${colorReset}] Output: ${output}" >&2
        return 1
    fi
}

function get_setting {
    local key="${1}"
    local default_val="${2:-}"
    local val
    val="$(db_query "SELECT COALESCE(setting_value, '') FROM settings WHERE setting_key = '$(sql_esc "${key}")' LIMIT 1;")"
    if [[ -z "${val}" ]]; then
        printf "%s" "${default_val}"
    else
        printf "%s" "${val}"
    fi
}

function log_media_history {
    local file_id="${1}"
    local field="${2}"
    local old_val="${3:-}"
    local new_val="${4:-}"

    if [[ "${old_val}" != "${new_val}" ]]; then
        db_query "INSERT INTO media_history (file_id, field_name, old_value, new_value)
                  VALUES ('$(sql_esc "${file_id}")', '$(sql_esc "${field}")', '$(sql_esc "${old_val}")', '$(sql_esc "${new_val}")');"
    fi
}

# Returns the most permissive settings across all enabled sources linked to a file_id,
# falling back to cached global default_* settings whenever a source leaves a rule blank.
# Guaranteed non-empty fields so IFS=$'\t' never shifts columns.
# Columns (14):
#   1:video_resolution 2:mark_watched 3:allow_shorts 4:allow_live 5:subtitle_languages
#   6:sb_video_mode 7:sb_video_required 8:sb_video_flags 9:audio_format
#   10:sb_audio_mode 11:sb_audio_required 12:sb_audio_flags
#   13:video_audio_langs 14:subtitle_auto_fallback
function get_effective_rules {
    local file_id="${1}"

    if [[ "${CACHED_DEFAULTS_LOADED:-0}" -ne 1 ]]; then
        CACHED_DEF_VID_AUDIO="$(get_setting "default_video_audio_langs" "original")"
        CACHED_DEF_VID_AUDIO="$(normalize_lang_spec "audio" "${CACHED_DEF_VID_AUDIO}" "original" || printf "original")"
        CACHED_DEF_SUBS="$(get_setting "default_subtitle_languages" "all")"
        CACHED_DEF_SUBS="$(normalize_lang_spec "subs" "${CACHED_DEF_SUBS}" "none" || printf "all")"
        CACHED_DEF_SUB_AUTO="$(get_setting "default_subtitle_auto_fallback" "0")"
        [[ "${CACHED_DEF_SUB_AUTO}" == "1" ]] || CACHED_DEF_SUB_AUTO="0"
        CACHED_DEFAULTS_LOADED=1
    fi

    local defVidAudio="${CACHED_DEF_VID_AUDIO}"
    local defSubs="${CACHED_DEF_SUBS}"
    local defSubAuto="${CACHED_DEF_SUB_AUTO}"

    local escDefVidAudio escDefSubs
    escDefVidAudio="$(sql_esc "${defVidAudio}")"
    escDefSubs="$(sql_esc "${defSubs}")"

    local rawRow
    rawRow="$(db_query "SELECT
        COALESCE(ELT(MAX(CAST(s.video_resolution AS UNSIGNED)),
            'none','import','144','240','360','480','720','1080','1440','2160','4320','original'), 'original'),
        COALESCE(MAX(s.mark_watched), 0),
        COALESCE(MAX(s.allow_shorts), 0),
        COALESCE(MAX(s.allow_live), 0),
        COALESCE(NULLIF(GROUP_CONCAT(DISTINCT COALESCE(NULLIF(s.subtitle_languages, ''), '${escDefSubs}') SEPARATOR ' '), ''), '${escDefSubs}'),
        COALESCE(ELT(MAX(CAST(s.sb_video_mode AS UNSIGNED)), 'disable', 'mark', 'remove'), 'disable'),
        COALESCE(MAX(IF(s.sb_video_mode != 'disable', s.sb_video_required, 0)), 0),
        COALESCE(NULLIF(SUBSTRING_INDEX(GROUP_CONCAT(CASE WHEN s.sb_video_mode != 'disable' THEN NULLIF(s.sb_video_flags, '') END ORDER BY CAST(s.sb_video_mode AS UNSIGNED) DESC, s.source_id ASC SEPARATOR '|'), '|', 1), ''), 'all'),
        COALESCE(ELT(MAX(CAST(s.audio_format AS UNSIGNED)), 'opus', 'mp3'), 'none'),
        COALESCE(ELT(MAX(CAST(s.sb_audio_mode AS UNSIGNED)), 'disable', 'remove'), 'disable'),
        COALESCE(MAX(IF(s.sb_audio_mode != 'disable', s.sb_audio_required, 0)), 0),
        COALESCE(NULLIF(SUBSTRING_INDEX(GROUP_CONCAT(CASE WHEN s.sb_audio_mode != 'disable' THEN NULLIF(s.sb_audio_flags, '') END ORDER BY CAST(s.sb_audio_mode AS UNSIGNED) DESC, s.source_id ASC SEPARATOR '|'), '|', 1), ''), 'all'),
        COALESCE(NULLIF(GROUP_CONCAT(DISTINCT COALESCE(NULLIF(s.video_audio_langs, ''), '${escDefVidAudio}') SEPARATOR ' '), ''), '${escDefVidAudio}'),
        COALESCE(MAX(COALESCE(s.subtitle_auto_fallback, ${defSubAuto})), ${defSubAuto})
    FROM media_sources ms
    JOIN sources s ON ms.source_id = s.source_id
    WHERE ms.file_id = '$(sql_esc "${file_id}")' AND s.enabled = 1
    HAVING COUNT(*) > 0;")"

    [[ -z "${rawRow}" ]] && return 1

    local rRes rWatched rShorts rLive rSubs rSbVid rSbVidReq rSbVidFlags rAudFmt rSbAud rSbAudReq rSbAudFlags rVidAudio rSubAuto
    IFS=$'\t' read -r rRes rWatched rShorts rLive rSubs rSbVid rSbVidReq rSbVidFlags rAudFmt rSbAud rSbAudReq rSbAudFlags rVidAudio rSubAuto <<<"${rawRow}"

    rSubs="$(normalize_lang_spec "subs" "${rSubs}" "none" || printf "%s" "${defSubs}")"
    rVidAudio="$(normalize_lang_spec "audio" "${rVidAudio}" "original" || printf "%s" "${defVidAudio}")"
    [[ "${rSubAuto}" == "1" ]] || rSubAuto="0"

    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
        "${rRes}" "${rWatched}" "${rShorts}" "${rLive}" "${rSubs}" \
        "${rSbVid}" "${rSbVidReq}" "${rSbVidFlags}" "${rAudFmt}" \
        "${rSbAud}" "${rSbAudReq}" "${rSbAudFlags}" "${rVidAudio}" "${rSubAuto}"
}

################################################################################
# Logging & Output Functions
################################################################################
function printOutput {
    local level="${1}"
    local msg="${2:-}"
    local logLevel

    if ! [[ "${level}" =~ ^[0-5]$ ]] || [[ -z "${msg}" ]]; then
        return 1
    fi

    case "${level}" in
        0) logLevel="[${colorRed}reqrd${colorReset}]" ;;
        1) logLevel="[${colorRed}error${colorReset}]" ;;
        2) logLevel="[${colorYellow}warn${colorReset}] " ;;
        3) logLevel="[${colorGreen}info${colorReset}] " ;;
        4) logLevel="[${colorCyan}verb${colorReset}] " ;;
        5) logLevel="[${colorPurple}DEBUG${colorReset}]" ;;
    esac

    if [[ "${level}" -le "${outputVerbosity:-3}" ]]; then
        if [[ "${level}" -eq 1 ]]; then
            echo -e "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   ${logLevel} ${msg}" >&2
            errorArr+=("${msg}")
        else
            echo -e "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   ${logLevel} ${msg}"
        fi
    fi

    if [[ -n "${CURRENT_JOB_ID:-}" ]] && [[ "${level}" -le "${outputVerbosity:-3}" ]]; then
        local esc=$'\033'
        local cleanMsg
        cleanMsg="$(sed -E -e "s/${esc}\[[0-9;]*m//g" -e 's/\\(033|e)\[[0-9;]*m//g' <<<"${msg}")"
        db_query "INSERT INTO job_logs (job_id, log_level, script_name, message)
                  VALUES (${CURRENT_JOB_ID}, ${level}, '$(sql_esc "${0##*/}")', '$(sql_esc "${cleanMsg}")');" >/dev/null 2>&1 || true
    fi
}

################################################################################
# Standard String, Time & Network Utilities
################################################################################
function timeDiff {
    local start="${1}"
    local end="${2:-$(($(date +%s%N)/1000000))}"
    if [[ "$(( (end - start) / 1000 ))" -le 5 ]]; then
        printf "%sms\n" "$(( end - start ))"
    else
        local T="$(( (end - start) / 1000 ))"
        local D="$((T/86400))" H="$((T/3600%24))" M="$((T/60%60))" S="$((T%60))"
        (( D > 0 )) && printf '%dd' "${D}"
        (( H > 0 )) && printf '%dh' "${H}"
        (( M > 0 )) && printf '%dm' "${M}"
        printf '%ds\n' "${S}"
    fi
}

function randomSleep {
    local min="${1:-5}"
    local max="${2:-30}"
    local sleepTime
    sleepTime="$(shuf -i "${min}-${max}" -n 1)"
    printOutput "4" "Pausing for ${sleepTime} seconds before continuing"
    sleep "${sleepTime}"
}

function throttleDlp {
    if ! [[ "${throttleMin:-0}" -eq 0 && "${throttleMax:-0}" -eq 0 ]]; then
        printOutput "4" "Throttling after yt-dlp call"
        randomSleep "${throttleMin}" "${throttleMax}"
    fi
}

function makeSafe {
    if [[ -z "${1:-}" ]]; then
        return 1
    fi
    local itemClean="${1}"
    while [[ "${itemClean:0:1}" =~ ^( |\.)$ ]]; do
        itemClean="${itemClean# }"
        itemClean="${itemClean#\.}"
    done
    while [[ "${itemClean:$(( ${#itemClean} - 1 )):1}" =~ ^( |\.)$ ]]; do
        itemClean="${itemClean% }"
        itemClean="${itemClean%\.}"
    done
    itemClean="${itemClean//\//_}"
    itemClean="${itemClean//\\/_}"
    itemClean="${itemClean//:/}"
    itemClean="${itemClean//\*/}"
    itemClean="${itemClean//\?/}"
    itemClean="${itemClean//\"/}"
    itemClean="${itemClean//</}"
    itemClean="${itemClean//>/}"
    itemClean="${itemClean//\|/}"
    while [[ "${itemClean}" =~ .*"_-_".* ]]; do
        itemClean="${itemClean//_-_/ - }"
    done
    while [[ "${itemClean}" =~ .*"  ".* ]]; do
        itemClean="${itemClean//  / }"
    done
    printf "%s" "${itemClean}"
}

function getBestThumbnailUrl {
    local ytId="${1}"
    assert_valid yt_id "${ytId}" "ytId" || return 1
    unset bestThumbUrl
    local resolutions=("maxresdefault" "sddefault" "hqdefault" "mqdefault" "default")
    local res httpCode
    for res in "${resolutions[@]}"; do
        httpCode="$(curl -sL -m 15 -o /dev/null -w '%{http_code}' "https://i.ytimg.com/vi/${ytId}/${res}.jpg" 2>/dev/null)"
        if [[ "${httpCode}" == "200" ]]; then
            bestThumbUrl="https://i.ytimg.com/vi/${ytId}/${res}.jpg"
            printOutput "5" "Validated thumbnail resolution [${res}] for file ID [${ytId}]"
            return 0
        fi
    done
    return 1
}

function callCurlDownload {
    local url="${1}"
    local dest="${2}"
    assert_valid url "${url}" "download_url" || return 1
    curl -sL -m 30 --retry 2 --retry-delay 5 "${url}" -o "${dest}" >/dev/null 2>&1
}

function sponsorApiCall {
    local endpoint="${1}"
    curlOutput="$(curl -sL -m 15 -A "madness-container (https://github.com/goose-ws)" "https://sponsor.ajay.app/api/${endpoint}" 2>&1)"
}

################################################################################
# Discord & Telegram Notification Suite
################################################################################
function raw_url_encode {
    local string="${1:-}"
    jq -rn --arg v "${string}" '$v|@uri'
}

function html_escape {
    local string="${1:-}"
    jq -rn --arg s "${string}" '$s | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")'
}

function send_telegram_msg {
    local botId="${1}"
    local chanId="${2}"
    local text="${3}"
    local image="${4:-}"

    [[ -z "${botId}" || -z "${chanId}" || -z "${text}" ]] && return 0

    if [[ -n "${image}" && -f "${image}" ]]; then
        local msgEncoded
        msgEncoded="$(raw_url_encode "${text}")"
        curl -sL -m 20 -X POST \
            "https://api.telegram.org/bot${botId}/sendPhoto?chat_id=${chanId}&parse_mode=html&caption=${msgEncoded}" \
            -F "photo=@\"${image}\"" >/dev/null 2>&1 || printOutput "2" "Failed to send Telegram image notification"
    else
        local msgEncoded
        msgEncoded="$(raw_url_encode "${text}")"
        curl -sL -m 20 \
            "https://api.telegram.org/bot${botId}/sendMessage?chat_id=${chanId}&parse_mode=html&text=${msgEncoded}" \
            >/dev/null 2>&1 || printOutput "2" "Failed to send Telegram text notification"
    fi
}

function send_discord_msg {
    local webhook="${1}"
    local text="${2}"
    local image="${3:-}"

    [[ -z "${webhook}" || -z "${text}" ]] && return 0

    local payloadJson
    payloadJson="$(jq -cn --arg content "${text}" '{content: $content}')"

    if [[ -n "${image}" && -f "${image}" ]]; then
        curl -sL -m 20 -H "Accept: application/json" -H "Content-Type: multipart/form-data" \
            -F "file=@\"${image}\"" \
            -F "payload_json=${payloadJson}" \
            -X POST "${webhook}" >/dev/null 2>&1 || printOutput "2" "Failed to send Discord image notification"
    else
        curl -sL -m 20 -H "Content-Type: application/json" \
            -d "${payloadJson}" \
            -X POST "${webhook}" >/dev/null 2>&1 || printOutput "2" "Failed to send Discord text notification"
    fi
}

# Unified notification dispatcher for 'video' or 'audio' downloads
# Usage: notify_download <video|audio> <header_title> <item_summary> [image_path]
function notify_download {
    local mediaKind="${1}" # 'video' or 'audio'
    local header="${2}"
    local summary="${3}"
    local imgPath="${4:-}"

    local tgBot tgChan dcWebhook
    tgBot="$(get_setting "telegram_bot_id" "")"
    if [[ "${mediaKind}" == "audio" ]]; then
        tgChan="$(get_setting "telegram_channel_audio" "")"
        dcWebhook="$(get_setting "discord_webhook_audio" "")"
    else
        tgChan="$(get_setting "telegram_channel_video" "")"
        dcWebhook="$(get_setting "discord_webhook_video" "")"
    fi

    if [[ -n "${tgBot}" && -n "${tgChan}" ]]; then
        local tgSummary="${summary}"
        local tgMax=3600
        [[ -n "${imgPath}" && -f "${imgPath}" ]] && tgMax=800
        if (( ${#tgSummary} > tgMax )); then
            tgSummary="${tgSummary:0:$(( tgMax - 3 ))}..."
        fi
        local tgHeaderEsc tgSummaryEsc
        tgHeaderEsc="$(html_escape "${header}")"
        tgSummaryEsc="$(html_escape "${tgSummary}")"
        printOutput "4" "Sending Telegram [${mediaKind}] notification..."
        send_telegram_msg "${tgBot}" "${tgChan}" "<b>${tgHeaderEsc}</b>${lineBreak}${tgSummaryEsc}" "${imgPath}"
    fi

    if [[ -n "${dcWebhook}" ]]; then
        local dcSummary="${summary}"
        if (( ${#dcSummary} > 1800 )); then
            dcSummary="${dcSummary:0:1797}..."
        fi
        printOutput "4" "Sending Discord [${mediaKind}] notification..."
        send_discord_msg "${dcWebhook}" "**${header}**${lineBreak}${dcSummary}" "${imgPath}"
    fi
}

function notify_error {
    local errMsg="${1}"
    local tgErrEnabled tgBot tgErrChan
    tgErrEnabled="$(get_setting "telegram_error_enabled" "0")"
    if [[ "${tgErrEnabled}" =~ ^(1|yes|true)$ ]]; then
        tgBot="$(get_setting "telegram_bot_id" "")"
        tgErrChan="$(get_setting "telegram_error_channel" "")"
        if [[ -n "${tgBot}" && -n "${tgErrChan}" ]]; then
            local tgErr="${errMsg}"
            if (( ${#tgErr} > 3600 )); then
                tgErr="${tgErr:0:3597}..."
            fi
            local tgScriptEsc tgErrEsc
            tgScriptEsc="$(html_escape "${0##*/}")"
            tgErrEsc="$(html_escape "${tgErr}")"
            send_telegram_msg "${tgBot}" "${tgErrChan}" "<b>${tgScriptEsc} Error</b>${lineBreak}${tgErrEsc}"
        fi
    fi
}

################################################################################
# Cookie Validation & Health Check Suite (/config/cookie.txt)
################################################################################
# Returns 0 if cookie is valid & logged-in, 1 if missing (optional), 2 if expired/invalid
function check_cookie_file {
    local doLiveCheck="${1:-1}"
    local prevStatus
    prevStatus="$(get_setting "cookie_status" "unknown")"

    if [[ ! -f "${COOKIE_FILE}" ]]; then
        printOutput "4" "No cookie file found at [${COOKIE_FILE}] -- Running in public-only mode."
        db_query "INSERT INTO settings (setting_key, setting_value, description)
                  VALUES ('cookie_status', 'missing', 'Current health status of /config/cookie.txt')
                  ON DUPLICATE KEY UPDATE setting_value = 'missing';"
        return 1
    fi
    if [[ ! -r "${COOKIE_FILE}" ]]; then
        local msg="Cookie file [${COOKIE_FILE}] is not readable by user [$(id -un)] -- Check host permissions!"
        printOutput "1" "${msg}"
        if [[ "${prevStatus}" != "unreadable" ]]; then
            notify_error "${msg}"
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('cookie_status', 'unreadable')
                      ON DUPLICATE KEY UPDATE setting_value = 'unreadable';"
        fi
        return 2
    fi

    if [[ ! -s "${COOKIE_FILE}" ]] || ! grep -qE "^# (Netscape )?HTTP Cookie File" "${COOKIE_FILE}" 2>/dev/null; then
        local msg="Cookie file [${COOKIE_FILE}] is empty or not in valid Netscape format!"
        printOutput "1" "${msg}"
        if [[ "${prevStatus}" != "invalid_format" ]]; then
            notify_error "${msg}"
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('cookie_status', 'invalid_format')
                      ON DUPLICATE KEY UPDATE setting_value = 'invalid_format';"
        fi
        return 2
    fi

    # Tier 2: Check for required auth cookies (SID, HSID, SSID, SAPISID, __Secure-1PSID, __Secure-3PSID)
    # and verify their expiration timestamps (column 5 in Netscape format)
    local nowEpoch
    nowEpoch="$(date +%s)"
    local authCount=0
    local expiredCount=0
    local earliestExpiry=0

    while IFS=$'\t' read -r domain flag path secure expiry name value || [[ -n "${domain:-}" ]]; do
        if [[ "${domain}" == "#HttpOnly_"* ]]; then
            domain="${domain#\#HttpOnly_}"
        elif [[ -z "${domain}" || "${domain:0:1}" == "#" ]]; then
            continue
        fi
        if [[ "${domain}" =~ youtube\.com|google\.com ]] && [[ "${name}" =~ ^(SID|HSID|SSID|APISID|SAPISID|__Secure-1PSID|__Secure-3PSID|LOGIN_INFO)$ ]]; then
            (( authCount++ ))
            if [[ "${expiry}" =~ ^[0-9]+$ && "${expiry}" -gt 0 ]]; then
                if (( expiry <= nowEpoch )); then
                    (( expiredCount++ ))
                elif (( earliestExpiry == 0 || expiry < earliestExpiry )); then
                    earliestExpiry="${expiry}"
                fi
            fi
        fi
    done < "${COOKIE_FILE}"

    if [[ "${authCount}" -eq 0 ]]; then
        local msg="Cookie file [${COOKIE_FILE}] contains no required authentication cookies (SID/__Secure-1PSID missing)!"
        printOutput "2" "${msg}"
        if [[ "${prevStatus}" != "unauthenticated" ]]; then
            notify_error "${msg}"
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('cookie_status', 'unauthenticated')
                      ON DUPLICATE KEY UPDATE setting_value = 'unauthenticated';"
        fi
        return 2
    fi

    if [[ "${expiredCount}" -gt 0 ]]; then
        local msg="Cookie file [${COOKIE_FILE}] has [${expiredCount}] expired authentication cookie(s)!"
        printOutput "1" "${msg}"
        if [[ "${prevStatus}" != "expired" ]]; then
            notify_error "${msg}"
            db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('cookie_status', 'expired')
                      ON DUPLICATE KEY UPDATE setting_value = 'expired';"
        fi
        return 2
    fi

    # Tier 3: Live check against upstream to verify session hasn't been revoked server-side
    if [[ "${doLiveCheck}" -eq 1 ]]; then
        printOutput "4" "Performing live authentication check with [${COOKIE_FILE}]..."
        local ytPage
        ytPage="$(curl -sL -m 15 -b "${COOKIE_FILE}" \
            -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
            "https://www.youtube.com/feed/playlists" 2>/dev/null || true)"

        if ! grep -q '"LOGGED_IN":true' <<<"${ytPage}"; then
            local msg="Upstream service rejected session in [${COOKIE_FILE}] (LOGGED_IN:false -- session expired or revoked server-side)!"
            printOutput "1" "${msg}"
            if [[ "${prevStatus}" != "revoked" ]]; then
                notify_error "${msg}"
                db_query "INSERT INTO settings (setting_key, setting_value) VALUES ('cookie_status', 'revoked')
                          ON DUPLICATE KEY UPDATE setting_value = 'revoked';"
            fi
            return 2
        fi
    fi

    local expMsg=""
    if (( earliestExpiry > 0 )); then
        local daysLeft="$(( (earliestExpiry - nowEpoch) / 86400 ))"
        expMsg=" (earliest auth token expires in ${daysLeft}d)"
        if (( daysLeft <= 14 )); then
            local warnMsg="Authentication cookie [${COOKIE_FILE}] will expire in ${daysLeft} day(s) -- Re-export soon to avoid interrupted downloads."
            printOutput "2" "${warnMsg}"
            local lastWarnEpoch
            lastWarnEpoch="$(get_setting "cookie_expiry_warn_last" "0")"
            is_valid_uint "${lastWarnEpoch}" || lastWarnEpoch=0
            if (( nowEpoch - lastWarnEpoch >= 86400 )); then
                notify_error "${warnMsg}"
                db_query "INSERT INTO settings (setting_key, setting_value, description)
                          VALUES ('cookie_expiry_warn_last', '${nowEpoch}', 'Internal timestamp of last proactive cookie expiration warning')
                          ON DUPLICATE KEY UPDATE setting_value = '${nowEpoch}';"
            fi
        else
            db_query "DELETE FROM settings WHERE setting_key = 'cookie_expiry_warn_last';"
        fi
    fi

    printOutput "3" "Cookie file [${COOKIE_FILE}] verified: Authenticated session active${expMsg}."
    db_query "INSERT INTO settings (setting_key, setting_value, description)
              VALUES ('cookie_status', 'valid', 'Current health status of /config/cookie.txt')
              ON DUPLICATE KEY UPDATE setting_value = 'valid';"
    return 0
}

function load_cookie_opts {
    local doLive="${1:-0}"
    COOKIE_OPTS=()
    if check_cookie_file "${doLive}"; then
        # Leading dot prevents per-item `rm -rf "${tmpDir:?}/"*` from wiping the cookie copy;
        # the script EXIT trap (`rm -rf "${tmpDir}"`) still cleans it up automatically.
        cp "${COOKIE_FILE}" "${tmpDir}/.working_cookie.txt"
        chmod 600 "${tmpDir}/.working_cookie.txt"
        COOKIE_OPTS=(--cookies "${tmpDir}/.working_cookie.txt")
    fi
}

################################################################################
# SponsorBlock Segment Availability Check
# Returns 0 if matching segments exist, 1 if not found (404/empty), 2 on API error
################################################################################
# Expands a yt-dlp-style SponsorBlock category spec (including all/default and
# -exclusions) into a compact JSON array for the SponsorBlock skipSegments API.
# Matches yt-dlp defaults: default=all for 'mark', default=all,-filler for 'remove'.
function expand_sponsorblock_categories {
    local flagsSpec="${1:-all}"
    local mode="${2:-remove}"

    jq -cn --arg spec "${flagsSpec}" --arg mode "${mode}" '
        ["sponsor","intro","outro","selfpromo","preview","filler","interaction","music_offtopic"] as $skip
        | (if $mode == "mark" then $skip + ["poi_highlight","chapter"] else $skip end) as $all
        | (if $mode == "mark" then $all else ($skip - ["filler"]) end) as $def
        | ($spec | ascii_downcase | gsub("[ \t\r\n,]+"; ",") | split(",") | map(select(length > 0))) as $toks
        | (if ($toks | length) == 0 then ["all"] else $toks end) as $items
        | reduce $items[] as $t ([];
            if ($t | startswith("-")) then
                ($t[1:]) as $rm
                | if $rm == "all" then []
                  elif $rm == "default" then (. - $def)
                  else (. - [$rm])
                  end
            elif $t == "all" then . + ($all - .)
            elif $t == "default" then . + ($def - .)
            elif (index($t) == null) then . + [$t]
            else .
            end
          )
    ' 2>/dev/null || printf '["sponsor"]'
}

# Usage: check_sponsorblock_segments <yt_id> [flags_spec] [mark|remove]
# Returns: 0 = segments found (or empty category list), 1 = not found, 2 = API/network error
function check_sponsorblock_segments {
    local ytId="${1}"
    local flagsSpec="${2:-all}"
    local mode="${3:-remove}"
    assert_valid yt_id "${ytId}" "sb_ytId" || return 2

    local catsJson
    catsJson="$(expand_sponsorblock_categories "${flagsSpec}" "${mode}")"
    if [[ "${catsJson}" == "[]" ]]; then
        printOutput "4" "SponsorBlock category spec [${flagsSpec}] resolved to empty for [${ytId}] -- Skipping wait."
        return 0
    fi

    local actionsJson='["skip"]'
    [[ "${mode}" == "mark" ]] && actionsJson='["skip","poi","chapter"]'

    local catsEnc actionsEnc
    catsEnc="$(raw_url_encode "${catsJson}")"
    actionsEnc="$(raw_url_encode "${actionsJson}")"

    local respFile
    if [[ -n "${tmpDir:-}" && -d "${tmpDir}" ]]; then
        respFile="${tmpDir}/sb_${ytId}_${RANDOM}.json"
    else
        respFile="/tmp/.madness_sb_${$}_${RANDOM}.json"
    fi

    local httpCode=""
    httpCode="$(curl -sL -m 10 \
        -A "madness-container (https://github.com/goose-ws)" \
        -o "${respFile}" -w "%{http_code}" \
        "https://sponsor.ajay.app/api/skipSegments?videoID=${ytId}&service=YouTube&categories=${catsEnc}&actionTypes=${actionsEnc}" \
        2>/dev/null)" || true
    [[ "${httpCode}" =~ ^[0-9]{3}$ ]] || httpCode="000"

    case "${httpCode}" in
        200)
            if jq -e 'type == "array" and length > 0' "${respFile}" >/dev/null 2>&1; then
                rm -f "${respFile}"
                db_query "UPDATE media SET sb_available = 'found', sb_checked_at = NOW() WHERE file_id = '$(sql_esc "${ytId}")';"
                return 0
            elif jq -e 'type == "array" and length == 0' "${respFile}" >/dev/null 2>&1; then
                rm -f "${respFile}"
                db_query "UPDATE media SET sb_available = 'not_found', sb_checked_at = NOW() WHERE file_id = '$(sql_esc "${ytId}")';"
                return 1
            else
                printOutput "2" "SponsorBlock API returned unexpected HTTP 200 payload for [${ytId}] -- Leaving sb_available unchanged."
                rm -f "${respFile}"
                return 2
            fi
            ;;
        404)
            rm -f "${respFile}"
            db_query "UPDATE media SET sb_available = 'not_found', sb_checked_at = NOW() WHERE file_id = '$(sql_esc "${ytId}")';"
            return 1
            ;;
        *)
            local errSnippet=""
            errSnippet="$(head -c 160 "${respFile}" 2>/dev/null | tr '\r\n' '  ' || true)"
            printOutput "2" "SponsorBlock API check for [${ytId}] returned HTTP ${httpCode}${errSnippet:+ (${errSnippet})} -- Leaving sb_available unchanged."
            rm -f "${respFile}"
            return 2
            ;;
    esac
}

################################################################################
# Shared Media, Tagging, Artwork & Upstream Metadata Helpers
################################################################################

# Single-pass unescape for MariaDB batch-mode (-B) text output without double-unescaping '\\n'.
function unescape_db_text {
    local raw="${1:-}"
    [[ -z "${raw}" ]] && return 0
    jq -rn --arg s "${raw}" '
        $s
        | gsub("\\\\(?<c>[\\\\ntr0])"; {"\\":"\\","n":"\n","t":"\t","r":"\r","0":""}[.c])
        | gsub("\r\n"; "\n")
    '
}

# Extracts the final 11-char media ID from a filename/folder ending in [ID] or [_ID]
function extract_yt_id_from_tag {
    local text="${1:-}"
    if [[ "${text}" =~ \[_?([A-Za-z0-9_-]{11})\](\.[A-Za-z0-9]{2,4})?$ ]]; then
        printf "%s" "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# Probes video readability + resolution/dimensions/ext/duration in a single ffprobe call.
# Sets PROBED_RES, PROBED_DIMS, PROBED_EXT, PROBED_DUR; returns 0 on valid video, 1 otherwise.
function probe_video_metadata {
    local filePath="${1:-}"
    PROBED_RES=""
    PROBED_DIMS=""
    PROBED_EXT="${filePath##*.}"
    PROBED_EXT="${PROBED_EXT,,}"
    PROBED_DUR=""

    [[ -f "${filePath}" && -s "${filePath}" ]] || return 1

    local probeOut
    probeOut="$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=width,height:format=duration \
        -of default=noprint_wrappers=1 "${filePath}" 2>/dev/null | tr -d '\r' || true)"
    [[ -z "${probeOut}" ]] && return 1

    local w="" h="" dur="" k v
    while IFS='=' read -r k v; do
        case "${k}" in
            width)    [[ -z "${w}" ]] && w="${v}" ;;
            height)   [[ -z "${h}" ]] && h="${v}" ;;
            duration) dur="${v}" ;;
        esac
    done <<<"${probeOut}"

    if [[ -z "${dur}" || "${dur}" == "N/A" ]] || ! [[ "${dur}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        return 1
    fi
    if ! awk -v d="${dur}" 'BEGIN { exit !(d > 0) }'; then
        return 1
    fi
    if ! [[ "${w}" =~ ^[0-9]+$ && "${h}" =~ ^[0-9]+$ ]] || (( w <= 0 || h <= 0 )); then
        return 1
    fi

    PROBED_DUR="${dur}"
    PROBED_DIMS="${w}x${h}"
    if (( h > w )); then
        if   (( w >= 4320 )); then PROBED_RES="4320p"
        elif (( w >= 2160 )); then PROBED_RES="2160p"
        elif (( w >= 1440 )); then PROBED_RES="1440p"
        elif (( w >= 1080 )); then PROBED_RES="1080p"
        elif (( w >= 720  )); then PROBED_RES="720p"
        elif (( w >= 480  )); then PROBED_RES="480p"
        elif (( w >= 360  )); then PROBED_RES="360p"
        elif (( w >= 240  )); then PROBED_RES="240p"
        elif (( w >= 144  )); then PROBED_RES="144p"
        else PROBED_RES="${w}p"
        fi
    else
        if   (( w >= 7680 || h >= 4320 )); then PROBED_RES="4320p"
        elif (( w >= 3840 || h >= 2160 )); then PROBED_RES="2160p"
        elif (( w >= 2560 || h >= 1440 )); then PROBED_RES="1440p"
        elif (( w >= 1920 || h >= 1080 )); then PROBED_RES="1080p"
        elif (( w >= 1280 || h >= 720  )); then PROBED_RES="720p"
        elif (( w >= 854  || h >= 480  )); then PROBED_RES="480p"
        elif (( w >= 640  || h >= 360  )); then PROBED_RES="360p"
        elif (( w >= 426  || h >= 240  )); then PROBED_RES="240p"
        elif (( w >= 256  || h >= 144  )); then PROBED_RES="144p"
        else PROBED_RES="${h}p"
        fi
    fi
    return 0
}

# Generates an annotated SeasonYYYY.jpg poster from show.jpg (falls back to plain copy on error).
function generate_season_poster {
    local showPoster="${1}"
    local seasonPoster="${2}"
    local year="${3}"

    [[ -f "${showPoster}" ]] || return 1
    assert_valid year "${year}" "year" || return 1
    if ! is_valid_image_file "${showPoster}"; then
        printOutput "2" "Skipping season poster [Season ${year}] -- Source [${showPoster}] is not a valid image."
        return 1
    fi

    local pHeight tHeight sHeight fontArg
    pHeight="$(identify -format "%h" "${showPoster}" 2>/dev/null || echo "1000")"
    is_valid_uint "${pHeight}" || pHeight=1000
    tHeight="$(( pHeight * 30 / 100 ))"
    sHeight="$(( tHeight * 3 / 100 ))"
    [[ "${sHeight}" -lt 1 ]] && sHeight=1

    if [[ -f "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf" ]]; then
        fontArg="/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf"
    elif [[ -f "/usr/share/fonts/dejavu/DejaVuSans.ttf" ]]; then
        fontArg="/usr/share/fonts/dejavu/DejaVuSans.ttf"
    else
        fontArg="DejaVu-Sans-Bold"
    fi

    local tmpRoot="${tmpDir:-/tmp}"
    local tmpSeason="${tmpRoot}/season_${year}_$(date +%s%N).jpg"
    if convert "${showPoster}" -gravity Center \
        -font "${fontArg}" -pointsize "${tHeight}" \
        -fill white -stroke black -strokewidth "${sHeight}" \
        -annotate 0 "${year}" "${tmpSeason}" 2>/dev/null && is_valid_image_file "${tmpSeason}"; then
        mv "${tmpSeason}" "${seasonPoster}"
        return 0
    fi

    rm -f "${tmpSeason}"
    printOutput "2" "ImageMagick annotation failed for [Season ${year}] -- Falling back to show.jpg copy."
    cp "${showPoster}" "${seasonPoster}"
    return 1
}

# Populates AUDIO_TAG_ARGS for Opus stream-level Vorbis comments or MP3 ID3v2.3 tags.
function build_audio_tag_args {
    local fmt="${1}"
    local tagTitle="${2}"
    local trackNum="${3}"
    local totalTracks="${4}"
    local tagArtist="${5}"
    local tagAlbum="${6}"
    local tagYear="${7}"

    AUDIO_TAG_ARGS=(-map_metadata -1 -map_metadata:s:a -1)
    if [[ "${fmt}" == "opus" ]]; then
        # Ogg/Opus stores Vorbis comments on the audio stream (s:a:0), not the container
        AUDIO_TAG_ARGS+=(
            -metadata:s:a:0 "TITLE=${tagTitle}"
            -metadata:s:a:0 "TRACKNUMBER=${trackNum}"
            -metadata:s:a:0 "TRACKTOTAL=${totalTracks}"
            -metadata:s:a:0 "ARTIST=${tagArtist}"
            -metadata:s:a:0 "ALBUMARTIST=${tagArtist}"
            -metadata:s:a:0 "ALBUM=${tagAlbum}"
            -metadata:s:a:0 "DATE=${tagYear}"
        )
    else
        AUDIO_TAG_ARGS+=(
            -id3v2_version 3
            -metadata "title=${tagTitle}"
            -metadata "track=${trackNum}/${totalTracks}"
            -metadata "artist=${tagArtist}"
            -metadata "album_artist=${tagArtist}"
            -metadata "album=${tagAlbum}"
            -metadata "date=${tagYear}"
        )
    fi
}

# Losslessly re-tags all .opus/.mp3 tracks inside an album directory (preserving ', Version N').
function retag_audio_album {
    local albDir="${1}"
    local artistName="${2}"
    local albumTitle="${3}"
    local albumYear="${4}"

    [[ -d "${albDir}" ]] || return 1
    if [[ ! -w "${albDir}" ]]; then
        printOutput "2" "Audio album directory [${albDir}] is not writable -- Skipping re-tag."
        return 1
    fi

    local albBase="${albDir##*/}"
    local albTag="${albumTitle}"
    if [[ "${albBase}" =~ ,\ Version\ ([0-9]+)\ \( ]] && [[ "${albTag}" != *", Version ${BASH_REMATCH[1]}" ]]; then
        albTag="${albumTitle}, Version ${BASH_REMATCH[1]}"
    fi

    local -a tracks=()
    readarray -t tracks < <(find "${albDir}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" \) 2>/dev/null | sort)
    if [[ "${#tracks[@]}" -eq 0 || -z "${tracks[0]:-}" ]]; then
        return 1
    fi

    local totalT="${#tracks[@]}"
    local tTot tmpRoot="${tmpDir:-/tmp}"
    tTot="$(printf '%02d' "${totalT}")"
    local tIdx=0 updatedAny=0 trk ext base tTitle tNum tmpOut

    for trk in "${tracks[@]}"; do
        [[ -z "${trk}" ]] && continue
        (( ++tIdx ))
        ext="${trk##*.}"
        ext="${ext,,}"
        base="${trk##*/}"
        tTitle="${base%.*}"
        if [[ "${tTitle}" =~ ^[0-9]{2,3}\ -\ (.+)$ ]]; then
            tTitle="${BASH_REMATCH[1]}"
        fi
        (( totalT == 1 )) && tTitle="${albumTitle}"

        tNum="$(printf '%02d' "${tIdx}")"
        tmpOut="${tmpRoot}/retag_${$}_${tIdx}_$(date +%s%N).${ext}"

        build_audio_tag_args "${ext}" "${tTitle}" "${tNum}" "${tTot}" "${artistName}" "${albTag}" "${albumYear}"

        if ffmpeg -nostdin -hide_banner -loglevel error -y -i "${trk}" -map 0:a:0 "${AUDIO_TAG_ARGS[@]}" -c:a copy "${tmpOut}" 2>/dev/null \
           && is_valid_media_file "${tmpOut}"; then
            mv "${tmpOut}" "${trk}"
            updatedAny=1
        else
            rm -f "${tmpOut}"
            printOutput "2" "Failed to re-tag audio track [${trk}]"
        fi
    done

    (( updatedAny == 1 ))
}

# Re-tags every album directory under a channel's audio folder; sets RETAGGED_ALBUM_COUNT.
function retag_channel_audio_tracks {
    local chanId="${1}"
    local artistDir="${2}"
    local newArtistName="${3}"
    RETAGGED_ALBUM_COUNT=0

    [[ -d "${artistDir}" ]] || return 0
    if [[ ! -w "${artistDir}" ]]; then
        printOutput "2" "Audio artist directory [${artistDir}] is not writable -- Skipping re-tag."
        return 0
    fi

    local -A mediaTitleById=()
    local -A mediaYearById=()
    local fId fTitle fYear
    while IFS=$'\t' read -r fId fTitle fYear; do
        [[ -z "${fId}" ]] && continue
        mediaTitleById["_${fId}"]="${fTitle}"
        mediaYearById["_${fId}"]="${fYear}"
    done < <(db_query "SELECT file_id, title, upload_year
                       FROM media
                       WHERE channel_id = '$(sql_esc "${chanId}")'
                         AND audio_status = 'downloaded';")

    printOutput "3" "Re-tagging embedded audio metadata under [${artistDir##*/}] for artist [${newArtistName}]..."

    local albDir albBase ytId albTitle albYear
    while IFS= read -r albDir; do
        [[ -z "${albDir}" ]] && continue
        albBase="${albDir##*/}"
        ytId="$(extract_yt_id_from_tag "${albBase}" || true)"

        if [[ -n "${ytId}" && -n "${mediaTitleById[_${ytId}]:-}" ]]; then
            albTitle="${mediaTitleById[_${ytId}]}"
            albYear="${mediaYearById[_${ytId}]}"
        else
            albTitle="${albBase% \[*\]}"
            albYear="$(date +%Y)"
            if [[ "${albTitle}" =~ ^(.*)\ \(([0-9]{4})\)$ ]]; then
                albTitle="${BASH_REMATCH[1]}"
                albYear="${BASH_REMATCH[2]}"
            fi
        fi

        if retag_audio_album "${albDir}" "${newArtistName}" "${albTitle}" "${albYear}"; then
            (( ++RETAGGED_ALBUM_COUNT ))
        fi
    done < <(find "${artistDir}" -maxdepth 1 -mindepth 1 -type d -not -name '.*' 2>/dev/null | sort)

    if (( RETAGGED_ALBUM_COUNT > 0 )); then
        printOutput "3" "Re-tagged [${RETAGGED_ALBUM_COUNT}] audio album(s) for artist [${newArtistName}]."
    fi
}

# Fetches channel /about metadata (aboutChannelViewModel, with browse fallback)
# using JSONDecoder.raw_decode and dynamic clientVersion, logging errors instead of dropping them.
function fetch_channel_about_stats {
    local chanId="${1}"
    assert_valid channel_id "${chanId}" "chanId" || return 1

    local errFile
    if [[ -n "${tmpDir:-}" && -d "${tmpDir}" ]]; then
        errFile="${tmpDir}/about_err_${chanId}_${RANDOM}.log"
    else
        errFile="/tmp/.madness_about_err_${$}_${RANDOM}.log"
    fi

    local outJson="" rc=0
    outJson="$(python3 - "${chanId}" <<'PY' 2>"${errFile}"
import datetime
import json
import re
import sys
import urllib.parse
import urllib.request

chan_id = sys.argv[1]
ua = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)


def extract_yt_initial_data(html):
    decoder = json.JSONDecoder()
    for marker in (
        "var ytInitialData",
        'window["ytInitialData"]',
        "window['ytInitialData']",
    ):
        pos = 0
        while True:
            idx = html.find(marker, pos)
            if idx == -1:
                break
            eq = html.find("=", idx + len(marker))
            if eq == -1:
                break
            j = eq + 1
            while j < len(html) and html[j].isspace():
                j += 1
            if j < len(html) and html[j] == "{":
                try:
                    obj, _ = decoder.raw_decode(html, j)
                    if isinstance(obj, dict):
                        return obj
                except json.JSONDecodeError:
                    pass
            pos = idx + len(marker)
    return None


def find_key(obj, target):
    if isinstance(obj, dict):
        if target in obj:
            yield obj[target]
        for v in obj.values():
            yield from find_key(v, target)
    elif isinstance(obj, list):
        for v in obj:
            yield from find_key(v, target)


def text_of(val):
    if isinstance(val, str):
        return val.strip()
    if isinstance(val, dict):
        if isinstance(val.get("content"), str):
            return val["content"].strip()
        if isinstance(val.get("simpleText"), str):
            return val["simpleText"].strip()
        if isinstance(val.get("runs"), list):
            return "".join(r.get("text", "") for r in val["runs"] if isinstance(r, dict)).strip()
    return ""


def parse_count(val):
    s = text_of(val).replace(",", "")
    if not s:
        return 0
    m = re.search(r"([0-9]+(?:\.[0-9]+)?)\s*([KMB])?\b", s, re.I)
    if not m:
        return 0
    num = float(m.group(1))
    mult = {"K": 1_000, "M": 1_000_000, "B": 1_000_000_000}.get((m.group(2) or "").upper(), 1)
    return int(round(num * mult))


def parse_joined_epoch(val):
    s = text_of(val)
    if not s:
        return 0
    s = re.sub(r"^\s*Joined\s+", "", s, flags=re.I).replace(".", "").strip()
    for fmt in ("%b %d, %Y", "%B %d, %Y", "%d %b %Y", "%d %B %Y"):
        try:
            dt = datetime.datetime.strptime(s, fmt).replace(tzinfo=datetime.timezone.utc)
            return int(dt.timestamp())
        except ValueError:
            continue
    return 0


try:
    url = f"https://www.youtube.com/channel/{chan_id}/about?hl=en&gl=US"
    base_headers = {
        "User-Agent": ua,
        "Accept-Language": "en-US,en;q=0.9",
        "Cookie": "SOCS=CAI",
    }
    req = urllib.request.Request(url, headers=base_headers)
    html = urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "ignore")
    data = extract_yt_initial_data(html)
    if not data:
        print(f"ytInitialData not found (html_len={len(html)})", file=sys.stderr)
        sys.exit(1)

    vms = list(find_key(data, "aboutChannelViewModel"))
    vm = vms[0] if vms else None

    if not vm:
        eps = list(find_key(data, "aboutChannelEndpoint"))
        tokens = list(find_key(eps, "token")) if eps else []
        if tokens:
            ver_m = re.search(r'"INNERTUBE_CLIENT_VERSION"\s*:\s*"([^"]+)"', html)
            client_ver = ver_m.group(1) if ver_m else f"2.{datetime.date.today().strftime('%Y%m%d')}.00.00"
            key_m = re.search(r'"INNERTUBE_API_KEY"\s*:\s*"([^"]+)"', html)
            browse_url = "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"
            if key_m:
                browse_url += f"&key={urllib.parse.quote(key_m.group(1), safe='')}"
            body = json.dumps({
                "context": {"client": {"clientName": "WEB", "clientVersion": client_ver, "hl": "en", "gl": "US"}},
                "continuation": tokens[0],
            }).encode("utf-8")
            post_headers = dict(base_headers)
            post_headers["Content-Type"] = "application/json"
            req2 = urllib.request.Request(browse_url, data=body, headers=post_headers)
            resp = json.loads(urllib.request.urlopen(req2, timeout=20).read().decode("utf-8", "ignore"))
            vms2 = list(find_key(resp, "aboutChannelViewModel"))
            if vms2:
                vm = vms2[0]

    if not isinstance(vm, dict):
        print(f"aboutChannelViewModel missing (html_len={len(html)})", file=sys.stderr)
        sys.exit(1)

    canon = text_of(vm.get("canonicalChannelUrl"))
    if canon.startswith("http://"):
        canon = "https://" + canon[7:]
    handle = ""
    hm = re.search(r"youtube\.com/(@[^/?#]+)", canon, re.I)
    if hm:
        handle = hm.group(1)

    out = {
        "description": text_of(vm.get("description")),
        "canonical_url": canon,
        "handle": handle,
        "sub_count": parse_count(vm.get("subscriberCountText")),
        "vid_count": parse_count(vm.get("videoCountText")),
        "view_count": parse_count(vm.get("viewCountText")),
        "joined_epoch": parse_joined_epoch(vm.get("joinedDateText")),
        "country": text_of(vm.get("country")),
    }
    print(json.dumps(out))
except Exception as err:
    print(str(err), file=sys.stderr)
    sys.exit(1)
PY
    )" || rc=$?

    local errMsg=""
    [[ -f "${errFile}" ]] && errMsg="$(tr '\r\n' '  ' < "${errFile}" | head -c 300)"
    rm -f "${errFile}"

    if [[ "${rc}" -ne 0 || -z "${outJson}" ]]; then
        [[ -n "${errMsg}" ]] && printOutput "2" "Failed to fetch /about stats for [${chanId}]: ${errMsg}" >&2
        return 1
    fi
    printf "%s\n" "${outJson}"
}

# Validates a Python-compatible regular expression (matching the Web UI Rule Simulator).
# Prints the compilation error to stderr and returns 1 if invalid.
function validate_regex_pattern {
    local pattern="${1:-}"
    [[ -z "${pattern}" ]] && return 0
    python3 - "${pattern}" <<'PY'
import re, sys
try:
    re.compile(sys.argv[1])
except re.error as err:
    print(err, file=sys.stderr)
    sys.exit(1)
PY
}

# Evaluates tab-separated "key<TAB>title" lines on stdin using Python regexes
# and an optional max_videos retention cap.
# Usage: eval_regex_catalog <inc_regex> <exc_regex> <max_videos> [unescape_db:0|1]
# Outputs "key<TAB>action<TAB>rank" (action: KEEP|FILTER_INC|FILTER_EXC|PRUNE).
# Exits 2 with an error message on stderr if either regex fails to compile.
function eval_regex_catalog {
    local incPattern="${1:-}"
    local excPattern="${2:-}"
    local maxVideos="${3:-0}"
    local unescapeDb="${4:-0}"
    [[ "${maxVideos}" =~ ^[0-9]+$ ]] || maxVideos=0

    local pyScript=""
    IFS= read -r -d '' pyScript <<'PY' || true
import re, sys

inc_pat = sys.argv[1]
exc_pat = sys.argv[2]
max_vids = int(sys.argv[3])
unescape_db = sys.argv[4] == "1"

try:
    inc_re = re.compile(inc_pat) if inc_pat else None
except re.error as err:
    print(f"include regex error: {err}", file=sys.stderr)
    sys.exit(2)

try:
    exc_re = re.compile(exc_pat) if exc_pat else None
except re.error as err:
    print(f"exclude regex error: {err}", file=sys.stderr)
    sys.exit(2)

unesc_re = re.compile(r"\\([\\ntr0])")
unesc_map = {"\\": "\\", "n": "\n", "t": "\t", "r": "\r", "0": ""}

kept = 0
write = sys.stdout.write
for raw in sys.stdin:
    line = raw.rstrip("\r\n")
    if not line:
        continue
    parts = line.split("\t", 1)
    key = parts[0]
    title = parts[1] if len(parts) > 1 else ""
    if unescape_db and "\\" in title:
        title = unesc_re.sub(lambda m: unesc_map[m.group(1)], title).replace("\r\n", "\n")

    if inc_re is not None and not inc_re.search(title):
        write(f"{key}\tFILTER_INC\t0\n")
    elif exc_re is not None and exc_re.search(title):
        write(f"{key}\tFILTER_EXC\t0\n")
    elif max_vids > 0 and kept >= max_vids:
        write(f"{key}\tPRUNE\t0\n")
    else:
        kept += 1
        write(f"{key}\tKEEP\t{kept}\n")
PY
    python3 -c "${pyScript}" "${incPattern}" "${excPattern}" "${maxVideos}" "${unescapeDb}"
}