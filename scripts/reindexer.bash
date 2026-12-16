#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/reindexer.bash
# Handles on-disk file renaming when episode numbers (year_index) shift due to
# newly discovered/unprivated older videos, or when a video title changes.
# Uses a two-pass staging rename to guarantee zero file overwrite collisions.
# Snapshots live Plex watch status (viewCount/viewOffset) into MariaDB and
# clears the vacated Plex episode slot BEFORE moving files so watch statuses
# shuffle cleanly with their [FILE_ID] on the next plex_sync run.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

# Find all downloaded videos where previous_year_index is set
shiftedRows=()
readarray -t shiftedRows < <(db_query "SELECT m.file_id, m.channel_id, m.title_safe, m.upload_year,
                                              m.previous_year_index, m.year_index,
                                              COALESCE(m.video_rating_key, 0),
                                              COALESCE(NULLIF(m.cached_watch_status, ''), 'unwatched'),
                                              c.dir_path, c.name_safe, COALESCE(c.video_rating_key, 0)
                                       FROM media m
                                       JOIN channels c ON m.channel_id = c.channel_id
                                       WHERE m.previous_year_index IS NOT NULL
                                         AND m.video_status = 'downloaded'
                                       ORDER BY m.upload_year ASC, m.year_index ASC;")

if [[ "${#shiftedRows[@]}" -eq 0 || -z "${shiftedRows[0]:-}" ]]; then
    db_query "UPDATE media SET previous_year_index = NULL WHERE previous_year_index IS NOT NULL AND video_status != 'downloaded';"
    printOutput "4" "No downloaded video files require re-indexing."
    exit 0
fi

printOutput "3" "${colorBlue}########## Re-indexing Shifted Video Files (${#shiftedRows[@]}) ##########${colorReset}"

if [[ ! -d "${VIDEO_DIR}" || ! -w "${VIDEO_DIR}" ]]; then
    printOutput "2" "Video directory [${VIDEO_DIR}] is read-only or missing -- Deferring re-index (keeping previous_year_index flags)."
    exit 0
fi
failedCount=0

# Connect to Plex (if configured) to snapshot live watch status before episode slots shift
PLEX_SCHEME="$(get_setting "plex_scheme" "https")"
PLEX_HOST="$(get_setting "plex_host" "plex")"
PLEX_PORT="$(get_setting "plex_port" "32400")"
PLEX_TOKEN="$(get_setting "plex_token" "")"
PLEX_BASE_URL="${PLEX_SCHEME}://${PLEX_HOST}:${PLEX_PORT}"
PLEX_ONLINE=0

function reindex_plex_get {
    local endpoint="${1}"
    local sep="?"
    [[ "${endpoint}" == *"?"* ]] && sep="&"
    curl -skL -m 15 -H "Accept: application/json" \
        "${PLEX_BASE_URL}${endpoint}${sep}X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null
}

declare -A FETCHED_SHOWS=()
declare -A PLEX_EP_RK_BY_YTID=()
declare -A PLEX_EP_YTID_BY_RK=()
declare -A PLEX_EP_VC_BY_RK=()
declare -A PLEX_EP_VO_BY_RK=()
declare -A PLEX_CLEAR_QUEUE=()

if [[ -n "${PLEX_TOKEN}" && "${PLEX_TOKEN}" != "NULL" ]]; then
    idJson="$(reindex_plex_get "/identity" || true)"
    if [[ -n "${idJson}" ]] && jq -e '.MediaContainer.machineIdentifier' <<<"${idJson}" >/dev/null 2>&1; then
        PLEX_ONLINE=1
        for row in "${shiftedRows[@]}"; do
            [[ -z "${row}" ]] && continue
            IFS=$'\t' read -r _ _ _ _ _ _ _ _ _ _ showRk <<<"${row}"
            if is_valid_uint "${showRk}" && [[ "${showRk}" -gt 0 && -z "${FETCHED_SHOWS[_${showRk}]:-}" ]]; then
                FETCHED_SHOWS["_${showRk}"]=1
                leavesJson="$(reindex_plex_get "/library/metadata/${showRk}/allLeaves" || true)"
                [[ -z "${leavesJson}" ]] && continue
                while IFS=$'\t' read -r epRk filePath vCount vOffset; do
                    [[ -z "${epRk}" ]] && continue
                    PLEX_EP_VC_BY_RK["_${epRk}"]="${vCount:-0}"
                    PLEX_EP_VO_BY_RK["_${epRk}"]="${vOffset:-0}"
                    if [[ "${filePath}" != "-" && "${filePath}" =~ \[_?([A-Za-z0-9_-]{11})\]\.([A-Za-z0-9]{2,4})$ ]]; then
                        matchedExt="${BASH_REMATCH[2],,}"
                        if [[ "${matchedExt}" == "mp4" || "${matchedExt}" == "mkv" || "${matchedExt}" == "webm" ]]; then
                            matchedYt="${BASH_REMATCH[1]}"
                            PLEX_EP_RK_BY_YTID["_${matchedYt}"]="${epRk}"
                            PLEX_EP_YTID_BY_RK["_${epRk}"]="${matchedYt}"
                        fi
                    fi
                done < <(jq -r '.MediaContainer.Metadata[]? | [
                    (.ratingKey | tostring),
                    ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                    (.viewCount // 0 | tostring),
                    (.viewOffset // 0 | tostring)
                ] | join("\t")' <<<"${leavesJson}" 2>/dev/null || true)
            fi
        done
    else
        printOutput "2" "Plex unreachable at [${PLEX_BASE_URL}] -- Skipping live watch-status snapshot before reindex."
    fi
fi

# Pass 1: Snapshot watch status & move all affected files to collision-proof temporary names
declare -A STAGED_EXT=()
for row in "${shiftedRows[@]}"; do
    [[ -z "${row}" ]] && continue
    IFS=$'\t' read -r ytId chanId vidTitleSafe vidYear oldIdx newIdx curEpRk curWatch cPath cNameSafe showRk <<<"${row}"

    assert_valid yt_id "${ytId}" "ytId" || continue
    assert_valid year "${vidYear}" "vidYear" || continue
    assert_valid episode_index "${oldIdx}" "oldIdx" || continue
    assert_valid episode_index "${newIdx}" "newIdx" || continue

    seasonDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
    oldBase="${cNameSafe} - S${vidYear}E$(printf '%03d' "${oldIdx}") - ${vidTitleSafe} [${ytId}]"
    tmpBase=".reindex_tmp_${ytId}"

    if [[ ! -d "${seasonDir}" || ! -w "${seasonDir}" ]]; then
        printOutput "2" "Season directory [${seasonDir}] is missing or not writable for [${ytId}] -- Skipping."
        (( ++failedCount ))
        continue
    fi

    # Locate the current video file (.mp4, .mkv, or .webm), including legacy [_ytId] tags
    srcVid=""
    for tagPrefix in "" "_"; do
        candBase="${cNameSafe} - S${vidYear}E$(printf '%03d' "${oldIdx}") - ${vidTitleSafe} [${tagPrefix}${ytId}]"
        for tryExt in mp4 mkv webm; do
            if [[ -f "${seasonDir}/${candBase}.${tryExt}" ]]; then
                srcVid="${seasonDir}/${candBase}.${tryExt}"
                break 2
            fi
        done
    done
    if [[ -z "${srcVid}" ]]; then
        srcVid="$(find "${seasonDir}" -maxdepth 1 -type f \( \
            -iname "*\[${ytId}\].mp4" -o -iname "*\[${ytId}\].mkv" -o -iname "*\[${ytId}\].webm" \
            -o -iname "*\[_${ytId}\].mp4" -o -iname "*\[_${ytId}\].mkv" -o -iname "*\[_${ytId}\].webm" \
        \) 2>/dev/null | sort | head -n 1 || true)"
    fi

    if [[ -z "${srcVid}" || ! -f "${srcVid}" ]]; then
        printOutput "1" "Cannot find downloaded file on disk for shifted video [${ytId}] (expected: ${oldBase}.{mp4,mkv,webm})"
        (( ++failedCount ))
        continue
    fi

    # Snapshot Plex watch status & clear vacated Plex slot only after confirming DB write succeeds
    if [[ "${PLEX_ONLINE}" -eq 1 ]]; then
        epRk="${PLEX_EP_RK_BY_YTID[_${ytId}]:-0}"
        if [[ "${epRk}" -eq 0 && "${curEpRk}" -gt 0 && -n "${PLEX_EP_VC_BY_RK[_${curEpRk}]:-}" ]]; then
            ownerYt="${PLEX_EP_YTID_BY_RK[_${curEpRk}]:-}"
            if [[ -z "${ownerYt}" || "${ownerYt}" == "${ytId}" ]]; then
                epRk="${curEpRk}"
            fi
        fi

        if is_valid_uint "${epRk}" && [[ "${epRk}" -gt 0 ]]; then
            vCount="${PLEX_EP_VC_BY_RK[_${epRk}]:-0}"
            vOffset="${PLEX_EP_VO_BY_RK[_${epRk}]:-0}"
            is_valid_uint "${vCount}" || vCount=0
            is_valid_uint "${vOffset}" || vOffset=0

            # Avoid overwriting a pending mark_watched='watched' on an episode never synced to Plex yet
            if [[ "${curEpRk}" -gt 0 || "${vCount}" -gt 0 || "${vOffset}" -gt 0 ]]; then
                snapWatch="unwatched"
                if [[ "${vCount}" -gt 0 ]]; then
                    snapWatch="watched"
                elif [[ "${vOffset}" -gt 0 ]]; then
                    snapWatch="offset:${vOffset}"
                fi

                if db_query "UPDATE media SET cached_watch_status = '${snapWatch}' WHERE file_id = '$(sql_esc "${ytId}")';"; then
                    if [[ "${snapWatch}" != "${curWatch}" ]]; then
                        printOutput "3" "Snapshotted Plex watch status for [${ytId}] (rk=${epRk}): ${curWatch} -> ${snapWatch}"
                    fi
                    if [[ "${vCount}" -gt 0 || "${vOffset}" -gt 0 ]]; then
                        PLEX_CLEAR_QUEUE["_${ytId}"]="${epRk}:${vCount}:${vOffset}"
                    fi
                fi
            fi
        fi
    fi

    ext="${srcVid##*.}"
    extLower="${ext,,}"
    stageVid="${seasonDir}/${tmpBase}.${extLower}"
    if [[ -e "${stageVid}" ]]; then
        printOutput "1" "Staging path already exists for [${ytId}] (${stageVid}) -- Skipping to avoid overwrite."
        (( ++failedCount ))
        continue
    fi
    printOutput "4" "Staging [${ytId}] (S${vidYear}E$(printf '%03d' "${oldIdx}") -> S${vidYear}E$(printf '%03d' "${newIdx}")) [${extLower}]..."
    if ! mv "${srcVid}" "${stageVid}"; then
        printOutput "1" "Failed to stage video [${srcVid}] -> [${stageVid}] -- Leaving Plex watch state untouched."
        (( ++failedCount ))
        continue
    fi

    # Stage all associated sidecar files (.jpg, .srt, .vtt, .ass, .nfo, etc.)
    srcVidStem="${srcVid%.*}"
    while IFS= read -r sideFile; do
        [[ -z "${sideFile}" || ! -f "${sideFile}" ]] && continue
        sideBase="${sideFile##*/}"
        [[ "${sideBase}" == .reindex_tmp_* ]] && continue
        if [[ "${sideFile}" == "${srcVidStem}."* ]]; then
            sideSuffix="${sideFile#${srcVidStem}}"
        else
            sideSuffix="${sideBase##*\[*${ytId}\]}"
        fi
        [[ -z "${sideSuffix}" || "${sideSuffix}" == ".${extLower}" ]] && continue
        [[ "${sideSuffix,,}" == ".mp4" || "${sideSuffix,,}" == ".mkv" || "${sideSuffix,,}" == ".webm" ]] && continue
        [[ -e "${seasonDir}/${tmpBase}${sideSuffix}" ]] && continue
        if ! mv "${sideFile}" "${seasonDir}/${tmpBase}${sideSuffix}"; then
            printOutput "2" "Failed to stage sidecar [${sideBase}] for [${ytId}]."
        fi
    done < <(find "${seasonDir}" -maxdepth 1 -type f \( -name "*\[${ytId}\]*" -o -name "*\[_${ytId}\]*" \) 2>/dev/null | sort || true)

    STAGED_EXT["_${ytId}"]="${extLower}"
done

# Pass 2: Move staged files to their final S[Year]E[NewIndex] filenames
reindexedCount=0
for row in "${shiftedRows[@]}"; do
    [[ -z "${row}" ]] && continue
    IFS=$'\t' read -r ytId chanId vidTitleSafe vidYear oldIdx newIdx curEpRk curWatch cPath cNameSafe showRk <<<"${row}"

    ext="${STAGED_EXT[_${ytId}]:-}"
    [[ -z "${ext}" ]] && continue

    seasonDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
    tmpBase=".reindex_tmp_${ytId}"
    newBase="${cNameSafe} - S${vidYear}E$(printf '%03d' "${newIdx}") - ${vidTitleSafe} [${ytId}]"

    finalVid="${seasonDir}/${newBase}.${ext}"
    if [[ -e "${finalVid}" ]]; then
        printOutput "1" "Destination [${finalVid}] already exists -- Leaving staged file [${tmpBase}.${ext}] in place."
        (( ++failedCount ))
        continue
    fi
    if ! mv "${seasonDir}/${tmpBase}.${ext}" "${finalVid}"; then
        printOutput "1" "Failed to move staged file [${tmpBase}.${ext}] -> [${finalVid}]."
        (( ++failedCount ))
        continue
    fi

    while IFS= read -r tmpSide; do
        [[ -z "${tmpSide}" || ! -f "${tmpSide}" ]] && continue
        sidePart="${tmpSide#${seasonDir}/${tmpBase}}"
        [[ -z "${sidePart}" ]] && continue
        if [[ -e "${seasonDir}/${newBase}${sidePart}" ]]; then
            printOutput "2" "Sidecar destination [${newBase}${sidePart}] already exists -- Skipping."
            continue
        fi
        if ! mv "${tmpSide}" "${seasonDir}/${newBase}${sidePart}"; then
            printOutput "2" "Failed to restore sidecar [${tmpSide##*/}] for [${ytId}]."
        fi
    done < <(find "${seasonDir}" -maxdepth 1 -type f -name "${tmpBase}.*" 2>/dev/null | sort || true)

    if assert_valid media_file "${finalVid}" "reindexedVid"; then
        printOutput "3" "Renamed [${ytId}]: S${vidYear}E$(printf '%03d' "${oldIdx}") -> ${newBase}.${ext}"
        db_query "UPDATE media SET previous_year_index = NULL, video_rating_key = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
        db_query "UPDATE playlists p
                  JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                  SET p.needs_plex_sync = 1
                  WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
        if [[ -n "${PLEX_CLEAR_QUEUE[_${ytId}]:-}" ]]; then
            IFS=':' read -r cEpRk cVc cVo <<<"${PLEX_CLEAR_QUEUE[_${ytId}]}"
            if [[ "${cVo:-0}" -gt 0 && "${cVc:-0}" -eq 0 ]]; then
                reindex_plex_get "/:/progress?identifier=com.plexapp.plugins.library&key=${cEpRk}&time=0&state=stopped" >/dev/null || true
            fi
            reindex_plex_get "/:/unscrobble?identifier=com.plexapp.plugins.library&key=${cEpRk}" >/dev/null || true
            printOutput "4" "Cleared vacated Plex slot watch state (rk=${cEpRk}) after shifting [${ytId}]."
        fi
        (( ++reindexedCount ))
    else
        printOutput "1" "Failed to verify re-indexed file at [${finalVid}]"
        (( ++failedCount ))
    fi
done

# Only clear previous_year_index on non-downloaded rows; failed/deferred downloaded renames stay flagged
db_query "UPDATE media SET previous_year_index = NULL WHERE previous_year_index IS NOT NULL AND video_status != 'downloaded';"
printOutput "3" "Re-indexer complete: Successfully shifted [${reindexedCount}] files on disk$( (( failedCount > 0 )) && printf ' | Failed/skipped [%d]' "${failedCount}" )."
(( failedCount > 0 )) && exit 1
exit 0
