#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/verifier.bash
# Cross-checks /media/video and /media/audio on disk against MariaDB.
# Detects:
#   1. Orphaned video/audio files on disk not tracked as 'downloaded' in DB
#   2. DB items marked 'downloaded' that are missing on disk
#   3. Corrupt / unreadable video or audio files (via ffprobe)
#   4. Downloaded video files or audio folders whose path/name doesn't match DB
#   5. Missing or mismatched media specs (video_resolution/dimensions/ext, audio_format)
# Pass '--fix' as $1 to automatically adopt/backfill orphans, quarantine &
# re-queue corrupt/missing items, and two-pass rename mismatched files.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

FIX_MODE=0
if [[ "${1:-}" == "--fix" ]]; then
    FIX_MODE=1
    load_cookie_opts 0
fi

VIDEO_DIR_WRITABLE=0
AUDIO_DIR_WRITABLE=0
[[ -w "${VIDEO_DIR}" ]] && VIDEO_DIR_WRITABLE=1
[[ -w "${AUDIO_DIR}" ]] && AUDIO_DIR_WRITABLE=1

PLEX_SCHEME="$(get_setting "plex_scheme" "https")"
PLEX_HOST="$(get_setting "plex_host" "plex")"
PLEX_PORT="$(get_setting "plex_port" "32400")"
PLEX_TOKEN="$(get_setting "plex_token" "")"
PLEX_BASE_URL="${PLEX_SCHEME}://${PLEX_HOST}:${PLEX_PORT}"

printOutput "3" "${colorBlue}############### Verifying Media Library Integrity (fix=${FIX_MODE}) ###############${colorReset}"
if [[ "${FIX_MODE}" -eq 1 ]]; then
    [[ "${VIDEO_DIR_WRITABLE}" -eq 0 ]] && printOutput "2" "Video directory [${VIDEO_DIR}] is read-only -- Filesystem moves/quarantines will be skipped."
    [[ "${AUDIO_DIR_WRITABLE}" -eq 0 ]] && printOutput "2" "Audio directory [${AUDIO_DIR}] is read-only -- Filesystem moves/quarantines will be skipped."
fi

# extract_yt_id_from_tag, probe_video_metadata, and retag_channel_audio_tracks are shared via lib/common.bash

################################################################################
# Helper: Snapshot a single episode's Plex watch status before moving/renaming
################################################################################
function snapshot_episode_watch_status {
    local ytId="${1}"
    local epRk="${2:-0}"

    [[ -z "${PLEX_TOKEN}" || "${PLEX_TOKEN}" == "NULL" ]] && return 0
    is_valid_uint "${epRk}" && [[ "${epRk}" -gt 0 ]] || return 0

    local metaJson
    metaJson="$(curl -skL -m 15 -H "Accept: application/json" \
        "${PLEX_BASE_URL}/library/metadata/${epRk}?X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null || true)"
    [[ -z "${metaJson}" ]] && return 0

    local rk="" vCount=0 vOffset=0 pFile="-"
    IFS=$'\t' read -r rk vCount vOffset pFile < <(jq -r '.MediaContainer.Metadata[0]? | [
        (.ratingKey // "" | tostring | if length > 0 then . else "-" end),
        (.viewCount // 0 | tostring),
        (.viewOffset // 0 | tostring),
        ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end)
    ] | join("\t")' <<<"${metaJson}" 2>/dev/null || true)
    [[ -z "${rk}" || "${rk}" == "-" ]] && return 0

    if [[ "${pFile}" != "-" ]]; then
        local ownerYt=""
        ownerYt="$(extract_yt_id_from_tag "${pFile##*/}" || true)"
        if [[ -n "${ownerYt}" && "${ownerYt}" != "${ytId}" ]]; then
            printOutput "4" "Skipping watch-status snapshot for [${ytId}]: Plex rk=${epRk} points to [${ownerYt}]."
            return 0
        fi
    fi

    is_valid_uint "${vCount}" || vCount=0
    is_valid_uint "${vOffset}" || vOffset=0

    local snapWatch="unwatched"
    if (( vCount > 0 )); then
        snapWatch="watched"
    elif (( vOffset > 0 )); then
        snapWatch="offset:${vOffset}"
    fi

    if db_query "UPDATE media SET cached_watch_status = '${snapWatch}' WHERE file_id = '$(sql_esc "${ytId}")';"; then
        if (( vCount > 0 || vOffset > 0 )); then
            PLEX_CLEAR_QUEUE["_${ytId}"]="${epRk}:${vCount}:${vOffset}"
        fi
    fi
}

function clear_plex_watch_slot {
    local ytId="${1}"
    [[ -z "${PLEX_TOKEN}" || "${PLEX_TOKEN}" == "NULL" ]] && return 0
    local entry="${PLEX_CLEAR_QUEUE[_${ytId}]:-}"
    [[ -z "${entry}" ]] && return 0
    unset "PLEX_CLEAR_QUEUE[_${ytId}]"

    local cEpRk cVc cVo
    IFS=':' read -r cEpRk cVc cVo <<<"${entry}"
    is_valid_uint "${cEpRk}" && [[ "${cEpRk}" -gt 0 ]] || return 0

    if [[ "${cVo:-0}" -gt 0 && "${cVc:-0}" -eq 0 ]]; then
        curl -skL -m 15 -o /dev/null \
            "${PLEX_BASE_URL}/:/progress?identifier=com.plexapp.plugins.library&key=${cEpRk}&time=0&state=stopped&X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null || true
    fi
    curl -skL -m 15 -o /dev/null \
        "${PLEX_BASE_URL}/:/unscrobble?identifier=com.plexapp.plugins.library&key=${cEpRk}&X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null || true
    printOutput "4" "Cleared vacated Plex slot watch state (rk=${cEpRk}) after moving [${ytId}]."
}

function _video_candidate_rank {
    local p="${1}"
    local b="${p##*/}"
    local ext="${b##*.}"
    ext="${ext,,}"
    local extScore=0
    case "${ext}" in
        mkv)  extScore=3 ;;
        mp4)  extScore=2 ;;
        webm) extScore=1 ;;
    esac
    local tagScore=1
    [[ "${b}" =~ \[_[A-Za-z0-9_-]{11}\]\.[^.]+$ ]] && tagScore=0
    local sz
    sz="$(stat -c '%s' "${p}" 2>/dev/null || echo 0)"
    is_valid_uint "${sz}" || sz=0
    printf '%d %d %020d' "${extScore}" "${tagScore}" "${sz}"
}

SHIFTED_DL_VID_COUNT=0
function recalc_verifier_season {
    local cId="${1}"
    local uYear="${2}"
    printOutput "3" "Recalculating season [${uYear}] episode indexes for channel [${cId}]..."

    local -a sRows=()
    readarray -t sRows < <(db_query "SELECT file_id, year_index, video_status
                                     FROM media
                                     WHERE channel_id = '$(sql_esc "${cId}")' AND upload_year = ${uYear}
                                     ORDER BY upload_epoch ASC, created_at ASC, file_id ASC;")
    local idx=1 sRow fId curIdx vStat
    for sRow in "${sRows[@]}"; do
        [[ -z "${sRow}" ]] && continue
        IFS=$'\t' read -r fId curIdx vStat <<<"${sRow}"
        if [[ "${curIdx}" -ne "${idx}" ]]; then
            log_media_history "${fId}" "year_index" "${curIdx}" "${idx}"
            if [[ "${curIdx}" -ne 0 && "${vStat}" == "downloaded" ]]; then
                db_query "UPDATE media
                          SET previous_year_index = COALESCE(previous_year_index, ${curIdx}),
                              year_index = ${idx}
                          WHERE file_id = '$(sql_esc "${fId}")';"
                (( ++SHIFTED_DL_VID_COUNT ))
            else
                db_query "UPDATE media SET year_index = ${idx} WHERE file_id = '$(sql_esc "${fId}")';"
            fi
        fi
        (( ++idx ))
    done
}

declare -A DISK_VIDEOS=()
declare -A EXPECTED_VIDEOS=()
declare -A DB_VIDEO_STATUS=()
declare -A DB_AUDIO_STATUS=()
declare -A PLEX_CLEAR_QUEUE=()
duplicateVidCount=0

# 1. Scan /media/video for all *[ytId].(mp4|mkv|webm) files on disk (ignoring hidden dirs like .corrupt/.archive)
while IFS= read -r fPath; do
    [[ -z "${fPath}" ]] && continue
    base="${fPath##*/}"
    if ytId="$(extract_yt_id_from_tag "${base}")"; then
        if [[ -n "${DISK_VIDEOS[_${ytId}]:-}" ]]; then
            (( ++duplicateVidCount ))
            prevPath="${DISK_VIDEOS[_${ytId}]}"
            if [[ "$(_video_candidate_rank "${fPath}")" > "$(_video_candidate_rank "${prevPath}")" ]]; then
                DISK_VIDEOS["_${ytId}"]="${fPath}"
                printOutput "2" "[DUPLICATE VIDEO ON DISK] Multiple files for [${ytId}] -- preferring [${fPath}] over [${prevPath}]"
            else
                printOutput "2" "[DUPLICATE VIDEO ON DISK] Multiple files for [${ytId}] -- keeping [${prevPath}] over [${fPath}]"
            fi
        else
            DISK_VIDEOS["_${ytId}"]="${fPath}"
        fi
    else
        printOutput "2" "Found video file without valid [FILE_ID] tag: ${fPath}"
    fi
done < <(find "${VIDEO_DIR}" -not -path '*/.*' -type f \( -iname "*\[*\].mp4" -o -iname "*\[*\].mkv" -o -iname "*\[*\].webm" \) 2>/dev/null | sort || true)

# Pre-load all known file_id -> video_status / audio_status mappings from MariaDB in one query
while IFS=$'\t' read -r fId vStat aStat; do
    [[ -z "${fId}" ]] && continue
    DB_VIDEO_STATUS["_${fId}"]="${vStat}"
    DB_AUDIO_STATUS["_${fId}"]="${aStat}"
done < <(db_query "SELECT file_id, video_status, audio_status FROM media;")

verifiedVidCount=0
missingVidCount=0
corruptVidCount=0
misnamedVidCount=0
orphanVidCount=0
specsSyncedVidCount=0
specsMismatchVidCount=0

declare -A TOUCHED_SEASONS=()

################################################################################
# Helper: Adopt an untracked video file on disk into the 'media' table
################################################################################
function adopt_untracked_file {
    local ytId="${1}"
    local fPath="${2}"
    local base="${fPath##*/}"
    local chanId=""

    # Extract channelId from parent path: /media/video/Channel Name [UCxxxx]/Season YYYY/...
    if [[ "${fPath}" =~ \[(UC[A-Za-z0-9_-]{22})\] ]]; then
        chanId="${BASH_REMATCH[1]}"
    fi

    if ! is_valid_channel_id "${chanId}"; then
        printOutput "1" "  -> [ERROR] Cannot extract valid channel_id from path: ${fPath}"
        return 1
    fi

    # Probe media file first so we don't adopt a corrupt file as 'downloaded'
    if ! probe_video_metadata "${fPath}"; then
        printOutput "1" "  -> [ERROR] Untracked file [${fPath}] failed ffprobe validation -- Skipping adoption."
        return 1
    fi
    local sqlRes="NULL" sqlDims="NULL" sqlExt="NULL"
    [[ -n "${PROBED_RES}" ]] && sqlRes="'$(sql_esc "${PROBED_RES}")'"
    [[ -n "${PROBED_DIMS}" ]] && sqlDims="'$(sql_esc "${PROBED_DIMS}")'"
    [[ -n "${PROBED_EXT}" ]] && sqlExt="'$(sql_esc "${PROBED_EXT}")'"

    # Parse fallback metadata from filename: "<Channel> - S<YYYY>E<NNN> - <Title> [<ytId>].<ext>"
    local parsedYear="2023"
    local parsedIdx="1"
    local parsedTitle="${base%\[*${ytId}\]*}"
    parsedTitle="${parsedTitle% }"

    if [[ "${base}" =~ -\ S(20[0-9]{2})E([0-9]+)\ -\ (.*)\ \[_?${ytId}\] ]]; then
        parsedYear="${BASH_REMATCH[1]}"
        parsedIdx="$(( 10#${BASH_REMATCH[2]} ))"
        parsedTitle="${BASH_REMATCH[3]}"
    elif [[ "${fPath}" =~ /Season\ (20[0-9]{2})/ ]]; then
        parsedYear="${BASH_REMATCH[1]}"
    fi

    local vidTitle="${parsedTitle}"
    local vidTitleClean
    vidTitleClean="$(makeSafe "${parsedTitle}" || printf "%s" "${parsedTitle}")"
    [[ -z "${vidTitleClean}" ]] && vidTitleClean="${ytId}"

    local vidDesc=""
    local thumbUrl=""
    local dbMediaType="video"
    local isAvailable=1
    local uploadEpoch=0
    local uploadYear="${parsedYear}"

    # Attempt deep metadata lookup via yt-dlp
    printOutput "4" "  -> Fetching upstream metadata via yt-dlp for untracked file [${ytId}]..."
    local vidJson
    vidJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings --skip-download --dump-json "https://www.youtube.com/watch?v=${ytId}" 2>/dev/null || true)"

    if [[ -n "${vidJson}" ]]; then
        local ytTitle ytDesc ytEpoch ytDate liveStatus mediaType availability ageLimit
        ytTitle="$(jq -r '.title // empty' <<<"${vidJson}")"
        ytDesc="$(jq -r '.description // empty' <<<"${vidJson}")"
        ytEpoch="$(jq -r '.timestamp // .release_timestamp // empty' <<<"${vidJson}")"
        ytDate="$(jq -r '.upload_date // empty' <<<"${vidJson}")"
        liveStatus="$(jq -r '.live_status // "not_live"' <<<"${vidJson}")"
        mediaType="$(jq -r '.media_type // "video"' <<<"${vidJson}")"
        availability="$(jq -r '.availability // "public"' <<<"${vidJson}")"
        ageLimit="$(jq -r '.age_limit // 0' <<<"${vidJson}")"
        is_valid_uint "${ageLimit}" || ageLimit=0

        if is_valid_nonempty "${ytTitle}"; then
            vidTitle="${ytTitle}"
            vidTitleClean="$(makeSafe "${ytTitle}" || printf "%s" "${parsedTitle}")"
        fi
        vidDesc="${ytDesc}"

        if ! is_valid_epoch "${ytEpoch}" && [[ "${ytDate}" =~ ^[0-9]{8}$ ]]; then
            ytEpoch="$(date -u -d "${ytDate:0:4}-${ytDate:4:2}-${ytDate:6:2} 00:00:00" +%s 2>/dev/null || echo 0)"
        fi
        if is_valid_epoch "${ytEpoch}"; then
            uploadEpoch="${ytEpoch}"
            uploadYear="$(date -d "@${uploadEpoch}" +%Y)"
        fi

        if getBestThumbnailUrl "${ytId}"; then
            thumbUrl="${bestThumbUrl}"
        else
            thumbUrl="$(jq -r '.thumbnail // empty' <<<"${vidJson}")"
            thumbUrl="${thumbUrl%\?*}"
        fi

        if [[ "${availability}" == "subscriber_only" ]]; then
            dbMediaType="members_only"
        elif [[ "${liveStatus}" == "is_live" || "${liveStatus}" == "is_upcoming" ]]; then
            dbMediaType="live"
        elif [[ "${liveStatus}" == "was_live" || "${liveStatus}" == "post_live" ]]; then
            dbMediaType="waslive"
        elif [[ "${mediaType}" == "short" ]]; then
            if [[ "${availability}" == "private" ]]; then
                dbMediaType="short_private"
            elif [[ "${availability}" == "needs_auth" ]] || (( ageLimit >= 18 )); then
                dbMediaType="short_age_gated"
            else
                dbMediaType="short"
            fi
        elif [[ "${availability}" == "private" ]]; then
            dbMediaType="normal_private"
        elif [[ "${availability}" == "needs_auth" ]] || (( ageLimit >= 18 )); then
            dbMediaType="video_age_gated"
        fi
    else
        isAvailable=0
        printOutput "2" "  -> Video [${ytId}] is unavailable upstream; adopting from local filename metadata (S${parsedYear}E$(printf '%03d' "${parsedIdx}"))."
    fi

    # Interpolate uploadEpoch from neighboring episodes if unavailable upstream
    if ! is_valid_epoch "${uploadEpoch}"; then
        local neighborEpoch=""
        if (( parsedIdx > 1 )); then
            neighborEpoch="$(db_query "SELECT upload_epoch + 1 FROM media
                                       WHERE channel_id = '$(sql_esc "${chanId}")'
                                         AND upload_year = ${uploadYear}
                                         AND year_index < ${parsedIdx}
                                       ORDER BY year_index DESC LIMIT 1;")"
        fi
        if ! is_valid_epoch "${neighborEpoch}"; then
            neighborEpoch="$(db_query "SELECT upload_epoch - 1 FROM media
                                       WHERE channel_id = '$(sql_esc "${chanId}")'
                                         AND upload_year = ${uploadYear}
                                         AND year_index >= ${parsedIdx}
                                       ORDER BY year_index ASC LIMIT 1;")"
        fi
        if is_valid_epoch "${neighborEpoch}"; then
            uploadEpoch="${neighborEpoch}"
        else
            local fileMtime
            fileMtime="$(stat -c '%Y' "${fPath}" 2>/dev/null || date +%s)"
            local mtimeYear
            mtimeYear="$(date -d "@${fileMtime}" +%Y 2>/dev/null || echo "${uploadYear}")"
            if [[ "${mtimeYear}" == "${uploadYear}" ]] && is_valid_epoch "${fileMtime}"; then
                uploadEpoch="${fileMtime}"
            else
                uploadEpoch="$(date -d "${uploadYear}-06-15 12:00:00" +%s)"
            fi
        fi
    fi

    # Ensure channel exists in 'channels' table
    local chanExists
    chanExists="$(db_query "SELECT COUNT(1) FROM channels WHERE channel_id = '$(sql_esc "${chanId}")';")"
    if [[ "${chanExists:-0}" -eq 0 ]]; then
        local folderChanName="${fPath#${VIDEO_DIR}/}"
        folderChanName="${folderChanName%%/*}"
        folderChanName="${folderChanName% \[${chanId}\]}"
        local chanNameSafe
        chanNameSafe="$(makeSafe "${folderChanName}" || printf "%s" "${chanId}")"
        db_query "INSERT INTO channels (channel_id, name, name_safe, created_epoch, dir_path)
                  VALUES ('$(sql_esc "${chanId}")', '$(sql_esc "${folderChanName}")', '$(sql_esc "${chanNameSafe}")',
                          $(date +%s), '$(sql_esc "${chanNameSafe} [${chanId}]")');"
    fi

    # Check if audio album already exists on disk or should be queued based on channel sources
    local audStatus="none" sqlAudFmt="NULL"
    local existingAlb
    existingAlb="$(find "${AUDIO_DIR}" -not -path '*/.*' -mindepth 2 -maxdepth 2 -type d \( -name "*\[${ytId}\]" -o -name "*\[_${ytId}\]" \) 2>/dev/null | sort | head -n 1 || true)"
    if [[ -n "${existingAlb}" ]]; then
        local firstTrack
        firstTrack="$(find "${existingAlb}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" -o -iname "*.m4a" -o -iname "*.flac" \) 2>/dev/null | sort | head -n 1 || true)"
        if [[ -n "${firstTrack}" ]] && is_valid_media_file "${firstTrack}"; then
            audStatus="downloaded"
            local aExt="${firstTrack##*.}"
            sqlAudFmt="'$(sql_esc "${aExt,,}")'"
        fi
    else
        local srcRuleRow srcAudFmt="none" srcShorts=0 srcLive=0
        srcRuleRow="$(db_query "SELECT COALESCE(ELT(MAX(CAST(audio_format AS UNSIGNED)), 'opus', 'mp3'), 'none'),
                                       COALESCE(MAX(allow_shorts), 0),
                                       COALESCE(MAX(allow_live), 0)
                                FROM sources WHERE source_type = 'channel' AND target_id = '$(sql_esc "${chanId}")' AND enabled = 1;")"
        if [[ -n "${srcRuleRow}" ]]; then
            IFS=$'\t' read -r srcAudFmt srcShorts srcLive <<<"${srcRuleRow}"
        fi
        if [[ "${srcAudFmt}" != "none" ]]; then
            if [[ "${dbMediaType}" == "video" || "${dbMediaType}" == "video_age_gated" ]] \
               || [[ ("${dbMediaType}" == "short" || "${dbMediaType}" == "short_age_gated") && "${srcShorts}" -eq 1 ]] \
               || [[ "${dbMediaType}" == "waslive" && "${srcLive}" -eq 1 ]]; then
                audStatus="queued"
            fi
        fi
    fi

    if db_query "INSERT INTO media (
                     file_id, channel_id, title, title_safe, description,
                     upload_epoch, upload_year, year_index, thumbnail_url,
                     media_type, is_available, video_status,
                     video_resolution, video_dimensions, video_ext,
                     audio_status, audio_format
                 ) VALUES (
                     '$(sql_esc "${ytId}")',
                     '$(sql_esc "${chanId}")',
                     '$(sql_esc "${vidTitle}")',
                     '$(sql_esc "${vidTitleClean}")',
                     '$(sql_esc "${vidDesc}")',
                     ${uploadEpoch},
                     ${uploadYear},${parsedIdx},
                     '$(sql_esc "${thumbUrl}")',
                     '${dbMediaType}',${isAvailable},
                     'downloaded',
                     ${sqlRes},
                     ${sqlDims},${sqlExt},
                     '${audStatus}',${sqlAudFmt}
                 )
                 ON DUPLICATE KEY UPDATE
                     video_status = 'downloaded',
                     video_error = NULL,
                     video_resolution = VALUES(video_resolution),
                     video_dimensions = VALUES(video_dimensions),
                     video_ext = VALUES(video_ext);"; then

        db_query "INSERT IGNORE INTO media_sources (file_id, source_id)
                  SELECT '$(sql_esc "${ytId}")', source_id
                  FROM sources
                  WHERE source_type = 'channel' AND target_id = '$(sql_esc "${chanId}")';"

        log_media_history "${ytId}" "video_status" "untracked" "downloaded"
        DB_VIDEO_STATUS["_${ytId}"]="downloaded"
        DB_AUDIO_STATUS["_${ytId}"]="${audStatus}"
        TOUCHED_SEASONS["_${chanId}_${uploadYear}"]="1"
        printOutput "3" "  -> [FIX] Adopted untracked file [${ytId}] into channel [${chanId}] (Season ${uploadYear}, res=${PROBED_RES:-unknown}, audio=${audStatus})"
    fi
}

# 2. Check for orphan video files on disk FIRST (so restored/adopted files get verified in Step 3)
for key in "${!DISK_VIDEOS[@]}"; do
    ytId="${key#_}"
    fPath="${DISK_VIDEOS[${key}]}"
    dbStat="${DB_VIDEO_STATUS[_${ytId}]:-untracked}"

    if [[ "${dbStat}" != "downloaded" ]]; then
        printOutput "2" "[ORPHAN ON DISK] File [${fPath}] has DB status: [${dbStat}]"
        (( ++orphanVidCount ))

        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${dbStat}" == "untracked" ]]; then
                adopt_untracked_file "${ytId}" "${fPath}"
            else
                if probe_video_metadata "${fPath}"; then
                    printOutput "3" "  -> [FIX] Flipping DB video_status from '${dbStat}' to 'downloaded' for existing file [${ytId}] (${PROBED_RES:-unknown})"
                    log_media_history "${ytId}" "video_status" "${dbStat}" "downloaded"
                    db_query "UPDATE media
                              SET video_status = 'downloaded',
                                  video_error = NULL,
                                  video_resolution = NULLIF('$(sql_esc "${PROBED_RES}")', ''),
                                  video_dimensions = NULLIF('$(sql_esc "${PROBED_DIMS}")', ''),
                                  video_ext = NULLIF('$(sql_esc "${PROBED_EXT}")', '')
                              WHERE file_id = '$(sql_esc "${ytId}")';"
                    DB_VIDEO_STATUS["_${ytId}"]="downloaded"
                    chanYear="$(db_query "SELECT CONCAT(channel_id, '_', upload_year) FROM media WHERE file_id = '$(sql_esc "${ytId}")';")"
                    [[ -n "${chanYear}" ]] && TOUCHED_SEASONS["_${chanYear}"]="1"
                else
                    printOutput "1" "  -> [CORRUPT ORPHAN] File [${fPath}] failed ffprobe validation -- Skipping status flip."
                fi
            fi
        fi
    fi
done

# Recalculate season episode numbers (year_index) for any seasons touched by adoption/restoration
if [[ "${FIX_MODE}" -eq 1 && "${#TOUCHED_SEASONS[@]}" -gt 0 ]]; then
    for sKey in "${!TOUCHED_SEASONS[@]}"; do
        raw="${sKey#_}"
        recalc_verifier_season "${raw%_*}" "${raw##*_}"
    done
fi

# 3. Query all videos marked 'downloaded' in MariaDB and verify existence, ffprobe integrity, specs & naming
dbVideos=()
readarray -t dbVideos < <(db_query "SELECT m.file_id, m.channel_id, m.title_safe, m.upload_year, m.year_index,
                                           COALESCE(m.previous_year_index, 0),
                                           m.is_available,
                                           COALESCE(m.video_rating_key, 0),
                                           COALESCE(NULLIF(m.video_resolution, ''), 'none'),
                                           COALESCE(NULLIF(m.video_dimensions, ''), 'none'),
                                           COALESCE(NULLIF(m.video_ext, ''), 'none'),
                                           c.dir_path, c.name_safe
                                    FROM media m
                                    JOIN channels c ON m.channel_id = c.channel_id
                                    WHERE m.video_status = 'downloaded'
                                    ORDER BY m.upload_epoch ASC;")

declare -a RENAME_STAGE_OPS=()
declare -a RENAME_FINAL_OPS=()
declare -A AFFECTED_CHANNELS=()

for row in "${dbVideos[@]}"; do
    [[ -z "${row}" ]] && continue
    IFS=$'\t' read -r ytId chanId vidTitleSafe vidYear vidIndex prevYIdx isAvail vRk dbRes dbDims dbExt cPath cNameSafe <<<"${row}"
    [[ "${dbRes}" == "none" ]] && dbRes=""
    [[ "${dbDims}" == "none" ]] && dbDims=""
    [[ "${dbExt}" == "none" ]] && dbExt=""
    [[ "${vidTitleSafe}" == *'\'* ]] && vidTitleSafe="$(unescape_db_text "${vidTitleSafe}")"
    [[ "${cPath}" == *'\'* ]] && cPath="$(unescape_db_text "${cPath}")"
    [[ "${cNameSafe}" == *'\'* ]] && cNameSafe="$(unescape_db_text "${cNameSafe}")"

    actualPath="${DISK_VIDEOS[_${ytId}]:-}"
    actualExt="mp4"
    actualTag="[${ytId}]"
    if [[ -n "${actualPath}" ]]; then
        actualExt="${actualPath##*.}"
        [[ "${actualPath##*/}" == *"[_${ytId}]"* ]] && actualTag="[_${ytId}]"
    fi

    expectedDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
    expectedBase="${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe}"
    expectedPath="${expectedDir}/${expectedBase} ${actualTag}.${actualExt}"
    EXPECTED_VIDEOS["_${ytId}"]="${expectedPath}"

    if [[ -z "${actualPath}" ]]; then
        printOutput "1" "[MISSING ON DISK] Video [${ytId}] expected at: ${expectedPath}"
        (( ++missingVidCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${isAvail:-1}" -eq 0 ]]; then
                printOutput "2" "  -> [FIX] Marking missing unavailable video [${ytId}] as 'skipped' (not re-queueing)."
                newMissStat="skipped"
                newMissErr="File missing on disk and video is unavailable upstream"
            else
                printOutput "3" "  -> [FIX] Resetting video_status to 'queued' for [${ytId}]"
                newMissStat="queued"
                newMissErr="File missing on disk during verification"
            fi
            log_media_history "${ytId}" "video_status" "downloaded" "${newMissStat}"
            db_query "UPDATE media
                      SET video_status = '${newMissStat}',
                          video_error = '$(sql_esc "${newMissErr}")',
                          previous_year_index = NULL,
                          video_rating_key = NULL,
                          video_resolution = NULL,
                          video_dimensions = NULL,
                          video_ext = NULL
                      WHERE file_id = '$(sql_esc "${ytId}")';"
        fi
        continue
    fi

    # Verify actual video stream & duration via ffprobe
    if ! probe_video_metadata "${actualPath}"; then
        printOutput "1" "[CORRUPT VIDEO] File [${actualPath}] failed ffprobe integrity check!"
        (( ++corruptVidCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            corruptDir="${actualPath%/*}/.corrupt"
            corruptDest="${corruptDir}/${actualPath##*/}"
            [[ -e "${corruptDest}" ]] && corruptDest="${corruptDir}/$(date +%Y%m%d-%H%M%S)_${actualPath##*/}"
            if [[ "${VIDEO_DIR_WRITABLE}" -eq 0 || ! -w "${actualPath%/*}" ]]; then
                printOutput "2" "  -> [SKIP] Cannot quarantine corrupt video (directory is read-only): ${actualPath}"
            elif mkdir -p "${corruptDir}" 2>/dev/null && mv "${actualPath}" "${corruptDest}" 2>/dev/null; then
                if [[ "${isAvail:-1}" -eq 0 ]]; then
                    newCorrStat="skipped"
                    newCorrErr="Corrupt file quarantined during verification (video unavailable upstream)"
                    printOutput "2" "  -> [FIX] Quarantined corrupt unavailable video to [${corruptDest##*/}] and marked 'skipped' for [${ytId}]"
                else
                    newCorrStat="queued"
                    newCorrErr="Corrupt file quarantined during verification"
                    printOutput "3" "  -> [FIX] Quarantined corrupt video to [${corruptDest##*/}] and re-queued [${ytId}]"
                fi
                log_media_history "${ytId}" "video_status" "downloaded" "${newCorrStat}"
                db_query "UPDATE media
                          SET video_status = '${newCorrStat}',
                              video_error = '$(sql_esc "${newCorrErr}")',
                              previous_year_index = NULL,
                              video_rating_key = NULL,
                              video_resolution = NULL,
                              video_dimensions = NULL,
                              video_ext = NULL
                          WHERE file_id = '$(sql_esc "${ytId}")';"
            else
                printOutput "1" "  -> [ERROR] Failed to quarantine corrupt video (check permissions/mount): ${actualPath}"
            fi
        fi
        continue
    fi

    # Sync probed video specs back to MariaDB only when --fix is enabled
    if [[ "${PROBED_RES}" != "${dbRes}" || "${PROBED_DIMS}" != "${dbDims}" || "${PROBED_EXT}" != "${dbExt}" ]]; then
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            db_query "UPDATE media
                      SET video_resolution = NULLIF('$(sql_esc "${PROBED_RES}")', ''),
                          video_dimensions = NULLIF('$(sql_esc "${PROBED_DIMS}")', ''),
                          video_ext = NULLIF('$(sql_esc "${PROBED_EXT}")', '')
                      WHERE file_id = '$(sql_esc "${ytId}")';"
            (( ++specsSyncedVidCount ))
            printOutput "4" "Updated DB media specs for [${ytId}]: ${PROBED_RES} (${PROBED_DIMS}, ${PROBED_EXT})"
        else
            (( ++specsMismatchVidCount ))
            printOutput "4" "[SPECS OUT-OF-SYNC] Video [${ytId}]: disk=${PROBED_RES} (${PROBED_DIMS}, ${PROBED_EXT}) vs db=${dbRes:-<null>} (${dbDims:-<null>}, ${dbExt:-<null>})"
        fi
    fi

    if [[ "${actualPath}" != "${expectedPath}" ]]; then
        printOutput "2" "[MISNAMED ON DISK] Video [${ytId}]:"
        printOutput "2" "  Actual  : ${actualPath}"
        printOutput "2" "  Expected: ${expectedPath}"
        (( ++misnamedVidCount ))

        if [[ "${FIX_MODE}" -eq 1 && "${VIDEO_DIR_WRITABLE}" -eq 1 ]]; then
            actualDir="${actualPath%/*}"
            if [[ ! -w "${actualDir}" ]]; then
                printOutput "2" "  -> [SKIP] Source season directory is not writable: ${actualDir}"
            elif [[ -d "${expectedDir}" && ! -w "${expectedDir}" ]]; then
                printOutput "2" "  -> [SKIP] Target season directory is not writable: ${expectedDir}"
            else
                snapshot_episode_watch_status "${ytId}" "${vRk}"
                AFFECTED_CHANNELS["${chanId}"]="${cPath}"
                while IFS= read -r sideFile; do
                    [[ -z "${sideFile}" ]] && continue
                    sideName="${sideFile##*/}"
                    [[ "${sideName}" == .verify_tmp_* ]] && continue
                    bracketTag="[${ytId}]"
                    [[ "${sideName}" == *"[_${ytId}]"* ]] && bracketTag="[_${ytId}]"
                    suffix="${sideName##*\[*${ytId}\]}"
                    isPrimary=0
                    if [[ "${sideFile}" == "${actualPath}" ]]; then
                        isPrimary=1
                    elif [[ "${suffix,,}" == ".mp4" || "${suffix,,}" == ".mkv" || "${suffix,,}" == ".webm" ]]; then
                        # Leave non-preferred duplicate video files untouched
                        continue
                    fi
                    stageFile="${actualDir}/.verify_tmp_${ytId}_${sideName}"
                    finalFile="${expectedDir}/${expectedBase} ${bracketTag}${suffix}"

                    RENAME_STAGE_OPS+=("${sideFile}"$'\t'"${stageFile}")
                    RENAME_FINAL_OPS+=("${stageFile}"$'\t'"${finalFile}"$'\t'"${expectedDir}"$'\t'"${ytId}"$'\t'"${isPrimary}")
                done < <(find "${actualDir}" -maxdepth 1 -type f \( -name "*\[${ytId}\]*" -o -name "*\[_${ytId}\]*" \) 2>/dev/null | sort || true)
            fi
        fi
    else
        if [[ "${FIX_MODE}" -eq 1 && "${prevYIdx:-0}" -gt 0 ]]; then
            db_query "UPDATE media SET previous_year_index = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
        fi
        (( ++verifiedVidCount ))
    fi
done

# Execute two-pass video renames if --fix was passed and VIDEO_DIR is writable
if [[ "${FIX_MODE}" -eq 1 && "${misnamedVidCount}" -gt 0 && "${VIDEO_DIR_WRITABLE}" -eq 0 ]]; then
    printOutput "2" "Skipping [${misnamedVidCount}] video rename(s) -- [${VIDEO_DIR}] is mounted read-only."
elif [[ "${FIX_MODE}" -eq 1 && "${#RENAME_STAGE_OPS[@]}" -gt 0 ]]; then
    printOutput "3" "Executing two-pass collision-proof rename for [${#RENAME_STAGE_OPS[@]}] video/sidecar files..."
    for op in "${RENAME_STAGE_OPS[@]}"; do
        IFS=$'\t' read -r src dst <<<"${op}"
        if [[ -f "${src}" ]]; then
            if [[ -e "${dst}" ]]; then
                printOutput "1" "  -> [ERROR] Staging path already exists -- Skipping: ${dst}"
            elif ! mv "${src}" "${dst}" 2>/dev/null; then
                printOutput "1" "  -> [ERROR] Failed to stage rename: ${src} -> ${dst}"
            fi
        fi
    done
    for op in "${RENAME_FINAL_OPS[@]}"; do
        IFS=$'\t' read -r stage dst dstDir ytId isPrimary <<<"${op}"
        if [[ -f "${stage}" ]]; then
            if [[ -e "${dst}" ]]; then
                printOutput "1" "  -> [ERROR] Destination already exists -- Leaving staged file [${stage}] in place."
            elif mkdir -p "${dstDir}" 2>/dev/null && mv "${stage}" "${dst}" 2>/dev/null; then
                if [[ "${isPrimary:-0}" == "1" ]]; then
                    db_query "UPDATE media SET previous_year_index = NULL, video_rating_key = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
                    db_query "UPDATE playlists p
                              JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                              SET p.needs_plex_sync = 1
                              WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
                    clear_plex_watch_slot "${ytId}"
                fi
            else
                printOutput "1" "  -> [ERROR] Failed to finalize rename: ${stage} -> ${dst}"
            fi
        fi
    done

    # Move show.jpg / background.jpg / Season*.jpg once per affected channel if a channel directory changed name
    for chanId in "${!AFFECTED_CHANNELS[@]}"; do
        cPath="${AFFECTED_CHANNELS[${chanId}]}"
        while IFS= read -r oldChanDir; do
            [[ -z "${oldChanDir}" || "${oldChanDir}" == "${VIDEO_DIR}/${cPath}" ]] && continue
            mkdir -p "${VIDEO_DIR}/${cPath}" 2>/dev/null || continue
            for art in "show.jpg" "background.jpg"; do
                [[ -f "${oldChanDir}/${art}" && ! -f "${VIDEO_DIR}/${cPath}/${art}" ]] && mv "${oldChanDir}/${art}" "${VIDEO_DIR}/${cPath}/${art}" 2>/dev/null || true
            done
            while IFS= read -r sArt; do
                [[ -z "${sArt}" ]] && continue
                relS="${sArt#${oldChanDir}/}"
                mkdir -p "${VIDEO_DIR}/${cPath}/${relS%/*}" 2>/dev/null || continue
                [[ ! -f "${VIDEO_DIR}/${cPath}/${relS}" ]] && mv "${sArt}" "${VIDEO_DIR}/${cPath}/${relS}" 2>/dev/null || true
            done < <(find "${oldChanDir}" -maxdepth 2 -type f -name "Season*.jpg" 2>/dev/null || true)
            find "${oldChanDir}" -type d -empty -delete 2>/dev/null || true
        done < <(find "${VIDEO_DIR}" -maxdepth 1 -type d -name "*\[${chanId}\]" 2>/dev/null || true)
    done
fi

# 4. Scan /media/audio for all album folders on disk containing audio tracks
declare -A DISK_AUDIO_DIRS=()
declare -A AUDIO_TOUCHED_SEASONS=()
duplicateAudCount=0

function scan_disk_audio_dirs {
    local quietDup="${1:-0}"
    DISK_AUDIO_DIRS=()
    duplicateAudCount=0
    local aDir base ytId tCount prevDir
    while IFS= read -r aDir; do
        [[ -z "${aDir}" ]] && continue
        base="${aDir##*/}"
        if ytId="$(extract_yt_id_from_tag "${base}")"; then
            tCount="$(find "${aDir}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" -o -iname "*.m4a" -o -iname "*.flac" \) 2>/dev/null | wc -l)"
            if [[ "${tCount}" -gt 0 ]]; then
                if [[ -n "${DISK_AUDIO_DIRS[_${ytId}]:-}" ]]; then
                    (( ++duplicateAudCount ))
                    prevDir="${DISK_AUDIO_DIRS[_${ytId}]}"
                    if [[ "${prevDir##*/}" =~ \[_[A-Za-z0-9_-]{11}\]$ && ! "${base}" =~ \[_[A-Za-z0-9_-]{11}\]$ ]]; then
                        DISK_AUDIO_DIRS["_${ytId}"]="${aDir}"
                        [[ "${quietDup}" -eq 0 ]] && printOutput "2" "[DUPLICATE AUDIO ON DISK] Multiple albums for [${ytId}] -- preferring [${aDir}] over [${prevDir}]"
                    else
                        [[ "${quietDup}" -eq 0 ]] && printOutput "2" "[DUPLICATE AUDIO ON DISK] Multiple albums for [${ytId}] -- keeping [${prevDir}] over [${aDir}]"
                    fi
                else
                    DISK_AUDIO_DIRS["_${ytId}"]="${aDir}"
                fi
            fi
        fi
    done < <(find "${AUDIO_DIR}" -not -path '*/.*' -mindepth 2 -maxdepth 2 -type d -name "*\[*\]" 2>/dev/null | sort || true)
}

function adopt_untracked_audio_album {
    local ytId="${1}"
    local aDir="${2}"
    local base="${aDir##*/}"
    local chanId=""

    if [[ "${aDir}" =~ \[(UC[A-Za-z0-9_-]{22})\] ]]; then
        chanId="${BASH_REMATCH[1]}"
    fi
    if ! is_valid_channel_id "${chanId}"; then
        printOutput "1" "  -> [ERROR] Cannot extract valid channel_id from audio path: ${aDir}"
        return 1
    fi

    local firstTrack
    firstTrack="$(find "${aDir}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" -o -iname "*.m4a" -o -iname "*.flac" \) 2>/dev/null | sort | head -n 1 || true)"
    if [[ -z "${firstTrack}" ]] || ! is_valid_media_file "${firstTrack}"; then
        printOutput "1" "  -> [ERROR] Untracked audio album [${aDir}] has no valid audio tracks -- Skipping adoption."
        return 1
    fi
    local aExt="${firstTrack##*.}"
    aExt="${aExt,,}"

    local parsedTitle="${base%\[*${ytId}\]*}"
    parsedTitle="${parsedTitle% }"
    local parsedYear=""
    if [[ "${parsedTitle}" =~ ^(.*)\ \(([0-9]{4})\)$ ]]; then
        parsedTitle="${BASH_REMATCH[1]}"
        parsedYear="${BASH_REMATCH[2]}"
    fi
    if [[ "${parsedTitle}" =~ ^(.*),\ Version\ [0-9]+$ ]]; then
        parsedTitle="${BASH_REMATCH[1]}"
    fi
    if ! is_valid_year "${parsedYear}"; then
        local trackMtime
        trackMtime="$(stat -c '%Y' "${firstTrack}" 2>/dev/null || date +%s)"
        parsedYear="$(date -d "@${trackMtime}" +%Y 2>/dev/null || date +%Y)"
        is_valid_year "${parsedYear}" || parsedYear="$(date +%Y)"
    fi

    local vidTitle="${parsedTitle:-${ytId}}"
    local vidTitleClean
    vidTitleClean="$(makeSafe "${vidTitle}" || printf "%s" "${ytId}")"
    [[ -z "${vidTitleClean}" ]] && vidTitleClean="${ytId}"

    local vidDesc="" thumbUrl="" dbMediaType="video" isAvailable=1 uploadEpoch=0 uploadYear="${parsedYear}"

    printOutput "4" "  -> Fetching upstream metadata via yt-dlp for untracked audio album [${ytId}]..."
    local vidJson
    vidJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings --skip-download --dump-json "https://www.youtube.com/watch?v=${ytId}" 2>/dev/null || true)"
    if [[ -n "${vidJson}" ]]; then
        local ytTitle ytDesc ytEpoch ytDate liveStatus mediaType availability ageLimit
        ytTitle="$(jq -r '.title // empty' <<<"${vidJson}")"
        ytDesc="$(jq -r '.description // empty' <<<"${vidJson}")"
        ytEpoch="$(jq -r '.timestamp // .release_timestamp // empty' <<<"${vidJson}")"
        ytDate="$(jq -r '.upload_date // empty' <<<"${vidJson}")"
        liveStatus="$(jq -r '.live_status // "not_live"' <<<"${vidJson}")"
        mediaType="$(jq -r '.media_type // "video"' <<<"${vidJson}")"
        availability="$(jq -r '.availability // "public"' <<<"${vidJson}")"
        ageLimit="$(jq -r '.age_limit // 0' <<<"${vidJson}")"
        is_valid_uint "${ageLimit}" || ageLimit=0

        if is_valid_nonempty "${ytTitle}"; then
            vidTitle="${ytTitle}"
            vidTitleClean="$(makeSafe "${ytTitle}" || printf "%s" "${vidTitleClean}")"
        fi
        vidDesc="${ytDesc}"

        if ! is_valid_epoch "${ytEpoch}" && [[ "${ytDate}" =~ ^[0-9]{8}$ ]]; then
            ytEpoch="$(date -u -d "${ytDate:0:4}-${ytDate:4:2}-${ytDate:6:2} 00:00:00" +%s 2>/dev/null || echo 0)"
        fi
        if is_valid_epoch "${ytEpoch}"; then
            uploadEpoch="${ytEpoch}"
            uploadYear="$(date -d "@${uploadEpoch}" +%Y)"
        fi

        if getBestThumbnailUrl "${ytId}"; then
            thumbUrl="${bestThumbUrl}"
        else
            thumbUrl="$(jq -r '.thumbnail // empty' <<<"${vidJson}")"
            thumbUrl="${thumbUrl%\?*}"
        fi

        if [[ "${availability}" == "subscriber_only" ]]; then
            dbMediaType="members_only"
        elif [[ "${liveStatus}" == "is_live" || "${liveStatus}" == "is_upcoming" ]]; then
            dbMediaType="live"
        elif [[ "${liveStatus}" == "was_live" || "${liveStatus}" == "post_live" ]]; then
            dbMediaType="waslive"
        elif [[ "${mediaType}" == "short" ]]; then
            if [[ "${availability}" == "private" ]]; then
                dbMediaType="short_private"
            elif [[ "${availability}" == "needs_auth" ]] || (( ageLimit >= 18 )); then
                dbMediaType="short_age_gated"
            else
                dbMediaType="short"
            fi
        elif [[ "${availability}" == "private" ]]; then
            dbMediaType="normal_private"
        elif [[ "${availability}" == "needs_auth" ]] || (( ageLimit >= 18 )); then
            dbMediaType="video_age_gated"
        fi
    else
        isAvailable=0
        printOutput "2" "  -> Audio item [${ytId}] is unavailable upstream; adopting from folder metadata (${parsedYear})."
    fi

    if ! is_valid_epoch "${uploadEpoch}"; then
        local fileMtime mtimeYear
        fileMtime="$(stat -c '%Y' "${firstTrack}" 2>/dev/null || date +%s)"
        mtimeYear="$(date -d "@${fileMtime}" +%Y 2>/dev/null || echo "${uploadYear}")"
        if [[ "${mtimeYear}" == "${uploadYear}" ]] && is_valid_epoch "${fileMtime}"; then
            uploadEpoch="${fileMtime}"
        else
            uploadEpoch="$(date -u -d "${uploadYear}-06-15 12:00:00" +%s)"
        fi
    fi

    local chanExists
    chanExists="$(db_query "SELECT COUNT(1) FROM channels WHERE channel_id = '$(sql_esc "${chanId}")';")"
    if [[ "${chanExists:-0}" -eq 0 ]]; then
        local folderChanName="${aDir#${AUDIO_DIR}/}"
        folderChanName="${folderChanName%%/*}"
        folderChanName="${folderChanName% \[${chanId}\]}"
        local chanNameSafe
        chanNameSafe="$(makeSafe "${folderChanName}" || printf "%s" "${chanId}")"
        db_query "INSERT INTO channels (channel_id, name, name_safe, created_epoch, dir_path)
                  VALUES ('$(sql_esc "${chanId}")', '$(sql_esc "${folderChanName}")', '$(sql_esc "${chanNameSafe}")',
                          $(date +%s), '$(sql_esc "${chanNameSafe} [${chanId}]")');"
    fi

    local srcVidRes
    srcVidRes="$(db_query "SELECT COALESCE(ELT(MAX(CAST(video_resolution AS UNSIGNED)),
                                  'none','import','144','240','360','480','720','1080','1440','2160','4320','original'), 'original')
                           FROM sources
                           WHERE source_type = 'channel' AND target_id = '$(sql_esc "${chanId}")' AND enabled = 1
                           HAVING COUNT(*) > 0;" || true)"
    local vidErr="Adopted from audio-only album on disk"
    [[ "${srcVidRes}" == "none" ]] && vidErr="Video resolution set to none"

    if db_query "INSERT INTO media (
                     file_id, channel_id, title, title_safe, description,
                     upload_epoch, upload_year, year_index, thumbnail_url,
                     media_type, is_available, video_status, video_error,
                     audio_status, audio_format
                 ) VALUES (
                     '$(sql_esc "${ytId}")',
                     '$(sql_esc "${chanId}")',
                     '$(sql_esc "${vidTitle}")',
                     '$(sql_esc "${vidTitleClean}")',
                     '$(sql_esc "${vidDesc}")',
                     ${uploadEpoch},
                     ${uploadYear}, 0,
                     NULLIF('$(sql_esc "${thumbUrl}")', ''),
                     '${dbMediaType}', ${isAvailable},
                     'skipped', '$(sql_esc "${vidErr}")',
                     'downloaded', '$(sql_esc "${aExt}")'
                 )
                 ON DUPLICATE KEY UPDATE
                     audio_status = 'downloaded',
                     audio_error = NULL,
                     audio_format = VALUES(audio_format);"; then
        db_query "INSERT IGNORE INTO media_sources (file_id, source_id)
                  SELECT '$(sql_esc "${ytId}")', source_id
                  FROM sources
                  WHERE source_type = 'channel' AND target_id = '$(sql_esc "${chanId}")';"
        DB_VIDEO_STATUS["_${ytId}"]="${DB_VIDEO_STATUS[_${ytId}]:-skipped}"
        DB_AUDIO_STATUS["_${ytId}"]="downloaded"
        AUDIO_TOUCHED_SEASONS["_${chanId}_${uploadYear}"]=1
        printOutput "3" "  -> [FIX] Adopted untracked audio album [${ytId}] into channel [${chanId}] (${uploadYear}, ${aExt})"
    fi
}

scan_disk_audio_dirs 0

# Check for orphan audio albums on disk whose DB audio_status != 'downloaded'
orphanAudCount=0
for aKey in "${!DISK_AUDIO_DIRS[@]}"; do
    ytId="${aKey#_}"
    aDir="${DISK_AUDIO_DIRS[${aKey}]}"
    aDbStat="${DB_AUDIO_STATUS[_${ytId}]:-untracked}"
    if [[ "${aDbStat}" != "downloaded" ]]; then
        printOutput "2" "[ORPHAN AUDIO ON DISK] Album [${aDir}] has DB audio_status: [${aDbStat}]"
        (( ++orphanAudCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${aDbStat}" == "untracked" ]]; then
                adopt_untracked_audio_album "${ytId}" "${aDir}"
            else
                firstTrack="$(find "${aDir}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" -o -iname "*.m4a" -o -iname "*.flac" \) 2>/dev/null | sort | head -n 1 || true)"
                if [[ -n "${firstTrack}" ]] && is_valid_media_file "${firstTrack}"; then
                    aExt="${firstTrack##*.}"
                    aExt="${aExt,,}"
                    db_query "UPDATE media
                              SET audio_status = 'downloaded',
                                  audio_error = NULL,
                                  audio_format = '$(sql_esc "${aExt}")'
                              WHERE file_id = '$(sql_esc "${ytId}")';"
                    DB_AUDIO_STATUS["_${ytId}"]="downloaded"
                    printOutput "3" "  -> [FIX] Flipped DB audio_status from '${aDbStat}' to 'downloaded' (${aExt}) for [${ytId}]"
                fi
            fi
        fi
    fi
done

if [[ "${FIX_MODE}" -eq 1 && "${#AUDIO_TOUCHED_SEASONS[@]}" -gt 0 ]]; then
    preShift="${SHIFTED_DL_VID_COUNT}"
    for sKey in "${!AUDIO_TOUCHED_SEASONS[@]}"; do
        raw="${sKey#_}"
        recalc_verifier_season "${raw%_*}" "${raw##*_}"
    done
    if (( SHIFTED_DL_VID_COUNT > preShift )); then
        if [[ "${VIDEO_DIR_WRITABLE}" -eq 1 && -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]]; then
            bash "${SCRIPT_DIR}/scripts/reindexer.bash" || true
        else
            printOutput "2" "Audio adoption shifted [$(( SHIFTED_DL_VID_COUNT - preShift ))] downloaded video index(es) -- Run reindexer.bash once ${VIDEO_DIR} is writable."
        fi
    fi
fi

# Check if any Artist folders in /media/audio have an outdated channel name
audChans=()
readarray -t audChans < <(db_query "SELECT DISTINCT c.channel_id, c.dir_path, c.name FROM channels c JOIN media m ON c.channel_id = m.channel_id WHERE m.audio_status = 'downloaded';")
misnamedAudArtistCount=0
renamedAudArtistCount=0
for acRow in "${audChans[@]}"; do
    [[ -z "${acRow}" ]] && continue
    IFS=$'\t' read -r chanId expectedChanDir chanName <<<"${acRow}"
    [[ "${expectedChanDir}" == *'\'* ]] && expectedChanDir="$(unescape_db_text "${expectedChanDir}")"
    [[ "${chanName}" == *'\'* ]] && chanName="$(unescape_db_text "${chanName}")"
    actualArtistDir="$(find "${AUDIO_DIR}" -maxdepth 1 -type d -name "*\[${chanId}\]" 2>/dev/null | head -n 1 || true)"
    if [[ -n "${actualArtistDir}" && "${actualArtistDir}" != "${AUDIO_DIR}/${expectedChanDir}" ]]; then
        printOutput "2" "[MISNAMED AUDIO ARTIST] Channel [${chanId}]:"
        printOutput "2" "  Actual  : ${actualArtistDir}"
        printOutput "2" "  Expected: ${AUDIO_DIR}/${expectedChanDir}"
        (( ++misnamedAudArtistCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${AUDIO_DIR_WRITABLE}" -eq 0 ]]; then
                printOutput "2" "  -> [SKIP] Cannot rename audio artist folder (${AUDIO_DIR} is read-only): ${actualArtistDir}"
            elif [[ -e "${AUDIO_DIR}/${expectedChanDir}" ]]; then
                printOutput "1" "  -> [ERROR] Target audio artist folder already exists -- Skipping rename: ${AUDIO_DIR}/${expectedChanDir}"
            elif mv "${actualArtistDir}" "${AUDIO_DIR}/${expectedChanDir}" 2>/dev/null; then
                (( ++renamedAudArtistCount ))
                retag_channel_audio_tracks "${chanId}" "${AUDIO_DIR}/${expectedChanDir}" "${chanName}" || true
                db_query "UPDATE channels SET audio_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                          UPDATE media SET album_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                          UPDATE playlists p
                          JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                          JOIN media m ON pi.file_id = m.file_id
                          SET p.needs_plex_sync = 1
                          WHERE m.channel_id = '$(sql_esc "${chanId}")';"
                printOutput "3" "  -> [FIX] Renamed audio artist folder to [${expectedChanDir}] and re-tagged tracks"
            else
                printOutput "1" "  -> [ERROR] Failed to rename audio artist folder (check permissions/mount): ${actualArtistDir}"
            fi
        fi
    fi
done

# Re-scan DISK_AUDIO_DIRS if any artist folders were actually renamed
if [[ "${FIX_MODE}" -eq 1 && "${renamedAudArtistCount}" -gt 0 ]]; then
    scan_disk_audio_dirs 1
fi

dbAudios=()
readarray -t dbAudios < <(db_query "SELECT m.file_id, m.title_safe, m.upload_year, m.is_available,
                                           COALESCE(NULLIF(m.audio_format, ''), 'none'),
                                           c.dir_path
                                    FROM media m
                                    JOIN channels c ON m.channel_id = c.channel_id
                                    WHERE m.audio_status = 'downloaded';")

verifiedAudCount=0
missingAudCount=0
corruptAudCount=0
misnamedAudCount=0
specsSyncedAudCount=0
specsMismatchAudCount=0

for aRow in "${dbAudios[@]}"; do
    [[ -z "${aRow}" ]] && continue
    IFS=$'\t' read -r ytId vidTitleSafe vidYear isAvail dbAudFmt cPath <<<"${aRow}"
    [[ "${dbAudFmt}" == "none" ]] && dbAudFmt=""
    [[ "${vidTitleSafe}" == *'\'* ]] && vidTitleSafe="$(unescape_db_text "${vidTitleSafe}")"
    [[ "${cPath}" == *'\'* ]] && cPath="$(unescape_db_text "${cPath}")"

    actualAlbDir="${DISK_AUDIO_DIRS[_${ytId}]:-}"
    verSuffix=""
    if [[ -n "${actualAlbDir}" && "${actualAlbDir##*/}" =~ (,\ Version\ [0-9]+)\ \( ]]; then
        verSuffix="${BASH_REMATCH[1]}"
    fi
    expectedAlbDir="${AUDIO_DIR}/${cPath}/${vidTitleSafe}${verSuffix} (${vidYear}) [${ytId}]"

    if [[ -z "${actualAlbDir}" ]]; then
        printOutput "1" "[MISSING AUDIO ON DISK] Album directory for [${ytId}] (${vidTitleSafe}) not found in [${AUDIO_DIR}/${cPath}]"
        (( ++missingAudCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${isAvail:-1}" -eq 0 && -z "${DISK_VIDEOS[_${ytId}]:-}" ]]; then
                newAudMissStat="skipped"
                newAudMissErr="Album missing on disk and video is unavailable upstream"
                printOutput "2" "  -> [FIX] Marking missing unavailable audio [${ytId}] as 'skipped' (not re-queueing)."
            else
                newAudMissStat="queued"
                newAudMissErr="Album missing on disk during verification"
                printOutput "3" "  -> [FIX] Resetting audio_status to 'queued' for [${ytId}]"
            fi
            db_query "UPDATE media
                      SET audio_status = '${newAudMissStat}',
                          audio_error = '$(sql_esc "${newAudMissErr}")',
                          album_rating_key = NULL,
                          audio_format = NULL
                      WHERE file_id = '$(sql_esc "${ytId}")';"
        fi
        continue
    fi

    # Verify every audio track in the album via ffprobe and detect format
    badTracks=0
    detectedFmt=""
    while IFS= read -r trackFile; do
        [[ -z "${trackFile}" ]] && continue
        if ! is_valid_media_file "${trackFile}"; then
            printOutput "1" "[CORRUPT AUDIO TRACK] Track [${trackFile}] failed ffprobe integrity check!"
            (( ++badTracks ))
        elif [[ -z "${detectedFmt}" ]]; then
            tExt="${trackFile##*.}"
            detectedFmt="${tExt,,}"
        fi
    done < <(find "${actualAlbDir}" -maxdepth 1 -type f \( -iname "*.opus" -o -iname "*.mp3" -o -iname "*.m4a" -o -iname "*.flac" \) 2>/dev/null | sort || true)

    if [[ "${badTracks}" -gt 0 ]]; then
        (( ++corruptAudCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            corruptAudRoot="${AUDIO_DIR}/${cPath}/.corrupt"
            corruptAudDest="${corruptAudRoot}/${actualAlbDir##*/}"
            [[ -e "${corruptAudDest}" ]] && corruptAudDest="${corruptAudDest}_$(date +%Y%m%d-%H%M%S)"
            if [[ "${AUDIO_DIR_WRITABLE}" -eq 0 || ! -w "${actualAlbDir%/*}" ]]; then
                printOutput "2" "  -> [SKIP] Cannot quarantine corrupt album (directory is read-only): ${actualAlbDir}"
            elif mkdir -p "${corruptAudRoot}" 2>/dev/null && mv "${actualAlbDir}" "${corruptAudDest}" 2>/dev/null; then
                if [[ "${isAvail:-1}" -eq 0 && -z "${DISK_VIDEOS[_${ytId}]:-}" ]]; then
                    newAudCorrStat="skipped"
                    newAudCorrErr="Corrupt audio track quarantined during verification (video unavailable upstream)"
                    printOutput "2" "  -> [FIX] Quarantined corrupt unavailable album to [${corruptAudDest##*/}] and marked 'skipped' for [${ytId}]"
                else
                    newAudCorrStat="queued"
                    newAudCorrErr="Corrupt audio track quarantined during verification"
                    printOutput "3" "  -> [FIX] Quarantined corrupt album to [${corruptAudDest##*/}] and re-queued audio for [${ytId}]"
                fi
                db_query "UPDATE media
                          SET audio_status = '${newAudCorrStat}',
                              audio_error = '$(sql_esc "${newAudCorrErr}")',
                              album_rating_key = NULL,
                              audio_format = NULL
                          WHERE file_id = '$(sql_esc "${ytId}")';"
            else
                printOutput "1" "  -> [ERROR] Failed to quarantine corrupt album (check permissions/mount): ${actualAlbDir}"
            fi
        fi
        continue
    fi

    if [[ -n "${detectedFmt}" && "${detectedFmt}" != "${dbAudFmt}" ]]; then
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            db_query "UPDATE media SET audio_format = '$(sql_esc "${detectedFmt}")' WHERE file_id = '$(sql_esc "${ytId}")';"
            (( ++specsSyncedAudCount ))
            printOutput "4" "Updated DB audio_format for [${ytId}]: ${detectedFmt}"
        else
            (( ++specsMismatchAudCount ))
            printOutput "4" "[SPECS OUT-OF-SYNC] Audio [${ytId}]: disk=${detectedFmt} vs db=${dbAudFmt:-<null>}"
        fi
    fi

    if [[ "${actualAlbDir%/*}" != "${AUDIO_DIR}/${cPath}" ]]; then
        printOutput "2" "[MISPLACED AUDIO ALBUM] Album [${ytId}] is at [${actualAlbDir}], expected inside [${AUDIO_DIR}/${cPath}]"
        (( ++misnamedAudCount ))
        if [[ "${FIX_MODE}" -eq 1 ]]; then
            if [[ "${AUDIO_DIR_WRITABLE}" -eq 0 ]]; then
                printOutput "2" "  -> [SKIP] Cannot move audio album (${AUDIO_DIR} is read-only): ${actualAlbDir}"
            elif [[ -e "${expectedAlbDir}" ]]; then
                printOutput "1" "  -> [ERROR] Destination album path already exists -- Skipping move: ${expectedAlbDir}"
            elif mkdir -p "${AUDIO_DIR}/${cPath}" 2>/dev/null && mv "${actualAlbDir}" "${expectedAlbDir}" 2>/dev/null; then
                db_query "UPDATE media SET album_rating_key = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
                db_query "UPDATE playlists p
                          JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                          SET p.needs_plex_sync = 1
                          WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
                printOutput "3" "  -> [FIX] Moved album [${ytId}] into [${expectedAlbDir}]"
            else
                printOutput "1" "  -> [ERROR] Failed to move audio album (check permissions/mount): ${actualAlbDir}"
            fi
        fi
    else
        (( ++verifiedAudCount ))
    fi
done

vidSpecLabel="$( (( FIX_MODE == 1 )) && printf 'Specs Synced: %d' "${specsSyncedVidCount}" || printf 'Specs Out-of-Sync: %d' "${specsMismatchVidCount}" )"
audSpecLabel="$( (( FIX_MODE == 1 )) && printf 'Specs Synced: %d' "${specsSyncedAudCount}" || printf 'Specs Out-of-Sync: %d' "${specsMismatchAudCount}" )"
printOutput "3" "Verification Summary:"
printOutput "3" "  Videos -> Verified: ${verifiedVidCount} | Missing: ${missingVidCount} | Corrupt: ${corruptVidCount} | Misnamed: ${misnamedVidCount} | Orphans: ${orphanVidCount}$( (( duplicateVidCount > 0 )) && printf ' | Duplicates: %d' "${duplicateVidCount}" ) | ${vidSpecLabel}"
printOutput "3" "  Audio  -> Verified: ${verifiedAudCount} | Missing: ${missingAudCount} | Corrupt: ${corruptAudCount} | Misnamed Artists/Albums: $(( misnamedAudArtistCount + misnamedAudCount )) | Orphans: ${orphanAudCount}$( (( duplicateAudCount > 0 )) && printf ' | Duplicates: %d' "${duplicateAudCount}" ) | ${audSpecLabel}"