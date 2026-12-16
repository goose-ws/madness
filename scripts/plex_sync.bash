#!/usr/bin/env bash
set -uo pipefail

################################################################################
# scripts/plex_sync.bash
# Synchronizes M.A.D.N.E.S.S. MariaDB state with Plex Media Server:
#   1. Triggers targeted library scans only when needed and waits for completion
#   2. Matches TV Shows (Channels) & locks show metadata + rich stats + artwork
#   3. Matches Episodes by [FILE_ID] path tag, locks metadata + thumb & scrobbles
#   4. Matches Music Artists & Albums (lazy bulk index), locks metadata + artwork
#   5. Diff-syncs Video & Audio Playlists (order-preserving) + posters
#
# Usage:
#   plex_sync.bash [incremental|full|full-art|<channel_id>|<file_id>|<playlist_id>] [--force-art]
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/common.bash"
init_env

MODE="${1:-incremental}"
FORCE_ART=0
[[ "${2:-}" == "--force-art" ]] && FORCE_ART=1

SINGLE_CHAN_MODE=0
SINGLE_YT_MODE=0
SINGLE_PL_MODE=0
TARGET_CHAN_ID=""
TARGET_YT_ID=""
TARGET_PL_ID=""

if [[ "${MODE}" == "incremental" || "${MODE}" == "full" ]]; then
    :
elif [[ "${MODE}" == "full-art" || "${MODE}" == "full:art" ]]; then
    MODE="full"
    FORCE_ART=1
elif [[ "${MODE}" == "--force-art" ]]; then
    MODE="incremental"
    FORCE_ART=1
elif is_valid_channel_id "${MODE}"; then
    SINGLE_CHAN_MODE=1
    TARGET_CHAN_ID="${MODE}"
elif is_valid_yt_id "${MODE}"; then
    SINGLE_YT_MODE=1
    TARGET_YT_ID="${MODE}"
elif is_valid_playlist_id "${MODE}"; then
    SINGLE_PL_MODE=1
    TARGET_PL_ID="${MODE}"
else
    printOutput "1" "Usage: plex_sync.bash [incremental|full|full-art|<channel_id>|<file_id>|<playlist_id>] [--force-art]"
    exit 1
fi

PLEX_SCHEME="$(get_setting "plex_scheme" "https")"
PLEX_HOST="$(get_setting "plex_host" "plex")"
PLEX_PORT="$(get_setting "plex_port" "32400")"
PLEX_TOKEN="$(get_setting "plex_token" "")"
PLEX_MACHINE_ID="$(get_setting "plex_machine_id" "")"
PLEX_VID_LIB="$(get_setting "plex_video_library_id" "")"
PLEX_AUD_LIB="$(get_setting "plex_audio_library_id" "")"

if [[ -z "${PLEX_TOKEN}" || "${PLEX_TOKEN}" == "NULL" ]]; then
    printOutput "2" "Plex token is not configured in settings ('plex_token'). Skipping Plex sync."
    exit 0
fi

PLEX_BASE_URL="${PLEX_SCHEME}://${PLEX_HOST}:${PLEX_PORT}"
PLEX_HTTP_CODE="000"
VID_SCANNED=0
AUD_SCANNED=0
ART_UPLOADED=0
ART_FAILED=0

################################################################################
# Plex HTTP API, Artwork & Text Encoding Helpers
################################################################################
function plex_api {
    local method="${1}"
    local endpoint="${2}"
    shift 2 || true

    local fullUrl="${PLEX_BASE_URL}${endpoint}"
    local respFile="${tmpDir}/plex_api_${$}_${RANDOM}.tmp"
    local httpCode=""

    httpCode="$(curl -skL -m 60 -X "${method}" \
        -H "Accept: application/json" \
        -H "X-Plex-Token: ${PLEX_TOKEN}" \
        -o "${respFile}" -w "%{http_code}" \
        "$@" \
        "${fullUrl}" 2>/dev/null)" || true
    [[ "${httpCode}" =~ ^[0-9]{3}$ ]] || httpCode="000"
    PLEX_HTTP_CODE="${httpCode}"

    if [[ "${httpCode}" == 2* ]]; then
        [[ -s "${respFile}" ]] && cat "${respFile}"
        rm -f "${respFile}"
        return 0
    fi

    if [[ "${PLEX_API_QUIET:-0}" -ne 1 ]]; then
        local safeEp="${endpoint%%\?*}"
        printOutput "2" "Plex API ${method} [${safeEp}] returned HTTP ${httpCode}." >&2
    fi
    rm -f "${respFile}"
    return 1
}

function plex_put_metadata {
    local endpoint="${1}"
    local baseParams="${2}"
    local sumEnc="${3:-}"
    local includeReview="${4:-0}"

    local params="${baseParams}&summary.value=${sumEnc}&summary.locked=1"
    if (( includeReview == 1 )); then
        params+="&review.value=${sumEnc}&review.locked=1"
    fi

    if plex_api PUT "${endpoint}?${params}" >/dev/null; then
        return 0
    fi
    [[ "${PLEX_HTTP_CODE}" == "414" ]] && return 14
    return 1
}

# Uploads local artwork to Plex when missing, forced (new item / target / --force-art),
# or newer than Plex's pre-sync updatedAt (with a 5-minute cushion for recent scans).
function maybe_upload_plex_art {
    local rk="${1}"
    local kind="${2}"          # 'posters' or 'arts'
    local filePath="${3}"
    local curPlexVal="${4:-}"
    local plexUpdated="${5:-0}"
    local forceUpload="${6:-0}"

    is_valid_uint "${rk}" && (( rk > 0 )) || return 0
    [[ -n "${filePath}" && -f "${filePath}" ]] || return 0
    [[ "${curPlexVal}" == "-" ]] && curPlexVal=""
    is_valid_uint "${plexUpdated}" || plexUpdated=0

    local doUpload=0
    if (( FORCE_ART == 1 || forceUpload == 1 )) || [[ -z "${curPlexVal}" ]]; then
        doUpload=1
    else
        local fileMtime
        fileMtime="$(stat -c '%Y' "${filePath}" 2>/dev/null || echo 0)"
        is_valid_uint "${fileMtime}" || fileMtime=0
        if (( fileMtime > 0 && (plexUpdated == 0 || fileMtime + 300 >= plexUpdated) )); then
            doUpload=1
        fi
    fi
    (( doUpload == 0 )) && return 0

    is_valid_image_file "${filePath}" || return 0

    local ctype="image/jpeg"
    case "${filePath##*.}" in
        png|PNG)   ctype="image/png" ;;
        webp|WEBP) ctype="image/webp" ;;
    esac

    if plex_api POST "/library/metadata/${rk}/${kind}" -H "Content-Type: ${ctype}" --data-binary "@${filePath}" >/dev/null; then
        (( ++ART_UPLOADED ))
        return 0
    fi
    (( ++ART_FAILED ))
    return 1
}

function unesc_if_needed {
    local val="${1:-}"
    if [[ "${val}" == *'\'* ]]; then
        unescape_db_text "${val}"
    else
        printf "%s" "${val}"
    fi
}

# Single-pass unescapes MariaDB batch-mode sequences, optionally appends a footer URL,
# trims the body so the URL-encoded string stays within maxEncoded (avoiding HTTP 414),
# and outputs the URI-encoded result.
function plex_encode_summary {
    local rawText="${1:-}"
    local appendUrl="${2:-}"
    local maxEncoded="${3:-6000}"

    [[ "${rawText}" == "none" ]] && rawText=""
    [[ -n "${rawText}" && "${rawText}" == *'\'* ]] && rawText="$(unescape_db_text "${rawText}")"
    is_valid_uint "${maxEncoded}" || maxEncoded=6000

    jq -rn --arg txt "${rawText}" --arg url "${appendUrl}" --argjson maxLen "${maxEncoded}" '
        def fit($s; $budget):
            if $budget <= 12 then ""
            elif ($s | @uri | length) <= $budget then $s
            else
                {lo: 0, hi: ($s | length)}
                | until(.hi - .lo <= 1;
                    (((.lo + .hi) / 2) | floor) as $m
                    | if ((($s[0:$m]) + "...") | @uri | length) <= $budget
                      then .lo = $m else .hi = $m end)
                | ($s[0:.lo] + "...")
            end;
        ($txt | sub("^\\s+"; "") | sub("\\s+$"; "")) as $clean
        | if ($url != "") then
            (($url | @uri | length) + 6) as $footerLen
            | if ($clean == "" or $footerLen >= $maxLen) then
                ($url | @uri)
              else
                fit($clean; ($maxLen - $footerLen)) as $body
                | (if $body != "" then ($body + "\n\n" + $url) else $url end) | @uri
              end
          else
            fit($clean; $maxLen) | @uri
          end
    '
}

# Builds the formatted channel bio + statistics summary block and URL-encodes it for Plex.
# Truncates only the bio if the encoded payload would exceed maxEncoded, preserving stats & URL.
function plex_encode_channel_summary {
    local chanId="${1}"
    local rawDesc="${2:-none}"
    local handle="${3:-none}"
    local customUrl="${4:-none}"
    local subCount="${5:-0}"
    local vidCount="${6:-0}"
    local viewCount="${7:-0}"
    local joinedEpoch="${8:-0}"
    local createdAtEpoch="${9:-0}"
    local country="${10:-none}"
    local updatedAt="${11:-none}"
    local maxEncoded="${12:-6000}"

    [[ "${rawDesc}" == "none" ]] && rawDesc=""
    [[ "${handle}" == "none" ]] && handle=""
    [[ "${customUrl}" == "none" ]] && customUrl=""
    [[ "${country}" == "none" ]] && country=""
    [[ "${updatedAt}" == "none" ]] && updatedAt=""
    is_valid_uint "${maxEncoded}" || maxEncoded=6000

    local updatedStr=""
    if [[ -n "${updatedAt}" ]]; then
        updatedStr="$(date -d "${updatedAt}" "+%a %b %-d %I:%M:%S %p %Z %Y" 2>/dev/null || true)"
    fi
    if [[ -z "${updatedStr}" ]]; then
        updatedStr="$(date "+%a %b %-d %I:%M:%S %p %Z %Y")"
    fi

    python3 - "${chanId}" "${rawDesc}" "${handle}" "${customUrl}" \
              "${subCount}" "${vidCount}" "${viewCount}" \
              "${joinedEpoch}" "${createdAtEpoch}" "${country}" \
              "${updatedStr}" "${maxEncoded}" <<'PY'
import datetime
import re
import sys
import urllib.parse

(
    chan_id, raw_desc, handle, custom_url,
    sub_s, vid_s, view_s,
    joined_s, created_at_s, country, updated_str, max_enc_s
) = sys.argv[1:13]

unesc_re = re.compile(r"\\([\\ntr0])")
unesc_map = {"\\": "\\", "n": "\n", "t": "\t", "r": "\r", "0": ""}
desc = unesc_re.sub(lambda m: unesc_map[m.group(1)], raw_desc).replace("\r\n", "\n").strip()

def to_int(val, default=0):
    try:
        return max(0, int(val))
    except (TypeError, ValueError):
        return default

def fit_text(text, budget):
    if budget <= 12 or not text:
        return ""
    if len(urllib.parse.quote(text, safe="")) <= budget:
        return text
    lo, hi = 0, len(text)
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if len(urllib.parse.quote(text[:mid] + "...", safe="")) <= budget:
            lo = mid
        else:
            hi = mid
    return text[:lo] + "..." if lo > 0 else ""

sub_count = to_int(sub_s)
vid_count = to_int(vid_s)
view_count = to_int(view_s)
joined_epoch = to_int(joined_s)
created_at_epoch = to_int(created_at_s)
max_encoded = to_int(max_enc_s, 6000) or 6000
chan_url = f"https://www.youtube.com/channel/{chan_id}"

# Preserve imported legacy formatted summaries until updater.bash refreshes vid_count/country
has_legacy_block = bool(re.search(r"\n-{5,}\n", desc)) and (f"Channel ID: {chan_id}" in desc)
if has_legacy_block and vid_count == 0 and not country:
    if chan_url in desc:
        final = desc
        if len(urllib.parse.quote(final, safe="")) > max_encoded:
            body, _, rest = desc.partition(f"\n\n{chan_url}")
            footer_len = len(urllib.parse.quote(f"\n\n{chan_url}", safe=""))
            trimmed = fit_text(body, max_encoded - footer_len)
            final = f"{trimmed}\n\n{chan_url}" if trimmed else chan_url
    else:
        footer_len = len(urllib.parse.quote(f"\n\n{chan_url}", safe=""))
        trimmed = fit_text(desc, max_encoded - footer_len)
        final = f"{trimmed}\n\n{chan_url}" if trimmed else chan_url
    sys.stdout.write(urllib.parse.quote(final, safe=""))
    sys.exit(0)

# Strip any legacy stats footer before rebuilding fresh stats
if has_legacy_block:
    desc = re.split(r"\n+-{5,}\n+", desc, maxsplit=1)[0].strip()

# Normalize custom / @handle URL
display_url = ""
if custom_url:
    if custom_url.startswith("http://"):
        custom_url = "https://" + custom_url[7:]
    elif custom_url.startswith("@"):
        custom_url = f"https://www.youtube.com/{custom_url}"
    if custom_url.startswith("https://") and f"/channel/{chan_id}" not in custom_url:
        display_url = custom_url
if not display_url and handle:
    h = handle if handle.startswith("@") else f"@{handle}"
    display_url = f"https://www.youtube.com/{h}"

stats = []
if display_url:
    stats.append(display_url)
if sub_count > 0:
    stats.append(f"{sub_count:,} {'subscriber' if sub_count == 1 else 'subscribers'}")
if vid_count > 0:
    stats.append(f"{vid_count:,} {'video' if vid_count == 1 else 'videos'}")
if view_count > 0:
    stats.append(f"{view_count:,} {'view' if view_count == 1 else 'views'}")

# Only render join date when created_epoch is a real channel join date (not DB row insert time)
if joined_epoch >= 1104537600 and (created_at_epoch == 0 or abs(joined_epoch - created_at_epoch) > 60):
    dt = datetime.datetime.fromtimestamp(joined_epoch, tz=datetime.timezone.utc)
    months = {
        1: "Jan.", 2: "Feb.", 3: "Mar.", 4: "Apr.",
        5: "May", 6: "Jun.", 7: "Jul.", 8: "Aug.",
        9: "Sep.", 10: "Oct.", 11: "Nov.", 12: "Dec.",
    }
    stats.append(f"Joined YouTube {months[dt.month]} {dt.day}, {dt.year}")

if country:
    c_clean = country.strip()
    the_countries = {
        "united states", "united kingdom", "netherlands", "philippines",
        "united arab emirates", "czech republic", "dominican republic",
        "bahamas", "gambia", "maldives", "marshall islands", "solomon islands",
        "seychelles", "comoros", "central african republic",
        "democratic republic of the congo", "republic of the congo",
        "cayman islands", "faroe islands", "turks and caicos islands",
        "british virgin islands", "u.s. virgin islands", "falkland islands",
    }
    if c_clean.lower().startswith("the "):
        stats.append(f"Based in {c_clean}")
    elif c_clean.lower() in the_countries:
        stats.append(f"Based in the {c_clean}")
    else:
        stats.append(f"Based in {c_clean}")

stats.append(f"Channel ID: {chan_id}")
stats.append(f"Channel description and statistics last updated {updated_str}")
stats.append(chan_url)

footer = "\n\n".join(stats)
if desc:
    suffix = "\n\n-----\n\n" + footer
    budget = max_encoded - len(urllib.parse.quote(suffix, safe=""))
    trimmed = fit_text(desc, budget)
    final = (trimmed + suffix) if trimmed else footer
else:
    final = footer

sys.stdout.write(urllib.parse.quote(final, safe=""))
PY
}

function wait_for_plex_scanner {
    local waited=0
    local maxWait=120
    sleep 2
    while (( waited < maxWait )); do
        local actJson
        actJson="$(plex_api GET "/activities" || true)"
        if [[ -z "${actJson}" ]]; then
            break
        fi
        local scanCount
        scanCount="$(jq -r '[.MediaContainer.Activity[]? | select(.type | startswith("library."))] | length' <<<"${actJson}" 2>/dev/null || echo "0")"
        if [[ "${scanCount}" -eq 0 ]]; then
            break
        fi
        printOutput "4" "Waiting for [${scanCount}] active Plex scanner task(s) to finish (${waited}s/${maxWait}s)..."
        sleep 3
        (( waited += 3 ))
    done
}

################################################################################
# Lazy Plex Index Loaders (Avoids Full-Library Fetches on Targeted Runs)
################################################################################
PLEX_SHOWS_LOADED=0
SHOW_LOCATIONS_LOADED=0
PLEX_SEASONS_LOADED=0
PLEX_ARTISTS_LOADED=0
PLEX_TRACKS_LOADED=0
PLEX_ALBUMS_META_LOADED=0
ALL_VID_PL_LOADED=0
ALL_AUD_PL_LOADED=0
SHOWS_JSON=""
ALL_VID_PL_JSON=""
ALL_AUD_PL_JSON=""

declare -A PLEX_SHOW_EXISTS=()
declare -A PLEX_SHOW_THUMB=()
declare -A PLEX_SHOW_ART=()
declare -A PLEX_SHOW_UPDATED=()
declare -A PLEX_SHOW_BY_TITLE=()
declare -A PLEX_SHOW_BY_CHAN=()

declare -A SEASON_RK=()
declare -A SEASON_THUMB=()
declare -A SEASON_UPDATED=()

declare -A PLEX_ARTIST_EXISTS=()
declare -A PLEX_ARTIST_THUMB=()
declare -A PLEX_ARTIST_UPDATED=()
declare -A PLEX_ARTIST_BY_TITLE=()
declare -A PLEX_ARTIST_BY_CHAN=()

declare -A PLEX_ALBUM_EXISTS=()
declare -A PLEX_ALBUM_TITLE_BY_RK=()
declare -A PLEX_ALBUM_ARTIST_RK_BY_RK=()
declare -A PLEX_ALBUM_ARTIST_TITLE_BY_RK=()
declare -A PLEX_ALBUM_BY_ARTIST_TITLE=()
declare -A PLEX_ALBUM_THUMB=()
declare -A PLEX_ALBUM_UPDATED=()
declare -A TRACK_ALBUM_RK_BY_YTID=()
declare -A ALBUM_SEEN_YTID=()
declare -A ALBUM_YTID_COUNT=()

function load_plex_shows {
    (( PLEX_SHOWS_LOADED == 1 )) && return 0
    SHOWS_JSON="$(plex_api GET "/library/sections/${PLEX_VID_LIB}/all?type=2" || true)"
    PLEX_SHOW_EXISTS=()
    PLEX_SHOW_THUMB=()
    PLEX_SHOW_ART=()
    PLEX_SHOW_UPDATED=()
    PLEX_SHOW_BY_TITLE=()
    local sRk sTitle sThumb sArt sUpdated
    while IFS=$'\t' read -r sRk sTitle sThumb sArt sUpdated; do
        [[ -z "${sRk}" || "${sRk}" == "0" ]] && continue
        PLEX_SHOW_EXISTS["_${sRk}"]=1
        PLEX_SHOW_THUMB["_${sRk}"]="${sThumb}"
        PLEX_SHOW_ART["_${sRk}"]="${sArt}"
        PLEX_SHOW_UPDATED["_${sRk}"]="${sUpdated}"
        [[ "${sTitle}" != "-" ]] && PLEX_SHOW_BY_TITLE["_${sTitle}"]="${sRk}"
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.ratingKey // 0 | tostring),
                ((.title // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                ((.art // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                (.updatedAt // 0 | tostring)
            ] | join("\t")' <<<"${SHOWS_JSON}" 2>/dev/null || true)
    PLEX_SHOWS_LOADED=1
}

function load_plex_seasons {
    (( PLEX_SEASONS_LOADED == 1 )) && return 0
    local seasonsJson pRk sIdx sRk sThumb sUpdated
    seasonsJson="$(plex_api GET "/library/sections/${PLEX_VID_LIB}/all?type=3" || true)"
    while IFS=$'\t' read -r pRk sIdx sRk sThumb sUpdated; do
        [[ -z "${pRk}" || "${pRk}" == "0" || -z "${sRk}" || "${sRk}" == "0" ]] && continue
        SEASON_RK["_${pRk}_${sIdx}"]="${sRk}"
        SEASON_THUMB["_${sRk}"]="${sThumb}"
        SEASON_UPDATED["_${sRk}"]="${sUpdated}"
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.parentRatingKey // 0 | tostring),
                (.index // 0 | tostring),
                (.ratingKey // 0 | tostring),
                ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                (.updatedAt // 0 | tostring)
            ] | join("\t")' <<<"${seasonsJson}" 2>/dev/null || true)
    PLEX_SEASONS_LOADED=1
}

function load_show_seasons {
    local showRk="${1}"
    local childrenJson sIdx sRk sThumb sUpdated
    childrenJson="$(plex_api GET "/library/metadata/${showRk}/children" || true)"
    while IFS=$'\t' read -r sIdx sRk sThumb sUpdated; do
        [[ -z "${sRk}" || "${sRk}" == "0" ]] && continue
        SEASON_RK["_${showRk}_${sIdx}"]="${sRk}"
        SEASON_THUMB["_${sRk}"]="${sThumb}"
        SEASON_UPDATED["_${sRk}"]="${sUpdated}"
    done < <(jq -r '.MediaContainer.Metadata[]? | select(.type == "season") | [
                (.index // 0 | tostring),
                (.ratingKey // 0 | tostring),
                ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                (.updatedAt // 0 | tostring)
            ] | join("\t")' <<<"${childrenJson}" 2>/dev/null || true)
}

function load_plex_artists {
    (( PLEX_ARTISTS_LOADED == 1 )) && return 0
    local artistsJson aRk aTitle aThumb aUpdated
    artistsJson="$(plex_api GET "/library/sections/${PLEX_AUD_LIB}/all?type=8" || true)"
    PLEX_ARTIST_EXISTS=()
    PLEX_ARTIST_THUMB=()
    PLEX_ARTIST_UPDATED=()
    PLEX_ARTIST_BY_TITLE=()
    while IFS=$'\t' read -r aRk aTitle aThumb aUpdated; do
        [[ -z "${aRk}" || "${aRk}" == "0" ]] && continue
        PLEX_ARTIST_EXISTS["_${aRk}"]=1
        PLEX_ARTIST_THUMB["_${aRk}"]="${aThumb}"
        PLEX_ARTIST_UPDATED["_${aRk}"]="${aUpdated}"
        [[ "${aTitle}" != "-" ]] && PLEX_ARTIST_BY_TITLE["_${aTitle}"]="${aRk}"
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.ratingKey // 0 | tostring),
                ((.title // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                (.updatedAt // 0 | tostring)
            ] | join("\t")' <<<"${artistsJson}" 2>/dev/null || true)
    PLEX_ARTISTS_LOADED=1
}

function load_plex_albums_meta {
    (( PLEX_ALBUMS_META_LOADED == 1 )) && return 0
    local albumsJson rk thumb updated
    albumsJson="$(plex_api GET "/library/sections/${PLEX_AUD_LIB}/all?type=9" || true)"
    while IFS=$'\t' read -r rk thumb updated; do
        [[ -z "${rk}" || "${rk}" == "0" ]] && continue
        PLEX_ALBUM_EXISTS["_${rk}"]=1
        PLEX_ALBUM_THUMB["_${rk}"]="${thumb}"
        PLEX_ALBUM_UPDATED["_${rk}"]="${updated}"
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.ratingKey // 0 | tostring),
                ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                (.updatedAt // 0 | tostring)
            ] | join("\t")' <<<"${albumsJson}" 2>/dev/null || true)
    PLEX_ALBUMS_META_LOADED=1
}

function load_plex_audio_tracks {
    (( PLEX_TRACKS_LOADED == 1 )) && return 0
    local tracksStart tracksJson tArtRk tArtTitle tAlbRk tAlbTitle tFile tChanId tYtId indexedTracks=0
    tracksStart="$(($(date +%s%N)/1000000))"
    tracksJson="$(plex_api GET "/library/sections/${PLEX_AUD_LIB}/all?type=10" || true)"

    PLEX_ALBUM_TITLE_BY_RK=()
    PLEX_ALBUM_ARTIST_RK_BY_RK=()
    PLEX_ALBUM_ARTIST_TITLE_BY_RK=()
    PLEX_ALBUM_BY_ARTIST_TITLE=()
    PLEX_ARTIST_BY_CHAN=()
    TRACK_ALBUM_RK_BY_YTID=()
    ALBUM_SEEN_YTID=()
    ALBUM_YTID_COUNT=()

    while IFS=$'\t' read -r tArtRk tArtTitle tAlbRk tAlbTitle tFile; do
        [[ -z "${tAlbRk}" || "${tAlbRk}" == "0" ]] && continue
        (( ++indexedTracks ))

        PLEX_ALBUM_EXISTS["_${tAlbRk}"]=1
        PLEX_ALBUM_TITLE_BY_RK["_${tAlbRk}"]="${tAlbTitle}"
        PLEX_ALBUM_ARTIST_RK_BY_RK["_${tAlbRk}"]="${tArtRk}"
        PLEX_ALBUM_ARTIST_TITLE_BY_RK["_${tAlbRk}"]="${tArtTitle}"
        if [[ "${tArtRk}" != "0" && "${tAlbTitle}" != "-" ]]; then
            PLEX_ALBUM_BY_ARTIST_TITLE["_${tArtRk}_${tAlbTitle}"]="${tAlbRk}"
        fi

        if [[ "${tFile}" =~ \[(UC[A-Za-z0-9_-]{22})\]/ ]]; then
            tChanId="${BASH_REMATCH[1]}"
            if [[ "${tArtRk}" != "0" && -z "${PLEX_ARTIST_BY_CHAN[_${tChanId}]:-}" ]]; then
                PLEX_ARTIST_BY_CHAN["_${tChanId}"]="${tArtRk}"
            fi
        fi

        if [[ "${tFile}" =~ \[_?([A-Za-z0-9_-]{11})\]/[^/]+$ ]]; then
            tYtId="${BASH_REMATCH[1]}"
            if [[ -z "${TRACK_ALBUM_RK_BY_YTID[_${tYtId}]:-}" ]]; then
                TRACK_ALBUM_RK_BY_YTID["_${tYtId}"]="${tAlbRk}"
            fi
            if [[ -z "${ALBUM_SEEN_YTID[_${tAlbRk}_${tYtId}]:-}" ]]; then
                ALBUM_SEEN_YTID["_${tAlbRk}_${tYtId}"]=1
                ALBUM_YTID_COUNT["_${tAlbRk}"]="$(( ${ALBUM_YTID_COUNT[_${tAlbRk}]:-0} + 1 ))"
            fi
        fi
    done < <(jq -r '.MediaContainer.Metadata[]? | [
                (.grandparentRatingKey // 0 | tostring),
                ((.grandparentTitle // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                (.parentRatingKey // 0 | tostring),
                ((.parentTitle // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end)
            ] | join("\t")' <<<"${tracksJson}" 2>/dev/null || true)

    printOutput "4" "Indexed [${indexedTracks}] Plex audio tracks ([${#TRACK_ALBUM_RK_BY_YTID[@]}] unique video IDs) in $(timeDiff "${tracksStart}")."
    PLEX_TRACKS_LOADED=1
}

################################################################################
# Step 0: Verify Connectivity, Machine ID & Library Section IDs
################################################################################
printOutput "3" "${colorBlue}############### Starting Plex Media Server Sync (mode: ${MODE}${FORCE_ART:+, force_art=${FORCE_ART}}) ###############${colorReset}"

identityJson="$(plex_api GET "/identity" || true)"
if [[ -z "${identityJson}" ]] || ! jq -e '.MediaContainer.machineIdentifier' <<<"${identityJson}" >/dev/null 2>&1; then
    printOutput "1" "Failed to connect to Plex Media Server at [${PLEX_BASE_URL}] -- Check plex_scheme, plex_host, plex_port, and plex_token."
    exit 1
fi

detectedMachineId="$(jq -r '.MediaContainer.machineIdentifier // empty' <<<"${identityJson}")"
assert_valid nonempty "${detectedMachineId}" "detectedMachineId" || exit 1

if [[ "${PLEX_MACHINE_ID}" != "${detectedMachineId}" ]]; then
    PLEX_MACHINE_ID="${detectedMachineId}"
    db_query "INSERT INTO settings (setting_key, setting_value, description)
              VALUES ('plex_machine_id', '$(sql_esc "${PLEX_MACHINE_ID}")', 'Cached Plex Server Machine Identifier')
              ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value);"
    printOutput "3" "Cached Plex Machine Identifier: [${PLEX_MACHINE_ID}]"
fi

if [[ -z "${PLEX_VID_LIB}" || -z "${PLEX_AUD_LIB}" ]]; then
    sectionsJson="$(plex_api GET "/library/sections" || true)"
    if [[ -z "${PLEX_VID_LIB}" ]]; then
        PLEX_VID_LIB="$(jq -r '(.MediaContainer.Directory[]? | select(.type == "show" and (.title | test("youtube|yt"; "i"))) | .key) // (.MediaContainer.Directory[]? | select(.type == "show") | .key) // empty' <<<"${sectionsJson}" | head -n 1)"
        if is_valid_uint "${PLEX_VID_LIB}"; then
            db_query "INSERT INTO settings (setting_key, setting_value, description)
                      VALUES ('plex_video_library_id', '${PLEX_VID_LIB}', 'Cached Plex TV Show Library section ID')
                      ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value);"
            printOutput "3" "Auto-detected Plex Video (TV Show) Library ID: [${PLEX_VID_LIB}]"
        fi
    fi

    if [[ -z "${PLEX_AUD_LIB}" ]]; then
        PLEX_AUD_LIB="$(jq -r '(.MediaContainer.Directory[]? | select(.type == "artist" and (.title | test("youtube|yt"; "i"))) | .key) // (.MediaContainer.Directory[]? | select(.type == "artist") | .key) // empty' <<<"${sectionsJson}" | head -n 1)"
        if is_valid_uint "${PLEX_AUD_LIB}"; then
            db_query "INSERT INTO settings (setting_key, setting_value, description)
                      VALUES ('plex_audio_library_id', '${PLEX_AUD_LIB}', 'Cached Plex Music Library section ID')
                      ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value);"
            printOutput "3" "Auto-detected Plex Audio (Music) Library ID: [${PLEX_AUD_LIB}]"
        fi
    fi
fi

YT_VSTAT="" YT_ASTAT="" YT_VRK=0 YT_ARK=0 YT_CVRK=0 YT_CARK=0
if (( SINGLE_YT_MODE == 1 )); then
    ytMetaRow="$(db_query "SELECT m.channel_id, m.video_status, COALESCE(m.video_rating_key, 0),
                                  m.audio_status, COALESCE(m.album_rating_key, 0),
                                  COALESCE(c.video_rating_key, 0), COALESCE(c.audio_rating_key, 0)
                           FROM media m
                           JOIN channels c ON m.channel_id = c.channel_id
                           WHERE m.file_id = '$(sql_esc "${TARGET_YT_ID}")' LIMIT 1;")"
    if [[ -z "${ytMetaRow}" ]]; then
        printOutput "1" "Video [${TARGET_YT_ID}] not found in database."
        exit 1
    fi
    IFS=$'\t' read -r TARGET_CHAN_ID YT_VSTAT YT_VRK YT_ASTAT YT_ARK YT_CVRK YT_CARK <<<"${ytMetaRow}"
fi

################################################################################
# Step 1: Trigger Library Scans (Only When Needed) & Wait for Completion
################################################################################
needVidScan=0
needAudScan=0
if (( SINGLE_PL_MODE == 0 )); then
    if [[ "${MODE}" == "incremental" || "${MODE}" == "full" ]]; then
        is_valid_uint "${PLEX_VID_LIB}" && needVidScan=1
        is_valid_uint "${PLEX_AUD_LIB}" && needAudScan=1
    elif (( SINGLE_CHAN_MODE == 1 )); then
        escChan="$(sql_esc "${TARGET_CHAN_ID}")"
        if is_valid_uint "${PLEX_VID_LIB}"; then
            vMiss="$(db_query "SELECT COUNT(1) FROM channels c
                               WHERE c.channel_id = '${escChan}'
                                 AND EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.video_status = 'downloaded')
                                 AND (c.video_rating_key IS NULL OR EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.video_status = 'downloaded' AND m.video_rating_key IS NULL));")"
            [[ "${vMiss:-0}" -gt 0 ]] && needVidScan=1
        fi
        if is_valid_uint "${PLEX_AUD_LIB}"; then
            aMiss="$(db_query "SELECT COUNT(1) FROM channels c
                               WHERE c.channel_id = '${escChan}'
                                 AND EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.audio_status = 'downloaded')
                                 AND (c.audio_rating_key IS NULL OR EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.audio_status = 'downloaded' AND m.album_rating_key IS NULL));")"
            [[ "${aMiss:-0}" -gt 0 ]] && needAudScan=1
        fi
    elif (( SINGLE_YT_MODE == 1 )); then
        if is_valid_uint "${PLEX_VID_LIB}" && [[ "${YT_VSTAT}" == "downloaded" ]] && (( YT_VRK == 0 || YT_CVRK == 0 )); then
            needVidScan=1
        fi
        if is_valid_uint "${PLEX_AUD_LIB}" && [[ "${YT_ASTAT}" == "downloaded" ]] && (( YT_ARK == 0 || YT_CARK == 0 )); then
            needAudScan=1
        fi
    fi
fi

if (( needVidScan == 1 )); then
    printOutput "3" "Triggering Plex scan on Video Library section [${PLEX_VID_LIB}]..."
    plex_api GET "/library/sections/${PLEX_VID_LIB}/refresh" >/dev/null || true
    VID_SCANNED=1
fi
if (( needAudScan == 1 )); then
    printOutput "3" "Triggering Plex scan on Audio Library section [${PLEX_AUD_LIB}]..."
    plex_api GET "/library/sections/${PLEX_AUD_LIB}/refresh" >/dev/null || true
    AUD_SCANNED=1
fi
if (( needVidScan == 1 || needAudScan == 1 )); then
    wait_for_plex_scanner
fi

declare -A EP_RK_BY_YTID=()
declare -A EP_YTID_BY_RK=()
declare -A EP_RK_BY_SE=()
declare -A EP_VIEWCOUNT_BY_RK=()
declare -A EP_VIEWOFFSET_BY_RK=()
declare -A EP_THUMB_BY_RK=()
declare -A EP_UPDATED_BY_RK=()

################################################################################
# Step 2: Sync TV Shows (Channels), Artwork & Episode Metadata
################################################################################
if (( SINGLE_PL_MODE == 0 )) && is_valid_uint "${PLEX_VID_LIB}"; then
    chanWhere="WHERE EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.video_status = 'downloaded')"
    if (( SINGLE_CHAN_MODE == 1 || SINGLE_YT_MODE == 1 )); then
        chanWhere+=" AND c.channel_id = '$(sql_esc "${TARGET_CHAN_ID}")'"
    elif [[ "${MODE}" != "full" ]]; then
        chanWhere+=" AND (c.video_rating_key IS NULL OR EXISTS (
            SELECT 1 FROM media m WHERE m.channel_id = c.channel_id
              AND m.video_status = 'downloaded'
              AND m.video_rating_key IS NULL
        ))"
    fi

    chanRows=()
    if (( SINGLE_YT_MODE == 0 )) || [[ "${YT_VSTAT}" == "downloaded" ]]; then
        readarray -t chanRows < <(db_query "SELECT c.channel_id, c.name, c.name_safe,
                                                   c.created_epoch,
                                                   COALESCE(UNIX_TIMESTAMP(c.created_at), 0),
                                                   COALESCE(c.sub_count, 0),
                                                   COALESCE(c.vid_count, 0),
                                                   COALESCE(c.view_count, 0),
                                                   COALESCE(NULLIF(c.country, ''), 'none'),
                                                   COALESCE(NULLIF(c.handle, ''), 'none'),
                                                   COALESCE(NULLIF(c.custom_url, ''), 'none'),
                                                   COALESCE(NULLIF(c.description, ''), 'none'),
                                                   COALESCE(DATE_FORMAT(c.updated_at, '%Y-%m-%d %H:%i:%s'), 'none'),
                                                   c.dir_path,
                                                   COALESCE(c.video_rating_key, 0)
                                            FROM channels c ${chanWhere};")
    fi

    if [[ "${#chanRows[@]}" -gt 0 && -n "${chanRows[0]:-}" ]]; then
        printOutput "3" "Syncing TV Shows & Episodes in Video Library [${PLEX_VID_LIB}] (${#chanRows[@]} channel(s))..."

        isBulkVid=0
        if (( SINGLE_CHAN_MODE == 0 && SINGLE_YT_MODE == 0 )); then
            isBulkVid=1
            load_plex_shows
        fi

        for cRow in "${chanRows[@]}"; do
            [[ -z "${cRow}" ]] && continue
            IFS=$'\t' read -r chanId chanName chanNameSafe chanEpoch chanCreatedAtEpoch chanSubs chanVids chanViews chanCountry chanHandle chanCustomUrl chanDesc chanUpdatedAt chanDir showRk <<<"${cRow}"
            chanName="$(unesc_if_needed "${chanName}")"
            chanNameSafe="$(unesc_if_needed "${chanNameSafe}")"
            chanDir="$(unesc_if_needed "${chanDir}")"
            [[ "${chanCountry}" != "none" ]] && chanCountry="$(unesc_if_needed "${chanCountry}")"
            [[ "${chanHandle}" != "none" ]] && chanHandle="$(unesc_if_needed "${chanHandle}")"
            [[ "${chanCustomUrl}" != "none" ]] && chanCustomUrl="$(unesc_if_needed "${chanCustomUrl}")"

            prevShowRk="${showRk}"
            if (( showRk > 0 )); then
                if (( isBulkVid == 1 )); then
                    if [[ -z "${PLEX_SHOW_EXISTS[_${showRk}]:-}" ]]; then
                        printOutput "2" "Cached Plex Show ratingKey [${showRk}] for [${chanName}] no longer exists -- Re-matching."
                        db_query "UPDATE channels SET video_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';"
                        showRk=0
                        prevShowRk=0
                    fi
                else
                    sMetaJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${showRk}" || true)"
                    sCheckRk="$(jq -r '.MediaContainer.Metadata[0].ratingKey // empty' <<<"${sMetaJson}" 2>/dev/null || true)"
                    if [[ -z "${sCheckRk}" ]]; then
                        printOutput "2" "Cached Plex Show ratingKey [${showRk}] for [${chanName}] no longer exists -- Re-matching."
                        db_query "UPDATE channels SET video_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';"
                        showRk=0
                        prevShowRk=0
                    else
                        PLEX_SHOW_EXISTS["_${showRk}"]=1
                        PLEX_SHOW_THUMB["_${showRk}"]="$(jq -r '.MediaContainer.Metadata[0].thumb // "-"' <<<"${sMetaJson}" 2>/dev/null || echo "-")"
                        PLEX_SHOW_ART["_${showRk}"]="$(jq -r '.MediaContainer.Metadata[0].art // "-"' <<<"${sMetaJson}" 2>/dev/null || echo "-")"
                        PLEX_SHOW_UPDATED["_${showRk}"]="$(jq -r '.MediaContainer.Metadata[0].updatedAt // 0' <<<"${sMetaJson}" 2>/dev/null || echo "0")"
                    fi
                fi
            fi

            if (( showRk == 0 )); then
                if (( isBulkVid == 0 && VID_SCANNED == 0 )); then
                    printOutput "3" "Triggering Plex scan on Video Library section [${PLEX_VID_LIB}] for unmatched channel [${chanName}]..."
                    plex_api GET "/library/sections/${PLEX_VID_LIB}/refresh" >/dev/null || true
                    VID_SCANNED=1
                    wait_for_plex_scanner
                    PLEX_SHOWS_LOADED=0
                    SHOW_LOCATIONS_LOADED=0
                fi
                load_plex_shows

                showRk="${PLEX_SHOW_BY_TITLE["_${chanName}"]:-${PLEX_SHOW_BY_TITLE["_${chanNameSafe}"]:-${PLEX_SHOW_BY_TITLE["_${chanDir}"]:-0}}}"
                if (( showRk == 0 )); then
                    if (( SHOW_LOCATIONS_LOADED == 0 )); then
                        for candRk in $(jq -r '.MediaContainer.Metadata[]?.ratingKey' <<<"${SHOWS_JSON}" 2>/dev/null || true); do
                            locPath="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${candRk}" | jq -r '.MediaContainer.Metadata[0].Location[0].path // empty' 2>/dev/null || true)"
                            if [[ "${locPath}" =~ \[(UC[A-Za-z0-9_-]{22})\] ]]; then
                                PLEX_SHOW_BY_CHAN["_${BASH_REMATCH[1]}"]="${candRk}"
                            fi
                        done
                        SHOW_LOCATIONS_LOADED=1
                    fi
                    showRk="${PLEX_SHOW_BY_CHAN["_${chanId}"]:-0}"
                fi

                if is_valid_uint "${showRk}" && (( showRk > 0 )); then
                    db_query "UPDATE channels SET video_rating_key = ${showRk} WHERE channel_id = '$(sql_esc "${chanId}")';"
                    printOutput "3" "Matched Channel [${chanName}] -> Plex Show ratingKey [${showRk}]"
                else
                    printOutput "2" "Could not find Plex Show for channel [${chanName}] (${chanId}) -- Has Plex scanned [${chanDir}]?"
                    continue
                fi
            fi

            isNewShow=0
            (( prevShowRk == 0 )) && isNewShow=1
            showForceArt="${isNewShow}"
            (( SINGLE_CHAN_MODE == 1 )) && showForceArt=1

            # Only set/lock originallyAvailableAt when created_epoch is a real channel join date (UTC)
            hasRealJoinDate=0
            if is_valid_uint "${chanEpoch}" && (( chanEpoch >= 1104537600 )); then
                if ! is_valid_uint "${chanCreatedAtEpoch}" || (( chanCreatedAtEpoch == 0 )); then
                    hasRealJoinDate=1
                else
                    epochDiff=$(( chanEpoch - chanCreatedAtEpoch ))
                    (( epochDiff < 0 )) && epochDiff=$(( -epochDiff ))
                    (( epochDiff > 60 )) && hasRealJoinDate=1
                fi
            fi

            showBaseParams="type=2&id=${showRk}&includeExternalMedia=1&title.value=$(raw_url_encode "${chanName}")&title.locked=1"
            if (( hasRealJoinDate == 1 )); then
                chanDate="$(date -u -d "@${chanEpoch}" "+%Y-%m-%d" 2>/dev/null || true)"
                if [[ -n "${chanDate}" ]]; then
                    showBaseParams+="&originallyAvailableAt.value=${chanDate}&originallyAvailableAt.locked=1"
                fi
            fi

            chanSummaryEnc="$(plex_encode_channel_summary "${chanId}" "${chanDesc}" "${chanHandle}" "${chanCustomUrl}" "${chanSubs}" "${chanVids}" "${chanViews}" "${chanEpoch}" "${chanCreatedAtEpoch}" "${chanCountry}" "${chanUpdatedAt}" 6000)"
            putRc=0
            plex_put_metadata "/library/sections/${PLEX_VID_LIB}/all" "${showBaseParams}" "${chanSummaryEnc}" 0 || putRc=$?
            if (( putRc == 14 )); then
                chanSummaryEnc="$(plex_encode_channel_summary "${chanId}" "${chanDesc}" "${chanHandle}" "${chanCustomUrl}" "${chanSubs}" "${chanVids}" "${chanViews}" "${chanEpoch}" "${chanCreatedAtEpoch}" "${chanCountry}" "${chanUpdatedAt}" 2500)"
                plex_put_metadata "/library/sections/${PLEX_VID_LIB}/all" "${showBaseParams}" "${chanSummaryEnc}" 0 || true
            fi
            (( SINGLE_CHAN_MODE == 1 )) && printOutput "3" "Updated Plex Show summary & metadata for [${chanName}] (ratingKey: ${showRk})."

            # Sync local show poster, background banner, and Season YYYY posters
            showDir="${VIDEO_DIR}/${chanDir}"
            if [[ -d "${showDir}" ]]; then
                sThumb="${PLEX_SHOW_THUMB[_${showRk}]:-}"
                sArt="${PLEX_SHOW_ART[_${showRk}]:-}"
                sUpd="${PLEX_SHOW_UPDATED[_${showRk}]:-0}"
                maybe_upload_plex_art "${showRk}" "posters" "${showDir}/show.jpg" "${sThumb}" "${sUpd}" "${showForceArt}" || true
                maybe_upload_plex_art "${showRk}" "arts" "${showDir}/background.jpg" "${sArt}" "${sUpd}" "${showForceArt}" || true

                if (( isBulkVid == 1 )); then
                    load_plex_seasons
                elif (( SINGLE_CHAN_MODE == 1 || isNewShow == 1 || FORCE_ART == 1 )); then
                    load_show_seasons "${showRk}"
                fi
                for sDir in "${showDir}"/Season\ [0-9][0-9][0-9][0-9]; do
                    [[ -d "${sDir}" ]] || continue
                    sYear="${sDir##*Season }"
                    sRk="${SEASON_RK[_${showRk}_${sYear}]:-0}"
                    if (( sRk > 0 )) && [[ -f "${sDir}/Season${sYear}.jpg" ]]; then
                        maybe_upload_plex_art "${sRk}" "posters" "${sDir}/Season${sYear}.jpg" "${SEASON_THUMB[_${sRk}]:-}" "${SEASON_UPDATED[_${sRk}]:-0}" "${isNewShow}" || true
                    fi
                done
            fi

            epWhere="WHERE channel_id = '$(sql_esc "${chanId}")' AND video_status = 'downloaded'"
            if (( SINGLE_YT_MODE == 1 )); then
                epWhere+=" AND file_id = '$(sql_esc "${TARGET_YT_ID}")'"
            elif [[ "${MODE}" != "full" ]]; then
                epWhere+=" AND video_rating_key IS NULL"
            fi

            epRows=()
            readarray -t epRows < <(db_query "SELECT file_id, title, title_safe, upload_epoch, upload_year, year_index,
                                                     COALESCE(NULLIF(description, ''), 'none'),
                                                     COALESCE(video_rating_key, 0),
                                                     COALESCE(NULLIF(cached_watch_status, ''), 'unwatched')
                                              FROM media ${epWhere} ORDER BY upload_epoch ASC;")

            if [[ "${#epRows[@]}" -eq 0 || -z "${epRows[0]:-}" ]]; then
                continue
            fi

            EP_RK_BY_YTID=()
            EP_YTID_BY_RK=()
            EP_RK_BY_SE=()
            EP_VIEWCOUNT_BY_RK=()
            EP_VIEWOFFSET_BY_RK=()
            EP_THUMB_BY_RK=()
            EP_UPDATED_BY_RK=()

            leavesLoaded=0
            if (( SINGLE_YT_MODE == 1 && YT_VRK > 0 )); then
                epSingleJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${YT_VRK}" || true)"
                if [[ -n "${epSingleJson}" ]]; then
                    IFS=$'\t' read -r epRk epGpRk pIdx eIdx filePath vCount vOffset epThumb epUpdated < <(jq -r '.MediaContainer.Metadata[0]? | [
                        (.ratingKey // 0 | tostring),
                        (.grandparentRatingKey // 0 | tostring),
                        (.parentIndex // 0 | tostring),
                        (.index // 0 | tostring),
                        ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                        (.viewCount // 0 | tostring),
                        (.viewOffset // 0 | tostring),
                        ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                        (.updatedAt // 0 | tostring)
                    ] | join("\t")' <<<"${epSingleJson}" 2>/dev/null || true)
                    if [[ "${epRk:-0}" == "${YT_VRK}" && "${epGpRk:-0}" == "${showRk}" ]]; then
                        epFoundYt=""
                        [[ "${filePath}" != "-" ]] && epFoundYt="$(extract_yt_id_from_tag "${filePath##*/}" || true)"
                        if [[ -z "${epFoundYt}" || "${epFoundYt}" == "${TARGET_YT_ID}" ]]; then
                            EP_RK_BY_YTID["_${TARGET_YT_ID}"]="${epRk}"
                            [[ -n "${epFoundYt}" ]] && EP_YTID_BY_RK["_${epRk}"]="${epFoundYt}"
                            EP_RK_BY_SE["_S${pIdx}E${eIdx}"]="${epRk}"
                            EP_VIEWCOUNT_BY_RK["_${epRk}"]="${vCount:-0}"
                            EP_VIEWOFFSET_BY_RK["_${epRk}"]="${vOffset:-0}"
                            EP_THUMB_BY_RK["_${epRk}"]="${epThumb:--}"
                            EP_UPDATED_BY_RK["_${epRk}"]="${epUpdated:-0}"
                            leavesLoaded=1
                        fi
                    fi
                fi
            fi

            if (( leavesLoaded == 0 )); then
                leavesJson="$(plex_api GET "/library/metadata/${showRk}/allLeaves" || true)"
                [[ -z "${leavesJson}" ]] && continue

                while IFS=$'\t' read -r epRk pIdx eIdx filePath vCount vOffset epThumb epUpdated; do
                    [[ -z "${epRk}" || "${epRk}" == "0" ]] && continue
                    EP_RK_BY_SE["_S${pIdx}E${eIdx}"]="${epRk}"
                    EP_VIEWCOUNT_BY_RK["_${epRk}"]="${vCount:-0}"
                    EP_VIEWOFFSET_BY_RK["_${epRk}"]="${vOffset:-0}"
                    EP_THUMB_BY_RK["_${epRk}"]="${epThumb}"
                    EP_UPDATED_BY_RK["_${epRk}"]="${epUpdated}"
                    if [[ "${filePath}" != "-" && "${filePath}" =~ \[_?([A-Za-z0-9_-]{11})\]\.([A-Za-z0-9]{2,4})$ ]]; then
                        epExt="${BASH_REMATCH[2],,}"
                        if [[ "${epExt}" == "mp4" || "${epExt}" == "mkv" || "${epExt}" == "webm" ]]; then
                            EP_RK_BY_YTID["_${BASH_REMATCH[1]}"]="${epRk}"
                            EP_YTID_BY_RK["_${epRk}"]="${BASH_REMATCH[1]}"
                        fi
                    fi
                done < <(jq -r '.MediaContainer.Metadata[]? | [
                            (.ratingKey // 0 | tostring),
                            (.parentIndex // 0 | tostring),
                            (.index // 0 | tostring),
                            ((.Media[0].Part[0].file // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                            (.viewCount // 0 | tostring),
                            (.viewOffset // 0 | tostring),
                            ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                            (.updatedAt // 0 | tostring)
                        ] | join("\t")' <<<"${leavesJson}" 2>/dev/null || true)
            fi

            syncedEpCount=0
            for eRow in "${epRows[@]}"; do
                [[ -z "${eRow}" ]] && continue
                IFS=$'\t' read -r ytId vTitle vTitleSafe vEpoch vYear vIdx vDesc curEpRk watchStat <<<"${eRow}"
                vTitle="$(unesc_if_needed "${vTitle}")"
                vTitleSafe="$(unesc_if_needed "${vTitleSafe}")"

                matchedRk="${EP_RK_BY_YTID["_${ytId}"]:-0}"
                if (( matchedRk == 0 )); then
                    candRk="${EP_RK_BY_SE["_S${vYear}E${vIdx}"]:-0}"
                    if (( candRk > 0 )); then
                        candYt="${EP_YTID_BY_RK["_${candRk}"]:-}"
                        if [[ -z "${candYt}" || "${candYt}" == "${ytId}" ]]; then
                            matchedRk="${candRk}"
                        else
                            printOutput "2" "Skipping S${vYear}E$(printf '%03d' "${vIdx}") fallback for [${ytId}]: Plex rk=${candRk} currently points to [${candYt}]."
                        fi
                    fi
                fi

                if ! is_valid_uint "${matchedRk}" || (( matchedRk == 0 )); then
                    printOutput "2" "Episode [${ytId}] (S${vYear}E$(printf '%03d' "${vIdx}")) not found in Plex Show [${chanName}] yet."
                    continue
                fi

                if [[ "${curEpRk}" -ne "${matchedRk}" ]]; then
                    db_query "UPDATE media SET video_rating_key = ${matchedRk} WHERE file_id = '$(sql_esc "${ytId}")';"
                fi

                # Keep episode air date in local time to stay consistent with Season YYYY
                vDate="$(date -d "@${vEpoch}" "+%Y-%m-%d" 2>/dev/null || date -u -d "@${vEpoch}" "+%Y-%m-%d")"
                epBaseParams="type=4&id=${matchedRk}&includeExternalMedia=1&title.value=$(raw_url_encode "${vTitle}")&title.locked=1&originallyAvailableAt.value=${vDate}&originallyAvailableAt.locked=1"
                vSummaryEnc="$(plex_encode_summary "${vDesc}" "https://www.youtube.com/watch?v=${ytId}" 6000)"
                putRc=0
                plex_put_metadata "/library/sections/${PLEX_VID_LIB}/all" "${epBaseParams}" "${vSummaryEnc}" 0 || putRc=$?
                if (( putRc == 14 )); then
                    vSummaryEnc="$(plex_encode_summary "${vDesc}" "https://www.youtube.com/watch?v=${ytId}" 2500)"
                    plex_put_metadata "/library/sections/${PLEX_VID_LIB}/all" "${epBaseParams}" "${vSummaryEnc}" 0 || true
                fi

                epForceArt=0
                (( curEpRk == 0 || SINGLE_YT_MODE == 1 )) && epForceArt=1
                epThumbFile="${showDir}/Season ${vYear}/${chanNameSafe} - S${vYear}E$(printf '%03d' "${vIdx}") - ${vTitleSafe} [${ytId}].jpg"
                [[ ! -f "${epThumbFile}" ]] && epThumbFile="${showDir}/Season ${vYear}/${chanNameSafe} - S${vYear}E$(printf '%03d' "${vIdx}") - ${vTitleSafe} [_${ytId}].jpg"
                if [[ -f "${epThumbFile}" ]]; then
                    maybe_upload_plex_art "${matchedRk}" "posters" "${epThumbFile}" "${EP_THUMB_BY_RK[_${matchedRk}]:-}" "${EP_UPDATED_BY_RK[_${matchedRk}]:-0}" "${epForceArt}" || true
                fi

                plexVc="${EP_VIEWCOUNT_BY_RK["_${matchedRk}"]:-0}"
                plexVo="${EP_VIEWOFFSET_BY_RK["_${matchedRk}"]:-0}"
                is_valid_uint "${plexVc}" || plexVc=0
                is_valid_uint "${plexVo}" || plexVo=0

                if (( curEpRk == 0 )); then
                    if [[ "${watchStat}" == "watched" ]]; then
                        if (( plexVc == 0 )); then
                            plex_api GET "/:/scrobble?identifier=com.plexapp.plugins.library&key=${matchedRk}" >/dev/null || true
                        fi
                    elif [[ "${watchStat}" =~ ^offset:([0-9]+)$ ]]; then
                        targetOffset="${BASH_REMATCH[1]}"
                        if (( plexVc > 0 )); then
                            plex_api GET "/:/unscrobble?identifier=com.plexapp.plugins.library&key=${matchedRk}" >/dev/null || true
                        fi
                        if (( plexVo != targetOffset || plexVc > 0 )); then
                            plex_api GET "/:/progress?identifier=com.plexapp.plugins.library&key=${matchedRk}&time=${targetOffset}&state=stopped" >/dev/null || true
                        fi
                    elif [[ "${watchStat}" == "unwatched" ]]; then
                        if (( plexVc > 0 )); then
                            db_query "UPDATE media SET cached_watch_status = 'watched' WHERE file_id = '$(sql_esc "${ytId}")';"
                        elif (( plexVo > 0 )); then
                            db_query "UPDATE media SET cached_watch_status = 'offset:${plexVo}' WHERE file_id = '$(sql_esc "${ytId}")';"
                        fi
                    fi
                else
                    if (( plexVc > 0 )) && [[ "${watchStat}" != "watched" ]]; then
                        db_query "UPDATE media SET cached_watch_status = 'watched' WHERE file_id = '$(sql_esc "${ytId}")';"
                    elif (( plexVc == 0 && plexVo > 0 )) && [[ "${watchStat}" != "offset:${plexVo}" ]]; then
                        db_query "UPDATE media SET cached_watch_status = 'offset:${plexVo}' WHERE file_id = '$(sql_esc "${ytId}")';"
                    elif [[ "${watchStat}" == "watched" ]] && (( plexVc == 0 )); then
                        plex_api GET "/:/scrobble?identifier=com.plexapp.plugins.library&key=${matchedRk}" >/dev/null || true
                    elif [[ "${watchStat}" =~ ^offset:([0-9]+)$ ]] && (( plexVc == 0 && plexVo == 0 )); then
                        plex_api GET "/:/progress?identifier=com.plexapp.plugins.library&key=${matchedRk}&time=${BASH_REMATCH[1]}&state=stopped" >/dev/null || true
                    fi
                fi
                (( ++syncedEpCount ))
            done

            (( syncedEpCount > 0 )) && printOutput "3" "Synced metadata for [${syncedEpCount}] episode(s) in [${chanName}]."
        done
    else
        printOutput "4" "No unsynced Video channels/episodes in Video Library [${PLEX_VID_LIB}]."
    fi
fi

declare -A ART_COVER_BY_YT=()
declare -A SINGLE_ALB_YT=()

################################################################################
# Step 3: Sync Music Artists, Artwork & Albums (Lazy Bulk Track Index)
################################################################################
if (( SINGLE_PL_MODE == 0 )) && is_valid_uint "${PLEX_AUD_LIB}"; then
    audChanWhere="WHERE EXISTS (SELECT 1 FROM media m WHERE m.channel_id = c.channel_id AND m.audio_status = 'downloaded')"
    if (( SINGLE_CHAN_MODE == 1 || SINGLE_YT_MODE == 1 )); then
        audChanWhere+=" AND c.channel_id = '$(sql_esc "${TARGET_CHAN_ID}")'"
    elif [[ "${MODE}" != "full" ]]; then
        audChanWhere+=" AND (c.audio_rating_key IS NULL OR EXISTS (
            SELECT 1 FROM media m WHERE m.channel_id = c.channel_id
              AND m.audio_status = 'downloaded'
              AND m.album_rating_key IS NULL
        ))"
    fi

    audChanRows=()
    if (( SINGLE_YT_MODE == 0 )) || [[ "${YT_ASTAT}" == "downloaded" ]]; then
        readarray -t audChanRows < <(db_query "SELECT c.channel_id, c.name, c.name_safe,
                                                      c.created_epoch,
                                                      COALESCE(UNIX_TIMESTAMP(c.created_at), 0),
                                                      COALESCE(c.sub_count, 0),
                                                      COALESCE(c.vid_count, 0),
                                                      COALESCE(c.view_count, 0),
                                                      COALESCE(NULLIF(c.country, ''), 'none'),
                                                      COALESCE(NULLIF(c.handle, ''), 'none'),
                                                      COALESCE(NULLIF(c.custom_url, ''), 'none'),
                                                      COALESCE(NULLIF(c.description, ''), 'none'),
                                                      COALESCE(DATE_FORMAT(c.updated_at, '%Y-%m-%d %H:%i:%s'), 'none'),
                                                      c.dir_path,
                                                      COALESCE(c.audio_rating_key, 0)
                                               FROM channels c ${audChanWhere};")
    fi

    if [[ "${#audChanRows[@]}" -gt 0 && -n "${audChanRows[0]:-}" ]]; then
        printOutput "3" "Syncing Music Artists & Albums in Audio Library [${PLEX_AUD_LIB}] (${#audChanRows[@]} artist(s))..."

        isBulkAud=0
        if (( SINGLE_CHAN_MODE == 0 && SINGLE_YT_MODE == 0 )); then
            isBulkAud=1
            load_plex_artists
        fi

        for acRow in "${audChanRows[@]}"; do
            [[ -z "${acRow}" ]] && continue
            IFS=$'\t' read -r chanId chanName chanNameSafe chanEpoch chanCreatedAtEpoch chanSubs chanVids chanViews chanCountry chanHandle chanCustomUrl chanDesc chanUpdatedAt chanDir artistRk <<<"${acRow}"
            chanName="$(unesc_if_needed "${chanName}")"
            chanNameSafe="$(unesc_if_needed "${chanNameSafe}")"
            chanDir="$(unesc_if_needed "${chanDir}")"
            [[ "${chanCountry}" != "none" ]] && chanCountry="$(unesc_if_needed "${chanCountry}")"
            [[ "${chanHandle}" != "none" ]] && chanHandle="$(unesc_if_needed "${chanHandle}")"
            [[ "${chanCustomUrl}" != "none" ]] && chanCustomUrl="$(unesc_if_needed "${chanCustomUrl}")"

            prevArtistRk="${artistRk}"
            if (( artistRk > 0 )); then
                if (( isBulkAud == 1 )); then
                    if [[ -z "${PLEX_ARTIST_EXISTS[_${artistRk}]:-}" ]]; then
                        printOutput "2" "Cached Plex Artist ratingKey [${artistRk}] for [${chanName}] no longer exists -- Re-matching."
                        db_query "UPDATE channels SET audio_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';"
                        artistRk=0
                        prevArtistRk=0
                    fi
                else
                    aMetaJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${artistRk}" || true)"
                    aCheckRk="$(jq -r '.MediaContainer.Metadata[0].ratingKey // empty' <<<"${aMetaJson}" 2>/dev/null || true)"
                    if [[ -z "${aCheckRk}" ]]; then
                        printOutput "2" "Cached Plex Artist ratingKey [${artistRk}] for [${chanName}] no longer exists -- Re-matching."
                        db_query "UPDATE channels SET audio_rating_key = NULL WHERE channel_id = '$(sql_esc "${chanId}")';"
                        artistRk=0
                        prevArtistRk=0
                    else
                        PLEX_ARTIST_EXISTS["_${artistRk}"]=1
                        PLEX_ARTIST_THUMB["_${artistRk}"]="$(jq -r '.MediaContainer.Metadata[0].thumb // "-"' <<<"${aMetaJson}" 2>/dev/null || echo "-")"
                        PLEX_ARTIST_UPDATED["_${artistRk}"]="$(jq -r '.MediaContainer.Metadata[0].updatedAt // 0' <<<"${aMetaJson}" 2>/dev/null || echo "0")"
                    fi
                fi
            fi

            if (( artistRk == 0 )); then
                if (( isBulkAud == 0 && AUD_SCANNED == 0 )); then
                    printOutput "3" "Triggering Plex scan on Audio Library section [${PLEX_AUD_LIB}] for unmatched artist [${chanName}]..."
                    plex_api GET "/library/sections/${PLEX_AUD_LIB}/refresh" >/dev/null || true
                    AUD_SCANNED=1
                    wait_for_plex_scanner
                    PLEX_ARTISTS_LOADED=0
                    PLEX_TRACKS_LOADED=0
                    PLEX_ALBUMS_META_LOADED=0
                fi
                load_plex_artists

                artistRk="${PLEX_ARTIST_BY_TITLE["_${chanName}"]:-${PLEX_ARTIST_BY_TITLE["_${chanNameSafe}"]:-${PLEX_ARTIST_BY_TITLE["_${chanDir}"]:-0}}}"
                if (( artistRk == 0 )); then
                    load_plex_audio_tracks
                    artistRk="${PLEX_ARTIST_BY_CHAN["_${chanId}"]:-0}"
                fi

                if is_valid_uint "${artistRk}" && (( artistRk > 0 )); then
                    db_query "UPDATE channels SET audio_rating_key = ${artistRk} WHERE channel_id = '$(sql_esc "${chanId}")';"
                    printOutput "3" "Matched Artist [${chanName}] -> Plex Artist ratingKey [${artistRk}]"
                else
                    printOutput "2" "Could not find Plex Artist for [${chanName}] (${chanId})"
                    continue
                fi
            fi

            isNewArtist=0
            (( prevArtistRk == 0 )) && isNewArtist=1
            artForce="${isNewArtist}"
            (( SINGLE_CHAN_MODE == 1 )) && artForce=1

            artBaseParams="type=8&id=${artistRk}&includeExternalMedia=1&title.value=$(raw_url_encode "${chanName}")&title.locked=1"
            artSummaryEnc="$(plex_encode_channel_summary "${chanId}" "${chanDesc}" "${chanHandle}" "${chanCustomUrl}" "${chanSubs}" "${chanVids}" "${chanViews}" "${chanEpoch}" "${chanCreatedAtEpoch}" "${chanCountry}" "${chanUpdatedAt}" 6000)"
            putRc=0
            plex_put_metadata "/library/sections/${PLEX_AUD_LIB}/all" "${artBaseParams}" "${artSummaryEnc}" 0 || putRc=$?
            if (( putRc == 14 )); then
                artSummaryEnc="$(plex_encode_channel_summary "${chanId}" "${chanDesc}" "${chanHandle}" "${chanCustomUrl}" "${chanSubs}" "${chanVids}" "${chanViews}" "${chanEpoch}" "${chanCreatedAtEpoch}" "${chanCountry}" "${chanUpdatedAt}" 2500)"
                plex_put_metadata "/library/sections/${PLEX_AUD_LIB}/all" "${artBaseParams}" "${artSummaryEnc}" 0 || true
            fi
            (( SINGLE_CHAN_MODE == 1 )) && printOutput "3" "Updated Plex Artist summary & metadata for [${chanName}] (ratingKey: ${artistRk})."

            artistDir="${AUDIO_DIR}/${chanDir}"
            if [[ -f "${artistDir}/artist.jpg" ]]; then
                maybe_upload_plex_art "${artistRk}" "posters" "${artistDir}/artist.jpg" "${PLEX_ARTIST_THUMB[_${artistRk}]:-}" "${PLEX_ARTIST_UPDATED[_${artistRk}]:-0}" "${artForce}" || true
            fi

            albWhere="WHERE channel_id = '$(sql_esc "${chanId}")' AND audio_status = 'downloaded'"
            if (( SINGLE_YT_MODE == 1 )); then
                albWhere+=" AND file_id = '$(sql_esc "${TARGET_YT_ID}")'"
            elif [[ "${MODE}" != "full" ]]; then
                albWhere+=" AND album_rating_key IS NULL"
            fi

            albRows=()
            readarray -t albRows < <(db_query "SELECT file_id, title, title_safe, upload_epoch,
                                                      COALESCE(NULLIF(description, ''), 'none'),
                                                      COALESCE(album_rating_key, 0)
                                               FROM media ${albWhere};")

            if [[ "${#albRows[@]}" -eq 0 || -z "${albRows[0]:-}" ]]; then
                continue
            fi

            ART_COVER_BY_YT=()
            if [[ -d "${artistDir}" ]]; then
                while IFS= read -r covFile; do
                    [[ -z "${covFile}" ]] && continue
                    covParent="${covFile%/*}"
                    covYt="$(extract_yt_id_from_tag "${covParent##*/}" || true)"
                    [[ -n "${covYt}" ]] && ART_COVER_BY_YT["_${covYt}"]="${covFile}"
                done < <(find "${artistDir}" -mindepth 2 -maxdepth 2 -type f -name "cover.jpg" 2>/dev/null | sort || true)
            fi

            if (( isBulkAud == 1 )); then
                load_plex_audio_tracks
                load_plex_albums_meta
            elif (( SINGLE_CHAN_MODE == 1 )); then
                load_plex_audio_tracks
            fi

            syncedAlbCount=0
            altArtistAlbCount=0
            mergedAlbCount=0

            for aRow in "${albRows[@]}"; do
                [[ -z "${aRow}" ]] && continue
                IFS=$'\t' read -r ytId aTitle aTitleSafe aEpoch aDesc curAlbRk <<<"${aRow}"
                aTitle="$(unesc_if_needed "${aTitle}")"
                aTitleSafe="$(unesc_if_needed "${aTitleSafe}")"

                matchedAlbRk=0
                if (( SINGLE_YT_MODE == 1 && curAlbRk > 0 && PLEX_TRACKS_LOADED == 0 )); then
                    albSingleJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${curAlbRk}" || true)"
                    if [[ -n "${albSingleJson}" ]]; then
                        IFS=$'\t' read -r saRk saTitle saArtRk saArtTitle saThumb saUpd < <(jq -r '.MediaContainer.Metadata[0]? | [
                            (.ratingKey // 0 | tostring),
                            ((.title // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                            (.parentRatingKey // 0 | tostring),
                            ((.parentTitle // "") | gsub("[\r\n\t]+"; " ") | if length > 0 then . else "-" end),
                            ((.thumb // "") | gsub("[\r\n\t]+"; "") | if length > 0 then . else "-" end),
                            (.updatedAt // 0 | tostring)
                        ] | join("\t")' <<<"${albSingleJson}" 2>/dev/null || true)
                        if [[ "${saRk:-0}" == "${curAlbRk}" ]]; then
                            saKidsJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${curAlbRk}/children" || true)"
                            SINGLE_ALB_YT=()
                            while IFS= read -r kFile; do
                                if [[ "${kFile}" =~ \[_?([A-Za-z0-9_-]{11})\]/[^/]+$ ]]; then
                                    SINGLE_ALB_YT["_${BASH_REMATCH[1]}"]=1
                                fi
                            done < <(jq -r '.MediaContainer.Metadata[]?.Media[0].Part[0].file // empty' <<<"${saKidsJson}" 2>/dev/null || true)
                            if (( ${#SINGLE_ALB_YT[@]} == 0 )) || [[ -n "${SINGLE_ALB_YT[_${ytId}]:-}" ]]; then
                                PLEX_ALBUM_EXISTS["_${curAlbRk}"]=1
                                PLEX_ALBUM_TITLE_BY_RK["_${curAlbRk}"]="${saTitle}"
                                PLEX_ALBUM_ARTIST_RK_BY_RK["_${curAlbRk}"]="${saArtRk}"
                                PLEX_ALBUM_ARTIST_TITLE_BY_RK["_${curAlbRk}"]="${saArtTitle}"
                                PLEX_ALBUM_THUMB["_${curAlbRk}"]="${saThumb}"
                                PLEX_ALBUM_UPDATED["_${curAlbRk}"]="${saUpd}"
                                ALBUM_YTID_COUNT["_${curAlbRk}"]="${#SINGLE_ALB_YT[@]}"
                                (( ${#SINGLE_ALB_YT[@]} == 0 )) && ALBUM_YTID_COUNT["_${curAlbRk}"]=1
                                matchedAlbRk="${curAlbRk}"
                            fi
                        fi
                    fi
                fi

                if (( matchedAlbRk == 0 )); then
                    load_plex_audio_tracks
                    matchedAlbRk="${TRACK_ALBUM_RK_BY_YTID["_${ytId}"]:-0}"
                    if (( matchedAlbRk == 0 )); then
                        matchedAlbRk="${PLEX_ALBUM_BY_ARTIST_TITLE["_${artistRk}_${aTitle}"]:-${PLEX_ALBUM_BY_ARTIST_TITLE["_${artistRk}_${aTitleSafe}"]:-0}}"
                    fi
                    if (( matchedAlbRk == 0 && curAlbRk > 0 )) && [[ -n "${PLEX_ALBUM_EXISTS[_${curAlbRk}]:-}" ]]; then
                        matchedAlbRk="${curAlbRk}"
                    fi
                fi

                if ! is_valid_uint "${matchedAlbRk}" || (( matchedAlbRk == 0 )); then
                    printOutput "2" "Album [${ytId}] (${aTitle}) not found in Plex Audio Library [${PLEX_AUD_LIB}] yet."
                    continue
                fi

                sharedCnt="${ALBUM_YTID_COUNT[_${matchedAlbRk}]:-1}"
                if (( sharedCnt > 1 )); then
                    albTitle="${PLEX_ALBUM_TITLE_BY_RK[_${matchedAlbRk}]:-Unknown}"
                    albArtTitle="${PLEX_ALBUM_ARTIST_TITLE_BY_RK[_${matchedAlbRk}]:-Unknown}"
                    printOutput "2" "Album [${ytId}] (${aTitle}) is merged with ${sharedCnt} video(s) inside Plex Album [${albTitle}] (ratingKey: ${matchedAlbRk}, Artist: [${albArtTitle}]) -- Skipping metadata lock until audio tags are fixed."
                    (( ++mergedAlbCount ))
                    continue
                fi

                albArtRk="${PLEX_ALBUM_ARTIST_RK_BY_RK[_${matchedAlbRk}]:-0}"
                if (( albArtRk > 0 && albArtRk != artistRk )); then
                    albArtTitle="${PLEX_ALBUM_ARTIST_TITLE_BY_RK[_${matchedAlbRk}]:-Unknown}"
                    printOutput "4" "Album [${ytId}] (${aTitle}) matched under alternate Plex Artist [${albArtTitle}] (expected [${chanName}]) -- Re-tag audio files to consolidate."
                    (( ++altArtistAlbCount ))
                fi

                if [[ "${curAlbRk}" -ne "${matchedAlbRk}" ]]; then
                    db_query "UPDATE media SET album_rating_key = ${matchedAlbRk} WHERE file_id = '$(sql_esc "${ytId}")';"
                fi

                # Keep album release date in local time to match Season YYYY / upload_year
                aDate="$(date -d "@${aEpoch}" "+%Y-%m-%d" 2>/dev/null || date -u -d "@${aEpoch}" "+%Y-%m-%d")"
                albSecBase="type=9&id=${matchedAlbRk}&includeExternalMedia=1&title.value=$(raw_url_encode "${aTitle}")&title.locked=1&originallyAvailableAt.value=${aDate}&originallyAvailableAt.locked=1"
                # summary + review are both included in the URL, so halve the per-field encoded cap
                aSummaryEnc="$(plex_encode_summary "${aDesc}" "https://www.youtube.com/watch?v=${ytId}" 3000)"
                putRc=0
                plex_put_metadata "/library/sections/${PLEX_AUD_LIB}/all" "${albSecBase}" "${aSummaryEnc}" 1 || putRc=$?
                if (( putRc == 14 )); then
                    aSummaryEnc="$(plex_encode_summary "${aDesc}" "https://www.youtube.com/watch?v=${ytId}" 1200)"
                    putRc=0
                    plex_put_metadata "/library/sections/${PLEX_AUD_LIB}/all" "${albSecBase}" "${aSummaryEnc}" 1 || putRc=$?
                fi
                if (( putRc != 0 )); then
                    albItemBase="title.value=$(raw_url_encode "${aTitle}")&title.locked=1&originallyAvailableAt.value=${aDate}&originallyAvailableAt.locked=1"
                    plex_put_metadata "/library/metadata/${matchedAlbRk}" "${albItemBase}" "${aSummaryEnc}" 1 || true
                fi

                covFile="${ART_COVER_BY_YT[_${ytId}]:-}"
                if [[ -n "${covFile}" ]]; then
                    albForceArt=0
                    (( curAlbRk == 0 || SINGLE_YT_MODE == 1 )) && albForceArt=1
                    if [[ "${albForceArt}" -eq 0 && "${FORCE_ART}" -eq 0 && -z "${PLEX_ALBUM_THUMB[_${matchedAlbRk}]:-}" ]]; then
                        if (( isBulkAud == 0 )); then
                            amJson="$(PLEX_API_QUIET=1 plex_api GET "/library/metadata/${matchedAlbRk}" || true)"
                            PLEX_ALBUM_THUMB["_${matchedAlbRk}"]="$(jq -r '.MediaContainer.Metadata[0].thumb // "-"' <<<"${amJson}" 2>/dev/null || echo "-")"
                            PLEX_ALBUM_UPDATED["_${matchedAlbRk}"]="$(jq -r '.MediaContainer.Metadata[0].updatedAt // 0' <<<"${amJson}" 2>/dev/null || echo "0")"
                        fi
                    fi
                    maybe_upload_plex_art "${matchedAlbRk}" "posters" "${covFile}" "${PLEX_ALBUM_THUMB[_${matchedAlbRk}]:-}" "${PLEX_ALBUM_UPDATED[_${matchedAlbRk}]:-0}" "${albForceArt}" || true
                fi

                (( ++syncedAlbCount ))
            done

            if (( syncedAlbCount > 0 || altArtistAlbCount > 0 || mergedAlbCount > 0 )); then
                printOutput "3" "Audio [${chanName}]: Synced [${syncedAlbCount}] album(s)${altArtistAlbCount:+ (${altArtistAlbCount} under alternate Plex artist)}${mergedAlbCount:+ | Skipped [${mergedAlbCount}] merged album(s) needing tag fix}."
            fi
        done
    else
        printOutput "4" "No unsynced Music artists/albums in Audio Library [${PLEX_AUD_LIB}]."
    fi
fi

################################################################################
# Step 4: Diff-Sync Video & Audio Playlists (Order-Preserving)
################################################################################
function load_plex_playlists {
    local plType="${1}"
    if [[ "${plType}" == "audio" ]]; then
        (( ALL_AUD_PL_LOADED == 1 )) && return 0
        ALL_AUD_PL_JSON="$(plex_api GET "/playlists?playlistType=audio" || true)"
        ALL_AUD_PL_LOADED=1
    else
        (( ALL_VID_PL_LOADED == 1 )) && return 0
        ALL_VID_PL_JSON="$(plex_api GET "/playlists?playlistType=video" || true)"
        ALL_VID_PL_LOADED=1
    fi
}

function sync_single_plex_playlist {
    local plId="${1}"
    local plType="${2}" # 'video' or 'audio'
    local plTitle="${3}"
    local plDesc="${4}"
    local plImg="${5}"
    local existingRk="${6:-0}"
    shift 6
    local ratingKeys=("$@")
    local targetLen="${#ratingKeys[@]}"

    if (( existingRk > 0 )); then
        local checkPl
        checkPl="$(PLEX_API_QUIET=1 plex_api GET "/playlists/${existingRk}" | jq -r '.MediaContainer.Metadata[0].ratingKey // empty' 2>/dev/null || true)"
        [[ -z "${checkPl}" ]] && existingRk=0
    fi

    if (( existingRk == 0 )); then
        (( targetLen == 0 )) && return 0
        load_plex_playlists "${plType}"
        local allPlJson="${ALL_VID_PL_JSON}"
        [[ "${plType}" == "audio" ]] && allPlJson="${ALL_AUD_PL_JSON}"
        existingRk="$(jq -r --arg t "${plTitle}" '.MediaContainer.Metadata[]? | select(.title == $t) | .ratingKey' <<<"${allPlJson}" 2>/dev/null | head -n 1 || true)"
        is_valid_uint "${existingRk}" || existingRk=0
    fi

    local isNewPl=0 itemsChanged=0 addOk=1 metaOk=1

    if (( targetLen == 0 )); then
        printOutput "3" "Clearing Plex [${plType}] playlist [${plTitle}] (ratingKey: ${existingRk}, 0 downloaded items remaining)..."
        if ! plex_api DELETE "/playlists/${existingRk}/items" >/dev/null; then
            return 1
        fi
        itemsChanged=1
    elif (( existingRk == 0 )); then
        isNewPl=1
        itemsChanged=1
        local firstUri="server://${PLEX_MACHINE_ID}/com.plexapp.plugins.library/library/metadata/${ratingKeys[0]}"
        printOutput "3" "Creating new Plex [${plType}] playlist: [${plTitle}] (${targetLen} item(s))..."
        local createJson
        createJson="$(plex_api POST "/playlists?uri=$(raw_url_encode "${firstUri}")&title=$(raw_url_encode "${plTitle}")&smart=0&type=${plType}" || true)"
        existingRk="$(jq -r '.MediaContainer.Metadata[0].ratingKey // 0' <<<"${createJson}" 2>/dev/null || echo "0")"
        if ! is_valid_uint "${existingRk}" || (( existingRk == 0 )); then
            printOutput "1" "Failed to create Plex [${plType}] playlist [${plTitle}]."
            return 1
        fi
        local i itemUri
        for (( i=1; i<targetLen; i++ )); do
            itemUri="server://${PLEX_MACHINE_ID}/com.plexapp.plugins.library/library/metadata/${ratingKeys[i]}"
            if ! plex_api PUT "/playlists/${existingRk}/items?uri=$(raw_url_encode "${itemUri}")" >/dev/null; then
                addOk=0
            fi
        done
    else
        local itemsJson
        itemsJson="$(PLEX_API_QUIET=1 plex_api GET "/playlists/${existingRk}/items" || true)"
        local -a curKeys=()
        if [[ -n "${itemsJson}" ]]; then
            if [[ "${plType}" == "audio" ]]; then
                local rkLine prevKey=""
                while IFS= read -r rkLine; do
                    [[ -z "${rkLine}" ]] && continue
                    if [[ "${rkLine}" != "${prevKey}" ]]; then
                        curKeys+=("${rkLine}")
                        prevKey="${rkLine}"
                    fi
                done < <(jq -r '.MediaContainer.Metadata[]?.parentRatingKey // empty | tostring' <<<"${itemsJson}" 2>/dev/null || true)
            else
                readarray -t curKeys < <(jq -r '.MediaContainer.Metadata[]?.ratingKey // empty | tostring' <<<"${itemsJson}" 2>/dev/null || true)
            fi
        fi

        local curLen="${#curKeys[@]}"
        local prefixLen=0
        while (( prefixLen < curLen && prefixLen < targetLen )); do
            if [[ "${curKeys[prefixLen]}" != "${ratingKeys[prefixLen]}" ]]; then
                break
            fi
            (( ++prefixLen ))
        done

        local appendFrom=0
        if (( curLen == targetLen && prefixLen == targetLen )); then
            printOutput "4" "Plex [${plType}] playlist [${plTitle}] (ratingKey: ${existingRk}) already matches ${targetLen} item(s) -- Skipping item rewrite."
            appendFrom="${targetLen}"
        elif (( curLen > 0 && prefixLen == curLen && curLen < targetLen )); then
            printOutput "3" "Appending [$(( targetLen - curLen ))] item(s) to Plex [${plType}] playlist [${plTitle}] (ratingKey: ${existingRk}, total: ${targetLen})..."
            itemsChanged=1
            appendFrom="${curLen}"
        else
            printOutput "3" "Rebuilding Plex [${plType}] playlist [${plTitle}] (ratingKey: ${existingRk}, ${targetLen} item(s))..."
            if ! plex_api DELETE "/playlists/${existingRk}/items" >/dev/null; then
                return 1
            fi
            itemsChanged=1
            appendFrom=0
        fi

        local i itemUri
        for (( i=appendFrom; i<targetLen; i++ )); do
            itemUri="server://${PLEX_MACHINE_ID}/com.plexapp.plugins.library/library/metadata/${ratingKeys[i]}"
            if ! plex_api PUT "/playlists/${existingRk}/items?uri=$(raw_url_encode "${itemUri}")" >/dev/null; then
                addOk=0
            fi
        done
    fi

    local plSummaryEnc plBaseParams plPutRc=0
    plBaseParams="title.value=$(raw_url_encode "${plTitle}")"
    plSummaryEnc="$(plex_encode_summary "${plDesc}" "https://www.youtube.com/playlist?list=${plId}" 6000)"
    plex_api PUT "/library/metadata/${existingRk}?${plBaseParams}&summary.value=${plSummaryEnc}" >/dev/null || plPutRc=1
    if (( plPutRc == 1 )) && [[ "${PLEX_HTTP_CODE}" == "414" ]]; then
        plSummaryEnc="$(plex_encode_summary "${plDesc}" "https://www.youtube.com/playlist?list=${plId}" 2500)"
        plPutRc=0
        plex_api PUT "/library/metadata/${existingRk}?${plBaseParams}&summary.value=${plSummaryEnc}" >/dev/null || plPutRc=1
    fi
    (( plPutRc != 0 )) && metaOk=0

    if (( isNewPl == 1 || itemsChanged == 1 || SINGLE_PL_MODE == 1 || FORCE_ART == 1 )) \
       && [[ -n "${plImg}" && "${plImg}" != "none" ]] && is_valid_url "${plImg}"; then
        plex_api POST "/library/metadata/${existingRk}/posters?url=$(raw_url_encode "${plImg}")" >/dev/null || true
    fi

    if [[ "${plType}" == "audio" ]]; then
        db_query "UPDATE playlists SET plex_audio_rating_key = ${existingRk} WHERE playlist_id = '$(sql_esc "${plId}")';"
    else
        db_query "UPDATE playlists SET plex_rating_key = ${existingRk} WHERE playlist_id = '$(sql_esc "${plId}")';"
    fi

    (( addOk == 1 && metaOk == 1 ))
}

if (( SINGLE_CHAN_MODE == 0 && SINGLE_YT_MODE == 0 )); then
    plWhere="WHERE p.needs_plex_sync = 1"
    if (( SINGLE_PL_MODE == 1 )); then
        plWhere="WHERE p.playlist_id = '$(sql_esc "${TARGET_PL_ID}")'"
    elif [[ "${MODE}" == "full" ]]; then
        plWhere=""
    fi

    plRows=()
    readarray -t plRows < <(db_query "SELECT p.playlist_id, p.title,
                                             COALESCE(NULLIF(p.description, ''), 'none'),
                                             COALESCE(NULLIF(p.image_url, ''), 'none'),
                                             COALESCE(p.plex_rating_key, 0),
                                             COALESCE(p.plex_audio_rating_key, 0),
                                             COALESCE(s.video_resolution, 'original'),
                                             COALESCE(s.audio_format, 'none')
                                      FROM playlists p
                                      LEFT JOIN sources s ON p.source_id = s.source_id
                                      ${plWhere};")

    for pRow in "${plRows[@]}"; do
        [[ -z "${pRow}" ]] && continue
        IFS=$'\t' read -r plId plTitle plDesc plImg vidPlRk audPlRk sVidRes sAudFmt <<<"${pRow}"
        plTitle="$(unesc_if_needed "${plTitle}")"
        plOk=1

        if [[ "${sVidRes}" != "none" ]] && is_valid_uint "${PLEX_VID_LIB}"; then
            vidKeys=()
            readarray -t vidKeys < <(db_query "SELECT m.video_rating_key
                                               FROM playlist_items pi
                                               JOIN media m ON pi.file_id = m.file_id
                                               WHERE pi.playlist_id = '$(sql_esc "${plId}")'
                                                 AND pi.is_present = 1
                                                 AND m.video_status = 'downloaded'
                                                 AND m.video_rating_key IS NOT NULL
                                               ORDER BY pi.playlist_index ASC;")
            if (( ${#vidKeys[@]} > 0 )) && [[ -n "${vidKeys[0]:-}" ]]; then
                sync_single_plex_playlist "${plId}" "video" "${plTitle}" "${plDesc}" "${plImg}" "${vidPlRk}" "${vidKeys[@]}" || plOk=0
            elif (( vidPlRk > 0 )); then
                sync_single_plex_playlist "${plId}" "video" "${plTitle}" "${plDesc}" "${plImg}" "${vidPlRk}" || plOk=0
            fi
        fi

        if [[ "${sAudFmt}" == "opus" || "${sAudFmt}" == "mp3" ]] && is_valid_uint "${PLEX_AUD_LIB}"; then
            audKeys=()
            readarray -t audKeys < <(db_query "SELECT m.album_rating_key
                                               FROM playlist_items pi
                                               JOIN media m ON pi.file_id = m.file_id
                                               WHERE pi.playlist_id = '$(sql_esc "${plId}")'
                                                 AND pi.is_present = 1
                                                 AND m.audio_status = 'downloaded'
                                                 AND m.album_rating_key IS NOT NULL
                                               ORDER BY pi.playlist_index ASC;")
            if (( ${#audKeys[@]} > 0 )) && [[ -n "${audKeys[0]:-}" ]]; then
                sync_single_plex_playlist "${plId}" "audio" "${plTitle}" "${plDesc}" "${plImg}" "${audPlRk}" "${audKeys[@]}" || plOk=0
            elif (( audPlRk > 0 )); then
                sync_single_plex_playlist "${plId}" "audio" "${plTitle}" "${plDesc}" "${plImg}" "${audPlRk}" || plOk=0
            fi
        fi

        if (( plOk == 1 )); then
            db_query "UPDATE playlists SET needs_plex_sync = 0 WHERE playlist_id = '$(sql_esc "${plId}")';"
        else
            printOutput "2" "Playlist [${plTitle}] (${plId}) had sync errors -- Leaving needs_plex_sync = 1 for retry."
        fi
    done
fi

if (( ART_UPLOADED > 0 || ART_FAILED > 0 )); then
    printOutput "3" "Plex synchronization complete (artwork uploaded: ${ART_UPLOADED}$( (( ART_FAILED > 0 )) && printf ', failed: %d' "${ART_FAILED}" ))."
else
    printOutput "3" "Plex synchronization complete."
fi
