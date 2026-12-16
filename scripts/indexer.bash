#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/indexer.bash
# Indexes enabled sources into MariaDB, caches all flat-scraped items into
# source_catalog for Web UI regex/retention previewing, and performs
# Stop-at-Prior-Year boundary walking on channels.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
    printOutput "2" "Maintenance mode is active -- Pausing indexing."
    exit 0
fi

TARGET_SOURCE_ID="${1:-}"
if [[ -n "${TARGET_SOURCE_ID}" ]]; then
    assert_valid uint "${TARGET_SOURCE_ID}" "TARGET_SOURCE_ID" || exit 1
fi

load_cookie_opts 0

declare -A VERIFIED_CHANNELS=()
declare -A VERIFIED_PLAYLISTS=()
declare -A TOUCHED_CHANNELS=()
declare -A PLAYLIST_POS_MAP=()
declare -A OLDEST_KEPT_YEAR_BY_CHAN=()

# Bulk-preloaded media state maps (populated once at startup)
declare -A MEDIA_VSTAT=()
declare -A MEDIA_ASTAT=()
declare -A MEDIA_TYPE=()
declare -A MEDIA_YEAR=()
declare -A MEDIA_EPOCH=()
declare -A MEDIA_CHAN=()
declare -A EVALUATED_WAITING_THIS_RUN=()
declare -A MEDIA_VID_REQUEUEABLE=()
declare -A MEDIA_AUD_REQUEUEABLE=()
declare -A SOURCE_LINKED=()

# 24-hour cooldown cache for unavailable/private IDs that return no yt-dlp JSON
UNAVAIL_CACHE_FILE="${CONFIG_DIR}/.indexer_unavailable_cache.tsv"
UNAVAIL_CACHE_TTL=86400
declare -A UNAVAIL_CACHE=()
UNAVAIL_CACHE_DIRTY=0

LAST_INDEXED_YEAR=0
LAST_INDEXED_CHAN=""
ABORTED_FOR_MAINTENANCE=0

function is_media_type_eligible {
    local mType="${1}"
    local allowShorts="${2:-0}"
    local allowLive="${3:-0}"

    case "${mType}" in
        video|normal_private|video_age_gated)
            return 0
            ;;
        short|short_private|short_age_gated)
            [[ "${allowShorts}" -eq 1 ]] && return 0 || return 1
            ;;
        waslive)
            [[ "${allowLive}" -eq 1 ]] && return 0 || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

################################################################################
# Startup Preload & Unavailable-ID Cooldown Cache
################################################################################
function preload_db_state {
    local preloadStart
    preloadStart="$(($(date +%s%N)/1000000))"

    local cId
    while IFS= read -r cId; do
        [[ -n "${cId}" ]] && VERIFIED_CHANNELS["_${cId}"]=1
    done < <(db_query "SELECT channel_id FROM channels;")

    local pId pSrcId
    while IFS=$'\t' read -r pId pSrcId; do
        [[ -n "${pId}" ]] && VERIFIED_PLAYLISTS["_${pId}"]="${pSrcId}"
    done < <(db_query "SELECT playlist_id, COALESCE(source_id, 0) FROM playlists;")

    local fId vStat aStat mType uEpoch uYear mChan yIdx vReq aReq
    local mediaCount=0
    while IFS=$'\t' read -r fId vStat aStat mType uEpoch uYear mChan yIdx vReq aReq; do
        [[ -z "${fId}" ]] && continue
        MEDIA_VSTAT["_${fId}"]="${vStat}"
        MEDIA_ASTAT["_${fId}"]="${aStat}"
        MEDIA_TYPE["_${fId}"]="${mType}"
        MEDIA_EPOCH["_${fId}"]="${uEpoch:-0}"
        MEDIA_YEAR["_${fId}"]="${uYear}"
        MEDIA_CHAN["_${fId}"]="${mChan}"
        [[ "${vReq}" == "1" ]] && MEDIA_VID_REQUEUEABLE["_${fId}"]=1
        [[ "${aReq}" == "1" ]] && MEDIA_AUD_REQUEUEABLE["_${fId}"]=1
        # Self-heal any row left with year_index=0 from an interrupted run
        if [[ "${yIdx}" == "0" ]]; then
            TOUCHED_CHANNELS["_${mChan}_${uYear}"]=1
        fi
        (( ++mediaCount ))
    done < <(db_query "SELECT file_id, video_status, audio_status, media_type, upload_epoch, upload_year, channel_id, year_index,
                              IF(video_status = 'skipped' AND video_error IN (
                                  'Shorts not allowed by source rules',
                                  'Live broadcasts not allowed by source rules',
                                  'Video resolution set to none'
                              ), 1, 0),
                              IF(audio_status = 'skipped' AND (
                                  audio_error LIKE 'Media type [%] not eligible for audio library'
                                  OR audio_error IN (
                                      'Shorts not allowed by source rules',
                                      'Live broadcasts not allowed by source rules'
                                  )
                              ), 1, 0)
                       FROM media;")

    local nowEp
    nowEp="$(date +%s)"
    if [[ -f "${UNAVAIL_CACHE_FILE}" && -r "${UNAVAIL_CACHE_FILE}" ]]; then
        local uId uEp
        while IFS=$'\t' read -r uId uEp; do
            [[ -z "${uId}" || -z "${uEp}" ]] && continue
            if is_valid_yt_id "${uId}" && is_valid_uint "${uEp}"; then
                if (( nowEp - uEp < UNAVAIL_CACHE_TTL )); then
                    UNAVAIL_CACHE["_${uId}"]="${uEp}"
                else
                    UNAVAIL_CACHE_DIRTY=1
                fi
            else
                UNAVAIL_CACHE_DIRTY=1
            fi
        done < "${UNAVAIL_CACHE_FILE}"
    fi

    printOutput "4" "Preloaded [${mediaCount}] media rows, [${#VERIFIED_CHANNELS[@]}] channels, [${#VERIFIED_PLAYLISTS[@]}] playlists, [${#UNAVAIL_CACHE[@]}] cached unavailable IDs in $(timeDiff "${preloadStart}")."
}

function save_unavail_cache {
    [[ "${UNAVAIL_CACHE_DIRTY}" -eq 1 ]] || return 0
    local cacheTmp="${tmpDir}/unavail_cache.tsv"
    : > "${cacheTmp}"
    local k
    for k in "${!UNAVAIL_CACHE[@]}"; do
        printf "%s\t%s\n" "${k#_}" "${UNAVAIL_CACHE[${k}]}" >> "${cacheTmp}"
    done
    mv "${cacheTmp}" "${UNAVAIL_CACHE_FILE}" 2>/dev/null || true
    UNAVAIL_CACHE_DIRTY=0
}

function flush_media_sources_batch {
    local sourceId="${1}"
    shift || true
    local count=0 batchSql="" fId
    for fId in "$@"; do
        [[ -z "${fId}" ]] && continue
        batchSql+="('$(sql_esc "${fId}")', ${sourceId}),"
        (( ++count ))
        if (( count % 250 == 0 )); then
            db_query "INSERT IGNORE INTO media_sources (file_id, source_id) VALUES ${batchSql%,};"
            batchSql=""
        fi
    done
    if [[ -n "${batchSql}" ]]; then
        db_query "INSERT IGNORE INTO media_sources (file_id, source_id) VALUES ${batchSql%,};"
    fi
}

function flush_playlist_items_batch {
    local plId="${1}"
    shift || true
    local plEsc
    plEsc="$(sql_esc "${plId}")"
    local count=0 batchSql="" fId pos
    for fId in "$@"; do
        [[ -z "${fId}" ]] && continue
        [[ -n "${MEDIA_VSTAT[_${fId}]:-}" ]] || continue
        pos="${PLAYLIST_POS_MAP["_${plId}_${fId}"]:-0}"
        [[ "${pos}" -gt 0 ]] || continue
        batchSql+="('${plEsc}', '$(sql_esc "${fId}")', ${pos}, 1),"
        (( ++count ))
        if (( count % 250 == 0 )); then
            db_query "INSERT INTO playlist_items (playlist_id, file_id, playlist_index, is_present)
                      VALUES ${batchSql%,}
                      ON DUPLICATE KEY UPDATE playlist_index = VALUES(playlist_index), is_present = 1;"
            batchSql=""
        fi
    done
    if [[ -n "${batchSql}" ]]; then
        db_query "INSERT INTO playlist_items (playlist_id, file_id, playlist_index, is_present)
                  VALUES ${batchSql%,}
                  ON DUPLICATE KEY UPDATE playlist_index = VALUES(playlist_index), is_present = 1;"
    fi
}

################################################################################
# Channel Metadata via yt-dlp (Only for Newly Discovered Channels)
################################################################################
function ensure_channel_in_db {
    local chanId="${1}"
    local fallbackName="${2:-Unknown Channel}"

    assert_valid channel_id "${chanId}" "chanId" || return 1

    if [[ -n "${VERIFIED_CHANNELS[_${chanId}]:-}" ]]; then
        return 0
    fi

    local exists
    exists="$(db_query "SELECT COUNT(1) FROM channels WHERE channel_id = '$(sql_esc "${chanId}")';")"
    assert_valid uint "${exists}" "channel_exists_count" || return 1

    if [[ "${exists}" -eq 1 ]]; then
        VERIFIED_CHANNELS["_${chanId}"]="1"
        return 0
    fi

    printOutput "3" "Fetching channel metadata for [${chanId}] via yt-dlp..."
    local chanJson
    chanJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings -J --playlist-items 0 "https://www.youtube.com/channel/${chanId}" 2>/dev/null || true)"

    local chanName="" chanHandle="" chanSubs=0 chanVids=0 chanViews=0 chanJoinedEpoch=0
    local chanCountry="" chanDesc="" chanUrl="" chanImg="" chanBanner=""
    if [[ -n "${chanJson}" ]]; then
        chanName="$(jq -r '.channel // .uploader // empty' <<<"${chanJson}")"
        chanHandle="$(jq -r '.uploader_id // empty' <<<"${chanJson}")"
        chanSubs="$(jq -r '.channel_follower_count // 0' <<<"${chanJson}")"
        chanViews="$(jq -r '.view_count // 0' <<<"${chanJson}")"
        chanDesc="$(jq -r '.description // empty' <<<"${chanJson}")"
        chanUrl="$(jq -r '.uploader_url // .channel_url // empty' <<<"${chanJson}")"
        chanImg="$(jq -r '[.thumbnails[]? | select(.id == "avatar_uncropped" or .id == "7" or (.width != null and .width == .height))] | last | .url // empty' <<<"${chanJson}")"
        chanBanner="$(jq -r '[.thumbnails[]? | select(.id == "banner_uncropped" or (.width != null and .width > (.height * 2)))] | last | .url // empty' <<<"${chanJson}")"
    fi

    # Enrich newly discovered channels with /about stats (video count, views, join date, country)
    local aboutJson
    aboutJson="$(fetch_channel_about_stats "${chanId}" || true)"
    if [[ -n "${aboutJson}" ]] && jq -e . >/dev/null 2>&1 <<<"${aboutJson}"; then
        local aDesc aCanon aHandle aSubs aVids aViews aJoined aCountry
        aDesc="$(jq -r '.description // empty' <<<"${aboutJson}")"
        aCanon="$(jq -r '.canonical_url // empty' <<<"${aboutJson}")"
        aHandle="$(jq -r '.handle // empty' <<<"${aboutJson}")"
        aSubs="$(jq -r '.sub_count // 0' <<<"${aboutJson}")"
        aVids="$(jq -r '.vid_count // 0' <<<"${aboutJson}")"
        aViews="$(jq -r '.view_count // 0' <<<"${aboutJson}")"
        aJoined="$(jq -r '.joined_epoch // 0' <<<"${aboutJson}")"
        aCountry="$(jq -r '.country // empty' <<<"${aboutJson}")"

        [[ -n "${aDesc}" ]] && chanDesc="${aDesc}"
        [[ -n "${aHandle}" ]] && chanHandle="${aHandle}"
        [[ -n "${aCanon}" ]] && chanUrl="${aCanon}"
        is_valid_uint "${aSubs}" && (( aSubs > 0 )) && chanSubs="${aSubs}"
        is_valid_uint "${aVids}" && (( aVids > 0 )) && chanVids="${aVids}"
        is_valid_uint "${aViews}" && (( aViews > 0 )) && chanViews="${aViews}"
        is_valid_uint "${aJoined}" && (( aJoined >= 1104537600 )) && chanJoinedEpoch="${aJoined}"
        [[ -n "${aCountry}" ]] && chanCountry="${aCountry}"
    fi

    if [[ "${chanUrl}" == http://* ]]; then
        chanUrl="https://${chanUrl#http://}"
    fi
    if [[ -z "${chanHandle}" && "${chanUrl}" =~ youtube\.com/(@[^/?#]+) ]]; then
        chanHandle="${BASH_REMATCH[1]}"
    fi
    if [[ -n "${chanHandle}" ]]; then
        if is_valid_channel_id "${chanHandle}" || [[ "${chanHandle}" == */* ]]; then
            chanHandle=""
        elif [[ "${chanHandle}" != @* ]]; then
            chanHandle="@${chanHandle}"
        fi
    fi
    if [[ -n "${chanHandle}" && ( -z "${chanUrl}" || "${chanUrl}" == *"/channel/${chanId}"* || "${chanUrl}" == @* ) ]]; then
        chanUrl="https://www.youtube.com/${chanHandle}"
    fi

    [[ -n "${chanImg}" ]] && chanImg="${chanImg%=*}"
    [[ -n "${chanBanner}" ]] && chanBanner="${chanBanner%=*}"

    if ! is_valid_nonempty "${chanName}"; then
        chanName="${fallbackName}"
    fi
    assert_valid nonempty "${chanName}" "chanName" || return 1

    if ! is_valid_url "${chanUrl}"; then
        chanUrl="https://www.youtube.com/channel/${chanId}"
    fi
    is_valid_uint "${chanSubs}" || chanSubs=0
    is_valid_uint "${chanVids}" || chanVids=0
    is_valid_uint "${chanViews}" || chanViews=0
    is_valid_uint "${chanJoinedEpoch}" || chanJoinedEpoch=0

    local chanNameSafe
    chanNameSafe="$(makeSafe "${chanName}" || printf "%s" "${chanId}")"
    assert_valid nonempty "${chanNameSafe}" "chanNameSafe" || chanNameSafe="${chanId}"

    local dirPath="${chanNameSafe} [${chanId}]"
    local initEpoch="${chanJoinedEpoch}"
    (( initEpoch < 1104537600 )) && initEpoch="$(date +%s)"
    assert_valid epoch "${initEpoch}" "initEpoch" || return 1

    db_query "INSERT INTO channels (
        channel_id, handle, name, name_safe, created_epoch,
        sub_count, vid_count, view_count, country, custom_url, description, dir_path, image_url, banner_url
    ) VALUES (
        '$(sql_esc "${chanId}")',
        NULLIF('$(sql_esc "${chanHandle}")', ''),
        '$(sql_esc "${chanName}")',
        '$(sql_esc "${chanNameSafe}")',
        ${initEpoch},
        ${chanSubs}, ${chanVids}, ${chanViews},
        NULLIF('$(sql_esc "${chanCountry}")', ''),
        NULLIF('$(sql_esc "${chanUrl}")', ''),
        NULLIF('$(sql_esc "${chanDesc}")', ''),
        '$(sql_esc "${dirPath}")',
        NULLIF('$(sql_esc "${chanImg}")', ''),
        NULLIF('$(sql_esc "${chanBanner}")', '')
    ) ON DUPLICATE KEY UPDATE
        name = VALUES(name),
        handle = COALESCE(VALUES(handle), handle),
        sub_count = GREATEST(sub_count, VALUES(sub_count)),
        vid_count = IF(VALUES(vid_count) > 0, VALUES(vid_count), vid_count),
        view_count = GREATEST(view_count, VALUES(view_count)),
        country = COALESCE(VALUES(country), country),
        custom_url = COALESCE(VALUES(custom_url), custom_url),
        description = COALESCE(VALUES(description), description),
        image_url = COALESCE(VALUES(image_url), image_url),
        banner_url = COALESCE(VALUES(banner_url), banner_url);"

    VERIFIED_CHANNELS["_${chanId}"]="1"
    printOutput "3" "Initialized channel [${chanName}] (${chanId}) in database."
}

################################################################################
# Playlist Metadata via yt-dlp (Only for New/Unlinked Playlists)
################################################################################
function sync_playlist_metadata {
    local plId="${1}"
    local sourceId="${2}"

    assert_valid playlist_id "${plId}" "plId" || return 1
    assert_valid uint "${sourceId}" "sourceId" || return 1

    if [[ "${VERIFIED_PLAYLISTS[_${plId}]:-}" == "${sourceId}" ]]; then
        return 0
    fi

    printOutput "4" "Fetching metadata for playlist [${plId}] via yt-dlp..."
    local plJson
    plJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings -J --playlist-items 0 "https://www.youtube.com/playlist?list=${plId}" 2>/dev/null || true)"

    if [[ -z "${plJson}" ]]; then
        printOutput "2" "Failed to retrieve playlist metadata for [${plId}]"
        return 1
    fi

    local plTitle plDesc plVis plImg
    plTitle="$(jq -r '.title // "Untitled Playlist"' <<<"${plJson}")"
    plDesc="$(jq -r '.description // empty' <<<"${plJson}")"
    plVis="$(jq -r '.availability // "public"' <<<"${plJson}")"
    [[ "${plVis}" != "private" ]] && plVis="public"
    plImg="$(jq -r '.thumbnails[-1].url // empty' <<<"${plJson}")"
    plImg="${plImg%\?*}"

    assert_valid nonempty "${plTitle}" "plTitle" || return 1
    assert_valid enum "${plVis}" "plVis" "public" "private" || return 1

    db_query "INSERT INTO playlists (
        playlist_id, source_id, visibility, title, description, image_url, needs_plex_sync
    ) VALUES (
        '$(sql_esc "${plId}")', ${sourceId}, '${plVis}', '$(sql_esc "${plTitle}")',
        '$(sql_esc "${plDesc}")', '$(sql_esc "${plImg}")', 1
    ) ON DUPLICATE KEY UPDATE
        needs_plex_sync = IF(
            NOT (title <=> VALUES(title))
            OR NOT (COALESCE(description, '') <=> COALESCE(VALUES(description), ''))
            OR NOT (COALESCE(image_url, '') <=> COALESCE(VALUES(image_url), '')),
            1,
            needs_plex_sync
        ),
        source_id = VALUES(source_id),
        visibility = VALUES(visibility),
        title = VALUES(title),
        description = VALUES(description),
        image_url = VALUES(image_url);"

    VERIFIED_PLAYLISTS["_${plId}"]="${sourceId}"
}

################################################################################
# Deep Video Metadata & Status Resolution
# Args: $1 = ytId, $2 = sourceId, $3 = mode ('active' or 'boundary_pruned')
################################################################################
function index_single_video {
    local ytId="${1}"
    local sourceId="${2}"
    local indexMode="${3:-active}"

    assert_valid yt_id "${ytId}" "ytId" || return 1
    assert_valid uint "${sourceId}" "sourceId" || return 1
    assert_valid enum "${indexMode}" "indexMode" "active" "boundary_pruned" || return 1

    LAST_INDEXED_YEAR=0
    LAST_INDEXED_CHAN=""

    local existingRow=""
    if [[ -n "${MEDIA_VSTAT[_${ytId}]:-}" ]]; then
        existingRow="$(db_query "SELECT video_status, audio_status, media_type, upload_year, channel_id,
                                        title, COALESCE(NULLIF(description,''), 'none'), COALESCE(NULLIF(thumbnail_url,''), 'none')
                                 FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
    fi

    if [[ -n "${existingRow}" ]]; then
        local curVidStatus curAudStatus curMediaType curYear curChan
        IFS=$'\t' read -r curVidStatus curAudStatus curMediaType curYear curChan _ _ _ <<<"${existingRow}"

        assert_valid year "${curYear}" "curYear" || return 1
        assert_valid channel_id "${curChan}" "curChan" || return 1
        LAST_INDEXED_YEAR="${curYear}"
        LAST_INDEXED_CHAN="${curChan}"

        if [[ -z "${SOURCE_LINKED[_${ytId}]:-}" ]]; then
            db_query "INSERT IGNORE INTO media_sources (file_id, source_id) VALUES ('$(sql_esc "${ytId}")', ${sourceId});"
            SOURCE_LINKED["_${ytId}"]=1
        fi

        if [[ "${indexMode}" == "boundary_pruned" ]]; then
            printOutput "5" "Boundary video [${ytId}] already in DB (Year: ${curYear}, Status: ${curVidStatus})."
            return 0
        fi

        local rulesLine effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags
        if ! rulesLine="$(get_effective_rules "${ytId}")"; then
            printOutput "4" "No enabled source linked for [${ytId}] -- Skipping rule evaluation."
            return 0
        fi
        IFS=$'\t' read -r effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags _ <<<"${rulesLine}"

        if [[ "${curVidStatus}" == "pruned" && "${effRes}" != "none" && "${effRes}" != "import" ]] && is_media_type_eligible "${curMediaType}" "${effShorts}" "${effLive}"; then
            db_query "UPDATE media SET video_status = 'queued', video_error = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
            log_media_history "${ytId}" "video_status" "${curVidStatus}" "queued"
            curVidStatus="queued"
            MEDIA_VSTAT["_${ytId}"]="queued"
            unset "MEDIA_VID_REQUEUEABLE[_${ytId}]"
        elif [[ "${curVidStatus}" == "skipped" && "${effRes}" != "none" && "${effRes}" != "import" ]] && is_media_type_eligible "${curMediaType}" "${effShorts}" "${effLive}"; then
            local curVidErr
            curVidErr="$(db_query "SELECT COALESCE(video_error, '') FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
            if [[ "${curVidErr}" == "Shorts not allowed by source rules" \
               || "${curVidErr}" == "Live broadcasts not allowed by source rules" \
               || "${curVidErr}" == "Video resolution set to none" ]]; then
                db_query "UPDATE media SET video_status = 'queued', video_error = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
                log_media_history "${ytId}" "video_status" "${curVidStatus}" "queued"
                curVidStatus="queued"
                MEDIA_VSTAT["_${ytId}"]="queued"
                unset "MEDIA_VID_REQUEUEABLE[_${ytId}]"
                printOutput "3" "Re-queued previously skipped video [${ytId}] (${curMediaType}) under updated source rules."
            fi
        fi

        if [[ "${effAudioFmt}" != "none" && "${curVidStatus}" != "ignore" ]] && is_media_type_eligible "${curMediaType}" "${effShorts}" "${effLive}"; then
            if [[ "${curAudStatus}" == "none" ]]; then
                db_query "UPDATE media SET audio_status = 'queued', audio_error = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
                curAudStatus="queued"
                MEDIA_ASTAT["_${ytId}"]="queued"
            elif [[ "${curAudStatus}" == "skipped" ]]; then
                local curAudErr
                curAudErr="$(db_query "SELECT COALESCE(audio_error, '') FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
                if [[ "${curAudErr}" == "Media type ["*"] not eligible for audio library" \
                   || "${curAudErr}" == "Shorts not allowed by source rules" \
                   || "${curAudErr}" == "Live broadcasts not allowed by source rules" ]]; then
                    db_query "UPDATE media SET audio_status = 'queued', audio_error = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
                    curAudStatus="queued"
                    MEDIA_ASTAT["_${ytId}"]="queued"
                    unset "MEDIA_AUD_REQUEUEABLE[_${ytId}]"
                    printOutput "3" "Re-queued previously skipped audio [${ytId}] (${curMediaType}) under updated source rules."
                fi
            fi
        fi

        if [[ "${curVidStatus}" != "waiting" && "${curVidStatus}" != "processing" ]]; then
            printOutput "5" "Video [${ytId}] already indexed (status: ${curVidStatus}), skipping deep lookup."
            return 0
        fi
        EVALUATED_WAITING_THIS_RUN["_${ytId}"]=1
    fi

    printOutput "4" "Fetching deep metadata for video [${ytId}] (mode: ${indexMode}) via yt-dlp..."
    local vidJson
    vidJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings --skip-download --dump-json "https://www.youtube.com/watch?v=${ytId}" 2>/dev/null || true)"

    if [[ -z "${vidJson}" ]]; then
        printOutput "2" "yt-dlp returned no JSON for [${ytId}] (Private, deleted, or members-only?)"
        if [[ -z "${existingRow}" ]]; then
            UNAVAIL_CACHE["_${ytId}"]="$(date +%s)"
            UNAVAIL_CACHE_DIRTY=1
        fi
        return 1
    fi

    if [[ -n "${UNAVAIL_CACHE[_${ytId}]:-}" ]]; then
        unset "UNAVAIL_CACHE[_${ytId}]"
        UNAVAIL_CACHE_DIRTY=1
    fi

    local vidTitle vidDesc chanId chanName uploadEpoch uploadDate liveStatus mediaType availability ageLimit thumbUrl
    vidTitle="$(jq -r '.title // empty' <<<"${vidJson}")"
    vidDesc="$(jq -r '.description // empty' <<<"${vidJson}")"
    chanId="$(jq -r '.channel_id // empty' <<<"${vidJson}")"
    chanName="$(jq -r '.channel // .uploader // "Unknown"' <<<"${vidJson}")"
    uploadEpoch="$(jq -r '.timestamp // .release_timestamp // empty' <<<"${vidJson}")"
    uploadDate="$(jq -r '.upload_date // empty' <<<"${vidJson}")"
    liveStatus="$(jq -r '.live_status // "not_live"' <<<"${vidJson}")"
    mediaType="$(jq -r '.media_type // "video"' <<<"${vidJson}")"
    availability="$(jq -r '.availability // "public"' <<<"${vidJson}")"
    ageLimit="$(jq -r '.age_limit // 0' <<<"${vidJson}")"
    is_valid_uint "${ageLimit}" || ageLimit=0

    assert_valid nonempty "${vidTitle}" "vidTitle" || return 1
    assert_valid channel_id "${chanId}" "chanId" || return 1

    if ! is_valid_epoch "${uploadEpoch}"; then
        if [[ "${uploadDate}" =~ ^[0-9]{8}$ ]]; then
            uploadEpoch="$(date -d "${uploadDate:0:4}-${uploadDate:4:2}-${uploadDate:6:2} 00:00:00" +%s)"
        else
            printOutput "1" "Failed to extract valid timestamp or upload_date for [${ytId}]"
            return 1
        fi
    fi
    assert_valid epoch "${uploadEpoch}" "uploadEpoch" || return 1

    local uploadYear
    uploadYear="$(date -d "@${uploadEpoch}" +%Y)"
    assert_valid year "${uploadYear}" "uploadYear" || return 1

    LAST_INDEXED_YEAR="${uploadYear}"
    LAST_INDEXED_CHAN="${chanId}"

    local targetOldestYear="${OLDEST_KEPT_YEAR_BY_CHAN[_${chanId}]:-0}"
    if [[ "${indexMode}" == "boundary_pruned" && "${targetOldestYear}" -gt 0 && "${uploadYear}" -lt "${targetOldestYear}" ]]; then
        printOutput "4" "Reached prior year boundary (${uploadYear} < ${targetOldestYear}) on [${ytId}] -- Stopping boundary walk."
        return 0
    fi

    local vidTitleClean
    vidTitleClean="$(makeSafe "${vidTitle}")"
    assert_valid nonempty "${vidTitleClean}" "vidTitleClean" || vidTitleClean="${ytId}"

    if [[ "${indexMode}" == "active" ]] && getBestThumbnailUrl "${ytId}"; then
        thumbUrl="${bestThumbUrl}"
    else
        thumbUrl="$(jq -r '.thumbnail // empty' <<<"${vidJson}")"
        thumbUrl="${thumbUrl%\?*}"
    fi

    local dbMediaType="video"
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
    assert_valid enum "${dbMediaType}" "dbMediaType" \
        "video" "short" "waslive" "live" "members_only" "hidden_broadcast" \
        "normal_private" "short_private" "video_age_gated" "short_age_gated" || return 1

    ensure_channel_in_db "${chanId}" "${chanName}" || return 1

    local oldVidStatus="" oldAudStatus=""
    if [[ -z "${existingRow}" ]]; then
        db_query "INSERT INTO media (
            file_id, channel_id, title, title_safe, description,
            upload_epoch, upload_year, year_index, thumbnail_url, media_type, is_available
        ) VALUES (
            '$(sql_esc "${ytId}")', '$(sql_esc "${chanId}")', '$(sql_esc "${vidTitle}")',
            '$(sql_esc "${vidTitleClean}")', '$(sql_esc "${vidDesc}")',
            ${uploadEpoch}, ${uploadYear}, 0, '$(sql_esc "${thumbUrl}")', '${dbMediaType}', 1
        );"
        # Only recalculate season episode numbers when a new video is inserted
        TOUCHED_CHANNELS["_${chanId}_${uploadYear}"]="1"
    else
        local oldType="" oldTitle="" oldDesc="" oldThumb=""
        IFS=$'\t' read -r oldVidStatus oldAudStatus oldType _ _ oldTitle oldDesc oldThumb <<<"${existingRow}"
        [[ "${oldDesc}" == "none" ]] && oldDesc=""
        [[ "${oldThumb}" == "none" ]] && oldThumb=""
        log_media_history "${ytId}" "title" "${oldTitle}" "${vidTitle}"
        log_media_history "${ytId}" "description" "${oldDesc}" "${vidDesc}"
        log_media_history "${ytId}" "thumbnail_url" "${oldThumb}" "${thumbUrl}"
        log_media_history "${ytId}" "media_type" "${oldType}" "${dbMediaType}"

        db_query "UPDATE media SET
            title = '$(sql_esc "${vidTitle}")',
            title_safe = '$(sql_esc "${vidTitleClean}")',
            description = '$(sql_esc "${vidDesc}")',
            thumbnail_url = '$(sql_esc "${thumbUrl}")',
            media_type = '${dbMediaType}',
            is_available = 1
        WHERE file_id = '$(sql_esc "${ytId}")';"
    fi

    if [[ -z "${SOURCE_LINKED[_${ytId}]:-}" ]]; then
        db_query "INSERT IGNORE INTO media_sources (file_id, source_id) VALUES ('$(sql_esc "${ytId}")', ${sourceId});"
        SOURCE_LINKED["_${ytId}"]=1
    fi

    local rulesLine effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags
    if ! rulesLine="$(get_effective_rules "${ytId}")"; then
        printOutput "4" "No enabled source linked for [${ytId}] -- Skipping status assignment."
        return 0
    fi
    IFS=$'\t' read -r effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags _ <<<"${rulesLine}"

    assert_valid enum "${effRes}" "effRes" "none" "import" "144" "240" "360" "480" "720" "1080" "1440" "2160" "4320" "original" || return 1
    assert_valid enum "${effSbVid}" "effSbVid" "disable" "mark" "remove" || return 1

    local vidStatus="queued"
    local vidError=""

    if [[ "${indexMode}" == "boundary_pruned" ]]; then
        vidStatus="pruned"
        vidError="Indexed as historical boundary item (beyond max_videos cap)"
    elif [[ "${effRes}" == "none" ]]; then
        vidStatus="skipped"
        vidError="Video resolution set to none"
    elif [[ "${dbMediaType}" == "members_only" ]]; then
        vidStatus="skipped"
        vidError="Members-only video"
    elif [[ "${dbMediaType}" == "live" ]]; then
        vidStatus="waiting"
        vidError="Live broadcast currently upcoming or in progress"
    elif [[ ("${dbMediaType}" == "short" || "${dbMediaType}" == "short_private" || "${dbMediaType}" == "short_age_gated") && "${effShorts}" -eq 0 ]]; then
        vidStatus="skipped"
        vidError="Shorts not allowed by source rules"
    elif [[ "${dbMediaType}" == "waslive" && "${effLive}" -eq 0 ]]; then
        vidStatus="skipped"
        vidError="Live broadcasts not allowed by source rules"
    fi

    local nowEp sbCacheKey="" sbCacheRc="" sbRc
    nowEp="$(date +%s)"
    if [[ "${vidStatus}" == "queued" && "${effSbVid}" != "disable" && "${effSbVidReq}" -eq 1 && $(( nowEp - uploadEpoch )) -le 1209600 ]]; then
        sbRc=0
        check_sponsorblock_segments "${ytId}" "${effSbVidFlags}" "${effSbVid}" || sbRc=$?
        sbCacheKey="${effSbVid}:${effSbVidFlags}"
        sbCacheRc="${sbRc}"
        if (( sbRc == 1 )); then
            vidStatus="sb_wait"
            vidError="Waiting for SponsorBlock segments"
        elif (( sbRc != 0 )); then
            vidStatus="sb_wait"
            vidError="SponsorBlock API unavailable (retrying)"
        fi
    fi

    local audStatus="none"
    local audError=""
    if [[ "${effAudioFmt}" != "none" ]]; then
        if [[ "${indexMode}" == "boundary_pruned" ]]; then
            audStatus="skipped"
            audError="Indexed as historical boundary item (beyond max_videos cap)"
        elif is_media_type_eligible "${dbMediaType}" "${effShorts}" "${effLive}"; then
            audStatus="queued"
            if [[ "${effSbAud}" == "remove" && "${effSbAudReq}" -eq 1 && $(( nowEp - uploadEpoch )) -le 1209600 ]]; then
                if [[ "${sbCacheKey}" == "remove:${effSbAudFlags}" && -n "${sbCacheRc}" ]]; then
                    sbRc="${sbCacheRc}"
                else
                    sbRc=0
                    check_sponsorblock_segments "${ytId}" "${effSbAudFlags}" "remove" || sbRc=$?
                fi
                if (( sbRc == 1 )); then
                    audStatus="sb_wait"
                    audError="Waiting for SponsorBlock segments"
                elif (( sbRc != 0 )); then
                    audStatus="sb_wait"
                    audError="SponsorBlock API unavailable (retrying)"
                fi
            fi
        else
            audStatus="skipped"
            if [[ ("${dbMediaType}" == "short" || "${dbMediaType}" == "short_private" || "${dbMediaType}" == "short_age_gated") && "${effShorts}" -eq 0 ]]; then
                audError="Shorts not allowed by source rules"
            elif [[ "${dbMediaType}" == "waslive" && "${effLive}" -eq 0 ]]; then
                audError="Live broadcasts not allowed by source rules"
            else
                audError="Media type [${dbMediaType}] not eligible for audio library"
            fi
        fi
    fi

    if [[ -n "${existingRow}" && "${oldAudStatus}" == "downloaded" ]]; then
        audStatus="downloaded"
        audError=""
    fi
    if [[ -n "${existingRow}" && -n "${oldVidStatus}" && "${oldVidStatus}" != "${vidStatus}" ]]; then
        log_media_history "${ytId}" "video_status" "${oldVidStatus}" "${vidStatus}"
    fi

    local watchVal="unwatched"
    [[ "${effWatched}" -eq 1 ]] && watchVal="watched"

    db_query "UPDATE media SET
        video_status = '${vidStatus}',
        video_error = NULLIF('$(sql_esc "${vidError}")', ''),
        audio_status = '${audStatus}',
        audio_error = NULLIF('$(sql_esc "${audError}")', ''),
        cached_watch_status = COALESCE(cached_watch_status, '${watchVal}')
    WHERE file_id = '$(sql_esc "${ytId}")';"

    # Keep in-memory state maps synchronized for subsequent sources in this run
    MEDIA_VSTAT["_${ytId}"]="${vidStatus}"
    MEDIA_ASTAT["_${ytId}"]="${audStatus}"
    MEDIA_TYPE["_${ytId}"]="${dbMediaType}"
    MEDIA_EPOCH["_${ytId}"]="${uploadEpoch}"
    MEDIA_YEAR["_${ytId}"]="${uploadYear}"
    MEDIA_CHAN["_${ytId}"]="${chanId}"
    if [[ "${vidStatus}" == "skipped" && ( "${vidError}" == "Shorts not allowed by source rules" || "${vidError}" == "Live broadcasts not allowed by source rules" || "${vidError}" == "Video resolution set to none" ) ]]; then
        MEDIA_VID_REQUEUEABLE["_${ytId}"]=1
    else
        unset "MEDIA_VID_REQUEUEABLE[_${ytId}]"
    fi
    if [[ "${audStatus}" == "skipped" && ( "${audError}" == "Media type ["*"] not eligible for audio library" || "${audError}" == "Shorts not allowed by source rules" || "${audError}" == "Live broadcasts not allowed by source rules" ) ]]; then
        MEDIA_AUD_REQUEUEABLE["_${ytId}"]=1
    else
        unset "MEDIA_AUD_REQUEUEABLE[_${ytId}]"
    fi

    printOutput "3" "Indexed [${ytId}] (${vidTitle} - ${uploadYear}) -> Video: [${vidStatus}] | Audio: [${audStatus}]"
}

################################################################################
# Season Episode Numbering (year_index) Recalculation
################################################################################
function recalculate_season_indexes {
    local chanId="${1}"
    local year="${2}"

    assert_valid channel_id "${chanId}" "chanId" || return 1
    assert_valid year "${year}" "year" || return 1

    printOutput "4" "Recalculating season [${year}] episode indexes for channel [${chanId}]..."

    local rows=()
    readarray -t rows < <(db_query "SELECT file_id, year_index, video_status
                                    FROM media
                                    WHERE channel_id = '$(sql_esc "${chanId}")' AND upload_year = ${year}
                                    ORDER BY upload_epoch ASC, created_at ASC, file_id ASC;")

    local idx=1
    local row fId curIdx vStat
    for row in "${rows[@]}"; do
        [[ -z "${row}" ]] && continue
        IFS=$'\t' read -r fId curIdx vStat <<<"${row}"

        assert_valid yt_id "${fId}" "fId" || continue
        assert_valid uint "${curIdx}" "curIdx" || continue

        if [[ "${curIdx}" -ne "${idx}" ]]; then
            if [[ "${curIdx}" -ne 0 && "${vStat}" == "downloaded" ]]; then
                printOutput "2" "Episode shift detected for downloaded video [${fId}]: S${year}E$(printf '%03d' "${curIdx}") -> S${year}E$(printf '%03d' "${idx}")"
                log_media_history "${fId}" "year_index" "${curIdx}" "${idx}"
                db_query "UPDATE media SET previous_year_index = COALESCE(previous_year_index, ${curIdx}), year_index = ${idx}
                          WHERE file_id = '$(sql_esc "${fId}")';"
            else
                db_query "UPDATE media SET year_index = ${idx} WHERE file_id = '$(sql_esc "${fId}")';"
            fi
        fi
        (( ++idx ))
    done
}

# Merges multiple reverse-chronological channel tabs (videos/shorts/streams) into
# a single newest-first list without extra HTTP requests.
# Input file:  feed_type<TAB>file_id<TAB>epoch<TAB>title  (epoch=0 if unknown)
# Output file: feed_type<TAB>file_id<TAB>title            (deduplicated by 11-char ID)
function merge_channel_flat_items {
    local inFile="${1}"
    local outFile="${2}"

    local pyScript=""
    IFS= read -r -d '' pyScript <<'PY' || true
from collections import defaultdict
import sys
import time

in_path, out_path = sys.argv[1], sys.argv[2]
now = float(int(time.time()))
feed_order = {"videos": 0, "shorts": 1, "streams": 2}
by_feed = defaultdict(list)

with open(in_path, "r", encoding="utf-8", errors="replace") as f:
    for raw in f:
        line = raw.rstrip("\r\n")
        if not line:
            continue
        parts = line.split("\t", 3)
        if len(parts) < 4:
            continue
        feed, vid, ep_s, title = parts
        try:
            ep = float(int(float(ep_s)))
        except (ValueError, TypeError):
            ep = 0.0
        if ep < 0:
            ep = 0.0
        by_feed[feed].append([vid, ep, title])

ref_epochs = []
ref_known_cnt = 0
for feed, rows in by_feed.items():
    kc = sum(1 for r in rows if r[1] > 0)
    if kc > ref_known_cnt or (kc == ref_known_cnt and feed == "videos" and kc > 0):
        ref_known_cnt = kc
        ref_epochs = [r[1] for r in rows]

if ref_epochs and ref_known_cnt > 0:
    n = len(ref_epochs)
    prev_i = [-1] * n
    last = -1
    for i in range(n):
        if ref_epochs[i] > 0:
            last = i
        prev_i[i] = last
    next_i = [-1] * n
    nxt = -1
    for i in range(n - 1, -1, -1):
        if ref_epochs[i] > 0:
            nxt = i
        next_i[i] = nxt
    for i in range(n):
        if ref_epochs[i] <= 0:
            p, q = prev_i[i], next_i[i]
            if p != -1 and q != -1:
                ref_epochs[i] = ref_epochs[p] - (ref_epochs[p] - ref_epochs[q]) * (i - p) / (q - p)
            elif q != -1:
                ref_epochs[i] = max(ref_epochs[q] + (q - i), now - i)
            elif p != -1:
                ref_epochs[i] = ref_epochs[p] - (i - p) * 60.0

scored = []
for feed, rows in by_feed.items():
    n = len(rows)
    fo = feed_order.get(feed, 9)
    known_cnt = sum(1 for r in rows if r[1] > 0)
    if known_cnt > 0:
        prev_i = [-1] * n
        last = -1
        for i in range(n):
            if rows[i][1] > 0:
                last = i
            prev_i[i] = last
        next_i = [-1] * n
        nxt = -1
        for i in range(n - 1, -1, -1):
            if rows[i][1] > 0:
                nxt = i
            next_i[i] = nxt
        for i, (vid, ep, title) in enumerate(rows):
            if ep > 0:
                se = ep
            elif prev_i[i] != -1 and next_i[i] != -1:
                p, q = prev_i[i], next_i[i]
                se = rows[p][1] - (rows[p][1] - rows[q][1]) * (i - p) / (q - p)
            elif next_i[i] != -1:
                q = next_i[i]
                se = max(rows[q][1] + (q - i), now - i)
            else:
                p = prev_i[i]
                se = rows[p][1] - (i - p) * 60.0
            scored.append((-se, i, fo, feed, vid, title))
    elif ref_known_cnt > 0:
        rn = len(ref_epochs)
        for i, (vid, _ep, title) in enumerate(rows):
            se = ref_epochs[i] if i < rn else (ref_epochs[-1] - (i - rn + 1) * 60.0)
            scored.append((-se, i, fo, feed, vid, title))
    else:
        for i, (vid, _ep, title) in enumerate(rows):
            scored.append((0.0, i, fo, feed, vid, title))

scored.sort(key=lambda x: (x[0], x[1], x[2]))
seen = set()
with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    for _nse, _i, _fo, feed, vid, title in scored:
        if len(vid) == 11:
            if vid in seen:
                continue
            seen.add(vid)
        f.write(f"{feed}\t{vid}\t{title}\n")
PY
    python3 -c "${pyScript}" "${inFile}" "${outFile}"
}

################################################################################
# Main Source Processing Loop
################################################################################
preload_db_state

whereClause="WHERE enabled = 1"
if [[ -n "${TARGET_SOURCE_ID}" ]]; then
    whereClause="WHERE source_id = $(sql_esc "${TARGET_SOURCE_ID}")"
fi

sourceRows=()
readarray -t sourceRows < <(db_query "SELECT
    source_id, name, source_type, target_id, source_url,
    COALESCE(max_videos, 0), reverse_playlist, allow_shorts, allow_live,
    COALESCE(NULLIF(regex_include, ''), 'none'), COALESCE(NULLIF(regex_exclude, ''), 'none'),
    video_resolution, COALESCE(audio_format, 'none')
FROM sources ${whereClause} ORDER BY source_id ASC;")

if [[ "${#sourceRows[@]}" -eq 0 || -z "${sourceRows[0]:-}" ]]; then
    printOutput "2" "No matching enabled sources found to index."
    exit 0
fi

printOutput "3" "${colorBlue}############### Indexing Media Sources (${#sourceRows[@]}) ###############${colorReset}"

for sRow in "${sourceRows[@]}"; do
    [[ -z "${sRow}" ]] && continue

    if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
        printOutput "2" "Maintenance mode activated -- Stopping indexing cleanly."
        ABORTED_FOR_MAINTENANCE=1
        break
    fi

    IFS=$'\t' read -r sId sName sType sTarget sUrl sMax sRev sShorts sLive sIncRegex sExcRegex sVidRes sAudioFmt <<<"${sRow}"
    [[ "${sIncRegex}" == "none" ]] && sIncRegex=""
    [[ "${sExcRegex}" == "none" ]] && sExcRegex=""
    [[ "${sIncRegex}" == *'\'* ]] && sIncRegex="$(unescape_db_text "${sIncRegex}")"
    [[ "${sExcRegex}" == *'\'* ]] && sExcRegex="$(unescape_db_text "${sExcRegex}")"

    if [[ -n "${sIncRegex}" ]]; then
        if ! rxErrMsg="$(validate_regex_pattern "${sIncRegex}" 2>&1)"; then
            printOutput "1" "Source #${sId} [${sName}] has invalid include regex [${sIncRegex}]: ${rxErrMsg} -- Skipping source."
            continue
        fi
    fi
    if [[ -n "${sExcRegex}" ]]; then
        if ! rxErrMsg="$(validate_regex_pattern "${sExcRegex}" 2>&1)"; then
            printOutput "1" "Source #${sId} [${sName}] has invalid exclude regex [${sExcRegex}]: ${rxErrMsg} -- Skipping source."
            continue
        fi
    fi

    assert_valid uint "${sId}" "sId" || continue
    assert_valid enum "${sType}" "sType" "channel" "playlist" "video" || continue
    assert_valid uint "${sMax}" "sMax" || continue

    startTime="$(($(date +%s%N)/1000000))"
    printOutput "3" "Indexing source #${sId}: [${sName}] (${sType}: ${sTarget})"

    # Preload existing media_sources links for this source in a single query
    unset SOURCE_LINKED
    declare -A SOURCE_LINKED=()
    while IFS= read -r linkedId; do
        [[ -n "${linkedId}" ]] && SOURCE_LINKED["_${linkedId}"]=1
    done < <(db_query "SELECT file_id FROM media_sources WHERE source_id = ${sId};")

    if [[ "${sType}" == "video" ]]; then
        index_single_video "${sTarget}" "${sId}" "active"
        db_query "INSERT INTO source_catalog (source_id, file_id, feed_type, position_index, title, is_present)
                  SELECT ${sId}, file_id, 'single', 1, title, 1 FROM media WHERE file_id = '$(sql_esc "${sTarget}")'
                  ON DUPLICATE KEY UPDATE position_index = 1, is_present = 1;"
        db_query "UPDATE sources SET last_indexed_at = NOW() WHERE source_id = ${sId};"
        continue
    fi

    flatItems=()

    # Deactivate stale catalog tabs when Shorts or Live are disabled on a channel source
    if [[ "${sType}" == "channel" ]]; then
        [[ "${sShorts}" -eq 0 ]] && db_query "UPDATE source_catalog SET is_present = 0 WHERE source_id = ${sId} AND feed_type = 'shorts' AND is_present = 1;"
        [[ "${sLive}" -eq 0 ]] && db_query "UPDATE source_catalog SET is_present = 0 WHERE source_id = ${sId} AND feed_type = 'streams' AND is_present = 1;"
    fi

    # If INDEX_USE_CACHE=1 is set, read directly from source_catalog instead of querying upstream
    if [[ "${INDEX_USE_CACHE:-0}" -eq 1 ]]; then
        printOutput "3" "Loading cached catalog from source_catalog for [${sName}]..."
        readarray -t flatItems < <(db_query "SELECT feed_type, file_id, title
                                             FROM source_catalog
                                             WHERE source_id = ${sId} AND is_present = 1
                                             ORDER BY position_index ASC;")
    else
        scrapeTargets=()
        flatOpts=(--flat-playlist --no-warnings)
        if [[ "${sType}" == "channel" ]]; then
            # Only initialize channels that do not exist yet; metadata refreshes run on new downloads / Maintenance
            ensure_channel_in_db "${sTarget}" "${sName}" || continue
            scrapeTargets+=("videos|https://www.youtube.com/channel/${sTarget}/videos")
            [[ "${sShorts}" -eq 1 ]] && scrapeTargets+=("shorts|https://www.youtube.com/channel/${sTarget}/shorts")
            [[ "${sLive}" -eq 1 ]] && scrapeTargets+=("streams|https://www.youtube.com/channel/${sTarget}/streams")
        elif [[ "${sType}" == "playlist" ]]; then
            sync_playlist_metadata "${sTarget}" "${sId}" || continue
            [[ "${sRev}" -eq 1 ]] && flatOpts+=(--playlist-reverse)
            scrapeTargets+=("playlist|https://www.youtube.com/playlist?list=${sTarget}")
        fi

        unset SUCCEEDED_FEEDS
        declare -A SUCCEEDED_FEEDS=()
        multiTabMerge=0
        mergeIn=""
        mergeOut=""
        if [[ "${sType}" == "channel" && "${#scrapeTargets[@]}" -gt 1 ]]; then
            multiTabMerge=1
            mergeIn="${tmpDir}/merge_in_${sId}.tsv"
            mergeOut="${tmpDir}/merge_out_${sId}.tsv"
            : > "${mergeIn}"
        fi

        for target in "${scrapeTargets[@]}"; do
            fType="${target%%|*}"
            u="${target#*|}"
            printOutput "4" "Running flat-playlist scrape on [${u}] (tab: ${fType})..."
            tabCount=0
            if (( multiTabMerge == 1 )); then
                while IFS=$'\t' read -r mId mTs mTitle; do
                    [[ -z "${mId}" ]] && continue
                    (( ++tabCount ))
                    mEp="${MEDIA_EPOCH[_${mId}]:-0}"
                    if [[ ! "${mEp}" =~ ^[0-9]+$ || "${mEp}" -eq 0 ]]; then
                        mEp="${mTs%%.*}"
                        [[ "${mEp}" =~ ^[0-9]+$ ]] || mEp=0
                    fi
                    printf '%s\t%s\t%s\t%s\n' "${fType}" "${mId}" "${mEp}" "${mTitle}" >> "${mergeIn}"
                done < <(yt-dlp "${COOKIE_OPTS[@]}" "${flatOpts[@]}" --extractor-args "youtubetab:approximate_date" --print "%(id)s"$'\t'"%(timestamp,release_timestamp|0)s"$'\t'"%(title)s" "${u}" 2>/dev/null || true)
            else
                while IFS= read -r line; do
                    if [[ -n "${line}" ]]; then
                        flatItems+=("${fType}"$'\t'"${line}")
                        (( ++tabCount ))
                    fi
                done < <(yt-dlp "${COOKIE_OPTS[@]}" "${flatOpts[@]}" --print "%(id)s"$'\t'"%(title)s" "${u}" 2>/dev/null || true)
            fi
            [[ "${tabCount}" -gt 0 ]] && SUCCEEDED_FEEDS["_${fType}"]=1
        done

        if (( multiTabMerge == 1 )); then
            if [[ -s "${mergeIn}" ]]; then
                if merge_channel_flat_items "${mergeIn}" "${mergeOut}" && [[ -s "${mergeOut}" ]]; then
                    readarray -t flatItems < "${mergeOut}"
                    (( ${#SUCCEEDED_FEEDS[@]} > 1 )) && printOutput "4" "Merged [${#SUCCEEDED_FEEDS[@]}] channel tabs chronologically ([${#flatItems[@]}] unique items)."
                else
                    while IFS=$'\t' read -r mFeed mId _mEp mTitle; do
                        [[ -n "${mId}" ]] && flatItems+=("${mFeed}"$'\t'"${mId}"$'\t'"${mTitle}")
                    done < "${mergeIn}"
                fi
            fi
            rm -f "${mergeIn}" "${mergeOut}"
        fi

        printOutput "3" "Pulled [${#flatItems[@]}] items from [${sName}] via flat-playlist."

        if [[ "${#flatItems[@]}" -eq 0 ]]; then
            printOutput "2" "Zero items returned for source [${sName}] -- Skipping."
            continue
        fi

        # Only reset is_present = 0 for feed_types that actually returned data
        for fKey in "${!SUCCEEDED_FEEDS[@]}"; do
            fName="${fKey#_}"
            db_query "UPDATE source_catalog SET is_present = 0 WHERE source_id = ${sId} AND feed_type = '$(sql_esc "${fName}")';"
        done

        catPos=0
        batchSql=""
        for item in "${flatItems[@]}"; do
            IFS=$'\t' read -r cFeed vId vTitle <<<"${item}"
            if ! is_valid_yt_id "${vId}" || [[ "${vTitle}" == "[Private video]" || "${vTitle}" == "[Deleted video]" ]]; then
                continue
            fi
            (( ++catPos ))
            batchSql+="(${sId}, '$(sql_esc "${vId}")', '${cFeed}', ${catPos}, '$(sql_esc "${vTitle}")', 1),"
            if (( catPos % 250 == 0 )); then
                batchSql="${batchSql%,}"
                db_query "INSERT INTO source_catalog (source_id, file_id, feed_type, position_index, title, is_present)
                          VALUES ${batchSql}
                          ON DUPLICATE KEY UPDATE feed_type = VALUES(feed_type), position_index = VALUES(position_index), title = VALUES(title), is_present = 1;"
                batchSql=""
            fi
        done
        if [[ -n "${batchSql}" ]]; then
            batchSql="${batchSql%,}"
            db_query "INSERT INTO source_catalog (source_id, file_id, feed_type, position_index, title, is_present)
                      VALUES ${batchSql}
                      ON DUPLICATE KEY UPDATE feed_type = VALUES(feed_type), position_index = VALUES(position_index), title = VALUES(title), is_present = 1;"
        fi
        printOutput "4" "Cached [${catPos}] valid items in source_catalog for source #${sId}."
    fi

    activeCount=0
    plPos=0
    toDeepIndex=()
    boundaryCandidates=()
    validIds=()
    validTitles=()
    unset CANDIDATE_FEED
    declare -A CANDIDATE_FEED=()

    for item in "${flatItems[@]}"; do
        IFS=$'\t' read -r cFeed vId vTitle <<<"${item}"

        if ! is_valid_yt_id "${vId}"; then
            continue
        fi

        if [[ "${vTitle}" == "[Private video]" || "${vTitle}" == "[Deleted video]" ]]; then
            continue
        fi

        if [[ "${sType}" == "playlist" ]]; then
            (( ++plPos ))
            PLAYLIST_POS_MAP["_${sTarget}_${vId}"]="${plPos}"
        fi

        CANDIDATE_FEED["_${vId}"]="${cFeed}"
        validIds+=("${vId}")
        validTitles+=("${vTitle}")
    done

    if [[ "${#validIds[@]}" -gt 0 ]]; then
        if [[ -z "${sIncRegex}" && -z "${sExcRegex}" ]]; then
            for vId in "${validIds[@]}"; do
                if [[ "${sMax}" -gt 0 && "${activeCount}" -ge "${sMax}" ]]; then
                    boundaryCandidates+=("${vId}")
                else
                    (( ++activeCount ))
                    toDeepIndex+=("${vId}")
                fi
            done
        else
            rxIn="${tmpDir}/idx_rx_in_${sId}.tsv"
            rxOut="${tmpDir}/idx_rx_out_${sId}.tsv"
            rxErr="${tmpDir}/idx_rx_err_${sId}.log"
            {
                for (( rI=0; rI<${#validIds[@]}; rI++ )); do
                    printf '%d\t%s\n' "${rI}" "${validTitles[rI]}"
                done
            } > "${rxIn}"

            unescFlag=0
            [[ "${INDEX_USE_CACHE:-0}" -eq 1 ]] && unescFlag=1
            rxRc=0
            eval_regex_catalog "${sIncRegex}" "${sExcRegex}" "${sMax}" "${unescFlag}" < "${rxIn}" > "${rxOut}" 2>"${rxErr}" || rxRc=$?
            if (( rxRc != 0 )) || [[ -s "${rxIn}" && ! -s "${rxOut}" ]]; then
                rxErrMsg="$(tr '\r\n' '  ' < "${rxErr}" 2>/dev/null | head -c 300 || true)"
                printOutput "1" "Source #${sId} [${sName}] regex evaluation failed (${rxErrMsg:-unknown error}) -- Skipping source."
                rm -f "${rxIn}" "${rxOut}" "${rxErr}"
                continue
            fi

            while IFS=$'\t' read -r rI rAction _rRank; do
                [[ -z "${rI}" ]] && continue
                vId="${validIds[rI]}"
                case "${rAction}" in
                    KEEP)
                        toDeepIndex+=("${vId}")
                        ;;
                    PRUNE)
                        boundaryCandidates+=("${vId}")
                        ;;
                    FILTER_INC)
                        printOutput "5" "Filtered out [${vId}] (${validTitles[rI]}) -- Did not match include regex [${sIncRegex}]"
                        ;;
                    FILTER_EXC)
                        printOutput "5" "Filtered out [${vId}] (${validTitles[rI]}) -- Matched exclude regex [${sExcRegex}]"
                        ;;
                esac
            done < "${rxOut}"
            rm -f "${rxIn}" "${rxOut}" "${rxErr}"
        fi
    fi

    OLDEST_KEPT_YEAR_BY_CHAN=()
    pendingMediaSources=()
    fastSkippedCount=0
    deepEvalCount=0
    unavailSkippedCount=0

    for ytId in "${toDeepIndex[@]}"; do
        if [[ -n "${MEDIA_VSTAT[_${ytId}]:-}" ]]; then
            curVStat="${MEDIA_VSTAT[_${ytId}]}"
            curAStat="${MEDIA_ASTAT[_${ytId}]}"
            curMType="${MEDIA_TYPE[_${ytId}]}"
            curYear="${MEDIA_YEAR[_${ytId}]}"
            curChan="${MEDIA_CHAN[_${ytId}]}"

            if [[ "${sType}" == "channel" && "${curYear}" -gt 0 && -n "${curChan}" ]]; then
                curOldest="${OLDEST_KEPT_YEAR_BY_CHAN[_${curChan}]:-9999}"
                if [[ "${curYear}" -lt "${curOldest}" ]]; then
                    OLDEST_KEPT_YEAR_BY_CHAN["_${curChan}"]="${curYear}"
                fi
            fi

            needsEval=0
            if [[ "${curVStat}" == "waiting" || "${curVStat}" == "processing" ]]; then
                needsEval=1
            elif [[ "${curVStat}" == "pruned" && "${sVidRes}" != "none" && "${sVidRes}" != "import" ]] && is_media_type_eligible "${curMType}" "${sShorts}" "${sLive}"; then
                needsEval=1
            elif [[ "${curVStat}" == "skipped" && -n "${MEDIA_VID_REQUEUEABLE[_${ytId}]:-}" && "${sVidRes}" != "none" && "${sVidRes}" != "import" ]] && is_media_type_eligible "${curMType}" "${sShorts}" "${sLive}"; then
                needsEval=1
            elif [[ "${sAudioFmt}" != "none" && "${curVStat}" != "ignore" ]] && is_media_type_eligible "${curMType}" "${sShorts}" "${sLive}"; then
                if [[ "${curAStat}" == "none" || ( "${curAStat}" == "skipped" && -n "${MEDIA_AUD_REQUEUEABLE[_${ytId}]:-}" ) ]]; then
                    needsEval=1
                fi
            fi

            if [[ "${needsEval}" -eq 0 ]]; then
                if [[ -z "${SOURCE_LINKED[_${ytId}]:-}" ]]; then
                    pendingMediaSources+=("${ytId}")
                    SOURCE_LINKED["_${ytId}"]=1
                fi
                (( ++fastSkippedCount ))
                continue
            fi
        elif [[ -z "${TARGET_SOURCE_ID}" && -n "${UNAVAIL_CACHE[_${ytId}]:-}" ]]; then
            (( ++unavailSkippedCount ))
            continue
        fi

        # Only check maintenance mode before performing an actual DB/yt-dlp evaluation
        if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
            printOutput "2" "Maintenance mode activated -- Pausing source #${sId} indexing cleanly."
            ABORTED_FOR_MAINTENANCE=1
            break
        fi

        (( ++deepEvalCount ))
        if index_single_video "${ytId}" "${sId}" "active"; then
            if [[ "${sType}" == "channel" && "${LAST_INDEXED_YEAR}" -gt 0 && -n "${LAST_INDEXED_CHAN}" ]]; then
                curOldest="${OLDEST_KEPT_YEAR_BY_CHAN[_${LAST_INDEXED_CHAN}]:-9999}"
                if [[ "${LAST_INDEXED_YEAR}" -lt "${curOldest}" ]]; then
                    OLDEST_KEPT_YEAR_BY_CHAN["_${LAST_INDEXED_CHAN}"]="${LAST_INDEXED_YEAR}"
                fi
            fi
        fi
    done

    if [[ "${#pendingMediaSources[@]}" -gt 0 ]]; then
        flush_media_sources_batch "${sId}" "${pendingMediaSources[@]}"
        pendingMediaSources=()
    fi

    printOutput "3" "Phase A: [${#toDeepIndex[@]}] active items (${fastSkippedCount} cached, ${deepEvalCount} evaluated/new$( (( unavailSkippedCount > 0 )) && printf ', %d unavailable cooldown' "${unavailSkippedCount}" ))."

    if [[ "${ABORTED_FOR_MAINTENANCE}" -eq 1 ]]; then
        break
    fi

    if [[ "${sType}" == "playlist" ]]; then
        preSourcePlHash="$(db_query "SELECT CONCAT(COUNT(1), ':', COALESCE(SUM(CRC32(CONCAT_WS(':', file_id, playlist_index))), 0), ':', COALESCE(BIT_XOR(CRC32(CONCAT_WS(':', file_id, playlist_index))), 0))
                                     FROM playlist_items
                                     WHERE playlist_id = '$(sql_esc "${sTarget}")' AND is_present = 1;")"
        db_query "UPDATE playlist_items SET is_present = 0 WHERE playlist_id = '$(sql_esc "${sTarget}")';"
        if [[ "${#toDeepIndex[@]}" -gt 0 ]]; then
            flush_playlist_items_batch "${sTarget}" "${toDeepIndex[@]}"
        fi
        postSourcePlHash="$(db_query "SELECT CONCAT(COUNT(1), ':', COALESCE(SUM(CRC32(CONCAT_WS(':', file_id, playlist_index))), 0), ':', COALESCE(BIT_XOR(CRC32(CONCAT_WS(':', file_id, playlist_index))), 0))
                                      FROM playlist_items
                                      WHERE playlist_id = '$(sql_esc "${sTarget}")' AND is_present = 1;")"
        if [[ "${preSourcePlHash}" != "${postSourcePlHash}" ]]; then
            printOutput "3" "Playlist [${sName}] (${sTarget}) items changed -- Flagging for Plex sync."
            db_query "UPDATE playlists SET needs_plex_sync = 1 WHERE playlist_id = '$(sql_esc "${sTarget}")';"
        fi
    fi

    # Phase B: Stop-at-Prior-Year Boundary Walk (Strictly for Channel sources, per feed tab)
    if [[ "${sType}" == "channel" && "${sMax}" -gt 0 && "${#boundaryCandidates[@]}" -gt 0 ]]; then
        unset BOUNDARY_SEEN_FEEDS BOUNDARY_DONE_FEEDS
        declare -A BOUNDARY_SEEN_FEEDS=()
        declare -A BOUNDARY_DONE_FEEDS=()
        for bId in "${boundaryCandidates[@]}"; do
            BOUNDARY_SEEN_FEEDS["_${CANDIDATE_FEED[_${bId}]:-videos}"]=1
        done

        printOutput "3" "Phase B: Walking channel boundary items past max_videos (${sMax}) until prior year across [${#BOUNDARY_SEEN_FEEDS[@]}] feed tab(s)..."
        for bId in "${boundaryCandidates[@]}"; do
            bFeed="${CANDIDATE_FEED[_${bId}]:-videos}"
            [[ -n "${BOUNDARY_DONE_FEEDS[_${bFeed}]:-}" ]] && continue

            if [[ -n "${MEDIA_VSTAT[_${bId}]:-}" ]]; then
                bYear="${MEDIA_YEAR[_${bId}]}"
                bChan="${MEDIA_CHAN[_${bId}]}"
                if [[ -z "${SOURCE_LINKED[_${bId}]:-}" ]]; then
                    pendingMediaSources+=("${bId}")
                    SOURCE_LINKED["_${bId}"]=1
                fi
                if [[ "${bYear}" -gt 0 && -n "${bChan}" ]]; then
                    targetOldest="${OLDEST_KEPT_YEAR_BY_CHAN[_${bChan}]:-0}"
                    if [[ "${targetOldest}" -gt 0 && "${bYear}" -lt "${targetOldest}" ]]; then
                        BOUNDARY_DONE_FEEDS["_${bFeed}"]=1
                        printOutput "3" "Stop-at-Prior-Year boundary reached for tab [${bFeed}] (${bYear} < ${targetOldest})."
                        (( ${#BOUNDARY_DONE_FEEDS[@]} >= ${#BOUNDARY_SEEN_FEEDS[@]} )) && break
                    fi
                fi
                continue
            elif [[ -z "${TARGET_SOURCE_ID}" && -n "${UNAVAIL_CACHE[_${bId}]:-}" ]]; then
                continue
            fi

            if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
                printOutput "2" "Maintenance mode activated -- Pausing boundary walk cleanly."
                ABORTED_FOR_MAINTENANCE=1
                break
            fi

            if index_single_video "${bId}" "${sId}" "boundary_pruned"; then
                if [[ "${LAST_INDEXED_YEAR}" -gt 0 && -n "${LAST_INDEXED_CHAN}" ]]; then
                    targetOldest="${OLDEST_KEPT_YEAR_BY_CHAN[_${LAST_INDEXED_CHAN}]:-0}"
                    if [[ "${targetOldest}" -gt 0 && "${LAST_INDEXED_YEAR}" -lt "${targetOldest}" ]]; then
                        BOUNDARY_DONE_FEEDS["_${bFeed}"]=1
                        printOutput "3" "Stop-at-Prior-Year boundary reached for tab [${bFeed}] (${LAST_INDEXED_YEAR} < ${targetOldest})."
                        (( ${#BOUNDARY_DONE_FEEDS[@]} >= ${#BOUNDARY_SEEN_FEEDS[@]} )) && break
                    fi
                fi
            fi
        done

        if [[ "${#pendingMediaSources[@]}" -gt 0 ]]; then
            flush_media_sources_batch "${sId}" "${pendingMediaSources[@]}"
            pendingMediaSources=()
        fi
    fi

    if [[ "${ABORTED_FOR_MAINTENANCE}" -eq 1 ]]; then
        break
    fi

    db_query "UPDATE sources SET last_indexed_at = NOW() WHERE source_id = ${sId};"
    printOutput "3" "Finished indexing source [${sName}] in $(timeDiff "${startTime}")."
done

save_unavail_cache

if [[ "${#TOUCHED_CHANNELS[@]}" -gt 0 ]]; then
    printOutput "3" "Recalculating season episode indexes for [${#TOUCHED_CHANNELS[@]}] newly updated channel-year(s)..."
    for key in "${!TOUCHED_CHANNELS[@]}"; do
        rawKey="${key#_}"
        cId="${rawKey%_*}"
        uYear="${rawKey##*_}"
        recalculate_season_indexes "${cId}" "${uYear}"
    done
else
    printOutput "4" "No new videos inserted -- Skipping season episode index recalculation."
fi

# Re-evaluate any previously 'waiting', 'processing', or 'sb_wait' items
if [[ "${ABORTED_FOR_MAINTENANCE}" -eq 0 ]]; then
    waitRows=()
    readarray -t waitRows < <(db_query "SELECT m.file_id, m.video_status, m.audio_status, m.upload_epoch FROM media m WHERE (m.video_status IN ('waiting', 'processing', 'sb_wait') OR m.audio_status = 'sb_wait') AND EXISTS (SELECT 1 FROM media_sources ms JOIN sources s ON ms.source_id = s.source_id WHERE ms.file_id = m.file_id AND s.enabled = 1);")
    for wRow in "${waitRows[@]}"; do
        [[ -z "${wRow}" ]] && continue
        if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
            printOutput "2" "Maintenance mode activated -- Skipping remaining waiting-item rechecks."
            break
        fi
        IFS=$'\t' read -r wId wVStat wAStat wEpoch <<<"${wRow}"
        if [[ "${wVStat}" == "waiting" || "${wVStat}" == "processing" ]]; then
            if [[ -z "${EVALUATED_WAITING_THIS_RUN[_${wId}]:-}" ]]; then
                bash "${SCRIPT_DIR}/scripts/updater.bash" "${wId}" || true
            else
                printOutput "5" "Skipping duplicate waiting/processing recheck for [${wId}] (already evaluated in Phase A)."
            fi
        fi
        if [[ "${wVStat}" == "sb_wait" || "${wAStat}" == "sb_wait" ]]; then
            if ! wRulesLine="$(get_effective_rules "${wId}")"; then
                continue
            fi
            IFS=$'\t' read -r wRes _ _ _ _ wSbVid wSbVidReq wSbVidFlags wAudFmt wSbAud wSbAudReq wSbAudFlags _ <<<"${wRulesLine}"
            is_valid_uint "${wEpoch}" || wEpoch=0
            nowEp="$(date +%s)"
            wSbCacheKey=""
            wSbCacheRc=""

            if [[ "${wVStat}" == "sb_wait" ]]; then
                wNewV=""
                wVReason=""
                if [[ "${wRes}" == "none" ]]; then
                    wNewV="skipped"
                    wVReason="video resolution set to none"
                elif [[ "${wSbVid}" == "disable" || "${wSbVidReq}" -ne 1 ]]; then
                    wNewV="queued"
                    wVReason="SponsorBlock no longer required"
                elif (( nowEp - wEpoch > 1209600 )); then
                    wNewV="queued"
                    wVReason="14-day wait window elapsed"
                else
                    wVSbRc=0
                    check_sponsorblock_segments "${wId}" "${wSbVidFlags}" "${wSbVid}" || wVSbRc=$?
                    wSbCacheKey="${wSbVid}:${wSbVidFlags}"
                    wSbCacheRc="${wVSbRc}"
                    if (( wVSbRc == 0 )); then
                        wNewV="queued"
                        wVReason="segments found"
                    elif (( wVSbRc == 2 )); then
                        db_query "UPDATE media SET video_error = 'SponsorBlock API unavailable (retrying)' WHERE file_id = '$(sql_esc "${wId}")';"
                    else
                        db_query "UPDATE media SET video_error = 'Waiting for SponsorBlock segments' WHERE file_id = '$(sql_esc "${wId}")';"
                    fi
                fi
                if [[ "${wNewV}" == "queued" ]]; then
                    log_media_history "${wId}" "video_status" "sb_wait" "queued"
                    db_query "UPDATE media SET video_status = 'queued', video_error = NULL WHERE file_id = '$(sql_esc "${wId}")';"
                    printOutput "3" "Promoted video [${wId}] from sb_wait -> queued (${wVReason})."
                elif [[ "${wNewV}" == "skipped" ]]; then
                    log_media_history "${wId}" "video_status" "sb_wait" "skipped"
                    db_query "UPDATE media SET video_status = 'skipped', video_error = 'Video resolution set to none' WHERE file_id = '$(sql_esc "${wId}")';"
                    printOutput "3" "Updated video [${wId}] from sb_wait -> skipped (${wVReason})."
                fi
            fi

            if [[ "${wAStat}" == "sb_wait" ]]; then
                wNewA=""
                wAReason=""
                if [[ "${wAudFmt}" == "none" ]]; then
                    wNewA="none"
                    wAReason="audio extraction disabled"
                elif [[ "${wSbAud}" != "remove" || "${wSbAudReq}" -ne 1 ]]; then
                    wNewA="queued"
                    wAReason="SponsorBlock no longer required"
                elif (( nowEp - wEpoch > 1209600 )); then
                    wNewA="queued"
                    wAReason="14-day wait window elapsed"
                else
                    if [[ "${wSbCacheKey}" == "remove:${wSbAudFlags}" && -n "${wSbCacheRc}" ]]; then
                        wASbRc="${wSbCacheRc}"
                    else
                        wASbRc=0
                        check_sponsorblock_segments "${wId}" "${wSbAudFlags}" "remove" || wASbRc=$?
                    fi
                    if (( wASbRc == 0 )); then
                        wNewA="queued"
                        wAReason="segments found"
                    elif (( wASbRc == 2 )); then
                        db_query "UPDATE media SET audio_error = 'SponsorBlock API unavailable (retrying)' WHERE file_id = '$(sql_esc "${wId}")';"
                    else
                        db_query "UPDATE media SET audio_error = 'Waiting for SponsorBlock segments' WHERE file_id = '$(sql_esc "${wId}")';"
                    fi
                fi
                if [[ "${wNewA}" == "queued" || "${wNewA}" == "none" ]]; then
                    db_query "UPDATE media SET audio_status = '${wNewA}', audio_error = NULL WHERE file_id = '$(sql_esc "${wId}")';"
                    printOutput "3" "Updated audio [${wId}] from sb_wait -> ${wNewA} (${wAReason})."
                fi
            fi
        fi
    done
fi

printOutput "3" "Indexing run complete."