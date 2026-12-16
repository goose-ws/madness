FROM alpine:3.20

RUN apk add --no-cache \
    bash \
    ca-certificates \
    coreutils \
    curl \
    ffmpeg \
    findutils \
    font-dejavu \
    grep \
    imagemagick \
    jq \
    mariadb-client \
    py3-flask \
    py3-gunicorn \
    py3-pymysql \
    python3 \
    shadow \
    su-exec \
    tzdata \
    && curl -fsSL https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp \
    && chmod a+rx /usr/local/bin/yt-dlp \
    && addgroup -g 1000 madness \
    && adduser -u 1000 -G madness -h /home/madness -s /bin/bash -D madness \
    && printf 'if [[ "$(id -u)" -eq 0 && -z "${AS_ROOT:-}" ]]; then\n    exec su-exec madness:madness bash\nfi\n' > /root/.bashrc

# Upstream Deno is built against glibc, so add a real glibc (sgerrand's Alpine
# package) alongside musl. gcompat doesn't work: Deno needs __res_init.
# x86_64 only: sgerrand doesn't publish an aarch64 package.
ARG GLIBC_VERSION=2.35-r1
RUN curl -fsSL https://alpine-pkgs.sgerrand.com/sgerrand.rsa.pub \
        -o /etc/apk/keys/sgerrand.rsa.pub \
    && curl -fsSL -o /tmp/glibc.apk \
        "https://github.com/sgerrand/alpine-pkg-glibc/releases/download/${GLIBC_VERSION}/glibc-${GLIBC_VERSION}.apk" \
    && apk add --no-cache --force-overwrite /tmp/glibc.apk \
    && rm -f /tmp/glibc.apk \
    # Deno's ELF interpreter is /lib64/ld-linux-x86-64.so.2, which the package doesn't create
    && mkdir -p /lib64 \
    && ln -sf /usr/glibc-compat/lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2

# Deno also needs a glibc build of libgcc_s, which the package doesn't ship
COPY --from=debian:bookworm-slim /usr/lib/x86_64-linux-gnu/libgcc_s.so.1 /usr/glibc-compat/lib/libgcc_s.so.1

# Install the latest upstream Deno to /usr/local/bin
COPY install-deno.sh /tmp/install-deno.sh
RUN bash /tmp/install-deno.sh && rm -f /tmp/install-deno.sh

WORKDIR /madness

# Copy application files explicitly so stray repo files or secrets are never baked in
COPY entrypoint.bash controller.bash init_db.bash /madness/
COPY lib/ /madness/lib/
COPY scripts/ /madness/scripts/
COPY web/ /madness/web/

# Keep /madness root-owned and read-only to the runtime madness user; create default mount points
RUN find /madness -type d -name '__pycache__' -prune -exec rm -rf {} + \
    && find /madness -type f -name '*.pyc' -delete \
    && chmod -R go-w,a+rX /madness \
    && chmod +x /madness/entrypoint.bash /madness/controller.bash /madness/init_db.bash /madness/scripts/*.bash \
    && mkdir -p /config /media/video /media/audio /media/tmp \
    && chown madness:madness /config /media /media/video /media/audio /media/tmp

ENV WEB_PORT=8080 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${WEB_PORT:-8080}/health" >/dev/null || exit 1

ENTRYPOINT ["/madness/entrypoint.bash"]
CMD ["default"]