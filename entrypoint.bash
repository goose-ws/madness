#!/usr/bin/env bash
set -euo pipefail

################################################################################
# entrypoint.bash
# Configures container user/group to match PUID/PGID, ensures permissions on
# mounted volumes, initializes DB schema if configured, validates cookie.txt,
# and starts both the Web UI server and (once setup completes) the daemon.
################################################################################

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"
export WEB_PORT="${WEB_PORT:-8080}"

echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Configuring madness user with PUID=${PUID} and PGID=${PGID}..."

if [[ "$(id -g madness)" -ne "${PGID}" ]]; then
    groupmod -o -g "${PGID}" madness
fi
if [[ "$(id -u madness)" -ne "${PUID}" ]]; then
    usermod -o -u "${PUID}" madness
fi

mkdir -p /config /media/tmp /home/madness
chown madness:madness /config /media/tmp /home/madness
chown -R madness:madness /madness /media/tmp

for mediaDir in /media/video /media/audio; do
    [[ -d "${mediaDir}" ]] || mkdir -p "${mediaDir}"
    if [[ -w "${mediaDir}" ]]; then
        chown madness:madness "${mediaDir}" 2>/dev/null || true
    else
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [warn]  ${mediaDir} is mounted read-only -- Skipping ownership change."
    fi
done

if [[ -f "/config/db.json" ]]; then
    chown madness:madness /config/db.json
    chmod 600 /config/db.json
    if [[ -f "/madness/init_db.bash" ]]; then
        su-exec madness:madness bash /madness/init_db.bash || true
    fi
else
    echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [warn]  /config/db.json not found -- Starting Web UI in Initial Setup Mode on port ${WEB_PORT}."
fi

if [[ -f "/config/cookie.txt" ]]; then
    if [[ -w "/config/cookie.txt" ]]; then
        chown madness:madness /config/cookie.txt
        chmod 600 /config/cookie.txt
    else
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [warn]  /config/cookie.txt is mounted read-only -- Skipping ownership/permission change."
    fi
fi

if [[ -f "/config/db.json" && -f "/madness/controller.bash" ]]; then
    su-exec madness:madness bash /madness/controller.bash cookie || true
fi

# Relocate yt-dlp into a madness-owned directory so scheduled self-updates work without root
ytdlpBin="$(command -v yt-dlp || true)"
if [[ -n "${ytdlpBin}" && ! -f "/opt/yt-dlp/yt-dlp" ]]; then
    ytdlpReal="$(readlink -f "${ytdlpBin}" 2>/dev/null || echo "${ytdlpBin}")"
    mkdir -p /opt/yt-dlp
    mv "${ytdlpReal}" /opt/yt-dlp/yt-dlp
    printf '#!/bin/sh\nexec /opt/yt-dlp/yt-dlp "$@"\n' > "${ytdlpReal}"
    chmod 755 "${ytdlpReal}"
fi
YTDLP_UPDATED_ON_START=0
if [[ -f "/opt/yt-dlp/yt-dlp" ]]; then
    chown -R madness:madness /opt/yt-dlp
    chmod 755 /opt/yt-dlp /opt/yt-dlp/yt-dlp
    echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Checking for yt-dlp updates on startup..."
    if ytdlpOut="$(su-exec madness:madness yt-dlp -U 2>&1)"; then
        YTDLP_UPDATED_ON_START=1
        ytdlpVer="$(su-exec madness:madness yt-dlp --version 2>/dev/null || echo unknown)"
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  yt-dlp startup check complete (version: ${ytdlpVer})."
    else
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [warn]  yt-dlp startup update failed: $(tr '\n' ' ' <<<"${ytdlpOut}" | sed 's/  */ /g')"
    fi
fi
export YTDLP_UPDATED_ON_START
export PYTHONDONTWRITEBYTECODE=1
_ub_norm="$(printf '%s' "${URL_BASE:-}" | tr -s '/')"
_ub_norm="${_ub_norm#/}"
_ub_norm="${_ub_norm%/}"
if [[ -n "${_ub_norm}" ]]; then
    _ub_norm="/${_ub_norm}"
fi
export URL_BASE="${_ub_norm}"

if [[ "${1:-default}" == "default" ]]; then
    echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Starting Web UI on port ${WEB_PORT}${URL_BASE:+ (base: ${URL_BASE})} and scheduler daemon watcher..."
    IFS= read -r -d '' supScript <<'SUP_EOF' || true
set -uo pipefail

_cnf_esc() {
    local v="${1:-}"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '%s' "${v}"
}

run_daemon_supervisor() {
    local cfg="/config/db.json"
    local cnf="/tmp/.madness_wait_my.cnf"
    local logged_wait=0
    local stop_req=0
    local child_pid=""
    local first_start=1

    on_stop() {
        stop_req=1
        rm -f "${cnf}"
        if [[ -n "${child_pid}" ]] && kill -0 "${child_pid}" 2>/dev/null; then
            kill -TERM "${child_pid}" 2>/dev/null || true
        fi
    }
    trap on_stop INT TERM
    trap 'rm -f "${cnf}"' EXIT

    while (( stop_req == 0 )); do
        if [[ -s "${cfg}" ]]; then
            local dbHost dbPort dbName dbUser dbPass
            dbHost="$(jq -r '.host // empty' "${cfg}" 2>/dev/null || true)"
            dbPort="$(jq -r '.port // 3306' "${cfg}" 2>/dev/null || true)"
            [[ "${dbPort}" =~ ^[0-9]+$ ]] || dbPort=3306
            dbName="$(jq -r '.database // empty' "${cfg}" 2>/dev/null || true)"
            dbUser="$(jq -r '.user // empty' "${cfg}" 2>/dev/null || true)"
            dbPass="$(jq -r '.password // empty' "${cfg}" 2>/dev/null || true)"

            if [[ -n "${dbHost}" && -n "${dbName}" && -n "${dbUser}" && -n "${dbPass}" ]]; then
                {
                    printf '[client]\n'
                    printf 'host="%s"\n' "$(_cnf_esc "${dbHost}")"
                    printf 'port=%s\n' "${dbPort}"
                    printf 'user="%s"\n' "$(_cnf_esc "${dbUser}")"
                    printf 'password="%s"\n' "$(_cnf_esc "${dbPass}")"
                    printf 'default-character-set=utf8mb4\n'
                } > "${cnf}"
                chmod 600 "${cnf}"
                local doneVal=""
                doneVal="$(mariadb --defaults-extra-file="${cnf}" -N -B -D "${dbName}" \
                    -e "SELECT setting_value FROM settings WHERE setting_key = 'setup_completed' LIMIT 1;" 2>/dev/null || true)"
                rm -f "${cnf}"

                if [[ "${doneVal}" == "1" ]]; then
                    if (( logged_wait == 1 )); then
                        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Initial setup completed -- Starting background scheduler daemon..."
                    fi
                    break
                fi
            fi
        fi

        if (( logged_wait == 0 )); then
            echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Daemon paused until initial setup is completed at http://<host>:${WEB_PORT:-8080}${URL_BASE:-}/setup"
            logged_wait=1
        fi
        sleep 3 &
        child_pid=$!
        wait "${child_pid}" 2>/dev/null || true
        child_pid=""
    done

    while (( stop_req == 0 )); do
        (( first_start == 0 )) && export YTDLP_UPDATED_ON_START=0
        first_start=0

        /madness/controller.bash daemon &
        child_pid=$!
        local rc=0
        wait "${child_pid}" || rc=$?
        child_pid=""
        (( stop_req == 1 )) && break

        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [warn]  Scheduler daemon exited unexpectedly (code ${rc}) -- Restarting in 5s..."
        sleep 5 &
        child_pid=$!
        wait "${child_pid}" 2>/dev/null || true
        child_pid=""
    done
    exit 0
}

shutting_down=0
sup_pid=""
web_pid=""

shutdown_all() {
    shutting_down=1
    echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [info]  Shutdown signal received -- Stopping Web UI and scheduler daemon..."
    [[ -n "${sup_pid}" ]] && kill -TERM "${sup_pid}" 2>/dev/null || true
    [[ -n "${web_pid}" ]] && kill -TERM "${web_pid}" 2>/dev/null || true
    [[ -n "${web_pid}" ]] && wait "${web_pid}" 2>/dev/null || true
    [[ -n "${sup_pid}" ]] && wait "${sup_pid}" 2>/dev/null || true
    exit 0
}
trap shutdown_all INT TERM

run_daemon_supervisor &
sup_pid=$!

gunicorn --bind "0.0.0.0:${WEB_PORT:-8080}" --workers 2 --threads 4 --chdir /madness/web app:app &
web_pid=$!

while (( shutting_down == 0 )); do
    rc=0
    wait -n "${web_pid}" "${sup_pid}" || rc=$?
    (( shutting_down == 1 )) && break
    if ! kill -0 "${web_pid}" 2>/dev/null; then
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [error] Web UI (gunicorn) exited (code ${rc}) -- Stopping daemon and exiting."
        kill -TERM "${sup_pid}" 2>/dev/null || true
        wait "${sup_pid}" 2>/dev/null || true
        (( rc == 0 )) && rc=1
        exit "${rc}"
    fi
    if ! kill -0 "${sup_pid}" 2>/dev/null; then
        echo "entrypoint.bash   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [error] Daemon supervisor exited unexpectedly (code ${rc}) -- Stopping Web UI and exiting."
        kill -TERM "${web_pid}" 2>/dev/null || true
        wait "${web_pid}" 2>/dev/null || true
        (( rc == 0 )) && rc=1
        exit "${rc}"
    fi
done
SUP_EOF
    exec su-exec madness:madness bash -c "${supScript}"
else
    exec su-exec madness:madness "$@"
fi
