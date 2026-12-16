#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/pruner.bash
# Evaluates retention limits (max_videos) and Python regex filters across sources.
# Optional $1: specific source_id to prune (all other sources still protect).
# SAFETY INVARIANTS:
#   1. A video is ONLY eligible for pruning if it belongs to an enabled video
#      source that explicitly configures max_videos > 0 or regex filters,
#      fails that source's rules, and is not protected by any other source
#      (active or disabled).
#   2. Disabled sources, unlimited sources (max_videos = NULL/0 and no regex),
#      and sources with invalid regexes protect 100% of their linked media.
#   3. Audio files (/media/audio) are NEVER pruned by video retention rules.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

TARGET_SOURCE_ID="${1:-}"
if [[ -n "${TARGET_SOURCE_ID}" ]]; then
    assert_valid uint "${TARGET_SOURCE_ID}" "TARGET_SOURCE_ID" || exit 1
fi

printOutput "3" "${colorBlue}############### Running Retention & Pruner Check${TARGET_SOURCE_ID:+ (source #${TARGET_SOURCE_ID})} ###############${colorReset}"

VIDEO_DIR_WRITABLE=0
if [[ -d "${VIDEO_DIR}" && -w "${VIDEO_DIR}" ]]; then
    VIDEO_DIR_WRITABLE=1
else
    printOutput "2" "Video directory [${VIDEO_DIR}] is read-only or missing -- Downloaded files will be skipped; only queued items will be unqueued."
fi

# Quick check: Do any enabled video sources have max_videos > 0 or regex filters configured?
prunableWhere="enabled = 1 AND video_resolution != 'none' AND ((max_videos IS NOT NULL AND max_videos > 0) OR (regex_include IS NOT NULL AND regex_include != '') OR (regex_exclude IS NOT NULL AND regex_exclude != ''))"
if [[ -n "${TARGET_SOURCE_ID}" ]]; then
    prunableSourceCount="$(db_query "SELECT COUNT(*) FROM sources WHERE source_id = ${TARGET_SOURCE_ID} AND ${prunableWhere};")"
    if [[ "${prunableSourceCount:-0}" -eq 0 ]]; then
        printOutput "3" "Source #${TARGET_SOURCE_ID} is missing, disabled, audio-only, or has no max_videos/regex pruning rules. Skipping pruner (0 files touched)."
        exit 0
    fi
else
    prunableSourceCount="$(db_query "SELECT COUNT(*) FROM sources WHERE ${prunableWhere};")"
    if [[ "${prunableSourceCount:-0}" -eq 0 ]]; then
        printOutput "3" "No enabled video sources have max_videos or regex pruning rules configured. Skipping pruner (0 files touched)."
        exit 0
    fi
fi

declare -A PROTECTED_VIDEOS=()
declare -A EXPLICITLY_EXPIRED_VIDEOS=()
invalidRegexCount=0

function protect_all_source_media {
    local srcId="${1}"
    local srcType="${2}"
    local srcTarget="${3}"
    local -a allLinked=()
    local fId
    readarray -t allLinked < <(db_query "SELECT file_id FROM media_sources WHERE source_id = ${srcId}
                                         UNION
                                         SELECT file_id FROM media WHERE '${srcType}' = 'channel' AND channel_id = '$(sql_esc "${srcTarget}")';")
    for fId in "${allLinked[@]}"; do
        [[ -n "${fId}" ]] && PROTECTED_VIDEOS["_${fId}"]=1
    done
}

# Evaluate ALL sources (including enabled=0 so paused sources still protect their media!)
srcRows=()
readarray -t srcRows < <(db_query "SELECT source_id, name, source_type, target_id, enabled,
                                          allow_shorts, allow_live,
                                          COALESCE(max_videos, 0),
                                          COALESCE(NULLIF(regex_include,''), 'none'),
                                          COALESCE(NULLIF(regex_exclude,''), 'none'),
                                          video_resolution
                                   FROM sources
                                   ORDER BY source_id ASC;")

for sRow in "${srcRows[@]}"; do
    [[ -z "${sRow}" ]] && continue
    IFS=$'\t' read -r sId sName sType sTarget sEnabled sShorts sLive sMax sInc sExc sVidRes <<<"${sRow}"
    [[ "${sInc}" == "none" ]] && sInc=""
    [[ "${sExc}" == "none" ]] && sExc=""
    [[ "${sInc}" == *'\'* ]] && sInc="$(unescape_db_text "${sInc}")"
    [[ "${sExc}" == *'\'* ]] && sExc="$(unescape_db_text "${sExc}")"

    # Audio-only sources don't govern video retention
    [[ "${sVidRes}" == "none" ]] && continue

    # Disabled sources and sources with no max_videos/regex rules protect ALL linked media unconditionally
    if [[ "${sEnabled}" -eq 0 ]]; then
        protect_all_source_media "${sId}" "${sType}" "${sTarget}"
        printOutput "4" "Source #${sId} [${sName}] is disabled -- Protecting all linked media (no expiry)."
        continue
    fi
    if (( sMax == 0 )) && [[ -z "${sInc}" && -z "${sExc}" ]]; then
        protect_all_source_media "${sId}" "${sType}" "${sTarget}"
        continue
    fi

    # Validate regexes before evaluating; a broken regex must protect rather than expire
    rxErrMsg=""
    if [[ -n "${sInc}" ]] && ! rxErrMsg="$(validate_regex_pattern "${sInc}" 2>&1)"; then
        printOutput "1" "Source #${sId} [${sName}] has invalid include regex [${sInc}]: ${rxErrMsg} -- Skipping pruning and protecting all its media."
        protect_all_source_media "${sId}" "${sType}" "${sTarget}"
        (( ++invalidRegexCount ))
        continue
    fi
    if [[ -n "${sExc}" ]] && ! rxErrMsg="$(validate_regex_pattern "${sExc}" 2>&1)"; then
        printOutput "1" "Source #${sId} [${sName}] has invalid exclude regex [${sExc}]: ${rxErrMsg} -- Skipping pruning and protecting all its media."
        protect_all_source_media "${sId}" "${sType}" "${sTarget}"
        (( ++invalidRegexCount ))
        continue
    fi

    # Otherwise, this enabled source has explicit retention (sMax > 0) or regex rules
    catItems=()
    readarray -t catItems < <(db_query "SELECT file_id, title FROM source_catalog
                                        WHERE source_id = ${sId} AND is_present = 1
                                          AND (
                                            feed_type NOT IN ('shorts', 'streams')
                                            OR (feed_type = 'shorts' AND ${sShorts} = 1)
                                            OR (feed_type = 'streams' AND ${sLive} = 1)
                                          )
                                        ORDER BY position_index ASC;")

    if [[ "${#catItems[@]}" -eq 0 || -z "${catItems[0]:-}" ]]; then
        catItems=()
        if [[ "${sType}" == "playlist" ]]; then
            readarray -t catItems < <(db_query "SELECT m.file_id, m.title
                                                FROM playlist_items pi
                                                JOIN media m ON pi.file_id = m.file_id
                                                WHERE pi.playlist_id = '$(sql_esc "${sTarget}")' AND pi.is_present = 1
                                                ORDER BY pi.playlist_index ASC;")
        elif [[ "${sType}" == "channel" ]]; then
            readarray -t catItems < <(db_query "SELECT m.file_id, m.title
                                                FROM media m
                                                WHERE m.channel_id = '$(sql_esc "${sTarget}")'
                                                  AND (
                                                    m.media_type NOT IN ('short','short_private','short_age_gated','waslive')
                                                    OR (m.media_type IN ('short','short_private','short_age_gated') AND ${sShorts} = 1)
                                                    OR (m.media_type = 'waslive' AND ${sLive} = 1)
                                                  )
                                                ORDER BY m.upload_epoch DESC;")
        else
            readarray -t catItems < <(db_query "SELECT m.file_id, m.title
                                                FROM media_sources ms
                                                JOIN media m ON ms.file_id = m.file_id
                                                WHERE ms.source_id = ${sId}
                                                ORDER BY m.upload_epoch DESC;")
        fi
    fi

    if [[ "${#catItems[@]}" -eq 0 || -z "${catItems[0]:-}" ]]; then
        printOutput "3" "Source #${sId} [${sName}] (max_videos: ${sMax}): Protected [0] | Expired [0]."
        continue
    fi

    rxIn="${tmpDir}/prune_rx_in_${sId}.tsv"
    rxOut="${tmpDir}/prune_rx_out_${sId}.tsv"
    rxErr="${tmpDir}/prune_rx_err_${sId}.log"
    {
        for item in "${catItems[@]}"; do
            [[ -n "${item}" ]] && printf '%s\n' "${item}"
        done
    } > "${rxIn}"

    rxRc=0
    eval_regex_catalog "${sInc}" "${sExc}" "${sMax}" 1 < "${rxIn}" > "${rxOut}" 2>"${rxErr}" || rxRc=$?
    if (( rxRc != 0 )) || [[ -s "${rxIn}" && ! -s "${rxOut}" ]]; then
        rxErrMsg="$(tr '\r\n' '  ' < "${rxErr}" 2>/dev/null | head -c 300 || true)"
        printOutput "1" "Source #${sId} [${sName}] regex evaluation failed (${rxErrMsg:-unknown error}) -- Skipping pruning and protecting all its media."
        protect_all_source_media "${sId}" "${sType}" "${sTarget}"
        (( ++invalidRegexCount ))
        rm -f "${rxIn}" "${rxOut}" "${rxErr}"
        continue
    fi

    canExpireForSource=1
    if [[ -n "${TARGET_SOURCE_ID}" && "${sId}" != "${TARGET_SOURCE_ID}" ]]; then
        canExpireForSource=0
    fi

    keptForSource=0
    expiredForSource=0
    while IFS=$'\t' read -r cId rAction _rRank; do
        [[ -z "${cId}" ]] && continue
        if [[ "${rAction}" == "KEEP" ]]; then
            PROTECTED_VIDEOS["_${cId}"]=1
            (( ++keptForSource ))
        else
            if (( canExpireForSource == 1 )); then
                EXPLICITLY_EXPIRED_VIDEOS["_${cId}"]=1
            fi
            (( ++expiredForSource ))
        fi
    done < "${rxOut}"
    rm -f "${rxIn}" "${rxOut}" "${rxErr}"

    printOutput "3" "Source #${sId} [${sName}] (max_videos: ${sMax}): Protected [${keptForSource}] | Expired [${expiredForSource}]$( (( canExpireForSource == 0 )) && printf ' (protect-only; target=%s)' "${TARGET_SOURCE_ID}" )."
done

prunedCount=0
unqueuedCount=0
skippedCount=0
failedCount=0

# Only inspect videos that were EXPLICITLY marked expired by a targeted enabled source AND are not protected by any other source
for expKey in "${!EXPLICITLY_EXPIRED_VIDEOS[@]}"; do
    ytId="${expKey#_}"
    if [[ -n "${PROTECTED_VIDEOS[_${ytId}]:-}" ]]; then
        continue
    fi

    mRow="$(db_query "SELECT m.file_id, m.channel_id, m.title_safe, m.upload_year, m.year_index,
                             m.video_status, c.dir_path, c.name_safe
                      FROM media m
                      JOIN channels c ON m.channel_id = c.channel_id
                      WHERE m.file_id = '$(sql_esc "${ytId}")'
                        AND m.video_status IN ('downloaded', 'queued')
                      LIMIT 1;")"
    [[ -z "${mRow}" ]] && continue
    IFS=$'\t' read -r ytId chanId vidTitleSafe vidYear vidIndex vStat cPath cNameSafe <<<"${mRow}"

    if [[ "${vStat}" == "queued" ]]; then
        printOutput "3" "Unqueuing video [${ytId}] (${vidTitleSafe}) -- Exceeds source retention/filter rules."
        log_media_history "${ytId}" "video_status" "queued" "pruned"
        db_query "UPDATE media SET video_status = 'pruned', video_error = 'Pruned before download by retention/filter rules' WHERE file_id = '$(sql_esc "${ytId}")';"
        (( ++unqueuedCount ))
        continue
    fi

    seasonDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
    if (( VIDEO_DIR_WRITABLE == 0 )); then
        printOutput "2" "[SKIP] Cannot prune downloaded video [${ytId}] (${VIDEO_DIR} is read-only or missing)."
        (( ++skippedCount ))
        continue
    fi
    if [[ ! -d "${seasonDir}" ]]; then
        printOutput "2" "[SKIP] Season directory missing for [${ytId}] (${seasonDir}) -- Run verifier to reconcile before pruning."
        (( ++skippedCount ))
        continue
    fi
    if [[ ! -w "${seasonDir}" ]]; then
        printOutput "2" "[SKIP] Season directory is not writable for [${ytId}] (${seasonDir})."
        (( ++skippedCount ))
        continue
    fi

    printOutput "3" "Pruning expired video from disk: ${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe} [${ytId}]"

    rmFailed=0
    removedFiles=0
    while IFS= read -r fMatch; do
        [[ -z "${fMatch}" ]] && continue
        if rm -f "${fMatch}" 2>/dev/null && [[ ! -e "${fMatch}" && ! -L "${fMatch}" ]]; then
            (( ++removedFiles ))
        else
            printOutput "1" "Failed to remove [${fMatch}] -- Leaving [${ytId}] marked 'downloaded'."
            rmFailed=1
        fi
    done < <(find "${seasonDir}" -maxdepth 1 -type f -name "*\[*${ytId}\]*" 2>/dev/null || true)

    if (( rmFailed == 1 )); then
        (( ++failedCount ))
        continue
    fi
    if (( removedFiles == 0 )); then
        printOutput "2" "No files matching [${ytId}] found inside [${seasonDir}] -- Marking DB row 'pruned'."
    fi

    if [[ -d "${seasonDir}" ]] && [[ -z "$(ls -A "${seasonDir}" 2>/dev/null)" ]]; then
        rmdir "${seasonDir}" 2>/dev/null || true
    fi

    log_media_history "${ytId}" "video_status" "downloaded" "pruned"
    db_query "UPDATE media
              SET video_status = 'pruned',
                  video_error = 'Pruned from disk by retention/filter rules',
                  video_rating_key = NULL,
                  video_resolution = NULL,
                  video_dimensions = NULL,
                  video_ext = NULL
              WHERE file_id = '$(sql_esc "${ytId}")';"

    db_query "UPDATE playlists p
              JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
              SET p.needs_plex_sync = 1
              WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"

    (( ++prunedCount ))
done

summary="Pruner complete: Removed [${prunedCount}] videos from disk | Unqueued [${unqueuedCount}] videos"
(( skippedCount > 0 )) && summary+=" | Skipped [${skippedCount}]"
(( failedCount > 0 )) && summary+=" | Failed [${failedCount}]"
(( invalidRegexCount > 0 )) && summary+=" | Invalid-regex sources protected [${invalidRegexCount}]"
printOutput "3" "${summary}."

(( failedCount > 0 )) && exit 1
exit 0
