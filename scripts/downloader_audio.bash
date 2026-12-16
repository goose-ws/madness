#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/downloader_audio.bash
# Downloads or extracts queued audio into Plexamp / Plex Music album structure,
# records audio format in MariaDB, generates 1:1 square cover.jpg & artist.jpg,
# writes clean Opus/MP3 tags (including ALBUMARTIST/DATE), splits multi-track
# albums using description timestamps, and refreshes channel metadata once per
# channel with new downloads.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env
declare -A UPDATED_CHANNELS_THIS_RUN=()

if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
    printOutput "2" "Maintenance mode is active -- Pausing audio downloads."
    exit 0
fi

TARGET_FILE_ID="${1:-}"
if [[ -n "${TARGET_FILE_ID}" ]]; then
    assert_valid yt_id "${TARGET_FILE_ID}" "TARGET_FILE_ID" || exit 1
fi

load_cookie_opts 0

################################################################################
# Track Name Sanitizer (Ported from cleanTrackName in monolith)
################################################################################
function clean_track_name {
    local name="${1:-}"
    [[ -z "${name}" ]] && return 1

    # Trim any URLs
    name="${name%%http*}"
    # Trim leading spaces/periods
    while [[ "${name:0:1}" =~ ^( |\.)$ ]]; do
        name="${name# }"
        name="${name#\.}"
    done
    # Remove leading track identifiers like "01. " or "1) "
    if [[ "${name}" =~ ^[0-9]+\.?\ ?\)\ ?.*$ ]]; then
        name="${name#*\)}"
        name="${name# }"
    fi
    # Trim trailing spaces, periods, colons, hyphens
    while [[ "${name}" =~ [[:space:]\.:-]$ ]]; do
        name="${name%[[:space:]\.:-]}"
    done
    # Filesystem-safe replacements
    name="$(makeSafe "${name}")"
    # Trim leading hyphens/en-dashes
    name="${name#–}"
    name="${name#-}"
    name="${name# }"
    printf "%s" "${name}"
}

# build_audio_tag_args is shared via lib/common.bash

################################################################################
# Artist Image Generator (artist.jpg)
################################################################################
function make_artist_image {
    local chanId="${1}"
    assert_valid channel_id "${chanId}" "chanId" || return 1

    local chanInfo
    chanInfo="$(db_query "SELECT dir_path, COALESCE(NULLIF(image_url, ''), 'none')
                          FROM channels WHERE channel_id = '$(sql_esc "${chanId}")' LIMIT 1;")"
    assert_valid nonempty "${chanInfo}" "chanInfo" || return 1

    local cPath cImg
    IFS=$'\t' read -r cPath cImg <<<"${chanInfo}"
    local artistDir="${AUDIO_DIR}/${cPath}"
    mkdir -p "${artistDir}"

    if [[ ! -f "${artistDir}/artist.jpg" ]]; then
        local siblingShow="${VIDEO_DIR}/${cPath}/show.jpg"
        if [[ -f "${siblingShow}" ]] && is_valid_image_file "${siblingShow}"; then
            cp "${siblingShow}" "${artistDir}/artist.jpg"
        elif [[ "${cImg}" != "none" ]] && is_valid_url "${cImg}"; then
            printOutput "4" "Downloading artist poster for channel [${chanId}]..."
            if callCurlDownload "${cImg}" "${tmpDir}/artist_${chanId}.jpg" && is_valid_image_file "${tmpDir}/artist_${chanId}.jpg"; then
                mv "${tmpDir}/artist_${chanId}.jpg" "${artistDir}/artist.jpg"
            else
                printOutput "2" "Artist image for [${chanId}] failed image validation."
                rm -f "${tmpDir}/artist_${chanId}.jpg"
            fi
        fi
    fi
}

################################################################################
# Parse HH:MM:SS or MM:SS timestamp into total seconds safely (Base-10 forced)
################################################################################
function parse_timestamp_to_seconds {
    local ts="${1}"
    local h=0 m=0 s=0
    if [[ "${ts}" =~ ^([0-9]{1,3}):([0-5]?[0-9]):([0-5][0-9])$ ]]; then
        h="$(( 10#${BASH_REMATCH[1]} ))"
        m="$(( 10#${BASH_REMATCH[2]} ))"
        s="$(( 10#${BASH_REMATCH[3]} ))"
    elif [[ "${ts}" =~ ^([0-5]?[0-9]):([0-5][0-9])$ ]]; then
        m="$(( 10#${BASH_REMATCH[1]} ))"
        s="$(( 10#${BASH_REMATCH[2]} ))"
    else
        return 1
    fi
    printf "%d" "$(( h * 3600 + m * 60 + s ))"
}

################################################################################
# Main Audio Queue Processing
################################################################################
whereClause="WHERE m.audio_status IN ('queued', 'sb_wait') AND EXISTS (SELECT 1 FROM media_sources ms JOIN sources s ON ms.source_id = s.source_id WHERE ms.file_id = m.file_id AND s.enabled = 1)"
if [[ -n "${TARGET_FILE_ID}" ]]; then
    whereClause="WHERE m.file_id = '$(sql_esc "${TARGET_FILE_ID}")'"
fi

queue=()
readarray -t queue < <(db_query "SELECT m.file_id, m.title, m.title_safe, m.channel_id,
                                        m.upload_epoch, m.upload_year, m.year_index, m.video_status,
                                        COALESCE(NULLIF(m.thumbnail_url, ''), 'none'),
                                        c.dir_path, c.name, c.name_safe
                                 FROM media m
                                 JOIN channels c ON m.channel_id = c.channel_id
                                 ${whereClause}
                                 ORDER BY m.upload_epoch ASC;")

if [[ "${#queue[@]}" -eq 0 || -z "${queue[0]:-}" ]]; then
    printOutput "3" "No audio items in download queue."
    exit 0
fi

printOutput "3" "${colorBlue}########## Processing Queued Audio Downloads (${#queue[@]}) ##########${colorReset}"

n=1
total="${#queue[@]}"
for item in "${queue[@]}"; do
    [[ -z "${item}" ]] && continue

    if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
        printOutput "2" "Maintenance mode activated -- Stopping audio download queue cleanly."
        break
    fi

    IFS=$'\t' read -r ytId vidTitle vidTitleSafe chanId vidEpoch vidYear vidIndex vidStatus thumbUrl cPath cName cNameSafe <<<"${item}"

    printOutput "3" "Processing audio [${n}/${total}] file ID [${ytId}]: ${vidTitle}"
    (( n++ ))

    # Sanity-check retrieved fields
    assert_valid yt_id "${ytId}" "ytId" || continue
    assert_valid nonempty "${vidTitle}" "vidTitle" || continue
    assert_valid nonempty "${vidTitleSafe}" "vidTitleSafe" || continue
    assert_valid channel_id "${chanId}" "chanId" || continue
    assert_valid uint "${vidEpoch}" "vidEpoch" || continue
    assert_valid year "${vidYear}" "vidYear" || continue
    assert_valid uint "${vidIndex}" "vidIndex" || continue
    assert_valid nonempty "${cPath}" "cPath" || continue
    assert_valid nonempty "${cName}" "cName" || continue
    assert_valid nonempty "${cNameSafe}" "cNameSafe" || continue

    rm -rf "${tmpDir:?}/"*

    # Get effective rules (trailing '_' discards appended video_audio_langs & subtitle_auto_fallback columns)
    if ! rulesLine="$(get_effective_rules "${ytId}")"; then
        printOutput "2" "No enabled source linked for [${ytId}] -- Skipping (keeping audio_status unchanged)."
        continue
    fi
    IFS=$'\t' read -r effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags _ <<<"${rulesLine}"

    if ! is_valid_enum "${effAudioFmt}" "opus" "mp3"; then
        printOutput "2" "No valid audio_format (${effAudioFmt}) configured on enabled source(s) for [${ytId}] -- Resetting audio_status to 'none'."
        db_query "UPDATE media SET audio_status = 'none', audio_error = NULL, audio_format = NULL WHERE file_id = '$(sql_esc "${ytId}")';"
        continue
    fi

    # Check SponsorBlock requirement before proceeding (only when required and <= 14 days old)
    if [[ "${effSbAud}" == "remove" && "${effSbAudReq}" -eq 1 ]]; then
        nowEp="$(date +%s)"
        if (( nowEp - vidEpoch <= 1209600 )); then
            sbRc=0
            check_sponsorblock_segments "${ytId}" "${effSbAudFlags}" "remove" || sbRc=$?
            if (( sbRc == 1 )); then
                printOutput "2" "SponsorBlock audio segments [${effSbAudFlags}] required but not found for [${ytId}] -- Setting audio_status to 'sb_wait'."
                db_query "UPDATE media SET audio_status = 'sb_wait', audio_error = 'Waiting for SponsorBlock segments' WHERE file_id = '$(sql_esc "${ytId}")';"
                continue
            elif (( sbRc != 0 )); then
                printOutput "2" "SponsorBlock API unavailable while checking [${ytId}] -- Keeping audio in 'sb_wait'."
                db_query "UPDATE media SET audio_status = 'sb_wait', audio_error = 'SponsorBlock API unavailable (retrying)' WHERE file_id = '$(sql_esc "${ytId}")';"
                continue
            fi
        fi
    fi

    # Determine Album Folder Name & Tag (Disambiguate if multiple same-title videos in same year)
    sameTitleIds=()
    readarray -t sameTitleIds < <(db_query "SELECT file_id FROM media
                                            WHERE channel_id = '$(sql_esc "${chanId}")'
                                              AND title_safe = '$(sql_esc "${vidTitleSafe}")'
                                              AND upload_year = ${vidYear}
                                            ORDER BY upload_epoch ASC, file_id ASC;")
    albumVersion=1
    if [[ "${#sameTitleIds[@]}" -gt 1 ]]; then
        vIdx=1
        for stId in "${sameTitleIds[@]}"; do
            if [[ "${stId}" == "${ytId}" ]]; then
                albumVersion="${vIdx}"
                break
            fi
            (( vIdx++ ))
        done
    fi

    if [[ "${albumVersion}" -eq 1 ]]; then
        albumFolder="${vidTitleSafe} (${vidYear}) [${ytId}]"
        albumTag="${vidTitle}"
    else
        albumFolder="${vidTitleSafe}, Version ${albumVersion} (${vidYear}) [${ytId}]"
        albumTag="${vidTitle}, Version ${albumVersion}"
    fi

    make_artist_image "${chanId}"
    albumDir="${AUDIO_DIR}/${cPath}/${albumFolder}"
    mkdir -p "${albumDir}"

    # Determine if we can rip audio directly from an already-downloaded local video file (.mkv, .mp4, .webm)
    localBase="${VIDEO_DIR}/${cPath}/Season ${vidYear}/${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe} [${ytId}]"
    localVid=""
    for tagPrefix in "" "_"; do
        candBase="${VIDEO_DIR}/${cPath}/Season ${vidYear}/${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe} [${tagPrefix}${ytId}]"
        for vExt in mkv mp4 webm; do
            if [[ -f "${candBase}.${vExt}" ]]; then
                localVid="${candBase}.${vExt}"
                break 2
            fi
        done
    done

    canRipFromLocal=0
    if [[ "${vidStatus}" == "downloaded" && -n "${localVid}" ]] && is_valid_media_file "${localVid}"; then
        # Only rip locally if uncut audio matches uncut/marked video, or both remove the exact same SB categories
        if [[ "${effSbAud}" == "disable" && "${effSbVid}" != "remove" ]]; then
            canRipFromLocal=1
        elif [[ "${effSbAud}" == "remove" && "${effSbVid}" == "remove" ]]; then
            if [[ "${effSbVidFlags}" == "${effSbAudFlags}" ]] || [[ "$(expand_sponsorblock_categories "${effSbVidFlags}" "remove" | jq -c 'sort')" == "$(expand_sponsorblock_categories "${effSbAudFlags}" "remove" | jq -c 'sort')" ]]; then
                canRipFromLocal=1
            fi
        fi
    fi

    rawAudioFile="${tmpDir}/${ytId}.${effAudioFmt}"

    if [[ "${canRipFromLocal}" -eq 1 ]]; then
        localCodec="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "${localVid}" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
        localCodec="${localCodec,,}"
        printOutput "3" "Extracting [${effAudioFmt}] audio directly from local video file for [${ytId}] (source codec: ${localCodec:-unknown})..."
        startTime="$(($(date +%s%N)/1000000))"

        if [[ "${localCodec}" == "${effAudioFmt}" ]]; then
            ffmpeg -nostdin -hide_banner -loglevel error -y -i "${localVid}" -map 0:a:0 -vn -c:a copy "${rawAudioFile}" 2>&1 || true
        fi

        if ! is_valid_media_file "${rawAudioFile}"; then
            rm -f "${rawAudioFile}"
            if [[ "${effAudioFmt}" == "opus" ]]; then
                ffmpeg -nostdin -hide_banner -loglevel error -y -i "${localVid}" -map 0:a:0 -vn -c:a libopus -b:a 160k "${rawAudioFile}" 2>&1 || true
            else
                ffmpeg -nostdin -hide_banner -loglevel error -y -i "${localVid}" -map 0:a:0 -vn -c:a libmp3lame -q:a 0 "${rawAudioFile}" 2>&1 || true
            fi
        fi

        endTime="$(($(date +%s%N)/1000000))"
        printOutput "4" "Local audio extraction finished in $(timeDiff "${startTime}" "${endTime}")."
    else
        printOutput "3" "Downloading [${effAudioFmt}] audio via yt-dlp for [${ytId}]..."
        dlpAudioOpts=(-f "bestaudio[format_id!*=drc]/bestaudio" -x --audio-format "${effAudioFmt}" --sleep-requests 1.25 --no-progress)
        if [[ "${effSbAud}" == "remove" ]]; then
            dlpAudioOpts+=(--sponsorblock-remove "${effSbAudFlags}")
        fi

        startTime="$(($(date +%s%N)/1000000))"
        dlpOutput=""
        for attempt in 1 2 3; do
            dlpExit=0
            dlpOutput="$(yt-dlp "${COOKIE_OPTS[@]}" "${dlpAudioOpts[@]}" -o "${tmpDir}/${ytId}.%(ext)s" "https://www.youtube.com/watch?v=${ytId}" 2>&1)" || dlpExit=$?
            if [[ "${dlpExit}" -eq 0 ]] && is_valid_media_file "${rawAudioFile}"; then
                break
            elif grep -q "HTTP Error 403: Forbidden" <<<"${dlpOutput}"; then
                printOutput "2" "IP throttling detected (403 Forbidden). Sleeping 120s before retry..."
                sleep 120
            else
                break
            fi
        done
        endTime="$(($(date +%s%N)/1000000))"

        if ! assert_valid media_file "${rawAudioFile}" "rawAudioFile"; then
            printOutput "1" "Audio download failed for [${ytId}]."
            failErr="$(sql_esc "${dlpOutput}")"
            db_query "UPDATE media SET audio_status = 'failed', audio_error = '${failErr}' WHERE file_id = '$(sql_esc "${ytId}")';"
            continue
        fi
        printOutput "3" "Downloaded audio [${ytId}] in $(timeDiff "${startTime}" "${endTime}")."
    fi

    if ! assert_valid media_file "${rawAudioFile}" "rawAudioFile"; then
        printOutput "1" "Failed to produce valid raw audio file for [${ytId}]."
        db_query "UPDATE media SET audio_status = 'failed', audio_error = 'Audio extraction/validation failed' WHERE file_id = '$(sql_esc "${ytId}")';"
        continue
    fi

    # Generate 1:1 square center-cropped cover.jpg for the album
    localThumb="${localVid:+${localVid%.*}.jpg}"
    [[ -z "${localThumb}" ]] && localThumb="${localBase}.jpg"
    srcThumb="${tmpDir}/${ytId}_thumb.jpg"
    if [[ -f "${localThumb}" ]] && is_valid_image_file "${localThumb}"; then
        cp "${localThumb}" "${srcThumb}"
    elif [[ "${thumbUrl}" != "none" ]] && is_valid_url "${thumbUrl}"; then
        callCurlDownload "${thumbUrl}" "${srcThumb}" || true
    fi

    if [[ -f "${srcThumb}" ]] && is_valid_image_file "${srcThumb}"; then
        cropDim="$(identify -format '%[fx:min(w,h)]x%[fx:min(w,h)]' "${srcThumb}" 2>/dev/null || echo "")"
        if [[ -n "${cropDim}" ]]; then
            convert "${srcThumb}" -gravity center -crop "${cropDim}+0+0" +repage "${albumDir}/cover.jpg" 2>/dev/null || cp "${srcThumb}" "${albumDir}/cover.jpg"
        else
            cp "${srcThumb}" "${albumDir}/cover.jpg"
        fi
    fi

    # Fetch & unescape description (MariaDB -B escapes newlines as literal \n)
    vidDesc="$(db_query "SELECT COALESCE(description, '') FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
    [[ -n "${vidDesc}" && "${vidDesc}" == *'\'* ]] && vidDesc="$(unescape_db_text "${vidDesc}")"

    trackStartTimes=()
    trackTitles=()
    while IFS= read -r line; do
        if [[ "${line}" =~ ^(([0-9]{1,3}:)?[0-5]?[0-9]:[0-5][0-9])[[:space:]]+(.+)$ ]]; then
            rawTs="${BASH_REMATCH[1]}"
            rawTitle="${BASH_REMATCH[3]}"
            rawTitle="${rawTitle#-}"
            rawTitle="${rawTitle#–}"
            rawTitle="${rawTitle# }"

            if sec="$(parse_timestamp_to_seconds "${rawTs}")"; then
                if [[ "${#trackStartTimes[@]}" -eq 0 ]]; then
                    trackStartTimes+=(0)
                else
                    trackStartTimes+=("${sec}")
                fi
                trackTitles+=("${rawTitle}")
            fi
        fi
    done <<<"${vidDesc}"

    # Split into multiple tracks if 2+ valid ascending timestamps were found
    splitSuccess=1
    if [[ "${#trackStartTimes[@]}" -ge 2 ]]; then
        printOutput "3" "Detected [${#trackStartTimes[@]}] track timestamps in description for [${ytId}] -- Splitting album..."
        totalTracks="${#trackStartTimes[@]}"
        for (( tIdx=0 ; tIdx<totalTracks ; tIdx++ )); do
            trackNum="$(printf "%02d" "$(( tIdx + 1 ))")"
            tStart="${trackStartTimes[tIdx]}"
            tTitleRaw="${trackTitles[tIdx]}"
            tTitleClean="$(clean_track_name "${tTitleRaw}")"
            [[ -z "${tTitleClean}" ]] && tTitleClean="Track ${trackNum}"

            outTrackPath="${albumDir}/${trackNum} - ${tTitleClean}.${effAudioFmt}"
            build_audio_tag_args "${effAudioFmt}" "${tTitleClean}" "${trackNum}" "$(printf '%02d' "${totalTracks}")" "${cName}" "${albumTag}" "${vidYear}"

            ffArgs=(-nostdin -hide_banner -loglevel error -y -i "${rawAudioFile}" -map 0:a:0 -ss "${tStart}")

            if [[ "$(( tIdx + 1 ))" -lt "${totalTracks}" ]]; then
                tEnd="${trackStartTimes[$(( tIdx + 1 ))]}"
                if [[ "${tEnd}" -le "${tStart}" ]]; then
                    printOutput "2" "Invalid track timestamp order (${tStart} >= ${tEnd}) on track ${trackNum} -- Skipping track."
                    continue
                fi
                ffArgs+=(-to "${tEnd}")
            fi

            ffArgs+=("${AUDIO_TAG_ARGS[@]}" -c:a copy "${outTrackPath}")
            ffmpeg "${ffArgs[@]}" 2>&1 || true

            if ! assert_valid media_file "${outTrackPath}" "outTrackPath"; then
                printOutput "1" "Failed to generate valid split track [${outTrackPath}]"
                splitSuccess=0
            else
                printOutput "4" "Created track [${trackNum}/${totalTracks}]: ${tTitleClean}.${effAudioFmt}"
            fi
        done
    else
        # Single track album
        outTrackPath="${albumDir}/01 - ${vidTitleSafe}.${effAudioFmt}"
        build_audio_tag_args "${effAudioFmt}" "${vidTitle}" "01" "01" "${cName}" "${albumTag}" "${vidYear}"

        if ! ffmpeg -nostdin -hide_banner -loglevel error -y -i "${rawAudioFile}" \
            -map 0:a:0 "${AUDIO_TAG_ARGS[@]}" -c:a copy "${outTrackPath}" 2>&1; then
            printOutput "2" "FFmpeg tagging failed for [${ytId}] -- Falling back to raw audio file."
            mv "${rawAudioFile}" "${outTrackPath}"
        fi

        if ! assert_valid media_file "${outTrackPath}" "outTrackPath"; then
            splitSuccess=0
        fi
    fi

    if [[ "${splitSuccess}" -eq 1 ]]; then
        printOutput "3" "Successfully imported audio album: ${albumFolder} (${effAudioFmt})"
        db_query "UPDATE media
                  SET audio_status = 'downloaded',
                      audio_error = NULL,
                      audio_format = '$(sql_esc "${effAudioFmt}")'
                  WHERE file_id = '$(sql_esc "${ytId}")';"
        db_query "UPDATE playlists p
                  JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                  SET p.needs_plex_sync = 1
                  WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
        notifSummary="${cName}"$'\n'"${albumTag} (${vidYear}) [${effAudioFmt}]"$'\n'"https://www.youtube.com/watch?v=${ytId}"
        notifImg=""
        [[ -f "${albumDir}/cover.jpg" ]] && notifImg="${albumDir}/cover.jpg"
        notify_download "audio" "New Audio Album Downloaded" "${notifSummary}" "${notifImg}"

        UPDATED_CHANNELS_THIS_RUN["_${chanId}"]=1
    else
        printOutput "1" "Audio track generation failed for [${ytId}]"
        db_query "UPDATE media SET audio_status = 'failed', audio_error = 'Track splitting or ffmpeg validation failed' WHERE file_id = '$(sql_esc "${ytId}")';"
    fi

    # Only throttle if we actually hit yt-dlp instead of ripping from local disk
    if [[ "${canRipFromLocal}" -eq 0 && "${n}" -le "${total}" ]]; then
        throttleDlp
    fi
done

if [[ "${#UPDATED_CHANNELS_THIS_RUN[@]}" -gt 0 ]]; then
    printOutput "3" "Refreshing channel metadata & artwork for [${#UPDATED_CHANNELS_THIS_RUN[@]}] channel(s) with new audio downloads..."
    for chanKey in "${!UPDATED_CHANNELS_THIS_RUN[@]}"; do
        if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
            printOutput "2" "Maintenance mode activated -- Skipping remaining channel metadata refreshes."
            break
        fi
        chanId="${chanKey#_}"
        bash "${SCRIPT_DIR}/scripts/updater.bash" "${chanId}" || true
    done
fi

printOutput "3" "Audio download worker complete."