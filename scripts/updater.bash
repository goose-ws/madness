#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/updater.bash
# Refreshes channel, playlist, and/or video metadata from upstream.
# Targets:
#   - <channel_id>       : Refresh a single channel (metadata, renames, artwork)
#   - <file_id>          : Refresh a single video (title, desc, thumb, status)
#   - <playlist_id>      : Refresh a single playlist's metadata
#   - source:<source_id> : Refresh metadata for any configured source
#   - all                : Refresh all active channels, playlists, and tracked videos
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

TARGET="${1:-all}"
EXTRA_FLAG="${2:-}"
load_cookie_opts 0

PLEX_SCHEME="$(get_setting "plex_scheme" "https")"
PLEX_HOST="$(get_setting "plex_host" "plex")"
PLEX_PORT="$(get_setting "plex_port" "32400")"
PLEX_TOKEN="$(get_setting "plex_token" "")"
PLEX_BASE_URL="${PLEX_SCHEME}://${PLEX_HOST}:${PLEX_PORT}"
ARTWORK_UPDATED=0
RETAGGED_ALBUM_COUNT=0
VIDEO_RATE_LIMITED=0

# fetch_channel_about_stats is shared via lib/common.bash

################################################################################
# Snapshot watch status from Plex before moving files on disk
################################################################################
function snapshot_channel_watch_status {
    local chanId="${1}"
    local showRk="${2:-0}"

    [[ -z "${PLEX_TOKEN}" || "${PLEX_TOKEN}" == "NULL" ]] && return 0
    is_valid_uint "${showRk}" && [[ "${showRk}" -gt 0 ]] || return 0

    printOutput "3" "Snapshotting Plex watch status for channel [${chanId}] (Show ratingKey: ${showRk}) prior to folder move..."
    local leavesJson
    leavesJson="$(curl -skL -m 20 -H "Accept: application/json" \
        "${PLEX_BASE_URL}/library/metadata/${showRk}/allLeaves?X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null || true)"
    [[ -z "${leavesJson}" ]] && return 0

    local savedWatched=0
    while IFS=$'\t' read -r epRk pIdx eIdx filePath vCount vOffset; do
        [[ -z "${epRk}" ]] && continue
        local ytId=""
        if [[ "${filePath}" =~ \[_?([A-Za-z0-9_-]{11})\]\.(mp4|mkv|webm)$ ]]; then
            ytId="${BASH_REMATCH[1]}"
        fi

        local newWatchStat=""
        if [[ "${vCount:-0}" -gt 0 ]]; then
            newWatchStat="watched"
        elif [[ "${vOffset:-0}" -gt 0 ]]; then
            newWatchStat="offset:${vOffset}"
        fi

        if [[ -n "${newWatchStat}" ]]; then
            if is_valid_yt_id "${ytId}"; then
                db_query "UPDATE media SET cached_watch_status = '${newWatchStat}' WHERE file_id = '$(sql_esc "${ytId}")';"
                (( ++savedWatched ))
            elif is_valid_uint "${pIdx}" && is_valid_uint "${eIdx}"; then
                db_query "UPDATE media SET cached_watch_status = '${newWatchStat}'
                          WHERE channel_id = '$(sql_esc "${chanId}")' AND upload_year = ${pIdx} AND year_index = ${eIdx};"
                (( ++savedWatched ))
            fi
        fi
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.ratingKey | tostring),
                (.parentIndex // 0 | tostring),
                (.index // 0 | tostring),
                ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                (.viewCount // 0 | tostring),
                (.viewOffset // 0 | tostring)
            ] | join("\t")' <<<"${leavesJson}" 2>/dev/null || true)

    printOutput "3" "Snapshotted watch status for [${savedWatched}] watched/in-progress episode(s)."
}

function snapshot_episode_watch_status {
    local ytId="${1}"
    local epRk="${2:-0}"

    [[ -z "${PLEX_TOKEN}" || "${PLEX_TOKEN}" == "NULL" ]] && return 0
    is_valid_uint "${epRk}" && [[ "${epRk}" -gt 0 ]] || return 0

    local metaJson
    metaJson="$(curl -skL -m 15 -H "Accept: application/json" \
        "${PLEX_BASE_URL}/library/metadata/${epRk}?X-Plex-Token=${PLEX_TOKEN}" 2>/dev/null || true)"
    [[ -z "${metaJson}" ]] && return 0

    local vCount vOffset
    IFS=$'\t' read -r vCount vOffset < <(jq -r '.MediaContainer.Metadata[0]? | "\(.viewCount // 0)\t\(.viewOffset // 0)"' <<<"${metaJson}" 2>/dev/null || true)
    if [[ "${vCount:-0}" -gt 0 ]]; then
        db_query "UPDATE media SET cached_watch_status = 'watched' WHERE file_id = '$(sql_esc "${ytId}")';"
    elif [[ "${vOffset:-0}" -gt 0 ]]; then
        db_query "UPDATE media SET cached_watch_status = 'offset:${vOffset}' WHERE file_id = '$(sql_esc "${ytId}")';"
    fi
}

# build_audio_tag_args, retag_audio_album, retag_channel_audio_tracks are shared via lib/common.bash

################################################################################
# Download artwork and archive existing file into .archive/ if SHA-256 differs
################################################################################
function update_and_archive_artwork {
    local url="${1}"
    local destPath="${2}"
    local label="${3}"
    ARTWORK_UPDATED=0

    local tmpArt="${tmpDir}/art_$(date +%s%N).jpg"
    local gotValid=0

    if [[ "${url}" =~ (googleusercontent\.com|ggpht\.com) && "${url}" != *"="* ]]; then
        if callCurlDownload "${url}=s0" "${tmpArt}" && is_valid_image_file "${tmpArt}"; then
            gotValid=1
        else
            rm -f "${tmpArt}"
        fi
    fi

    if [[ "${gotValid}" -eq 0 ]]; then
        if callCurlDownload "${url}" "${tmpArt}" && is_valid_image_file "${tmpArt}"; then
            gotValid=1
        else
            rm -f "${tmpArt}"
            return 1
        fi
    fi

    if [[ -f "${destPath}" ]]; then
        local oldHash newHash
        oldHash="$(sha256sum "${destPath}" | awk '{print $1}')"
        newHash="$(sha256sum "${tmpArt}" | awk '{print $1}')"

        if [[ "${oldHash}" == "${newHash}" ]]; then
            printOutput "4" "Artwork [${label}] hash unchanged (${oldHash:0:12}) -- Keeping current file."
            rm -f "${tmpArt}"
            return 0
        fi

        local parentDir="${destPath%/*}"
        local baseFile="${destPath##*/}"
        local baseName="${baseFile%.*}"
        local ext="${baseFile##*.}"
        local archiveDir="${parentDir}/.archive"
        mkdir -p "${archiveDir}"

        local ts
        ts="$(date -r "${destPath}" "+%Y%m%d-%H%M%S" 2>/dev/null || date "+%Y%m%d-%H%M%S")"
        local archivePath="${archiveDir}/${baseName}-${ts}.${ext}"

        cp -a "${destPath}" "${archivePath}"
        printOutput "3" "Archived previous [${baseFile}] -> [.archive/${baseName}-${ts}.${ext}]"
    fi

    mv "${tmpArt}" "${destPath}"
    ARTWORK_UPDATED=1
    printOutput "3" "Updated [${label}] at [${destPath##*/}]"
    return 0
}

################################################################################
# Generate & Sync Season YYYY Posters (with explicit DejaVu font)
################################################################################
# generate_season_poster is shared via lib/common.bash

function sync_channel_season_posters {
    local chanVidDir="${1}"
    local forceRegen="${2:-0}"

    local showPoster="${chanVidDir}/show.jpg"
    [[ -f "${showPoster}" ]] || return 0

    local showHash
    showHash="$(sha256sum "${showPoster}" | awk '{print $1}')"

    local sDir sBase sYear sPoster sHash needsRegen
    for sDir in "${chanVidDir}"/Season\ [0-9][0-9][0-9][0-9]; do
        [[ -d "${sDir}" ]] || continue
        sBase="${sDir##*/}"
        sYear="${sBase#Season }"
        is_valid_year "${sYear}" || continue
        sPoster="${sDir}/Season${sYear}.jpg"

        needsRegen=0
        if [[ "${forceRegen}" -eq 1 || ! -f "${sPoster}" || "${showPoster}" -nt "${sPoster}" ]]; then
            needsRegen=1
        else
            sHash="$(sha256sum "${sPoster}" | awk '{print $1}')"
            [[ "${sHash}" == "${showHash}" ]] && needsRegen=1
        fi

        if [[ "${needsRegen}" -eq 1 && -w "${sDir}" ]]; then
            if generate_season_poster "${showPoster}" "${sPoster}" "${sYear}"; then
                printOutput "3" "Generated season poster [${sBase}/Season${sYear}.jpg]"
            fi
        fi
    done
}

################################################################################
# Refresh a single channel's metadata, folder/file names, and artwork
################################################################################
function update_single_channel {
    local chanId="${1}"
    assert_valid channel_id "${chanId}" "chanId" || return 1

    local curRow
    curRow="$(db_query "SELECT name, name_safe, dir_path,
                               COALESCE(NULLIF(image_url, ''), 'none'),
                               COALESCE(NULLIF(banner_url, ''), 'none'),
                               COALESCE(video_rating_key, 0),
                               COALESCE(audio_rating_key, 0)
                        FROM channels WHERE channel_id = '$(sql_esc "${chanId}")' LIMIT 1;")"

    local oldName="" oldNameSafe="" oldDirPath="" oldImgUrl="" oldBannerUrl="" showRk=0 artistRk=0
    local channelExists=0
    if [[ -n "${curRow}" ]]; then
        channelExists=1
        IFS=$'\t' read -r oldName oldNameSafe oldDirPath oldImgUrl oldBannerUrl showRk artistRk <<<"${curRow}"
        [[ "${oldImgUrl}" == "none" ]] && oldImgUrl=""
        [[ "${oldBannerUrl}" == "none" ]] && oldBannerUrl=""
        [[ "${oldName}" == *'\'* ]] && oldName="$(unescape_db_text "${oldName}")"
        [[ "${oldNameSafe}" == *'\'* ]] && oldNameSafe="$(unescape_db_text "${oldNameSafe}")"
    fi

    printOutput "3" "Refreshing channel metadata for [${oldName:-${chanId}}] (${chanId})..."

    local newName="" newDesc="" newSubs=0 newVids=0 newViews=0 newJoinedEpoch=0
    local newCountry="" newHandle="" newCustomUrl="" newImgUrl="" newBannerUrl=""

    local chanJson
    chanJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings -J --playlist-items 0 \
        "https://www.youtube.com/channel/${chanId}" 2>/dev/null || true)"
    if [[ -n "${chanJson}" ]]; then
        newName="$(jq -r '.channel // .uploader // .title // empty' <<<"${chanJson}")"
        newDesc="$(jq -r '.description // empty' <<<"${chanJson}")"
        newSubs="$(jq -r '.channel_follower_count // 0' <<<"${chanJson}")"
        newHandle="$(jq -r '.uploader_id // empty' <<<"${chanJson}")"
        newCustomUrl="$(jq -r '.uploader_url // .channel_url // empty' <<<"${chanJson}")"
        newImgUrl="$(jq -r '[.thumbnails[]? | select(.id == "avatar_uncropped" or .id == "7" or (.width != null and .width == .height))] | last | .url // empty' <<<"${chanJson}")"
        newBannerUrl="$(jq -r '[.thumbnails[]? | select(.id == "banner_uncropped" or (.width != null and .width > (.height * 2)))] | last | .url // empty' <<<"${chanJson}")"
    fi

    # Enrich with full /about channel statistics (video count, view count, join date, country)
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

        [[ -n "${aDesc}" ]] && newDesc="${aDesc}"
        [[ -n "${aHandle}" ]] && newHandle="${aHandle}"
        [[ -n "${aCanon}" ]] && newCustomUrl="${aCanon}"
        is_valid_uint "${aSubs}" && (( aSubs > 0 )) && newSubs="${aSubs}"
        is_valid_uint "${aVids}" && (( aVids > 0 )) && newVids="${aVids}"
        is_valid_uint "${aViews}" && (( aViews > 0 )) && newViews="${aViews}"
        is_valid_uint "${aJoined}" && (( aJoined >= 1104537600 )) && newJoinedEpoch="${aJoined}"
        [[ -n "${aCountry}" ]] && newCountry="${aCountry}"
    fi

    # Normalize handle (@Name) and canonical custom_url
    if [[ "${newCustomUrl}" == http://* ]]; then
        newCustomUrl="https://${newCustomUrl#http://}"
    fi
    if [[ -z "${newHandle}" && "${newCustomUrl}" =~ youtube\.com/(@[^/?#]+) ]]; then
        newHandle="${BASH_REMATCH[1]}"
    fi
    if [[ -n "${newHandle}" ]]; then
        if is_valid_channel_id "${newHandle}" || [[ "${newHandle}" == */* ]]; then
            newHandle=""
        elif [[ "${newHandle}" != @* ]]; then
            newHandle="@${newHandle}"
        fi
    fi
    if [[ -n "${newHandle}" && ( -z "${newCustomUrl}" || "${newCustomUrl}" == *"/channel/${chanId}"* || "${newCustomUrl}" == @* ) ]]; then
        newCustomUrl="https://www.youtube.com/${newHandle}"
    fi

    if [[ -z "${newName}" ]]; then
        if [[ "${channelExists}" -eq 0 ]]; then
            printOutput "1" "Channel [${chanId}] not found in database and live upstream lookup returned no data."
            return 1
        fi
        printOutput "2" "Could not fetch live metadata for channel [${chanId}] -- Checking disk consistency using existing DB name [${oldName}]."
        newName="${oldName}"
    fi

    [[ -n "${newImgUrl}" ]] && newImgUrl="${newImgUrl%=*}"
    [[ -n "${newBannerUrl}" ]] && newBannerUrl="${newBannerUrl%=*}"

    local newNameSafe newDirPath
    newNameSafe="$(makeSafe "${newName}")"
    [[ -z "${newNameSafe}" ]] && newNameSafe="${chanId}"
    newDirPath="${newNameSafe} [${chanId}]"

    is_valid_uint "${newSubs}" || newSubs=0
    is_valid_uint "${newVids}" || newVids=0
    is_valid_uint "${newViews}" || newViews=0
    is_valid_uint "${newJoinedEpoch}" || newJoinedEpoch=0

    # Insert channel row if triggered before the channel's first index run
    if [[ "${channelExists}" -eq 0 ]]; then
        local initEpoch
        initEpoch="${newJoinedEpoch}"
        (( initEpoch < 1104537600 )) && initEpoch="$(date +%s)"

        db_query "INSERT IGNORE INTO channels (
                    channel_id, handle, name, name_safe, created_epoch,
                    sub_count, vid_count, view_count, country,
                    custom_url, description, dir_path, image_url, banner_url
                  ) VALUES (
                    '$(sql_esc "${chanId}")',
                    NULLIF('$(sql_esc "${newHandle}")', ''),
                    '$(sql_esc "${newName}")',
                    '$(sql_esc "${newNameSafe}")',
                    ${initEpoch},
                    ${newSubs},
                    ${newVids},
                    ${newViews},
                    NULLIF('$(sql_esc "${newCountry}")', ''),
                    NULLIF('$(sql_esc "${newCustomUrl}")', ''),
                    NULLIF('$(sql_esc "${newDesc}")', ''),
                    '$(sql_esc "${newDirPath}")',
                    NULLIF('$(sql_esc "${newImgUrl}")', ''),
                    NULLIF('$(sql_esc "${newBannerUrl}")', '')
                  );"
        printOutput "3" "Created channel record for [${newName}] (${chanId})."
        return 0
    fi

    # Handle Channel Folder & Episode File Renaming on Disk
    local curVidDir vidMoved=0 vidSnapshotted=0 audMoved=0 audRetagged=0
    curVidDir="$(find "${VIDEO_DIR}" -maxdepth 1 -type d -name "*\[${chanId}\]" 2>/dev/null | head -n 1 || true)"
    if [[ -n "${curVidDir}" ]]; then
        local targetVidDir="${VIDEO_DIR}/${newDirPath}"
        if [[ "${curVidDir}" != "${targetVidDir}" ]]; then
            if [[ ! -w "${VIDEO_DIR}" ]]; then
                printOutput "2" "Video directory [${VIDEO_DIR}] is not writable -- Skipping rename of [${curVidDir##*/}]."
            elif [[ -e "${targetVidDir}" ]]; then
                printOutput "1" "Target video directory [${targetVidDir}] already exists -- Skipping rename to avoid nesting."
            else
                snapshot_channel_watch_status "${chanId}" "${showRk}"
                vidSnapshotted=1
                printOutput "3" "Renaming Video Channel Directory: [${curVidDir##*/}] -> [${newDirPath}]"
                if mv "${curVidDir}" "${targetVidDir}"; then
                    curVidDir="${targetVidDir}"
                    vidMoved=1
                else
                    printOutput "1" "Failed to rename video directory [${curVidDir}] -> [${targetVidDir}]."
                fi
            fi
        fi

        # Ensure all episode files inside Season folders start with "${newNameSafe} - S"
        while IFS= read -r epFile; do
            [[ -z "${epFile}" ]] && continue
            local epDir="${epFile%/*}"
            local epBase="${epFile##*/}"
            if [[ "${epBase}" =~ ^(.*)\ -\ (S[0-9]{4}E[0-9]{3,}\ -\ .*)$ ]]; then
                local curPrefix="${BASH_REMATCH[1]}"
                local restOfName="${BASH_REMATCH[2]}"
                local epDest="${epDir}/${newNameSafe} - ${restOfName}"
                if [[ "${curPrefix}" != "${newNameSafe}" ]]; then
                    if [[ ! -w "${epDir}" ]]; then
                        printOutput "2" "Season directory [${epDir}] is not writable -- Skipping rename of [${epBase}]."
                        continue
                    elif [[ -e "${epDest}" ]]; then
                        printOutput "1" "Target episode file [${epDest}] already exists -- Skipping rename of [${epBase}]."
                        continue
                    fi
                    if [[ "${vidSnapshotted}" -eq 0 ]]; then
                        snapshot_channel_watch_status "${chanId}" "${showRk}"
                        vidSnapshotted=1
                    fi
                    printOutput "3" "Renaming episode file for channel rename: [${epBase}] -> [${newNameSafe} - ${restOfName}]"
                    if mv "${epFile}" "${epDest}"; then
                        vidMoved=1
                    else
                        printOutput "1" "Failed to rename episode file [${epFile}] -> [${epDest}]."
                    fi
                fi
            fi
        done < <(find "${curVidDir}" -maxdepth 2 -not -path '*/.*' -type f -name "* - S[0-9][0-9][0-9][0-9]E*" 2>/dev/null || true)
    fi

    if [[ "${vidMoved}" -eq 1 ]]; then
        db_query "UPDATE channels SET video_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                  UPDATE media SET video_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                  UPDATE playlists p
                  JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                  JOIN media m ON pi.file_id = m.file_id
                  SET p.needs_plex_sync = 1
                  WHERE m.channel_id = '$(sql_esc "${chanId}")';"
        printOutput "3" "Cleared stale Plex video rating keys for [${newName}] (watch statuses preserved for next Plex sync)."
    fi

    local curAudDir
    curAudDir="$(find "${AUDIO_DIR}" -maxdepth 1 -type d -name "*\[${chanId}\]" 2>/dev/null | head -n 1 || true)"
    if [[ -n "${curAudDir}" ]]; then
        local targetAudDir="${AUDIO_DIR}/${newDirPath}"
        if [[ "${curAudDir}" != "${targetAudDir}" ]]; then
            if [[ ! -w "${AUDIO_DIR}" ]]; then
                printOutput "2" "Audio directory [${AUDIO_DIR}] is not writable -- Skipping rename of [${curAudDir##*/}]."
            elif [[ -e "${targetAudDir}" ]]; then
                printOutput "1" "Target audio directory [${targetAudDir}] already exists -- Skipping rename to avoid nesting."
            else
                printOutput "3" "Renaming Audio Artist Directory: [${curAudDir##*/}] -> [${newDirPath}]"
                if mv "${curAudDir}" "${targetAudDir}"; then
                    curAudDir="${targetAudDir}"
                    audMoved=1
                else
                    printOutput "1" "Failed to rename audio directory [${curAudDir}] -> [${targetAudDir}]."
                fi
            fi
        fi

        # Re-tag embedded audio ARTIST/ALBUMARTIST metadata whenever the channel renames
        if [[ "${audMoved}" -eq 1 || "${newName}" != "${oldName}" ]]; then
            retag_channel_audio_tracks "${chanId}" "${curAudDir}" "${newName}"
            if (( RETAGGED_ALBUM_COUNT > 0 )); then
                audRetagged=1
                if [[ "${audMoved}" -eq 0 ]]; then
                    printOutput "2" "Channel display name changed without folder rename -- If Plex keeps old artist grouping for [${newName}], run a quick Plex Dance on [${curAudDir##*/}]."
                fi
            fi
        fi
    fi

    if [[ "${audMoved}" -eq 1 || "${audRetagged}" -eq 1 ]]; then
        db_query "UPDATE channels SET audio_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                  UPDATE media SET album_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';
                  UPDATE playlists p
                  JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                  JOIN media m ON pi.file_id = m.file_id
                  SET p.needs_plex_sync = 1
                  WHERE m.channel_id = '$(sql_esc "${chanId}")';"
        printOutput "3" "Cleared stale Plex audio/album rating keys for [${newName}] and flagged audio playlists for re-sync."
    fi

    # Check, Archive & Update Channel Avatar (show.jpg / artist.jpg) and Banner (background.jpg)
    local showPosterUpdated=0
    local effectiveImgUrl="${newImgUrl:-${oldImgUrl}}"
    if [[ -n "${effectiveImgUrl}" ]] && is_valid_url "${effectiveImgUrl}"; then
        local imgChanged=0
        [[ -n "${newImgUrl}" && "${newImgUrl}" != "${oldImgUrl}" ]] && imgChanged=1

        if [[ -n "${curVidDir}" && -w "${curVidDir}" && ( "${imgChanged}" -eq 1 || ! -f "${curVidDir}/show.jpg" ) ]]; then
            if update_and_archive_artwork "${effectiveImgUrl}" "${curVidDir}/show.jpg" "${newName} show.jpg"; then
                [[ "${ARTWORK_UPDATED}" -eq 1 ]] && showPosterUpdated=1
            fi
        fi
        if [[ -n "${curAudDir}" && -w "${curAudDir}" && ( "${imgChanged}" -eq 1 || ! -f "${curAudDir}/artist.jpg" ) ]]; then
            update_and_archive_artwork "${effectiveImgUrl}" "${curAudDir}/artist.jpg" "${newName} artist.jpg" || true
        fi
    fi

    # Regenerate any missing, stale, or un-annotated SeasonYYYY.jpg posters from show.jpg
    if [[ -n "${curVidDir}" && -f "${curVidDir}/show.jpg" ]]; then
        sync_channel_season_posters "${curVidDir}" "${showPosterUpdated}"
    fi

    local effectiveBannerUrl="${newBannerUrl:-${oldBannerUrl}}"
    if [[ -n "${effectiveBannerUrl}" ]] && is_valid_url "${effectiveBannerUrl}"; then
        local bannerChanged=0
        [[ -n "${newBannerUrl}" && "${newBannerUrl}" != "${oldBannerUrl}" ]] && bannerChanged=1

        if [[ -n "${curVidDir}" && -w "${curVidDir}" && ( "${bannerChanged}" -eq 1 || ! -f "${curVidDir}/background.jpg" ) ]]; then
            update_and_archive_artwork "${effectiveBannerUrl}" "${curVidDir}/background.jpg" "${newName} background.jpg" || true
        fi
    fi

    # Persist updated channel metadata & statistics to MariaDB
    local sqlDesc=""
    [[ -n "${newDesc}" ]] && sqlDesc=", description = '$(sql_esc "${newDesc}")'"
    local sqlCountry=""
    [[ -n "${newCountry}" ]] && sqlCountry=", country = '$(sql_esc "${newCountry}")'"
    local sqlHandle=""
    [[ -n "${newHandle}" ]] && sqlHandle=", handle = '$(sql_esc "${newHandle}")'"
    local sqlCustom=""
    [[ -n "${newCustomUrl}" ]] && sqlCustom=", custom_url = '$(sql_esc "${newCustomUrl}")'"
    local sqlImg=""
    [[ -n "${newImgUrl}" ]] && sqlImg=", image_url = '$(sql_esc "${newImgUrl}")'"
    local sqlBan=""
    [[ -n "${newBannerUrl}" ]] && sqlBan=", banner_url = '$(sql_esc "${newBannerUrl}")'"
    local sqlJoined=""
    (( newJoinedEpoch >= 1104537600 )) && sqlJoined=", created_epoch = ${newJoinedEpoch}"
    local sqlStats=""
    (( newSubs > 0 )) && sqlStats+=", sub_count = ${newSubs}"
    (( newVids > 0 )) && sqlStats+=", vid_count = ${newVids}"
    (( newViews > 0 )) && sqlStats+=", view_count = ${newViews}"

    db_query "UPDATE channels SET
                name = '$(sql_esc "${newName}")',
                name_safe = '$(sql_esc "${newNameSafe}")',
                dir_path = '$(sql_esc "${newDirPath}")',
                updated_at = NOW()
                ${sqlDesc}${sqlCountry}${sqlHandle}${sqlCustom}${sqlImg}${sqlBan}${sqlJoined}${sqlStats}
              WHERE channel_id = '$(sql_esc "${chanId}")';"

    printOutput "3" "Channel [${newName}] (${chanId}) metadata verified (subs=${newSubs}, videos=${newVids}, views=${newViews}${newCountry:+, country=${newCountry}})."
}

################################################################################
# Refresh a single playlist's metadata (title, description, image_url)
################################################################################
function update_single_playlist {
    local plId="${1}"
    assert_valid playlist_id "${plId}" "plId" || return 1

    local curRow
    curRow="$(db_query "SELECT title,
                               COALESCE(NULLIF(description, ''), 'none'),
                               COALESCE(NULLIF(image_url, ''), 'none')
                        FROM playlists WHERE playlist_id = '$(sql_esc "${plId}")' LIMIT 1;")"
    [[ -z "${curRow}" ]] && return 0

    local oldTitle oldDesc oldImg
    IFS=$'\t' read -r oldTitle oldDesc oldImg <<<"${curRow}"
    [[ "${oldDesc}" == "none" ]] && oldDesc=""
    [[ "${oldImg}" == "none" ]] && oldImg=""

    printOutput "3" "Refreshing playlist metadata for [${oldTitle}] (${plId})..."
    local plJson
    plJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings -J --flat-playlist --playlist-items 0 \
        "https://www.youtube.com/playlist?list=${plId}" 2>/dev/null || true)"
    [[ -z "${plJson}" ]] && return 0

    local newTitle newDesc newImg
    newTitle="$(jq -r '.title // empty' <<<"${plJson}")"
    newDesc="$(jq -r '.description // empty' <<<"${plJson}")"
    newImg="$(jq -r '[.thumbnails[]? | .url] | last // empty' <<<"${plJson}")"
    [[ -z "${newTitle}" ]] && newTitle="${oldTitle}"

    local cleanOldDesc
    cleanOldDesc="$(unescape_db_text "${oldDesc}")"

    if [[ "${newTitle}" != "${oldTitle}" || "${newDesc}" != "${cleanOldDesc}" || ( -n "${newImg}" && "${newImg}" != "${oldImg}" ) ]]; then
        db_query "UPDATE playlists SET
                    title = '$(sql_esc "${newTitle}")',
                    description = NULLIF('$(sql_esc "${newDesc}")', ''),
                    image_url = COALESCE(NULLIF('$(sql_esc "${newImg}")', ''), image_url),
                    needs_plex_sync = 1
                  WHERE playlist_id = '$(sql_esc "${plId}")';"
        printOutput "3" "Updated playlist [${newTitle}] (${plId}) and flagged for Plex sync."
    fi
}

################################################################################
# Refresh a single video's metadata (title, description, thumb, availability)
################################################################################
function update_single_video {
    local ytId="${1}"
    assert_valid yt_id "${ytId}" "ytId" || return 1

    local mRow
    mRow="$(db_query "SELECT m.channel_id, m.title, m.title_safe,
                             COALESCE(NULLIF(m.description, ''), 'none'),
                             COALESCE(NULLIF(m.thumbnail_url, ''), 'none'),
                             m.media_type, m.is_available, m.upload_epoch, m.upload_year, m.year_index,
                             m.video_status, m.audio_status,
                             COALESCE(m.video_rating_key, 0),
                             c.dir_path, c.name, c.name_safe
                      FROM media m
                      JOIN channels c ON m.channel_id = c.channel_id
                      WHERE m.file_id = '$(sql_esc "${ytId}")' LIMIT 1;")"
    if [[ -z "${mRow}" ]]; then
        printOutput "1" "Video [${ytId}] not found in database."
        return 1
    fi

    local chanId oldTitle oldTitleSafe oldDesc oldThumb oldType oldAvail vEpoch vYear vIdx vStat aStat vRk cPath cName cNameSafe
    IFS=$'\t' read -r chanId oldTitle oldTitleSafe oldDesc oldThumb oldType oldAvail vEpoch vYear vIdx vStat aStat vRk cPath cName cNameSafe <<<"${mRow}"
    is_valid_uint "${vEpoch}" || vEpoch=0
    [[ "${oldDesc}" == "none" ]] && oldDesc=""
    [[ "${oldThumb}" == "none" ]] && oldThumb=""
    [[ "${oldTitle}" == *'\'* ]] && oldTitle="$(unescape_db_text "${oldTitle}")"
    [[ "${oldTitleSafe}" == *'\'* ]] && oldTitleSafe="$(unescape_db_text "${oldTitleSafe}")"
    [[ "${cName}" == *'\'* ]] && cName="$(unescape_db_text "${cName}")"
    [[ "${cNameSafe}" == *'\'* ]] && cNameSafe="$(unescape_db_text "${cNameSafe}")"
    VIDEO_RATE_LIMITED=0

    printOutput "3" "Refreshing video metadata for [${ytId}] (${oldTitle})..."

    local errFile="${tmpDir}/yt_err_${ytId}.log"
    local vidJson dlpErr=""
    vidJson="$(yt-dlp "${COOKIE_OPTS[@]}" --no-warnings --skip-download --dump-json \
        "https://www.youtube.com/watch?v=${ytId}" 2>"${errFile}" || true)"
    [[ -f "${errFile}" ]] && dlpErr="$(cat "${errFile}")"
    rm -f "${errFile}"

    if [[ -z "${vidJson}" ]]; then
        if grep -Eiq "Private video|Video unavailable|video is unavailable|has been removed|account associated with this video has been terminated|This video is no longer available|recording is not available|copyright claim|Join this channel|members-only" <<<"${dlpErr}"; then
            if [[ "${oldAvail}" -eq 1 ]]; then
                printOutput "2" "Video [${ytId}] confirmed unavailable/private upstream -- Marking is_available = 0."
                log_media_history "${ytId}" "is_available" "1" "0"
                db_query "UPDATE media SET is_available = 0 WHERE file_id = '$(sql_esc "${ytId}")';"
            fi
            if [[ "${vStat}" == "waiting" || "${vStat}" == "processing" ]]; then
                printOutput "2" "Marking unavailable ${vStat} video [${ytId}] as skipped."
                log_media_history "${ytId}" "video_status" "${vStat}" "skipped"
                db_query "UPDATE media SET video_status = 'skipped', video_error = 'Unavailable upstream during metadata refresh' WHERE file_id = '$(sql_esc "${ytId}")';"
            fi
        else
            if grep -Eiq "HTTP Error 429|Too Many Requests|Sign in to confirm" <<<"${dlpErr}"; then
                VIDEO_RATE_LIMITED=1
            fi
            local errSnippet=""
            errSnippet="$(tr '\r\n' '  ' <<<"${dlpErr}" | head -c 240)"
            printOutput "2" "Transient/unknown lookup failure for [${ytId}]${errSnippet:+ (${errSnippet})} -- Leaving is_available unchanged."
        fi
        return 0
    fi

    if [[ "${oldAvail}" -eq 0 ]]; then
        log_media_history "${ytId}" "is_available" "0" "1"
        db_query "UPDATE media SET is_available = 1 WHERE file_id = '$(sql_esc "${ytId}")';"
    fi

    local newTitle newTitleSafe newDesc newThumb liveStatus mediaType availability ageLimit
    newTitle="$(jq -r '.title // empty' <<<"${vidJson}")"
    [[ -z "${newTitle}" ]] && return 0
    newTitleSafe="$(makeSafe "${newTitle}")"
    [[ -z "${newTitleSafe}" ]] && newTitleSafe="${ytId}"
    newDesc="$(jq -r '.description // empty' <<<"${vidJson}")"
    liveStatus="$(jq -r '.live_status // "not_live"' <<<"${vidJson}")"
    mediaType="$(jq -r '.media_type // "video"' <<<"${vidJson}")"
    availability="$(jq -r '.availability // "public"' <<<"${vidJson}")"
    ageLimit="$(jq -r '.age_limit // 0' <<<"${vidJson}")"
    is_valid_uint "${ageLimit}" || ageLimit=0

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

    if getBestThumbnailUrl "${ytId}"; then
        newThumb="${bestThumbUrl}"
    else
        newThumb="$(jq -r '.thumbnail // empty' <<<"${vidJson}")"
        newThumb="${newThumb%\?*}"
    fi

    # Resolve waiting/processing items against enabled source rules once no longer live
    if [[ "${vStat}" == "waiting" || "${vStat}" == "processing" ]]; then
        if [[ "${dbMediaType}" != "live" ]]; then
            local rulesLine=""
            if rulesLine="$(get_effective_rules "${ytId}")"; then
                local effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags
                IFS=$'\t' read -r effRes effWatched effShorts effLive effSubs effSbVid effSbVidReq effSbVidFlags effAudioFmt effSbAud effSbAudReq effSbAudFlags _ <<<"${rulesLine}"

                local newVStat="queued" newVErr=""
                if [[ "${effRes}" == "none" ]]; then
                    newVStat="skipped"
                    newVErr="Video resolution set to none"
                elif [[ "${dbMediaType}" == "members_only" ]]; then
                    newVStat="skipped"
                    newVErr="Members-only video"
                elif [[ "${dbMediaType}" == "normal_private" || "${dbMediaType}" == "short_private" ]]; then
                    newVStat="skipped"
                    newVErr="Private video"
                elif [[ ("${dbMediaType}" == "short" || "${dbMediaType}" == "short_age_gated") && "${effShorts}" -eq 0 ]]; then
                    newVStat="skipped"
                    newVErr="Shorts not allowed by source rules"
                elif [[ "${dbMediaType}" == "waslive" && "${effLive}" -eq 0 ]]; then
                    newVStat="skipped"
                    newVErr="Live broadcasts not allowed by source rules"
                fi

                local nowEp sbCacheKey="" sbCacheRc="" vSbRc aSbRc
                nowEp="$(date +%s)"
                if [[ "${newVStat}" == "queued" && "${effSbVid}" != "disable" && "${effSbVidReq}" -eq 1 && $(( nowEp - vEpoch )) -le 1209600 ]]; then
                    vSbRc=0
                    check_sponsorblock_segments "${ytId}" "${effSbVidFlags}" "${effSbVid}" || vSbRc=$?
                    sbCacheKey="${effSbVid}:${effSbVidFlags}"
                    sbCacheRc="${vSbRc}"
                    if (( vSbRc == 1 )); then
                        newVStat="sb_wait"
                        newVErr="Waiting for SponsorBlock segments"
                    elif (( vSbRc != 0 )); then
                        newVStat="sb_wait"
                        newVErr="SponsorBlock API unavailable (retrying)"
                    fi
                fi

                local newAStat="${aStat}" sqlAudErr=""
                if [[ "${effAudioFmt}" != "none" && "${aStat}" == "none" ]]; then
                    if [[ "${dbMediaType}" == "video" || "${dbMediaType}" == "video_age_gated" ]] \
                       || [[ ("${dbMediaType}" == "short" || "${dbMediaType}" == "short_age_gated") && "${effShorts}" -eq 1 ]] \
                       || [[ "${dbMediaType}" == "waslive" && "${effLive}" -eq 1 ]]; then
                        newAStat="queued"
                        sqlAudErr=", audio_error = NULL"
                        if [[ "${effSbAud}" == "remove" && "${effSbAudReq}" -eq 1 && $(( nowEp - vEpoch )) -le 1209600 ]]; then
                            if [[ "${sbCacheKey}" == "remove:${effSbAudFlags}" && -n "${sbCacheRc}" ]]; then
                                aSbRc="${sbCacheRc}"
                            else
                                aSbRc=0
                                check_sponsorblock_segments "${ytId}" "${effSbAudFlags}" "remove" || aSbRc=$?
                            fi
                            if (( aSbRc == 1 )); then
                                newAStat="sb_wait"
                                sqlAudErr=", audio_error = 'Waiting for SponsorBlock segments'"
                            elif (( aSbRc != 0 )); then
                                newAStat="sb_wait"
                                sqlAudErr=", audio_error = 'SponsorBlock API unavailable (retrying)'"
                            fi
                        fi
                    fi
                fi

                printOutput "3" "Previously ${vStat} item [${ytId}] (${dbMediaType}) resolved -> video: [${newVStat}], audio: [${newAStat}]"
                log_media_history "${ytId}" "media_type" "${oldType}" "${dbMediaType}"
                log_media_history "${ytId}" "video_status" "${vStat}" "${newVStat}"
                db_query "UPDATE media SET
                            media_type = '${dbMediaType}',
                            video_status = '${newVStat}',
                            video_error = NULLIF('$(sql_esc "${newVErr}")', ''),
                            audio_status = '${newAStat}'
                            ${sqlAudErr}
                          WHERE file_id = '$(sql_esc "${ytId}")';"
                oldType="${dbMediaType}"
                vStat="${newVStat}"
                aStat="${newAStat}"
            else
                printOutput "4" "No enabled source linked for [${ytId}] -- Leaving video_status [${vStat}] unchanged."
            fi
        fi
    fi

    local metaChanged=0 vidRenamedOnDisk=0 audRenamedOnDisk=0 thumbChanged=0
    local seasonDir="${VIDEO_DIR}/${cPath}/Season ${vYear}"

    # Check Media Type change (e.g. newly age-gated or reclassified)
    if [[ "${dbMediaType}" != "${oldType}" ]]; then
        printOutput "3" "Media type changed for [${ytId}]: [${oldType}] -> [${dbMediaType}]"
        log_media_history "${ytId}" "media_type" "${oldType}" "${dbMediaType}"
        metaChanged=1
    fi

    # Check Title change & rename/re-tag on-disk files if downloaded
    if [[ "${newTitle}" != "${oldTitle}" ]]; then
        printOutput "3" "Title changed for [${ytId}]: [${oldTitle}] -> [${newTitle}]"
        log_media_history "${ytId}" "title" "${oldTitle}" "${newTitle}"
        metaChanged=1

        if [[ "${vStat}" == "downloaded" && "${newTitleSafe}" != "${oldTitleSafe}" && -d "${seasonDir}" ]]; then
            if [[ ! -w "${seasonDir}" ]]; then
                printOutput "2" "Season directory [${seasonDir}] is not writable -- Skipping rename of [${ytId}]."
            else
                local epSnapDone=0
                while IFS= read -r fMatch; do
                    [[ -z "${fMatch}" ]] && continue
                    local fName="${fMatch##*/}"
                    local suffix="${fName##*\[*${ytId}\]}"
                    local bracketTag="[${ytId}]"
                    [[ "${fName}" == *"[_${ytId}]"* ]] && bracketTag="[_${ytId}]"
                    local destFile="${seasonDir}/${cNameSafe} - S${vYear}E$(printf '%03d' "${vIdx}") - ${newTitleSafe} ${bracketTag}${suffix}"
                    if [[ "${fMatch}" != "${destFile}" ]]; then
                        if [[ -e "${destFile}" ]]; then
                            printOutput "1" "Target video file [${destFile}] already exists -- Skipping rename of [${fName}]."
                            continue
                        fi
                        if [[ "${epSnapDone}" -eq 0 ]]; then
                            snapshot_episode_watch_status "${ytId}" "${vRk}"
                            epSnapDone=1
                        fi
                        if mv "${fMatch}" "${destFile}"; then
                            vidRenamedOnDisk=1
                            printOutput "3" "Renamed video file on disk: [${fName}] -> [${destFile##*/}]"
                        else
                            printOutput "1" "Failed to rename video file [${fName}] -> [${destFile##*/}]."
                        fi
                    fi
                done < <(find "${seasonDir}" -maxdepth 1 -type f \( -name "*\[${ytId}\]*" -o -name "*\[_${ytId}\]*" \) 2>/dev/null || true)
            fi
        fi

        if [[ "${aStat}" == "downloaded" && -d "${AUDIO_DIR}/${cPath}" ]]; then
            local oldAlbDir
            oldAlbDir="$(find "${AUDIO_DIR}/${cPath}" -maxdepth 1 -type d \( -name "*\[${ytId}\]" -o -name "*\[_${ytId}\]" \) 2>/dev/null | head -n 1 || true)"
            if [[ -n "${oldAlbDir}" ]]; then
                local verSuffix=""
                if [[ "${oldAlbDir##*/}" =~ (,\ Version\ [0-9]+)\ \( ]]; then
                    verSuffix="${BASH_REMATCH[1]}"
                fi
                local targetAlbDir="${oldAlbDir}"
                if [[ "${newTitleSafe}" != "${oldTitleSafe}" ]]; then
                    local newAlbDir="${AUDIO_DIR}/${cPath}/${newTitleSafe}${verSuffix} (${vYear}) [${ytId}]"
                    if [[ "${oldAlbDir}" != "${newAlbDir}" ]]; then
                        if [[ ! -w "${AUDIO_DIR}/${cPath}" ]]; then
                            printOutput "2" "Audio artist directory [${AUDIO_DIR}/${cPath}] is not writable -- Skipping album rename."
                        elif [[ -e "${newAlbDir}" ]]; then
                            printOutput "1" "Target audio album directory [${newAlbDir}] already exists -- Skipping rename."
                        elif mv "${oldAlbDir}" "${newAlbDir}"; then
                            targetAlbDir="${newAlbDir}"
                            audRenamedOnDisk=1
                            printOutput "3" "Renamed audio album folder on disk -> [${newAlbDir##*/}]"
                        else
                            printOutput "1" "Failed to rename audio album folder [${oldAlbDir}] -> [${newAlbDir}]."
                        fi
                    fi
                    if [[ -w "${targetAlbDir}" ]]; then
                        local singleExt
                        for singleExt in opus mp3; do
                            if [[ -f "${targetAlbDir}/01 - ${oldTitleSafe}.${singleExt}" && ! -e "${targetAlbDir}/01 - ${newTitleSafe}.${singleExt}" ]]; then
                                if mv "${targetAlbDir}/01 - ${oldTitleSafe}.${singleExt}" "${targetAlbDir}/01 - ${newTitleSafe}.${singleExt}"; then
                                    audRenamedOnDisk=1
                                fi
                            fi
                        done
                    fi
                fi
                if retag_audio_album "${targetAlbDir}" "${cName}" "${newTitle}" "${vYear}"; then
                    audRenamedOnDisk=1
                    printOutput "3" "Updated embedded audio tags for renamed album [${ytId}]."
                fi
            fi
        fi
    fi

    # Check Description change (unescape MariaDB batch \n before comparing)
    local cleanOldDesc
    cleanOldDesc="$(unescape_db_text "${oldDesc}")"
    if [[ "${newDesc}" != "${cleanOldDesc}" ]]; then
        printOutput "3" "Description updated for [${ytId}]."
        log_media_history "${ytId}" "description" "${cleanOldDesc}" "${newDesc}"
        metaChanged=1
    fi

    # Check Thumbnail URL change
    if [[ -n "${newThumb}" && "${newThumb}" != "${oldThumb}" ]]; then
        log_media_history "${ytId}" "thumbnail_url" "${oldThumb}" "${newThumb}"
        metaChanged=1
        thumbChanged=1
    fi

    # Refresh on-disk episode thumbnail / album cover if thumbnail changed or file is missing
    local effectiveThumb="${newThumb:-${oldThumb}}"
    if [[ -n "${effectiveThumb}" ]] && is_valid_url "${effectiveThumb}"; then
        if [[ "${vStat}" == "downloaded" && -d "${seasonDir}" && -w "${seasonDir}" ]]; then
            local vidFile
            vidFile="$(find "${seasonDir}" -maxdepth 1 -type f \( -iname "*\[${ytId}\].mp4" -o -iname "*\[${ytId}\].mkv" -o -iname "*\[${ytId}\].webm" -o -iname "*\[_${ytId}\].mp4" -o -iname "*\[_${ytId}\].mkv" -o -iname "*\[_${ytId}\].webm" \) 2>/dev/null | head -n 1 || true)"
            if [[ -n "${vidFile}" ]]; then
                local epThumbPath="${vidFile%.*}.jpg"
                if [[ "${thumbChanged}" -eq 1 || ! -f "${epThumbPath}" ]]; then
                    update_and_archive_artwork "${effectiveThumb}" "${epThumbPath}" "${ytId} thumbnail" || true
                fi
            fi
        fi

        if [[ "${aStat}" == "downloaded" && -d "${AUDIO_DIR}/${cPath}" ]]; then
            local albDir
            albDir="$(find "${AUDIO_DIR}/${cPath}" -maxdepth 1 -type d \( -name "*\[${ytId}\]" -o -name "*\[_${ytId}\]" \) 2>/dev/null | head -n 1 || true)"
            if [[ -n "${albDir}" && -w "${albDir}" && ( "${thumbChanged}" -eq 1 || ! -f "${albDir}/cover.jpg" ) ]]; then
                local tmpCov="${tmpDir}/cov_${ytId}.jpg"
                if callCurlDownload "${effectiveThumb}" "${tmpCov}" && is_valid_image_file "${tmpCov}"; then
                    local cropDim
                    cropDim="$(identify -format '%[fx:min(w,h)]x%[fx:min(w,h)]' "${tmpCov}" 2>/dev/null || echo "")"
                    if [[ -n "${cropDim}" ]]; then
                        convert "${tmpCov}" -gravity center -crop "${cropDim}+0+0" +repage "${albDir}/cover.jpg" 2>/dev/null || mv "${tmpCov}" "${albDir}/cover.jpg"
                    else
                        mv "${tmpCov}" "${albDir}/cover.jpg"
                    fi
                    rm -f "${tmpCov}"
                    printOutput "3" "Updated album cover.jpg for [${ytId}]."
                else
                    rm -f "${tmpCov}"
                fi
            fi
        fi
    fi

    if [[ "${metaChanged}" -eq 1 ]]; then
        local rkClear=""
        [[ "${vidRenamedOnDisk}" -eq 1 ]] && rkClear+=", video_rating_key = NULL"
        [[ "${audRenamedOnDisk}" -eq 1 ]] && rkClear+=", album_rating_key = NULL"
        db_query "UPDATE media SET
                    title = '$(sql_esc "${newTitle}")',
                    title_safe = '$(sql_esc "${newTitleSafe}")',
                    description = '$(sql_esc "${newDesc}")',
                    thumbnail_url = NULLIF('$(sql_esc "${newThumb}")', ''),
                    media_type = '${dbMediaType}'
                    ${rkClear}
                  WHERE file_id = '$(sql_esc "${ytId}")';"
        if [[ "${vidRenamedOnDisk}" -eq 1 || "${audRenamedOnDisk}" -eq 1 ]]; then
            db_query "UPDATE playlists p
                      JOIN playlist_items pi ON p.playlist_id = pi.playlist_id
                      SET p.needs_plex_sync = 1
                      WHERE pi.file_id = '$(sql_esc "${ytId}")' AND pi.is_present = 1;"
        fi
    else
        printOutput "4" "No metadata changes detected for [${ytId}]."
    fi
}

################################################################################
# Refresh metadata for a configured source (channel, playlist, or single video)
################################################################################
function update_source_metadata {
    local sId="${1}"
    assert_valid uint "${sId}" "source_id" || return 1

    local sRow
    sRow="$(db_query "SELECT name, source_type, target_id FROM sources WHERE source_id = ${sId} LIMIT 1;")"
    if [[ -z "${sRow}" ]]; then
        printOutput "1" "Source #${sId} not found."
        return 1
    fi

    local sName sType sTarget
    IFS=$'\t' read -r sName sType sTarget <<<"${sRow}"
    printOutput "3" "Refreshing metadata for Source #${sId} [${sName}] (${sType}: ${sTarget})..."

    case "${sType}" in
        channel)
            update_single_channel "${sTarget}"
            ;;
        video)
            update_single_video "${sTarget}"
            local cId
            cId="$(db_query "SELECT channel_id FROM media WHERE file_id = '$(sql_esc "${sTarget}")' LIMIT 1;")"
            if is_valid_channel_id "${cId}"; then
                update_single_channel "${cId}"
            fi
            ;;
        playlist)
            update_single_playlist "${sTarget}"
            local plChans=()
            readarray -t plChans < <(db_query "SELECT DISTINCT m.channel_id
                                               FROM media_sources ms
                                               JOIN media m ON ms.file_id = m.file_id
                                               WHERE ms.source_id = ${sId}
                                               ORDER BY m.channel_id ASC;")
            for c in "${plChans[@]}"; do
                [[ -z "${c}" ]] && continue
                update_single_channel "${c}"
            done
            ;;
    esac
}

################################################################################
# Main Dispatch
################################################################################
if [[ "${TARGET}" =~ ^source:([0-9]+)$ ]]; then
    update_source_metadata "${BASH_REMATCH[1]}"
elif is_valid_channel_id "${TARGET}"; then
    update_single_channel "${TARGET}"
elif is_valid_yt_id "${TARGET}"; then
    update_single_video "${TARGET}"
    if [[ "${EXTRA_FLAG}" == "--with-channel" ]]; then
        cId="$(db_query "SELECT channel_id FROM media WHERE file_id = '$(sql_esc "${TARGET}")' LIMIT 1;")"
        if is_valid_channel_id "${cId}"; then
            update_single_channel "${cId}"
        fi
    fi
elif is_valid_playlist_id "${TARGET}"; then
    update_single_playlist "${TARGET}"
elif [[ "${TARGET}" == "all" ]]; then
    printOutput "3" "${colorBlue}############### Refreshing All Active Channels, Playlists & Tracked Media ###############${colorReset}"

    chans=()
    readarray -t chans < <(db_query "SELECT c.channel_id
                                     FROM channels c
                                     WHERE EXISTS (
                                         SELECT 1 FROM sources s
                                         WHERE s.source_type = 'channel' AND s.target_id = c.channel_id AND s.enabled = 1
                                     )
                                     OR EXISTS (
                                         SELECT 1 FROM media m
                                         JOIN media_sources ms ON m.file_id = ms.file_id
                                         JOIN sources s ON ms.source_id = s.source_id
                                         WHERE m.channel_id = c.channel_id AND s.enabled = 1
                                     )
                                     ORDER BY c.name ASC;")
    for c in "${chans[@]}"; do
        [[ -z "${c}" ]] && continue
        update_single_channel "${c}"
    done

    pls=()
    readarray -t pls < <(db_query "SELECT p.playlist_id
                                   FROM playlists p
                                   JOIN sources s ON p.source_id = s.source_id
                                   WHERE s.enabled = 1
                                   ORDER BY p.title ASC;")
    for p in "${pls[@]}"; do
        [[ -z "${p}" ]] && continue
        update_single_playlist "${p}"
    done

    vids=()
    readarray -t vids < <(db_query "SELECT DISTINCT m.file_id
                                    FROM media m
                                    JOIN media_sources ms ON m.file_id = ms.file_id
                                    JOIN sources s ON ms.source_id = s.source_id
                                    WHERE s.enabled = 1
                                      AND (m.video_status IN ('downloaded', 'waiting', 'processing')
                                           OR m.audio_status = 'downloaded')
                                    ORDER BY m.upload_epoch DESC;")
    if [[ "${#vids[@]}" -gt 0 && -n "${vids[0]:-}" ]]; then
        printOutput "3" "Refreshing video metadata for [${#vids[@]}] downloaded/waiting/processing item(s)..."
        vCount=0
        consecRateLimits=0
        for v in "${vids[@]}"; do
            [[ -z "${v}" ]] && continue
            (( ++vCount ))
            update_single_video "${v}"
            if [[ "${VIDEO_RATE_LIMITED:-0}" -eq 1 ]]; then
                (( ++consecRateLimits ))
                if (( consecRateLimits >= 5 )); then
                    printOutput "1" "Hit 5 consecutive upstream rate-limit responses during metadata refresh -- Stopping remaining video lookups."
                    break
                fi
                printOutput "2" "Upstream rate-limit detected (${consecRateLimits}/5) -- Backing off 60s before next video..."
                sleep 60
            else
                consecRateLimits=0
                (( vCount < ${#vids[@]} )) && sleep 2
            fi
        done
    fi

    printOutput "3" "Full metadata refresh complete."
else
    printOutput "1" "Usage: updater.bash <channel_id|file_id|playlist_id|source:id|all>"
    exit 1
fi