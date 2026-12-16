#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/downloader_video.bash
# Downloads queued videos as MKV using yt-dlp (with per-source/default audio
# track selection, embedded subtitles, chapters, metadata, and thumbnail),
# validates media/images with ffprobe and ImageMagick identify, records media
# specs in MariaDB, places them into the Plex TV Show folder structure, and
# refreshes channel metadata once per channel with new downloads.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env
declare -A UPDATED_CHANNELS_THIS_RUN=()

if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
    printOutput "2" "Maintenance mode is active -- Pausing video downloads."
    exit 0
fi

TARGET_FILE_ID="${1:-}"
if [[ -n "${TARGET_FILE_ID}" ]]; then
    assert_valid yt_id "${TARGET_FILE_ID}" "TARGET_FILE_ID" || exit 1
fi

load_cookie_opts 0

# probe_video_metadata is shared via lib/common.bash

################################################################################
# Dynamic yt-dlp Audio Format & Subtitle Argument Builders
################################################################################
function build_video_audio_format {
    local audioSpec="${1:-original}"
    VIDEO_FORMAT_SPEC="bv*[format_id!*=-sr]+ba[format_id!*=drc]/bv*+ba/b"
    USE_AUDIO_MULTISTREAMS=0

    if [[ -z "${audioSpec}" || "${audioSpec}" == "original" ]]; then
        return 0
    fi

    if [[ "${audioSpec}" == "all" ]]; then
        VIDEO_FORMAT_SPEC="bv*[format_id!*=-sr]+mergeall[format_id^=251][format_id!*=drc]/bv*[format_id!*=-sr]+mergeall[format_id^=140][format_id!*=drc]/bv*+ba/b"
        USE_AUDIO_MULTISTREAMS=1
        return 0
    fi

    local -a rawToks=() langToks=()
    local tok includeOrig=0
    IFS=' ' read -ra rawToks <<<"${audioSpec}"
    for tok in "${rawToks[@]}"; do
        [[ -z "${tok}" ]] && continue
        if [[ "${tok}" == "original" ]]; then
            includeOrig=1
        else
            langToks+=("${tok}")
        fi
    done

    if [[ "${#langToks[@]}" -eq 0 ]]; then
        return 0
    fi

    local IFS='|'
    local langRegex="${langToks[*]}"
    local langFilter="[language~='^(?i)(${langRegex})(-|\$)']"

    if [[ "${includeOrig}" -eq 1 ]]; then
        local notLangFilter="[language!~='^(?i)(${langRegex})(-|\$)']"
        local origOnly="ba[format_id!*=drc][format_note~='(?i)original']${notLangFilter}"
        VIDEO_FORMAT_SPEC="bv*[format_id!*=-sr]+${origOnly}+mergeall[format_id^=251][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+${origOnly}+mergeall[format_id^=140][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+mergeall[format_id^=251][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+mergeall[format_id^=140][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+ba[format_id!*=drc]/bv*+ba/b"
        USE_AUDIO_MULTISTREAMS=1
    elif [[ "${#langToks[@]}" -eq 1 ]]; then
        VIDEO_FORMAT_SPEC="bv*[format_id!*=-sr]+ba[format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+ba[format_id!*=drc]/bv*+ba/b"
        USE_AUDIO_MULTISTREAMS=0
    else
        VIDEO_FORMAT_SPEC="bv*[format_id!*=-sr]+mergeall[format_id^=251][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+mergeall[format_id^=140][format_id!*=drc]${langFilter}/bv*[format_id!*=-sr]+ba[format_id!*=drc]/bv*+ba/b"
        USE_AUDIO_MULTISTREAMS=1
    fi
}

function build_sub_langs_arg {
    local subSpec="${1:-none}"
    SUB_LANGS_ARG=""

    if [[ -z "${subSpec}" || "${subSpec}" == "none" ]]; then
        return 0
    fi

    if [[ "${subSpec}" == "all" ]]; then
        SUB_LANGS_ARG="all,-live_chat"
        return 0
    fi

    local -a rawToks=() outToks=()
    local tok
    IFS=' ' read -ra rawToks <<<"${subSpec}"
    for tok in "${rawToks[@]}"; do
        [[ -z "${tok}" || "${tok}" == "none" ]] && continue
        if [[ "${tok}" == *".*" || "${tok}" == *"-"* || "${tok}" == *"_"* ]]; then
            outToks+=("${tok}")
        else
            outToks+=("${tok}" "${tok}-.*")
        fi
    done

    if [[ "${#outToks[@]}" -eq 0 ]]; then
        return 0
    fi

    outToks+=("-live_chat")
    local IFS=','
    SUB_LANGS_ARG="${outToks[*]}"
}

################################################################################
# Plex Poster & Season Image Generator
################################################################################
function make_show_images {
    local chanId="${1}"
    local year="${2:-}"

    assert_valid channel_id "${chanId}" "chanId" || return 1

    local chanInfo
    chanInfo="$(db_query "SELECT dir_path,
                                 COALESCE(NULLIF(image_url, ''), 'none'),
                                 COALESCE(NULLIF(banner_url, ''), 'none')
                          FROM channels WHERE channel_id = '$(sql_esc "${chanId}")' LIMIT 1;")"
    assert_valid nonempty "${chanInfo}" "chanInfo" || return 1

    local cPath cImg cBanner
    IFS=$'\t' read -r cPath cImg cBanner <<<"${chanInfo}"
    assert_valid nonempty "${cPath}" "cPath" || return 1

    local showDir="${VIDEO_DIR}/${cPath}"
    mkdir -p "${showDir}"

    # Handle channel poster (show.jpg)
    if [[ ! -f "${showDir}/show.jpg" ]]; then
        local siblingArtist="${AUDIO_DIR}/${cPath}/artist.jpg"
        if [[ -f "${siblingArtist}" ]] && is_valid_image_file "${siblingArtist}"; then
            cp "${siblingArtist}" "${showDir}/show.jpg"
        elif [[ "${cImg}" != "none" ]] && is_valid_url "${cImg}"; then
            printOutput "3" "Downloading show poster for channel [${chanId}]..."
            if callCurlDownload "${cImg}" "${tmpDir}/show_${chanId}.jpg" && is_valid_image_file "${tmpDir}/show_${chanId}.jpg"; then
                mv "${tmpDir}/show_${chanId}.jpg" "${showDir}/show.jpg"
            else
                printOutput "2" "Downloaded show poster for [${chanId}] failed image validation."
                rm -f "${tmpDir}/show_${chanId}.jpg"
            fi
        fi
    fi

    # Handle season poster if a year is provided
    if [[ -n "${year}" ]]; then
        assert_valid year "${year}" "year" || return 1
        local seasonDir="${showDir}/Season ${year}"
        mkdir -p "${seasonDir}"

        if [[ -f "${showDir}/show.jpg" && ! -f "${seasonDir}/Season${year}.jpg" ]]; then
            printOutput "4" "Generating season poster for [Season ${year}]..."
            generate_season_poster "${showDir}/show.jpg" "${seasonDir}/Season${year}.jpg" "${year}" || true
        fi
    fi

    # Handle background banner
    if [[ "${cBanner}" != "none" ]] && is_valid_url "${cBanner}" && [[ ! -f "${showDir}/background.jpg" ]]; then
        if callCurlDownload "${cBanner}=w2560-fcrop64=1,00005a57ffffa5a8-k-c0xffffffff-no-nd-rj" "${tmpDir}/bg_${chanId}.jpg" && is_valid_image_file "${tmpDir}/bg_${chanId}.jpg"; then
            mv "${tmpDir}/bg_${chanId}.jpg" "${showDir}/background.jpg"
        else
            rm -f "${tmpDir}/bg_${chanId}.jpg"
        fi
    fi
}

################################################################################
# Embedded Subtitle Sync & Auto-Sub MKV Fallback
################################################################################
function sync_and_embed_subs {
    local ytId="${1}"
    local mkvPath="${2}"
    local effSubs="${3:-none}"
    local effSubAuto="${4:-0}"

    assert_valid yt_id "${ytId}" "ytId" || return 1
    [[ -f "${mkvPath}" ]] || return 1

    # Record all manual subtitle streams (including untagged) so s:s:${subCount} never drifts
    local -A embeddedLangs=()
    local -A embeddedLangBases=()
    local sIdx sLang sBase subCount=0
    while IFS=$'\t' read -r sIdx sLang; do
        [[ -z "${sIdx}" ]] && continue
        (( ++subCount ))
        [[ -z "${sLang}" || "${sLang}" == "-" ]] && continue
        sBase="${sLang,,}"
        embeddedLangs["${sBase}"]=1
        embeddedLangBases["${sBase%%[-_]*}"]=1
        db_query "INSERT INTO subtitles (file_id, lang_code, track_type)
                  VALUES ('$(sql_esc "${ytId}")', '$(sql_esc "${sLang}")', 'standard')
                  ON DUPLICATE KEY UPDATE track_type = 'standard', updated_at = NOW();"
    done < <(ffprobe -v error -select_streams s -show_entries stream=index:stream_tags=language -of json "${mkvPath}" 2>/dev/null \
             | jq -r '.streams[]? | "\(.index)\t\((.tags.language // .tags.LANGUAGE // "-") | gsub("[\r\n\t]+"; ""))"' || true)

    if (( subCount > 0 )); then
        printOutput "4" "Recorded [${subCount}] embedded subtitle track(s) in MKV for [${ytId}]."
    fi

    if [[ "${effSubAuto}" != "1" || -z "${effSubs}" || "${effSubs}" == "none" ]]; then
        return 0
    fi

    # Guard against HTTP 429 rate limits: never fetch auto-generated subs for 'all'
    if [[ "${effSubs}" == "all" ]]; then
        printOutput "4" "Skipping auto-sub fallback for [${ytId}] because subtitle_languages is 'all' (applies only to specific language codes)."
        return 0
    fi

    # Only fetch auto-generated subs for explicitly configured effSubs languages missing from the MKV
    local subLangs=()
    IFS=' ' read -ra subLangs <<<"${effSubs}"

    local lang cleanLang baseLang iso3
    for lang in "${subLangs[@]}"; do
        [[ -z "${lang}" || "${lang}" == "none" || "${lang}" == "all" ]] && continue
        cleanLang="${lang%.\*}"
        baseLang="${cleanLang%%[-_]*}"
        baseLang="${baseLang,,}"
        case "${baseLang}" in
            en) iso3="eng" ;; es) iso3="spa" ;; fr) iso3="fra" ;; de) iso3="deu" ;;
            ja) iso3="jpn" ;; ko) iso3="kor" ;; pt) iso3="por" ;; it) iso3="ita" ;;
            ru) iso3="rus" ;; zh) iso3="zho" ;; nl) iso3="nld" ;; pl) iso3="pol" ;;
            sv) iso3="swe" ;; uk) iso3="ukr" ;; ar) iso3="ara" ;; hi) iso3="hin" ;;
            *)  iso3="${baseLang}" ;;
        esac

        if [[ -n "${embeddedLangs[${cleanLang,,}]:-}" || -n "${embeddedLangs[${baseLang}]:-}" || -n "${embeddedLangs[${iso3}]:-}" ]] \
           || [[ "${cleanLang}" != *[-_]* && ( -n "${embeddedLangBases[${baseLang}]:-}" || -n "${embeddedLangBases[${iso3}]:-}" ) ]]; then
            continue
        fi

        printOutput "4" "Manual subtitle [${cleanLang}] not in MKV for [${ytId}] -- Checking auto-subs..."
        rm -f "${tmpDir}/${ytId}"*.vtt "${tmpDir}/${ytId}"*.srt
        yt-dlp "${COOKIE_OPTS[@]}" --sleep-requests 1.25 --no-warnings \
            --write-auto-subs --sub-langs "${cleanLang}" --convert-subs srt --skip-download \
            -o "${tmpDir}/%(id)s.%(ext)s" \
            "https://www.youtube.com/watch?v=${ytId}" >/dev/null 2>&1 || true

        local srtFile
        for srtFile in "${tmpDir}/${ytId}"*.srt; do
            if [[ -f "${srtFile}" && -s "${srtFile}" ]]; then
                local muxTmp="${tmpDir}/${ytId}_submux.mkv"
                if ffmpeg -nostdin -hide_banner -loglevel error -y \
                    -i "${mkvPath}" -i "${srtFile}" \
                    -map 0 -map 1 -c copy \
                    -metadata:s:s:${subCount} "language=${iso3}" \
                    -metadata:s:s:${subCount} "title=Auto-generated (${cleanLang})" \
                    "${muxTmp}" && is_valid_media_file "${muxTmp}"; then
                    mv "${muxTmp}" "${mkvPath}"
                    (( ++subCount ))
                    embeddedLangs["${baseLang}"]=1
                    embeddedLangBases["${baseLang}"]=1
                    db_query "INSERT INTO subtitles (file_id, lang_code, track_type)
                              VALUES ('$(sql_esc "${ytId}")', '$(sql_esc "${cleanLang}")', 'asr')
                              ON DUPLICATE KEY UPDATE track_type = 'asr', updated_at = NOW();"
                    printOutput "3" "Embedded auto-generated [${cleanLang}] subtitles into MKV for [${ytId}]"
                else
                    rm -f "${muxTmp}"
                fi
                rm -f "${srtFile}"
                break
            fi
        done
    done
}

################################################################################
# Main Download Queue Processing
################################################################################
whereClause="WHERE m.video_status IN ('queued', 'sb_wait') AND EXISTS (SELECT 1 FROM media_sources ms JOIN sources s ON ms.source_id = s.source_id WHERE ms.file_id = m.file_id AND s.enabled = 1)"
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
    printOutput "3" "No videos in download queue."
    exit 0
fi

printOutput "3" "${colorBlue}########## Processing Queued Video Downloads (${#queue[@]}) ##########${colorReset}"

n=1
total="${#queue[@]}"
for item in "${queue[@]}"; do
    [[ -z "${item}" ]] && continue

    if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
        printOutput "2" "Maintenance mode activated -- Stopping video download queue cleanly."
        break
    fi

    IFS=$'\t' read -r ytId vidTitle vidTitleSafe chanId vidEpoch vidYear vidIndex curVidStatus thumbUrl cPath cName cNameSafe <<<"${item}"

    printOutput "3" "Downloading [${n}/${total}] file ID [${ytId}]: ${vidTitle}"
    (( n++ ))

    # Sanity-check every retrieved database field before touching the filesystem
    assert_valid yt_id "${ytId}" "ytId" || continue
    assert_valid nonempty "${vidTitle}" "vidTitle" || continue
    assert_valid nonempty "${vidTitleSafe}" "vidTitleSafe" || continue
    assert_valid channel_id "${chanId}" "chanId" || continue
    assert_valid uint "${vidEpoch}" "vidEpoch" || continue
    assert_valid year "${vidYear}" "vidYear" || continue
    assert_valid episode_index "${vidIndex}" "vidIndex" || continue
    assert_valid nonempty "${cPath}" "cPath" || continue
    assert_valid nonempty "${cName}" "cName" || continue
    assert_valid nonempty "${cNameSafe}" "cNameSafe" || continue

    rm -rf "${tmpDir:?}/"*

    if ! rulesLine="$(get_effective_rules "${ytId}")"; then
        printOutput "2" "No enabled source linked for [${ytId}] -- Skipping (keeping video_status unchanged)."
        continue
    fi
    IFS=$'\t' read -r effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudFmt effSbAud effSbAudReq effSbAudFlags effVidAudio effSubAuto <<<"${rulesLine}"

    [[ -z "${effVidAudio:-}" ]] && effVidAudio="original"
    [[ -z "${effSubs:-}" ]] && effSubs="none"
    [[ "${effSubAuto:-0}" == "1" ]] || effSubAuto="0"

    assert_valid enum "${effRes}" "effRes" "none" "import" "144" "240" "360" "480" "720" "1080" "1440" "2160" "4320" "original" || continue
    assert_valid enum "${effSbVid}" "effSbVid" "disable" "mark" "remove" || continue

    if [[ "${effRes}" == "none" ]]; then
        printOutput "2" "Effective video_resolution is 'none' for [${ytId}] -- Marking skipped."
        log_media_history "${ytId}" "video_status" "${curVidStatus}" "skipped"
        db_query "UPDATE media SET video_status = 'skipped', video_error = 'Video resolution set to none' WHERE file_id = '$(sql_esc "${ytId}")';"
        continue
    elif [[ "${effRes}" == "import" ]]; then
        printOutput "4" "Effective video_resolution is 'import' for [${ytId}] -- Skipping download."
        continue
    fi

    if [[ "${effSbVid}" != "disable" && "${effSbVidReq}" -eq 1 ]]; then
        nowEp="$(date +%s)"
        if (( nowEp - vidEpoch <= 1209600 )); then
            sbRc=0
            check_sponsorblock_segments "${ytId}" "${effSbVidFlags}" "${effSbVid}" || sbRc=$?
            if (( sbRc == 1 )); then
                printOutput "2" "SponsorBlock video segments [${effSbVidFlags}] required but not found for [${ytId}] -- Keeping in 'sb_wait'."
                log_media_history "${ytId}" "video_status" "${curVidStatus}" "sb_wait"
                db_query "UPDATE media SET video_status = 'sb_wait', video_error = 'Waiting for SponsorBlock segments' WHERE file_id = '$(sql_esc "${ytId}")';"
                continue
            elif (( sbRc != 0 )); then
                printOutput "2" "SponsorBlock API unavailable while checking [${ytId}] -- Keeping in 'sb_wait'."
                log_media_history "${ytId}" "video_status" "${curVidStatus}" "sb_wait"
                db_query "UPDATE media SET video_status = 'sb_wait', video_error = 'SponsorBlock API unavailable (retrying)' WHERE file_id = '$(sql_esc "${ytId}")';"
                continue
            fi
        fi
    fi

    make_show_images "${chanId}" "${vidYear}"

    seasonDir="${VIDEO_DIR}/${cPath}/Season ${vidYear}"
    mkdir -p "${seasonDir}"

    build_video_audio_format "${effVidAudio}"
    build_sub_langs_arg "${effSubs}"
    printOutput "4" "Effective rules for [${ytId}]: res=${effRes}, audio_tracks=${effVidAudio}, subs=${effSubs} (auto_fallback=${effSubAuto}), sb=${effSbVid}"

    dlpOpts=()
    if [[ "${effRes}" != "original" ]]; then
        dlpOpts+=("-S" "res:${effRes}")
    fi
    if [[ "${effSbVid}" == "mark" ]]; then
        dlpOpts+=("--sponsorblock-mark" "${effSbVidFlags}")
    elif [[ "${effSbVid}" == "remove" ]]; then
        dlpOpts+=("--sponsorblock-remove" "${effSbVidFlags}")
    fi
    dlpOpts+=(-f "${VIDEO_FORMAT_SPEC}")
    if [[ "${USE_AUDIO_MULTISTREAMS}" -eq 1 ]]; then
        dlpOpts+=(--audio-multistreams)
    fi
    dlpOpts+=(
        --no-progress --retry-sleep 10
        --merge-output-format mkv --remux-video mkv
    )
    if [[ -n "${SUB_LANGS_ARG}" ]]; then
        dlpOpts+=(--write-subs --sub-langs "${SUB_LANGS_ARG}" --convert-subs srt --embed-subs)
    fi
    dlpOpts+=(
        --convert-thumbnails jpg --embed-thumbnail
        --embed-metadata --embed-chapters
        --sleep-requests 1.25
    )

    startTime="$(($(date +%s%N)/1000000))"
    dlpOutput=""
    dlpExit=0

    for attempt in 1 2 3; do
        dlpExit=0
        printOutput "4" "Running yt-dlp (Attempt ${attempt})..."
        dlpOutput="$(yt-dlp "${COOKIE_OPTS[@]}" "${dlpOpts[@]}" -o "${tmpDir}/${ytId}.%(ext)s" "https://www.youtube.com/watch?v=${ytId}" 2>&1)" || dlpExit=$?

        if [[ "${dlpExit}" -eq 0 ]] && is_valid_media_file "${tmpDir}/${ytId}.mkv"; then
            break
        elif grep -q "HTTP Error 403: Forbidden" <<<"${dlpOutput}"; then
            printOutput "2" "IP throttling detected (403 Forbidden). Sleeping 120s before retry..."
            sleep 120
        else
            break
        fi
    done

    endTime="$(($(date +%s%N)/1000000))"

    if ! assert_valid media_file "${tmpDir}/${ytId}.mkv" "downloaded_mkv"; then
        printOutput "1" "Download or media validation of file ID [${ytId}] failed."
        printOutput "1" "yt-dlp output:\n${dlpOutput}"

        failStatus="failed"
        failErr="$(sql_esc "${dlpOutput}")"
        if grep -q "Join this channel" <<<"${dlpOutput}" || grep -q "members-only content" <<<"${dlpOutput}"; then
            failStatus="skipped"
            failErr="Video is members only"
        elif grep -q "This live stream recording is not available" <<<"${dlpOutput}"; then
            failStatus="skipped"
            failErr="Live stream recording unavailable"
        fi

        log_media_history "${ytId}" "video_status" "${curVidStatus}" "${failStatus}"
        db_query "UPDATE media SET video_status = '${failStatus}', video_error = '${failErr}' WHERE file_id = '$(sql_esc "${ytId}")';"
        continue
    fi

    printOutput "3" "Downloaded and verified [${ytId}] in $(timeDiff "${startTime}" "${endTime}")."

    # Record embedded subtitles & mux any missing configured auto-subs before moving into Plex
    if [[ "${effSubs}" != "none" ]]; then
        sync_and_embed_subs "${ytId}" "${tmpDir}/${ytId}.mkv" "${effSubs}" "${effSubAuto}"
    fi

    # Download & validate sidecar thumbnail
    if [[ "${thumbUrl}" != "none" ]] && is_valid_url "${thumbUrl}"; then
        if ! callCurlDownload "${thumbUrl}" "${tmpDir}/${ytId}.jpg" || ! is_valid_image_file "${tmpDir}/${ytId}.jpg"; then
            printOutput "2" "Thumbnail for [${ytId}] failed image validation -- Removing corrupt file."
            rm -f "${tmpDir}/${ytId}.jpg"
        fi
    fi

    plexBase="${cNameSafe} - S${vidYear}E$(printf '%03d' "${vidIndex}") - ${vidTitleSafe} [${ytId}]"
    finalVideoPath="${seasonDir}/${plexBase}.mkv"
    finalThumbPath="${seasonDir}/${plexBase}.jpg"

    mv "${tmpDir}/${ytId}.mkv" "${finalVideoPath}"
    if [[ -f "${tmpDir}/${ytId}.jpg" ]]; then
        mv "${tmpDir}/${ytId}.jpg" "${finalThumbPath}"
    fi

    if assert_valid media_file "${finalVideoPath}" "finalVideoPath"; then
        probe_video_metadata "${finalVideoPath}" || true
        sqlRes="NULL"
        [[ -n "${PROBED_RES}" ]] && sqlRes="'$(sql_esc "${PROBED_RES}")'"
        sqlDims="NULL"
        [[ -n "${PROBED_DIMS}" ]] && sqlDims="'$(sql_esc "${PROBED_DIMS}")'"
        sqlExt="NULL"
        [[ -n "${PROBED_EXT}" ]] && sqlExt="'$(sql_esc "${PROBED_EXT}")'"

        printOutput "3" "Imported video into Plex structure: ${plexBase}.mkv${PROBED_RES:+ (${PROBED_RES})}"
        log_media_history "${ytId}" "video_status" "${curVidStatus}" "downloaded"
        db_query "UPDATE media
                  SET video_status = 'downloaded',
                      video_error = NULL,
                      video_resolution = ${sqlRes},
                      video_dimensions = ${sqlDims},
                      video_ext = ${sqlExt}
                  WHERE file_id = '$(sql_esc "${ytId}")';"
        db_query "UPDATE playlists p
                  JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                  SET p.needs_plex_sync = 1
                  WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"

        if [[ "${effWatched}" -eq 1 ]]; then
            db_query "UPDATE media SET cached_watch_status = 'watched' WHERE file_id = '$(sql_esc "${ytId}")';"
        fi

        notifEp="S${vidYear}E$(printf '%03d' "${vidIndex}")"
        notifSummary="${cName} - ${notifEp}${PROBED_RES:+ (${PROBED_RES})}"$'\n'"${vidTitle}"$'\n'"https://www.youtube.com/watch?v=${ytId}"
        notifImg=""
        [[ -f "${finalThumbPath}" ]] && notifImg="${finalThumbPath}"
        notify_download "video" "New Video Downloaded" "${notifSummary}" "${notifImg}"

        UPDATED_CHANNELS_THIS_RUN["_${chanId}"]=1
    else
        printOutput "1" "Failed to verify video at final Plex path [${finalVideoPath}]."
        log_media_history "${ytId}" "video_status" "${curVidStatus}" "failed"
        db_query "UPDATE media SET video_status = 'failed', video_error = 'Failed to move/verify file at final destination' WHERE file_id = '$(sql_esc "${ytId}")';"
    fi

    if [[ "${n}" -le "${total}" ]]; then
        throttleDlp
    fi
done

if [[ "${#UPDATED_CHANNELS_THIS_RUN[@]}" -gt 0 ]]; then
    printOutput "3" "Refreshing channel metadata & artwork for [${#UPDATED_CHANNELS_THIS_RUN[@]}] channel(s) with new downloads..."
    for chanKey in "${!UPDATED_CHANNELS_THIS_RUN[@]}"; do
        if [[ "$(get_setting "maintenance_mode" "0")" == "1" ]]; then
            printOutput "2" "Maintenance mode activated -- Skipping remaining channel metadata refreshes."
            break
        fi
        chanId="${chanKey#_}"
        bash "${SCRIPT_DIR}/scripts/updater.bash" "${chanId}" || true
    done
fi

printOutput "3" "Video download worker complete."