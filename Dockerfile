# syntax=docker/dockerfile:1

##############################################################################
# build — runs natively and cross-compiles via GOOS/GOARCH, so the Go build
# never goes through QEMU on a multi-arch build.
##############################################################################
FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine3.24 AS builder

ENV CGO_ENABLED=0
WORKDIR /src

# Dependencies first, so editing source doesn't re-download the module graph.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY . .

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" \
      -o /out/pdf-renderer .

##############################################################################
# distroless — the runtime base: glibc, libstdc++, CA certificates and tzdata,
# with no shell and no package manager. Pinned by digest because distroless
# publishes no versioned tags; Dependabot keeps the digest current.
##############################################################################
FROM gcr.io/distroless/cc-debian13:nonroot@sha256:46bae1955087b0be4992274c775bbc94896c664fad4a45c0ab0cbbb6d4cf47ea AS distroless

##############################################################################
# rootfs — assembles every file the runtime adds on top of distroless.
##############################################################################
# chromedp/headless-shell is Chromium's headless shell on Debian trixie, the
# same release and glibc as cc-debian13, so its files run unchanged on the
# distroless base. The Chrome team recommends this binary (rather than full
# Chrome in new-headless mode) for exactly this workload: it needs no X11, no
# Wayland and no D-Bus. Only its files are copied out; its shell, apt and
# coreutils stay behind.
FROM chromedp/headless-shell:159.0.8154.59 AS rootfs

# The base image ships NO FONTS. Chromium with an empty fontconfig renders tofu
# boxes or nothing at all, so these are required, not optional.
#
# Build with --build-arg FONTS="fonts-liberation" for a Latin-only image; see
# the README for sizes. fonts-noto-cjk-extra (215MB installed) is deliberately
# excluded.
ARG FONTS="fonts-liberation fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji"
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends tini fontconfig ${FONTS} \
 && fc-cache -f \
 && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

COPY --from=distroless /etc/passwd /etc/group /tmp/distroless/
COPY --from=distroless /var/lib/dpkg/status.d/ /tmp/distroless/status.d/

# Copy the installed files of every package the runtime needs, with their
# dependencies, into /rootfs:
#   - libnspr4, libnss3, libexpat1: linked by headless-shell
#   - libfontconfig1, libuuid1: loaded by Chromium at runtime
#   - fontconfig: fc-cache and fc-list, which the service runs over mounted fonts
#   - tini: reaps the zygote/renderer/GPU orphans that reparent to PID 1, since
#     the Go runtime will not wait() for arbitrary children
# A package distroless already ships is skipped, and so are debconf, perl-base
# and dpkg, which only maintainer scripts need. A package's dpkg record goes to
# /var/lib/dpkg/status.d, where distroless keeps its own, so image scanners see
# every package.
RUN <<'EOF'
#!/bin/sh
set -eu
installed() { [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; }

skip=" $(ls /tmp/distroless/status.d | grep -v '\.md5sums$' | tr '\n' ' ') debconf perl-base dpkg "
todo="libnspr4 libnss3 libexpat1 libfontconfig1 libuuid1 fontconfig tini ${FONTS}"
keep=""
while [ -n "$todo" ]; do
  set -- $todo; pkg=$1; shift; todo="$*"
  case " $keep $skip " in *" $pkg "*) continue ;; esac
  installed "$pkg" || { echo "required package $pkg is not installed" >&2; exit 1; }
  keep="$keep $pkg"
  # One dependency per line; of the alternatives in "a | b", take the first one
  # that is installed. Version constraints and arch qualifiers are dropped.
  deps=$(dpkg-query -W -f='${Pre-Depends}, ${Depends}' "$pkg" | tr ',' '\n')
  while IFS= read -r group; do
    for alt in $(printf '%s' "$group" | sed 's/([^)]*)//g; s/|/ /g'); do
      alt=${alt%%:*}
      if installed "$alt"; then todo="$todo $alt"; break; fi
    done
  done <<DEPS
$deps
DEPS
done

mkdir -p /rootfs/var/lib/dpkg/status.d
for pkg in $keep; do
  dpkg-query -L "$pkg" | while IFS= read -r f; do
    case "$f" in /usr/share/doc/*|/usr/share/man/*|/usr/share/lintian/*|/usr/share/bug/*) continue ;; esac
    if [ -L "$f" ] || [ -f "$f" ]; then cp -a --parents "$f" /rootfs; fi
  done
  dpkg-query -s "$pkg" > "/rootfs/var/lib/dpkg/status.d/$pkg"
done

# Maintainer scripts create the conf.d links and the cache, so take them whole.
mkdir -p /rootfs/etc /rootfs/var/cache
cp -a /etc/fonts /rootfs/etc/
cp -a /var/cache/fontconfig /rootfs/var/cache/
cp -a /headless-shell /rootfs/

# Mount point for extra fonts supplied at runtime (brand or licensed faces that
# should not be baked into the image). fontconfig already scans this path per
# /etc/fonts/fonts.conf, so a plain bind mount needs no further configuration;
# the service runs fc-cache over it at startup.
mkdir -p /rootfs/usr/local/share/fonts

# Non-root. Chromium writes profile and crash data under $HOME, and an
# unwritable home fails in confusing ways, hence the home directory and the
# XDG vars below.
{ cat /tmp/distroless/passwd; echo 'render:x:10001:10001:render:/home/render:/sbin/nologin'; } > /rootfs/etc/passwd
{ cat /tmp/distroless/group; echo 'render:x:10001:'; } > /rootfs/etc/group
mkdir -p /home-render

# distroless links /bin, /lib and /sbin into /usr. A real directory at one of
# those paths would replace the link when copied over the base.
for d in bin lib lib64 sbin; do
  if [ -e "/rootfs/$d" ]; then echo "rootfs has /$d; package files must live under /usr" >&2; exit 1; fi
done
EOF

##############################################################################
# runtime
##############################################################################
FROM distroless AS runtime

LABEL org.opencontainers.image.title="pdf-renderer" \
      org.opencontainers.image.description="HTML to PDF micro-service (headless Chromium)" \
      org.opencontainers.image.source="https://github.com/m18h/pdf-renderer" \
      org.opencontainers.image.authors="Michael K. Essandoh"

COPY --from=rootfs /rootfs/ /
COPY --from=rootfs --chown=10001:10001 /home-render/ /home/render/
COPY --from=builder /out/pdf-renderer /usr/local/bin/pdf-renderer

# PORT is 8080, not 80: a non-root UID cannot bind a privileged port.
ENV GIN_MODE=release \
    PORT=8080 \
    PDFRENDER_EXEC_PATH=/headless-shell/headless-shell \
    PDFRENDER_LOG_FORMAT=json \
    PDFRENDER_FONTS_DIR=/usr/local/share/fonts \
    HOME=/home/render \
    XDG_CONFIG_HOME=/home/render/.config \
    XDG_CACHE_HOME=/home/render/.cache

USER 10001:10001
WORKDIR /home/render
EXPOSE 8080

# The image has no shell, curl or wget, so the binary probes itself.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["/usr/local/bin/pdf-renderer", "-healthcheck"]

# tini -g puts itself in its own process group and forwards signals to the whole
# group, so SIGTERM reaches the Go process and any stray Chromium.
ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/usr/local/bin/pdf-renderer"]
