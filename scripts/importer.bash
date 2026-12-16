#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/importer.bash
# Recursively scans a supplied directory ($1) for *[_?FILE_ID].(mp4|mkv|webm|
# opus|mp3) files (case-insensitive), indexes metadata via yt-dlp if not in
# MariaDB, tags audio, crops cover.jpg to 1:1, probes specs, moves files into
# /media/video or /media/audio, flags playlists, and refreshes channel artwork.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

IMPORT_DIR="${1:-}"
if [[ -z "${IMPORT_DIR}" || ! -d "${IMPORT_DIR}" ]]; then
    printOutput "1" "Usage: importer.bash </path/to/import_directory>"
    exit 1
fi

load_cookie_opts 0

printOutput "3" "${colorBlue}############### Scanning Import Directory [${IMPORT_DIR}] ###############${colorReset}"

files=()
readarray -t files < <(find "${IMPORT_DIR}" -type f -regextype egrep \
    -iregex '^.*\[_?[A-Za-z0-9_-]{11}\]\.(mp4|mkv|webm|opus|mp3)$' 2>/dev/null | sort || true)

if [[ "${#files[@]}" -eq 0 || -z "${files[0]:-}" ]]; then
    printOutput "2" "No matching *[FILE_ID].(mp4|mkv|webm|opus|mp3) files found in [${IMPORT_DIR}]."
    exit 0
fi

printOutput "3" "Found [${#files[@]}] candidate media files to import."

declare -A TOUCHED_SEASONS=()
declare -A CHANNELS_TO_UPDATE=()
importedVid=0
importedAud=0
failedImport=0

for fPath in "${files[@]}"; do
    [[ -z "${fPath}" ]] && continue
    base="${fPath##*/}"
    extLower="${base##*.}"
    extLower="${extLower,,}"
    ytId="$(extract_yt_id_from_tag "${base}" || true)"

    if ! assert_valid yt_id "${ytId}" "import_ytId"; then
        continue
    fi

    isVideo=0
    if [[ "${extLower}" == "mp4" || "${extLower}" == "mkv" || "${extLower}" == "webm" ]]; then
        isVideo=1
        if ! probe_video_metadata "${fPath}"; then
            printOutput "1" "Skipping corrupt/unreadable video file: ${fPath}"
            continue
        fi
    else
        if ! assert_valid media_file "${fPath}" "import_fPath"; then
            printOutput "1" "Skipping corrupt audio file: ${fPath}"
            continue
        fi
    fi

    chanId=""
    uploadYear=""
    exists="$(db_query "SELECT COUNT(1) FROM media WHERE file_id = '$(sql_esc "${ytId}")';")"
    if [[ "${exists:-0}" -eq 0 ]]; then
        printOutput "3" "Fetching metadata via yt-dlp for imported file [${ytId}]..."
        vidJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings --skip-download --dump-json "https://www.youtube.com/watch?v=${ytId}" 2>/dev/null || true)"
        if [[ -z "${vidJson}" ]]; then
            printOutput "1" "Unable to fetch upstream metadata for [${ytId}] -- Skipping import of [${fPath}]."
            continue
        fi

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

        if ! is_valid_epoch "${uploadEpoch}" && [[ "${uploadDate}" =~ ^[0-9]{8}$ ]]; then
            uploadEpoch="$(date -u -d "${uploadDate:0:4}-${uploadDate:4:2}-${uploadDate:6:2} 00:00:00" +%s 2>/dev/null || echo 0)"
        fi
        assert_valid nonempty "${vidTitle}" "vidTitle" || continue
        assert_valid channel_id "${chanId}" "chanId" || continue
        assert_valid epoch "${uploadEpoch}" "uploadEpoch" || continue

        uploadYear="$(date -d "@${uploadEpoch}" +%Y)"
        vidTitleClean="$(makeSafe "${vidTitle}" || printf "%s" "${ytId}")"
        [[ -z "${vidTitleClean}" ]] && vidTitleClean="${ytId}"

        if getBestThumbnailUrl "${ytId}"; then
            thumbUrl="${bestThumbUrl}"
        else
            thumbUrl="$(jq -r '.thumbnail // empty' <<<"${vidJson}")"
            thumbUrl="${thumbUrl%\?*}"
        fi

        dbMediaType="video"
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

        chanExists="$(db_query "SELECT COUNT(1) FROM channels WHERE channel_id = '$(sql_esc "${chanId}")';")"
        if [[ "${chanExists:-0}" -eq 0 ]]; then
            chanNameSafe="$(makeSafe "${chanName}" || printf "%s" "${chanId}")"
            [[ -z "${chanNameSafe}" ]] && chanNameSafe="${chanId}"
            db_query "INSERT INTO channels (channel_id, name, name_safe, created_epoch, dir_path)
                      VALUES ('$(sql_esc "${chanId}")', '$(sql_esc "${chanName}")', '$(sql_esc "${chanNameSafe}")',
                              $(date +%s), '$(sql_esc "${chanNameSafe} [${chanId}]")');"
            CHANNELS_TO_UPDATE["_${chanId}"]=1
        fi

        db_query "INSERT INTO media (
            file_id, channel_id, title, title_safe, description,
            upload_epoch, upload_year, year_index, thumbnail_url, media_type, video_status, audio_status
        ) VALUES (
            '$(sql_esc "${ytId}")', '$(sql_esc "${chanId}")', '$(sql_esc "${vidTitle}")',
            '$(sql_esc "${vidTitleClean}")', '$(sql_esc "${vidDesc}")',
            ${uploadEpoch}, ${uploadYear}, 0, NULLIF('$(sql_esc "${thumbUrl}")', ''), '${dbMediaType}', 'skipped', 'none'
        );"
        if (( isVideo == 1 )); then
            TOUCHED_SEASONS["_${chanId}_${uploadYear}"]=1
        fi
    else
        IFS=$'\t' read -r chanId uploadYear curYIdx < <(db_query "SELECT channel_id, upload_year, year_index FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")
        if (( isVideo == 1 )) && [[ "${curYIdx:-0}" -eq 0 ]]; then
            TOUCHED_SEASONS["_${chanId}_${uploadYear}"]=1
        fi
    fi

    # Link to any matching channel source
    if is_valid_channel_id "${chanId}"; then
        db_query "INSERT IGNORE INTO media_sources (file_id, source_id)
                  SELECT '$(sql_esc "${ytId}")', source_id
                  FROM sources
                  WHERE source_type = 'channel' AND target_id = '$(sql_esc "${chanId}")';"
    fi

    if (( isVideo == 1 )); then
        oldVStat="$(db_query "SELECT video_status FROM media WHERE file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
        log_media_history "${ytId}" "video_status" "${oldVStat}" "import"
        db_query "UPDATE media SET import_path_video = '$(sql_esc "${fPath}")', video_status = 'import' WHERE file_id = '$(sql_esc "${ytId}")';"
    else
        db_query "UPDATE media SET import_path_audio = '$(sql_esc "${fPath}")', audio_status = 'import' WHERE file_id = '$(sql_esc "${ytId}")';"
    fi
done

# Recalculate season indexes for touched channels/years and run reindexer if existing downloaded files shifted
if [[ "${#TOUCHED_SEASONS[@]}" -gt 0 ]]; then
    for key in "${!TOUCHED_SEASONS[@]}"; do
        raw="${key#_}"
        cId="${raw%_*}"
        uYear="${raw##*_}"
        rows=()
        readarray -t rows < <(db_query "SELECT file_id, year_index, video_status FROM media
                                        WHERE channel_id = '$(sql_esc "${cId}")' AND upload_year = ${uYear}
                                        ORDER BY upload_epoch ASC, created_at ASC, file_id ASC;")
        idx=1
        for r in "${rows[@]}"; do
            [[ -z "${r}" ]] && continue
            IFS=$'\t' read -r fId curIdx vStat <<<"${r}"
            if [[ "${curIdx}" -ne "${idx}" ]]; then
                if [[ "${curIdx}" -ne 0 && "${vStat}" == "downloaded" ]]; then
                    log_media_history "${fId}" "year_index" "${curIdx}" "${idx}"
                    db_query "UPDATE media SET previous_year_index = COALESCE(previous_year_index, ${curIdx}), year_index = ${idx} WHERE file_id = '$(sql_esc "${fId}")';"
                else
                    db_query "UPDATE media SET year_index = ${idx} WHERE file_id = '$(sql_esc "${fId}")';"
                fi
            fi
            (( ++idx ))
        done
    done

    [[ -f "${SCRIPT_DIR}/scripts/reindexer.bash" ]] && bash "${SCRIPT_DIR}/scripts/reindexer.bash" || true
fi

# Move staged video imports into final Plex structure
vidImports=()
readarray -t vidImports < <(db_query "SELECT m.file_id, m.channel_id, m.title_safe, m.upload_year, m.year_index,
                                             m.import_path_video, COALESCE(NULLIF(m.thumbnail_url,''), 'none'),
                                             c.dir_path, c.name_safe
                                      FROM media m
                                      JOIN channels c ON m.channel_id = c.channel_id
                                      WHERE m.video_status = 'import' AND m.import_path_video IS NOT NULL;")

if [[ "${#vidImports[@]}" -gt 0 && -n "${vidImports[0]:-}" ]]; then
    if [[ ! -d "${VIDEO_DIR}" || ! -w "${VIDEO_DIR}" ]]; then
        printOutput "1" "Video directory [${VIDEO_DIR}] is not writable -- Skipping [${#vidImports[@]}] staged video import(s)."
        (( failedImport += ${#vidImports[@]} ))
    else
        for vRow in "${vidImports[@]}"; do
            [[ -z "${vRow}" ]] && continue
            IFS=$'\t' read -r ytId chanId vidTitleSafe vidYear vidIndex srcPath thumbUrl cPath cNameSafe <<<"${vRow}"
            [[ "${vidTitleSafe}" == *'\'* ]] && vidTitleSafe="$(unescape_db_text "${vidTitleSafe}")"
            [[ "${srcPath}" == *'\'* ]] && srcPath="$(unescape_db_text "${srcPath}")"
            [[ "${cPath}" == *'\'* ]] && cPath="$(unescape_db_text "${cPath}")"
            [[ "${cNameSafe}" == *'\'* ]] && cNameSafe="$(unescape_db_text "${cNameSafe}")"

            srcExt="${srcPath##*.}"
            srcExt="${srcExt,,}"
            seasonDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
            mkdir -p "${seasonDir}"
            destBase="${seasonDir}/${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe} [${ytId}]"
            destVid="${destBase}.${srcExt}"

            if [[ ! -f "${srcPath}" ]]; then
                printOutput "1" "Staged video missing on disk: [${srcPath}]"
                log_media_history "${ytId}" "video_status" "import" "import_failed"
                db_query "UPDATE media SET video_status = 'import_failed', video_error = 'Source import file missing' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
                continue
            fi
            if [[ -e "${destVid}" && "${srcPath}" != "${destVid}" ]]; then
                printOutput "1" "Destination video already exists: [${destVid}] -- Skipping import of [${ytId}]."
                log_media_history "${ytId}" "video_status" "import" "import_failed"
                db_query "UPDATE media SET video_status = 'import_failed', video_error = 'Destination video file already exists' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
                continue
            fi

            movedOk=0
            if [[ "${srcPath}" == "${destVid}" ]] || mv "${srcPath}" "${destVid}"; then
                movedOk=1
            fi

            if (( movedOk == 1 )); then
                srcStem="${srcPath%.*}"
                if [[ -f "${srcStem}.jpg" ]] && is_valid_image_file "${srcStem}.jpg"; then
                    [[ ! -e "${destBase}.jpg" ]] && mv "${srcStem}.jpg" "${destBase}.jpg" || true
                elif [[ ! -f "${destBase}.jpg" && "${thumbUrl}" != "none" ]] && is_valid_url "${thumbUrl}"; then
                    tmpThumb="${tmpDir}/imp_${ytId}.jpg"
                    if callCurlDownload "${thumbUrl}" "${tmpThumb}" && is_valid_image_file "${tmpThumb}"; then
                        mv "${tmpThumb}" "${destBase}.jpg"
                    else
                        rm -f "${tmpThumb}"
                    fi
                fi

                for sideSub in "${srcStem}".srt "${srcStem}".vtt "${srcStem}".ass "${srcStem}".*.srt "${srcStem}".*.vtt "${srcStem}".*.ass; do
                    [[ -f "${sideSub}" ]] || continue
                    subSuffix="${sideSub#${srcStem}}"
                    [[ ! -e "${destBase}${subSuffix}" ]] && mv "${sideSub}" "${destBase}${subSuffix}" || true
                done

                probe_video_metadata "${destVid}" || true
                sqlRes="NULL"; [[ -n "${PROBED_RES}" ]] && sqlRes="'$(sql_esc "${PROBED_RES}")'"
                sqlDims="NULL"; [[ -n "${PROBED_DIMS}" ]] && sqlDims="'$(sql_esc "${PROBED_DIMS}")'"
                sqlExt="'$(sql_esc "${srcExt}")'"

                log_media_history "${ytId}" "video_status" "import" "downloaded"
                db_query "UPDATE media
                          SET video_status = 'downloaded',
                              import_path_video = NULL,
                              video_error = NULL,
                              video_rating_key = NULL,
                              video_resolution = ${sqlRes},
                              video_dimensions = ${sqlDims},
                              video_ext = ${sqlExt}
                          WHERE file_id = '$(sql_esc "${ytId}")';"
                db_query "UPDATE playlists p
                          JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                          SET p.needs_plex_sync = 1
                          WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
                if [[ ! -f "${VIDEO_DIR}/${cPath}/show.jpg" || ! -f "${seasonDir}/Season${vidYear}.jpg" ]]; then
                    CHANNELS_TO_UPDATE["_${chanId}"]=1
                fi
                printOutput "3" "Imported video [${ytId}] -> ${destVid##*/}${PROBED_RES:+ (${PROBED_RES})}"
                (( ++importedVid ))
            else
                log_media_history "${ytId}" "video_status" "import" "import_failed"
                db_query "UPDATE media SET video_status = 'import_failed', video_error = 'Failed to move file from import path' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
            fi
        done
    fi
fi

# Move staged audio imports into final Plex Music structure
audImports=()
readarray -t audImports < <(db_query "SELECT m.file_id, m.channel_id, m.title, m.title_safe, m.upload_year,
                                             m.import_path_audio, COALESCE(NULLIF(m.thumbnail_url,''), 'none'),
                                             c.dir_path, c.name
                                      FROM media m
                                      JOIN channels c ON m.channel_id = c.channel_id
                                      WHERE m.audio_status = 'import' AND m.import_path_audio IS NOT NULL;")

if [[ "${#audImports[@]}" -gt 0 && -n "${audImports[0]:-}" ]]; then
    if [[ ! -d "${AUDIO_DIR}" || ! -w "${AUDIO_DIR}" ]]; then
        printOutput "1" "Audio directory [${AUDIO_DIR}] is not writable -- Skipping [${#audImports[@]}] staged audio import(s)."
        (( failedImport += ${#audImports[@]} ))
    else
        for aRow in "${audImports[@]}"; do
            [[ -z "${aRow}" ]] && continue
            IFS=$'\t' read -r ytId chanId vidTitle vidTitleSafe vidYear srcPath thumbUrl cPath cName <<<"${aRow}"
            [[ "${vidTitle}" == *'\'* ]] && vidTitle="$(unescape_db_text "${vidTitle}")"
            [[ "${vidTitleSafe}" == *'\'* ]] && vidTitleSafe="$(unescape_db_text "${vidTitleSafe}")"
            [[ "${srcPath}" == *'\'* ]] && srcPath="$(unescape_db_text "${srcPath}")"
            [[ "${cPath}" == *'\'* ]] && cPath="$(unescape_db_text "${cPath}")"
            [[ "${cName}" == *'\'* ]] && cName="$(unescape_db_text "${cName}")"

            srcExt="${srcPath##*.}"
            srcExt="${srcExt,,}"

            if [[ ! -f "${srcPath}" ]]; then
                printOutput "1" "Staged audio missing on disk: [${srcPath}]"
                db_query "UPDATE media SET audio_status = 'import_failed', audio_error = 'Source import file missing' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
                continue
            fi

            # Disambiguate album folder if multiple same-title videos exist in the same year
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
                    (( ++vIdx ))
                done
            fi

            if [[ "${albumVersion}" -eq 1 ]]; then
                albumFolder="${vidTitleSafe} (${vidYear}) [${ytId}]"
            else
                albumFolder="${vidTitleSafe}, Version ${albumVersion} (${vidYear}) [${ytId}]"
            fi

            albumDir="${AUDIO_DIR}/${cPath}/${albumFolder}"
            mkdir -p "${albumDir}"
            destTrack="${albumDir}/01 - ${vidTitleSafe}.${srcExt}"

            if [[ -e "${destTrack}" && "${srcPath}" != "${destTrack}" ]]; then
                printOutput "1" "Destination audio track already exists: [${destTrack}] -- Skipping import of [${ytId}]."
                db_query "UPDATE media SET audio_status = 'import_failed', audio_error = 'Destination audio track already exists' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
                continue
            fi

            movedOk=0
            if [[ "${srcPath}" == "${destTrack}" ]] || mv "${srcPath}" "${destTrack}"; then
                movedOk=1
            fi

            if (( movedOk == 1 )); then
                retag_audio_album "${albumDir}" "${cName}" "${vidTitle}" "${vidYear}" || true

                srcThumb="${tmpDir}/imp_cov_${ytId}.jpg"
                rm -f "${srcThumb}"
                srcStem="${srcPath%.*}"
                if [[ -f "${srcStem}.jpg" ]] && is_valid_image_file "${srcStem}.jpg"; then
                    mv "${srcStem}.jpg" "${srcThumb}" || cp "${srcStem}.jpg" "${srcThumb}" || true
                elif [[ "${thumbUrl}" != "none" ]] && is_valid_url "${thumbUrl}"; then
                    callCurlDownload "${thumbUrl}" "${srcThumb}" || true
                fi

                if [[ ! -f "${albumDir}/cover.jpg" && -f "${srcThumb}" ]] && is_valid_image_file "${srcThumb}"; then
                    cropDim="$(identify -format '%[fx:min(w,h)]x%[fx:min(w,h)]' "${srcThumb}" 2>/dev/null || echo "")"
                    if [[ -n "${cropDim}" ]]; then
                        convert "${srcThumb}" -gravity center -crop "${cropDim}+0+0" +repage "${albumDir}/cover.jpg" 2>/dev/null || cp "${srcThumb}" "${albumDir}/cover.jpg"
                    else
                        cp "${srcThumb}" "${albumDir}/cover.jpg"
                    fi
                fi
                rm -f "${srcThumb}"

                db_query "UPDATE media
                          SET audio_status = 'downloaded',
                              import_path_audio = NULL,
                              audio_error = NULL,
                              album_rating_key = NULL,
                              audio_format = '$(sql_esc "${srcExt}")'
                          WHERE file_id = '$(sql_esc "${ytId}")';"
                db_query "UPDATE playlists p
                          JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                          SET p.needs_plex_sync = 1
                          WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
                if [[ ! -f "${AUDIO_DIR}/${cPath}/artist.jpg" ]]; then
                    CHANNELS_TO_UPDATE["_${chanId}"]=1
                fi
                printOutput "3" "Imported audio [${ytId}] -> ${albumFolder}/${destTrack##*/}"
                (( ++importedAud ))
            else
                db_query "UPDATE media SET audio_status = 'import_failed', audio_error = 'Failed to move audio file from import path' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++failedImport ))
            fi
        done
    fi
fi

# Refresh metadata, /about stats, and artwork for newly added or missing-artwork channels
if [[ "${#CHANNELS_TO_UPDATE[@]}" -gt 0 ]]; then
    printOutput "3" "Refreshing metadata & artwork for [${#CHANNELS_TO_UPDATE[@]}] imported channel(s)..."
    for cKey in "${!CHANNELS_TO_UPDATE[@]}"; do
        bash "${SCRIPT_DIR}/scripts/updater.bash" "${cKey#_}" || true
    done
fi

printOutput "3" "Import complete: Imported [${importedVid}] video files and [${importedAud}] audio files$( (( failedImport > 0 )) && printf ' | Failed [%d]' "${failedImport}" )."
(( failedImport > 0 )) && exit 1
exit 0
