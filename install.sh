#!/usr/bin/env sh
# CodeMaster installer.
#
# Detects the OS, CPU and C library of this machine, downloads the matching
# release binaries (cm, cm-mcp, cm-daemon) plus the agent skills, checks that
# the downloaded build actually runs here, installs them into a directory on
# PATH and optionally starts the local PostgreSQL service through Docker,
# Podman or docker compose. No root is needed: the default prefix is a
# writable directory already on PATH (~/.local/bin).
#
# The configuration file it leaves behind is the full template of the build:
# [storage] with the coordinates the installer verified, [embeddings] when
# the user enabled the channel interactively, and every remaining section at
# its default (T173) — `cm config explain` shows what is actually in effect.
# The one exception is [admin]: a debug surface (ADR-0018) the template
# announces as a commented note but never writes live at its defaults.
#
# Typical usage:
#   curl -fsSL https://raw.githubusercontent.com/lvl73/codemaster-dist/master/install.sh -o install.sh
#   sh install.sh
#
# Non-interactive (CI / provisioning):
#   sh install.sh --yes --db docker --password "$(openssl rand -hex 16)"
#
# Everything can be driven by environment variables too; flags win.
# POSIX sh on purpose: the documented way to run this is `sh install.sh`.
set -eu

# Where the release assets live. The publishing repository of the source tree
# and the public distribution repository are different: assets and install.sh
# are what a user downloads, and pointing this at a private repository makes
# every external install fail with a 404 on the first request.
# Repeat-install defaults (M17): every knob read below is an env var, and an
# optional file can set them all at once, so a re-run is `sh install.sh --yes`
# with no retyped flags. The file is sourced before the defaults are read —
# exported like a shell profile would (`set -a`) — and real flags still win,
# because the parser assigns after it. Absent file = today's behavior.
INSTALL_ENV_FILE="${CM_INSTALL_ENV:-$HOME/.codemaster/install.env}"
if [ -f "$INSTALL_ENV_FILE" ]; then
    set -a
    # shellcheck source=/dev/null
    . "$INSTALL_ENV_FILE"
    set +a
fi

REPO="${CM_REPO:-lvl73/codemaster-dist}"
# --from-source needs the source repository, which is not the asset channel.
SOURCE_REPO="${CM_SOURCE_REPO:-$REPO}"
VERSION="${CM_VERSION:-latest}"
PREFIX="${CM_PREFIX:-}"
HOME_DIR="${CODEMASTER_HOME:-$HOME/.codemaster}"
DB="${CM_DB:-}"                                  # auto|compose|docker|podman|none
# Portability contract of the published binaries (ADR-0026): a build must run
# on a host with at least this glibc. The installer enforces it instead of
# letting the dynamic loader print its own message on every later run.
MIN_GLIBC="${CM_MIN_GLIBC:-2.35}"
LIBC="${CM_LIBC:-}"                              # gnu | musl (empty = detect)
TRIPLE=""                                        # empty = detect
TRIPLE_EXPLICIT=0
# The platform checks guard a *downloaded* asset. Building from source or
# installing prebuilt binaries (--local-bin) is still legitimate on a host the
# release does not cover, so those paths only warn.
ASSET_NEEDED=1
ALLOW_UNSUPPORTED=0                              # downgrade platform checks to warnings
UNVERIFIED_ASSETS=0                              # tolerate a missing .sha256 asset
PATH_MODE=""                                     # "" = ask/print | yes = edit rc | no = never
# PostgreSQL parameters: intentionally without hardcoded defaults. Flags and
# env vars win; in an interactive run the installer asks for whatever is unset.
DB_IMAGE="${PG_IMAGE:-}"
DB_USER="${PG_USER:-}"
DB_PASS="${PG_PASSWORD:-}"
DB_PORT="${PG_PORT:-}"
# Memory reservation of the database container (beads T516). PostgreSQL sizes
# shared_buffers from the memory it can see; with no limit it reads the HOST's
# total, and on a machine that also pins a GPU model the kernel answers by
# swapping — which is how a routine index operation turns into an hour of
# disk I/O.
DB_MEM="${PG_MEM_LIMIT:-8g}"
# External instance (--db none): full connection coordinates, asked interactively.
DB_ENDPOINT="${CM_STORAGE_ENDPOINT:-}"
DB_MISSING_HINT=""
DB_DATABASE="${PG_DATABASE:-}"
# storage.namespace is one of the five coordinate keys the daemon requires to
# be non-empty (StorageConfig::REQUIRED_KEYS), but PostgreSQL does not use it
# (PgConfig has no namespace — it is a SurrealDB concept). write_storage_config
# still has to emit it or `cm config init --from-environment` fills the key with
# the empty template default and the daemon refuses to start ("storage.namespace
# are missing"). Default to the product name; overridable, never asked (it
# carries no meaning for the postgres engine).
DB_NAMESPACE="${CODEMASTER_STORAGE_NAMESPACE:-codemaster}"
# Per-instance identity of the managed PostgreSQL: the loopback port is the
# instance key. A second instance on another port never shares a volume, a
# container name or a compose project with the first one, and neither collides
# with a project-local dev docker-compose (same-name collision destroyed a
# developer's stack and made verify_storage reject the "new" password, because
# PostgreSQL bootstraps the superuser password only once, at empty-storage init).
PROJECT=""        # cm-postgres-<port>, set once the port is resolved
CONTAINER=""      # cm-postgres-<port>
VOL=""            # cm-postgres-<port>-data
DB_EXPLICIT=0
DOCKER_OK=0
PODMAN_OK=0
ASSUME_YES="${CM_ASSUME_YES:-0}"
SKIP_RUN=0
FROM_SOURCE="${CM_FROM_SOURCE:-0}"
LOCAL_BIN=""
NO_SKILLS=0
NO_USAGE=0
MERGE_TEMPLATE="${CM_MERGE_TEMPLATE:-0}"
KEEP_CONFIG=0
WITH_COMMUNITIES=0
STORAGE_REUSED=0
LOCAL_SKILLS=""
SKILLS_SRC=""
SKILLS_ASSET=cm-skills.tar.gz
DB_PASS_SET=0
TMPDIR_CM=""

log() { printf 'cm-install: %s\n' "$*"; }
die() { printf 'cm-install: error: %s\n' "$*" >&2; exit 1; }

SECRET_ECHO_OFF=0

cleanup() {
    # A terminal left with echo disabled is worse than a failed install.
    if [ "$SECRET_ECHO_OFF" = 1 ]; then
        stty echo 2>/dev/null || true
        printf '\n' >&2
    fi
    [ -n "$TMPDIR_CM" ] && [ -d "$TMPDIR_CM" ] && rm -rf "$TMPDIR_CM" || true
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
CodeMaster installer — detects OS/CPU/libc, installs the release binaries on PATH.

Usage: sh install.sh [options]

Platform:
  --triple SLUG        target triple instead of the detected one (advanced)
  --libc NAME          gnu | musl instead of the detected C library (advanced)
  --min-glibc VERSION  required glibc for the published build (default 2.35)
  --allow-unsupported  turn the OS/CPU/libc/glibc checks into warnings
  --allow-unverified   install a release asset even when its .sha256 is missing

Install:
  --prefix DIR         install directory (default: first writable directory
                       already on PATH, e.g. ~/.local/bin; /usr/local/bin only
                       for root or after an explicit confirmation)
  --path               also add the install directory to PATH by writing a
                       marked block into the shell startup file
  --no-path            never touch a shell startup file
  --version TAG        release tag to download (default: latest)
  --repo SLUG          GitHub owner/repo of the release assets (env CM_REPO)
  --home PATH          CodeMaster home (default: ~/.codemaster or $CODEMASTER_HOME)
  --from-source        build with cargo instead of downloading release assets
                       (env CM_FROM_SOURCE=1, or install.env below)
  --local-bin DIR      take binaries from DIR instead of downloading (advanced)
  --local-skills DIR   take the portable agent skills from DIR instead of the
                       release asset (e.g. .agents/skills in a checkout)
  --no-skills          do not install agent skills at all (binaries only)
  --no-usage           do not record local usage events ([usage] record=false;
                       the table, reports and identity files stay unused;
                       events never contain paths or query text)
  --merge-template     instead of re-rendering config.toml, append only the
                       keys it lacks (cm-config owns the merge; comments,
                       order, unknown keys and [storage] stay untouched;
                       second run = 0 changes) (env CM_MERGE_TEMPLATE=1)
  --with-communities   enable seeded Leiden community detection ([communities]
                       in config.toml; seed 17, algorithm leiden-rbconfig-1)
  --keep-config        never touch the configuration: reuse a working
                       config.toml as it is (fails if doctor does not confirm
                       it). A repeat run on a live install needs no answers
  --no-run             do not start PostgreSQL or the daemon
  -y, --yes            non-interactive: accept defaults (env CM_ASSUME_YES=1)
  -h, --help           show this help

PostgreSQL:
  --db MODE            auto|compose|docker|podman|none (default: prompt or auto)
  --image REF          PostgreSQL image (env PG_IMAGE; interactive prompt
                       defaults to pgvector/pgvector:pg17)
  --user NAME          PostgreSQL superuser (env PG_USER; asked interactively)
  --password PASS      PostgreSQL password (env PG_PASSWORD; asked interactively,
                       empty answer = generated)
  --port PORT          PostgreSQL loopback port (env PG_PORT; asked interactively).
  --mem SIZE           memory limit of the database container, e.g. 4g or 512m
                       (env PG_MEM_LIMIT; default 8g). PostgreSQL sizes
                       shared_buffers from this number, so it is a reservation,
                       not a guess.
  --mem-unlimited      do not limit the database container's memory (not recommended:
                       shared_buffers then sizes itself from the whole host)
                       The port keys the managed instance: container
                       cm-postgres-<port>, volume cm-postgres-<port>-data, so
                       several instances can coexist on one machine.
  --endpoint HOST:PORT your own PostgreSQL for --db none (env CM_STORAGE_ENDPOINT)
  --database NAME      storage database (env PG_DATABASE, prompt default: codemaster)

Repeat installs without retyping flags — put the stable choices in a file:
  ~/.codemaster/install.env      (or point CM_INSTALL_ENV elsewhere)
    CM_DB=compose
    CM_FROM_SOURCE=1
    CM_MERGE_TEMPLATE=1
    CM_ASSUME_YES=1
    PG_PORT=5432
  sh install.sh            # then this single command is the whole install
Flags override the file; the file never overrides a flag given on the line.

Examples:
  sh install.sh                                   # interactive, no sudo needed
  sh install.sh --yes --db docker --password "$(openssl rand -hex 16)"
  sh install.sh --from-source --db compose
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) PREFIX=$2; shift 2 ;;
        --version) VERSION=$2; shift 2 ;;
        --repo) REPO=$2; [ -n "${CM_SOURCE_REPO:-}" ] || SOURCE_REPO=$2; shift 2 ;;
        --db) DB=$2; DB_EXPLICIT=1; shift 2 ;;
        --image) DB_IMAGE=$2; shift 2 ;;
        --user) DB_USER=$2; shift 2 ;;
        --password) DB_PASS=$2; DB_PASS_SET=1; shift 2 ;;
        --port) DB_PORT=$2; shift 2 ;;
        --mem) DB_MEM=$2; shift 2 ;;
        --mem-unlimited) DB_MEM=""; shift 2 ;;
        --endpoint) DB_ENDPOINT=$2; shift 2 ;;
        --database) DB_DATABASE=$2; shift 2 ;;
        --home) HOME_DIR=$2; shift 2 ;;
        --triple) TRIPLE=$2; TRIPLE_EXPLICIT=1; shift 2 ;;
        --libc) LIBC=$2; shift 2 ;;
        --min-glibc) MIN_GLIBC=$2; shift 2 ;;
        --allow-unsupported) ALLOW_UNSUPPORTED=1; shift ;;
        --allow-unverified) UNVERIFIED_ASSETS=1; shift ;;
        --path) PATH_MODE=yes; shift ;;
        --no-path) PATH_MODE=no; shift ;;
        --from-source) FROM_SOURCE=1; ASSET_NEEDED=0; shift ;;
        --local-bin) LOCAL_BIN=$2; ASSET_NEEDED=0; shift 2 ;;
        --local-skills) LOCAL_SKILLS=$2; shift 2 ;;
        --no-skills) NO_SKILLS=1; shift ;;
        --no-usage) NO_USAGE=1; shift ;;
        --merge-template) MERGE_TEMPLATE=1; shift ;;
        --keep-config) KEEP_CONFIG=1; shift ;;
        --with-communities) WITH_COMMUNITIES=1; shift ;;
        --no-run) SKIP_RUN=1; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

# --from-source may also arrive through CM_FROM_SOURCE or install.env; the
# flag branch clears ASSET_NEEDED inline, mirror that for the other channels.
if [ "$FROM_SOURCE" = 1 ]; then ASSET_NEEDED=0; fi

case "$DB" in
    ""|auto|compose|docker|podman|none) ;;
    *) die "invalid --db: $DB (use auto|compose|docker|podman|none)" ;;
esac

# The memory limit reaches both `docker compose` (mem_limit) and `docker run`
# (--memory), which parse sizes like 8g / 512m / 2048000. A typo here is not a
# cosmetic failure: compose accepts the string and docker rejects the unit, so
# the two branches would silently disagree about how much the database may hold.
case "$DB_MEM" in
    "") ;;
    *[!0-9kmgtKMGT]*) die "invalid --mem: $DB_MEM (use e.g. 4g, 512m, or --mem-unlimited)" ;;
    [0-9]*) ;;
    *) die "invalid --mem: $DB_MEM must start with a number, e.g. 8g" ;;
esac

have() { command -v "$1" >/dev/null 2>&1; }

# Reads a secret without echoing it, portably. The silent-read option that some
# shells offer is not POSIX, and this script is documented to run as
# `sh install.sh` — under dash (= Ubuntu's /bin/sh) that option fails outright.
# Where the terminal cannot be configured, the value is simply echoed while
# typed — the same behaviour the managed-instance prompt has always had.
read_secret() { # VAR
    if [ -t 0 ] && have stty && stty -echo 2>/dev/null; then
        SECRET_ECHO_OFF=1
        read -r "$1" || { stty echo 2>/dev/null || true; SECRET_ECHO_OFF=0; return 1; }
        stty echo 2>/dev/null || true
        SECRET_ECHO_OFF=0
        printf '\n'
        return 0
    fi
    read -r "$1"
}

interactive() { [ "$ASSUME_YES" = 0 ] && [ -t 0 ]; }

gen_pass() {
    if have openssl; then openssl rand -hex 16
    else head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'; fi
}

FETCH_ERR=""
fetch() { # fetch URL DEST  (0 on success; the tool's own message is kept in FETCH_ERR)
    if have curl; then FETCH_ERR=$(curl -fsSL "$1" -o "$2" 2>&1)
    else FETCH_ERR=$(wget -qO "$2" "$1" 2>&1); fi
    if [ -n "$FETCH_ERR" ]; then return 1; fi
    return 0
}

# ---------------------------------------------------------------- platform
# sort -V orders dotted versions; the installer stays POSIX sh, so no bash-only
# version comparison.
version_lt() { # version_lt A B → true when A is strictly older than B
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}

platform_refuse() { # platform_refuse MESSAGE — the escape hatches are the point
    # A refusal is an error: both lines go to stderr, so `install.sh 2>log`
    # captures the whole reason and a caller can grep it.
    printf 'cm-install: error: %s\n' "$1" >&2
    printf 'cm-install: error: this machine needs a build this release does not publish; options: --from-source (builds for exactly this host), --triple/--libc (another published asset), --allow-unsupported (install without the check)\n' >&2
    exit 1
}

# Only a downloaded asset has to match this machine: a source build or
# --local-bin input is the operator's own responsibility.
asset_refuse() {
    if [ "$ASSET_NEEDED" = 1 ]; then
        platform_refuse "$1"
    else
        log "warning: $1"
    fi
}

glibc_version() {
    # "ldd (Ubuntu GLIBC 2.35-0ubuntu3.13) 2.35", "ldd (GNU libc) 2.31":
    ldd --version 2>&1 | head -n 1 | grep -oE '[0-9]+\.[0-9]+' | tail -n 1 || true
}

detect_libc() { # gnu | musl | macos
    if [ -n "$LIBC" ]; then
        printf '%s' "$LIBC"
        return
    fi
    if [ "$OS" = darwin ]; then
        printf 'macos'
        return
    fi
    if have ldd && ldd --version 2>&1 | head -n 1 | grep -qi 'musl'; then
        printf 'musl'
        return
    fi
    for candidate in /lib/ld-musl-*.so.1 /usr/lib/ld-musl-*/libc.so.1; do
        if [ -e "$candidate" ]; then
            printf 'musl'
            return
        fi
    done
    printf 'gnu'
}

# The triple names the release asset, so it is derived, never guessed: an
# x86_64 host that is handed an aarch64 tar.gz fails at the first exec.
detect_triple() {
    OS=$(uname -s)
    ARCH=$(uname -m)
    case "$OS" in
        Linux) OS=linux ;;
        Darwin) OS=darwin ;;
        *) TRIPLE_EXPLICIT=1 ;;
    esac
    case "$ARCH" in
        x86_64|amd64) CPU=x86_64 ;;
        aarch64|arm64) CPU=aarch64 ;;
        *) CPU=$ARCH; asset_refuse "unsupported CPU: $ARCH (published builds cover x86_64 and aarch64)" ;;
    esac
    LIBC=$(detect_libc)
    if [ "$TRIPLE_EXPLICIT" = 1 ]; then
        log "using --triple $TRIPLE"
        return
    fi
    case "$OS" in
        darwin)
            asset_refuse "no macOS assets in this release: the publish workflow has no macOS runners yet"
            TRIPLE="$CPU-apple-darwin"
            ;;
        linux)
            # ADR-0034: the aarch64 leg left the pipeline because its only
            # verification was qemu user-mode emulation on an amd64 runner — an
            # asset nobody had executed on the platform it claims to support.
            # Say that here, at the machine that would otherwise download it.
            if [ "$CPU" = aarch64 ]; then
                asset_refuse "no aarch64 assets in this release (published for x86_64 only until 1.0, see docs/adr/0034)"
            fi
            case "$LIBC" in
                gnu) TRIPLE="$CPU-unknown-linux-gnu" ;;
                musl) TRIPLE="$CPU-unknown-linux-musl" ;;
                *) die "unknown C library: $LIBC (--libc gnu|musl sets it explicitly)" ;;
            esac
            ;;
        *)
            asset_refuse "unsupported OS: $OS (published builds cover Linux; on Windows use WSL)"
            TRIPLE="$CPU-$OS-$LIBC"
            ;;
    esac
}

# A glibc host older than the published baseline is the failure users see as
# "weak version GLIBC_2.39 not found" or "version not found" from ld.so, and a
# musl host cannot start a glibc build at all. Detect it before anything is
# installed rather than leaving a binary that only prints errors.
check_platform() {
    if [ "$LIBC" != gnu ]; then
        log "platform: $OS $CPU, libc $LIBC"
        return 0
    fi
    host=$(glibc_version)
    [ -n "$host" ] || { log "warning: cannot read the glibc version, skipping the check"; return 0; }
    if version_lt "$host" "$MIN_GLIBC"; then
        if [ "$ALLOW_UNSUPPORTED" = 1 ]; then
            log "warning: glibc $host is older than the $MIN_GLIBC baseline"
            return 0
        fi
        platform_refuse "this host has glibc $host, the published $TRIPLE build requires $MIN_GLIBC or newer"
    fi
    log "platform: $OS $CPU, glibc $host (>= $MIN_GLIBC)"
}

elf_machine() { # FILE → x86_64 | aarch64 | not-elf | other
    magic=$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')
    [ "$magic" = "7f454c46" ] || { printf 'not-elf'; return; }
    # e_machine, little-endian ELF64: 0x3e = x86_64, 0xb7 = aarch64.
    case "$(od -An -tx1 -j18 -N2 "$1" | tr -d ' \n')" in
        3e00) printf 'x86_64' ;;
        b700) printf 'aarch64' ;;
        *) printf 'other' ;;
    esac
}

# Run the downloaded build before it can reach PATH: a wrong libc, a wrong CPU
# or a missing shared library all fail here with one clear message instead of
# on every later invocation.
verify_binaries() { # DIR
    for bin in cm cm-mcp cm-daemon; do
        [ -f "$1/$bin" ] || die "the asset for $TRIPLE does not contain $bin"
        if [ "$OS" = linux ] && [ "$ALLOW_UNSUPPORTED" = 0 ]; then
            got=$(elf_machine "$1/$bin")
            [ "$got" = "$CPU" ] || platform_refuse "$1/$bin is $got, this CPU is $CPU"
        fi
    done
    if ! loader_out=$( { "$1/cm" --version >/dev/null; } 2>&1 ); then
        platform_refuse "the downloaded cm does not run here: $(printf '%s' "$loader_out" | head -n 3 | tr '\n' ' ')"
    fi
    if [ -n "$loader_out" ]; then
        log "warning: the dynamic loader reported: $loader_out"
    fi
    log "downloaded build verified: $("$1/cm" --version 2>/dev/null)"
}

# ---------------------------------------------------------------- binaries
# A release asset without its checksum is not "verified": silently installing
# whatever the CDN returned is how a broken or replaced tarball becomes a
# running daemon. sha256sum/shasum are both accepted; the check can be waived
# once per run with --allow-unverified.
verify_checksum() { # FILE_DIR ASSET_NAME BASE_URL — the checksum asset drops the
    # .tar.gz suffix: release.yml publishes cm-<triple>.sha256, not ….tar.gz.sha256.
    checksum_asset=${2%.tar.gz}.sha256
    if ! fetch "$3/$checksum_asset" "$1/$checksum_asset"; then
        if [ "$UNVERIFIED_ASSETS" = 1 ]; then
            log "warning: no $checksum_asset published, installing unverified (--allow-unverified)"
            return 0
        fi
        die "$2 has no published checksum ($checksum_asset); refusing to install it (re-run with --allow-unverified if you trust the channel)"
    fi
    want=$(awk '{print $1}' "$1/$checksum_asset")
    if have sha256sum; then got=$(sha256sum "$1/$2" | awk '{print $1}')
    elif have shasum; then got=$(shasum -a 256 "$1/$2" | awk '{print $1}')
    elif [ "$UNVERIFIED_ASSETS" = 1 ]; then
        log "warning: no sha256 tool found, skipping verification (--allow-unverified)"
        return 0
    else
        die "neither sha256sum nor shasum is available to verify $2 (install coreutils, or pass --allow-unverified)"
    fi
    [ "$got" = "$want" ] || die "checksum mismatch for $2 (expected $want, got $got): the download is corrupt, nothing was installed"
    log "checksum verified: $2"
}

install_from_release() {
    detect_triple
    check_platform
    asset="cm-${TRIPLE}.tar.gz"
    if [ "$VERSION" = latest ]; then
        base="https://github.com/$REPO/releases/latest/download"
    else
        base="https://github.com/$REPO/releases/download/$VERSION"
    fi
    TMPDIR_CM=$(mktemp -d)
    log "downloading $base/$asset"
    if ! fetch "$base/$asset" "$TMPDIR_CM/$asset"; then
        die "no $asset in $REPO ($VERSION): ${FETCH_ERR:-not found}. Published assets cover linux x86_64/gnu and x86_64/musl (docs/adr/0034); detected here: $OS $CPU/$LIBC. Options: --from-source (builds for exactly this host), --repo, --triple"
    fi
    verify_checksum "$TMPDIR_CM" "$asset" "$base"
    tar -xzf "$TMPDIR_CM/$asset" -C "$TMPDIR_CM"
    SRC_DIR=$TMPDIR_CM
    # The published build has to work on THIS machine, not merely unpack: the
    # loader, the CPU and the C library all fail in ways a user would otherwise
    # read as "cm is broken" on every later run.
    verify_binaries "$TMPDIR_CM"
    # Скилы — отдельный ассет: они меняются чаще Rust-кода и могут отсутствовать,
    # не ломая установку бинарников.
    if fetch "$base/$SKILLS_ASSET" "$TMPDIR_CM/$SKILLS_ASSET"; then
        verify_checksum "$TMPDIR_CM" "$SKILLS_ASSET" "$base"
        mkdir -p "$TMPDIR_CM/skills-asset"
        tar -xzf "$TMPDIR_CM/$SKILLS_ASSET" -C "$TMPDIR_CM/skills-asset"
        SKILLS_SRC="$TMPDIR_CM/skills-asset/skills"
    else
        log "warning: release has no $SKILLS_ASSET; skipping skills (binaries are installed)"
    fi
}

install_from_source() {
    have cargo || die "cargo not found; install Rust (rustup) or download release assets"
    if [ ! -f Cargo.toml ]; then
        TMPDIR_CM=$(mktemp -d)
        log "cloning https://github.com/$SOURCE_REPO"
        git clone --depth 1 "https://github.com/$SOURCE_REPO.git" "$TMPDIR_CM/repo" \
            || die "git clone failed: $SOURCE_REPO may be private or need credentials. Run the installer inside your own checkout, or pass --local-bin DIR with binaries you built."
        cd "$TMPDIR_CM/repo"
    fi
    log "building release binaries (this can take a while)"
    # T271: stamp the revision this build actually comes from. cm-buildinfo
    # follows its own package, not HEAD — without this a dev install from a
    # newer tree would keep the old +g<commit>, and the version-skew guard
    # (beads T256) could not tell the new binaries from the running daemon.
    # Environment precedence is the release-workflow channel of ADR-0033.
    CM_BUILD_COMMIT=$(git rev-parse HEAD 2>/dev/null || true)
    export CM_BUILD_COMMIT
    cargo build --release --locked -p cm-cli -p cm-mcp -p cm-daemon
    SRC_DIR=target/release
    SKILLS_SRC=.agents/skills
}

in_path() { # in_path DIR — is DIR an element of PATH
    case ":$PATH:" in
        *":$1:"*) return 0 ;;
    esac
    return 1
}

# A single-user tool must not need root: prefer a directory that is writable
# AND already on PATH, so the install needs no follow-up at all.
pick_prefix() {
    if [ -n "$PREFIX" ]; then return 0; fi
    for candidate in "$HOME/.local/bin" "$HOME/.cargo/bin" /usr/local/bin; do
        if [ -d "$candidate" ] && [ -w "$candidate" ] && in_path "$candidate"; then
            PREFIX=$candidate
            return 0
        fi
    done
    if [ "$(id -u)" = 0 ] || [ -w /usr/local/bin ]; then
        PREFIX=/usr/local/bin
        return 0
    fi
    PREFIX="$HOME/.local/bin"
    return 0
}

PATH_MARKER='# >>> CodeMaster: install directory on PATH >>>'

shell_rc() { # startup file of the interactive shell of this user
    case "${SHELL:-}" in
        */zsh) printf '%s' "$HOME/.zshrc" ;;
        */bash) printf '%s' "$HOME/.bashrc" ;;
        *) printf '%s' "$HOME/.profile" ;;
    esac
}

# "Installed" means reachable as `cm`: a fresh ~/.local/bin stays invisible
# until some startup file mentions it (Debian/Ubuntu ~/.profile does, many
# others do not). A dotfile is edited only on an explicit --path or an
# interactive confirmation, never silently and never twice.
ensure_on_path() { # ensure_on_path DIR
    # PATH entries and the written export must be absolute: a relative --prefix
    # would install fine and then name a directory that only exists from $PWD.
    dir=$(cd "$1" 2>/dev/null && pwd) || dir=$1
    if in_path "$dir"; then
        log "on PATH: $dir"
        return 0
    fi
    hint="export PATH=\"$dir:\$PATH\""
    if [ "$PATH_MODE" = no ]; then
        log "warning: $dir is not in PATH (--no-path); add it yourself: $hint"
        return 0
    fi
    if [ "$dir" = "$HOME/.local/bin" ] && [ -f "$HOME/.profile" ] \
       && grep -q '\.local/bin' "$HOME/.profile" 2>/dev/null; then
        log "$dir will be on PATH in a new shell (~/.profile already handles it)"
        return 0
    fi
    rc=$(shell_rc)
    if [ "$PATH_MODE" != yes ]; then
        if interactive; then
            printf 'add %s to PATH in %s? [Y/n] ' "$dir" "$rc"
            read -r ans
            case "$ans" in
                [nN]*) log "not touching $rc; add it yourself: $hint" ;;
                *) PATH_MODE=yes ;;
            esac
        fi
    fi
    if [ "$PATH_MODE" != yes ]; then
        log "warning: $dir is not in PATH; run: $hint   (or re-run with --path to write it into $rc)"
        return 0
    fi
    if [ -e "$rc" ] && [ ! -w "$rc" ]; then
        log "warning: $rc is not writable; add it yourself: $hint"
        return 0
    fi
    if ! grep -qF "$PATH_MARKER" "$rc" 2>/dev/null; then
        printf '\n%s\n%s\n# <<< CodeMaster <<<\n' "$PATH_MARKER" "$hint" >> "$rc" \
            || { log "warning: cannot write $rc; add it yourself: $hint"; return 0; }
        log "PATH: added $dir to $rc"
    else
        log "PATH: $rc already has the CodeMaster block"
    fi
    log "open a new shell, or run: $hint"
    return 0
}

run_install() { # run_install SRC DEST
    if [ "$(dirname "$2")" = /usr/local/bin ] && [ ! -w /usr/local/bin ]; then
        sudo install -m 0755 "$1" "$2"
    else
        install -m 0755 "$1" "$2"
    fi
}

install_binaries() {
    mkdir -p "$PREFIX"
    for bin in cm cm-mcp cm-daemon; do
        [ -f "$SRC_DIR/$bin" ] || die "$bin not found in $SRC_DIR"
        run_install "$SRC_DIR/$bin" "$PREFIX/$bin"
    done
    log "installed $PREFIX/cm $PREFIX/cm-mcp $PREFIX/cm-daemon"
    ensure_on_path "$PREFIX"
    "$PREFIX/cm" --version >/dev/null 2>&1 \
        || die "the installed binary does not run: $PREFIX/cm --version failed"
}

# ---------------------------------------------------------------- postgres
install_skills() {
    # Скилы — данные, а не код: они кладутся в домашний каталог CodeMaster и уже
    # оттуда раскладываются по агентам командой `cm skill install` (T153, T154).
    [ "$NO_SKILLS" = 1 ] && { log "--no-skills: agent skills not installed"; return 0; }
    source_dir=$LOCAL_SKILLS
    [ -z "$source_dir" ] && source_dir=$SKILLS_SRC
    if [ -z "$source_dir" ] || [ ! -d "$source_dir" ]; then
        log "warning: no skills source found; run 'cm skill install' later after fetching skills"
        return 0
    fi
    dest="$HOME_DIR/skills"
    mkdir -p "$dest"
    # Копируем содержимое, а не сам каталог: повторный запуск сходится к тому же
    # состоянию (правило 7 AGENTS.md).
    # Только каталоги скилов: README.md источника — документация репозитория,
    # а не скил, и в домашний каталог ему идти не нужно.
    for item in "$source_dir"/*/; do
        [ -d "$item" ] || continue
        name=$(basename "$item")
        [ "$name" = "skills-manifest.json" ] && continue
        rm -rf "${dest:?}/$name"
        cp -R "$item" "$dest/$name"
    done
    if [ -f "$source_dir/skills-manifest.json" ]; then
        cp "$source_dir/skills-manifest.json" "$dest/skills-manifest.json"
    elif have python3 && [ -f tools/skills_manifest.py ]; then
        # «latest» — имя релизного канала, а не версия: в манифесте должен быть
        # настоящий тег либо metка локальной сборки.
        case "$VERSION" in
            latest|"") skills_version=local-build ;;
            *) skills_version=${VERSION#v} ;;
        esac
        python3 tools/skills_manifest.py "$dest" --version "$skills_version" \
            --out "$dest/skills-manifest.json" >/dev/null 2>&1 || true
    fi
    if [ -f "$dest/skills-manifest.json" ]; then
        count=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["skills"]))' "$dest/skills-manifest.json" 2>/dev/null || echo '?')
        log "skills: $count → $dest"
    else
        log "skills copied to $dest (no manifest: cm skill ls works, status --check cannot version them)"
    fi
}

# The docker CLI can exist while its daemon is unreachable: on Ubuntu with
# Docker Desktop the socket is ~/.docker/run/docker.sock (or the legacy
# ~/.docker/desktop/docker.sock), resolved through the current user's docker
# context — which a sudo/root shell does not see, so the CLI falls back to the
# non-existent /var/run/docker.sock. Probe, then try the known Desktop sockets
# and every configured context endpoint before declaring docker dead.
probe_docker() {
    have docker || return 1
    if docker info >/dev/null 2>&1; then return 0; fi
    cands=""
    for sock in "$HOME/.docker/run/docker.sock" "$HOME/.docker/desktop/docker.sock"; do
        [ -S "$sock" ] && cands="$cands unix://$sock"
    done
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
        uhome=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)
        for sock in "$uhome/.docker/run/docker.sock" "$uhome/.docker/desktop/docker.sock"; do
            [ -S "$sock" ] && cands="$cands unix://$sock"
        done
    fi
    for ctx in $(docker context ls -q 2>/dev/null); do
        host=$(docker context inspect -f '{{.Endpoints.docker.Host}}' "$ctx" 2>/dev/null)
        case "$host" in unix://*) cands="$cands $host" ;; esac
    done
    for cand in $cands; do
        if DOCKER_HOST=$cand docker info >/dev/null 2>&1; then
            DOCKER_HOST=$cand; export DOCKER_HOST
            log "docker daemon reached via $DOCKER_HOST"
            return 0
        fi
    done
    return 1
}

# Resolves daemon availability before any mutation, so a machine with
# Docker Desktop (or no runtime at all) fails with instructions instead of
# half-installed binaries and a raw "cannot connect to the docker daemon".
preflight_runtimes() {
    [ "$SKIP_RUN" = 1 ] && return 0
    [ "$DB" = none ] && return 0
    probe_docker && DOCKER_OK=1
    if have podman && podman info >/dev/null 2>&1; then PODMAN_OK=1; fi
    if [ "$DOCKER_OK" = 0 ] && [ "$PODMAN_OK" = 0 ]; then
        # shellcheck disable=SC2016  # $HOME в цитируемом совете не раскрывается намеренно
        die "no usable container runtime: $(have docker && printf 'the docker CLI is installed but no daemon is reachable through it.\n  Docker Desktop: start it, or enable Settings -> Advanced ->\n  \"Allow the default Docker socket to be used\", or re-run as your desktop\n  user (not sudo) / export DOCKER_HOST=unix://\$HOME/.docker/run/docker.sock.\n  ' || printf 'docker is not installed.\n')$(have podman || printf 'podman is not installed.\n')Start PostgreSQL yourself and re-run with --db none, or fix the runtime above."
    fi
}

pick_db_mode() {
    [ -n "$DB" ] && { [ "$DB" != auto ] && return; }
    if [ "$DOCKER_OK" = 1 ] && docker compose version >/dev/null 2>&1; then DB=compose; return; fi
    if [ "$DOCKER_OK" = 1 ]; then DB=docker; return; fi
    if [ "$PODMAN_OK" = 1 ]; then DB=podman; return; fi
    DB=none
}

# The managed instance is keyed by its loopback port: same port = same
# container/volume (a re-run converges), different port = a separate instance.
# The compose project is per-instance too: sharing one project would give two
# installs the same (project, service) identity, and the second `up -d` would
# recreate the first instance's container.
instance_names() {
    PROJECT=cm-postgres-$DB_PORT
    CONTAINER=cm-postgres-$DB_PORT
    VOL=cm-postgres-$DB_PORT-data
}

# PostgreSQL sets the superuser password only when the data directory is empty;
# restarting with another --pass silently keeps the original one. When the
# instance already exists, ask for the password that actually works instead of
# collecting one that cannot (and offer an explicit, confirmed reset).
reuse_existing_storage() {
    "$RUNNER" volume inspect "$VOL" >/dev/null 2>&1 || return 0
    log "existing storage found: volume $VOL (container $CONTAINER)"
    log "its superuser password was set at the first init; restarting with a different password does not change it"
    interactive || return 0
    printf 'reuse this storage? [Y/n] '
    read -r ans
    case "${ans:-y}" in
        [nN]*)
            printf 'a fresh storage deletes every indexed project in %s.\ntype the volume name to confirm: ' "$VOL"
            read -r conf
            [ "$conf" = "$VOL" ] || die "aborted; nothing was deleted"
            "$RUNNER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
            "$RUNNER" volume rm "$VOL" >/dev/null || die "cannot remove volume $VOL"
            log "volume $VOL removed; initializing a fresh storage"
            log "note: a reset volume needs the new credentials in $HOME_DIR/config.toml; this run rewrites [storage] when it finishes"
            ;;
        *)
            [ -n "$DB_USER" ] || { printf 'PostgreSQL superuser of the existing storage (no default): '
                read -r DB_USER; }
            if [ -z "$DB_PASS" ]; then
                printf 'password of the existing storage (the one set at its first init): '
                read -r DB_PASS
                [ -n "$DB_PASS" ] || die "no password provided; re-run and reuse with the right password, or reset the volume"
            fi
            ;;
    esac
}

# Port is the instance key, so a different container publishing it is a real
# conflict (e.g. an instance from an older installer layout, or a dev stack).
other_container_on_port() {
    "$RUNNER" ps -a --format '{{.Names}} {{.Ports}}' 2>/dev/null \
        | awk -v me="$CONTAINER" -v p="127.0.0.1:$DB_PORT->" \
              '$1 != me && index($0, p) { print $1; exit }'
}

ask_db_mode() {
    [ "$ASSUME_YES" = 1 ] && return
    [ -t 0 ] || return
    [ -n "${CM_DB:-}" ] && return
    [ "$DB_EXPLICIT" = 1 ] && return
    cat <<EOF
How should the local PostgreSQL service be started?
  1) compose  - write $HOME_DIR/docker-compose.yml and docker compose up -d (recommended)
  2) docker   - plain docker run
  3) podman   - plain podman run
  4) none     - I run PostgreSQL myself (or already do)
EOF
    printf 'choice [1]: '
    read -r ans
    case "${ans:-1}" in
        1) DB=compose ;; 2) DB=docker ;; 3) DB=podman ;; 4) DB=none ;; *) die "invalid choice: $ans" ;;
    esac
    return 0
}

wait_ready() {
    i=0
    while [ $i -lt 60 ]; do
        if "$RUNNER" exec "$CONTAINER" pg_isready -h localhost -U "$DB_USER" -d "$DB_DATABASE" >/dev/null 2>&1; then
            log "PostgreSQL is ready on 127.0.0.1:$DB_PORT"
            return 0
        fi
        i=$((i + 1)); sleep 1
    done
    die "PostgreSQL did not become ready in 60s; check: $RUNNER logs $CONTAINER"
}

# Resolves the PostgreSQL parameters. Port and database are
# *proposals* the installer records into config.toml; the username and the
# password are never invented: CodeMaster has no built-in credentials
# (ADR-0027), so a scripted run has to say them (--password "" generates one)
# and an interactive run has to type them.
ask_db_params() {
    if [ "$DB" = none ]; then
        DB_MISSING_HINT=" (this instance is external: pass --endpoint, --user and --password)"
    else
        DB_MISSING_HINT=" (pass --user and --password, or --password \" \" to generate one)"
    fi
    img_def=pgvector/pgvector:pg17
    db_def=codemaster
    # An existing configuration is the default for an empty answer (T204):
    # re-running the installer on a live machine must be Enter-Enter-Enter,
    # not a re-interrogation. Values are read, never rewritten here — the
    # writing stays in write_storage_config/cm-config (rule 3).
    cur_endpoint=$(stored_value endpoint)
    cur_user=$(stored_value username)
    cur_database=$(stored_value database)
    if [ "$DB" = none ]; then
        if interactive; then
            [ -n "$DB_ENDPOINT" ] || { printf 'Your PostgreSQL endpoint host:port%s: ' \
                    "${cur_endpoint:+ [$cur_endpoint]}"
                read -r DB_ENDPOINT; DB_ENDPOINT=${DB_ENDPOINT:-$cur_endpoint}; }
            [ -n "$DB_USER" ] || { printf 'PostgreSQL superuser%s: ' "${cur_user:+ [$cur_user]}"
                read -r DB_USER; DB_USER=${DB_USER:-$cur_user}; }
            [ -n "$DB_PASS" ] || { printf 'PostgreSQL password for %s (no default): ' "${DB_USER:-?}"
                read_secret DB_PASS; }
            [ -n "$DB_DATABASE" ] || { printf 'Database [%s]: ' "${cur_database:-$db_def}"
                read -r DB_DATABASE; DB_DATABASE=${DB_DATABASE:-${cur_database:-$db_def}}; }
        fi
        DB_DATABASE=${DB_DATABASE:-${cur_database:-$db_def}}
        require_credentials
        return 0
    fi

    [ -n "$DB_IMAGE" ] || DB_IMAGE=$img_def
    if interactive; then
        printf 'PostgreSQL image [%s]: ' "$DB_IMAGE"; read -r ans
        [ -n "$ans" ] && DB_IMAGE=$ans
        if [ -z "$DB_PORT" ]; then
            port_def=${cur_endpoint##*:}
            case "$port_def" in ''|*[!0-9]*) port_def=5432 ;; esac
            printf 'PostgreSQL loopback port [%s]: ' "$port_def"; read -r DB_PORT
            DB_PORT=${DB_PORT:-$port_def}
        fi
    fi
    DB_PORT=${DB_PORT:-5432}
    DB_DATABASE=${DB_DATABASE:-$db_def}
    DB_ENDPOINT=127.0.0.1:$DB_PORT
    # Port is known -> the instance has a name; an existing storage changes what
    # the credentials questions mean (reuse asks for the original password, and
    # its reset is confirmed by typing the volume name).
    instance_names
    reuse_existing_storage
    if interactive; then
        [ -n "$DB_USER" ] || { printf 'PostgreSQL superuser (no default): '; read -r DB_USER; }
        if [ -z "$DB_PASS" ]; then
            printf 'PostgreSQL superuser password [Enter = generate]: '; read -r DB_PASS
        fi
    fi
    # An explicit empty --password is the documented way to ask for a generated
    # secret in a scripted run; it is not the same as "not provided".
    if [ -z "$DB_PASS" ] && [ "$DB_PASS_SET" = 1 ]; then
        DB_PASS=$(gen_pass)
        log "generated PostgreSQL password: $DB_PASS"
    fi
    require_credentials
    return 0
}

# Fails with the exact flags to add, instead of writing a configuration that
# cannot connect. Root/root was never a working answer on a real machine: it is
# what made a sudo install and a user install look like two different products.
require_credentials() {
    missing=""
    [ -n "$DB_ENDPOINT" ] || missing="$missing --endpoint"
    [ -n "$DB_USER" ] || missing="$missing --user"
    [ -n "$DB_PASS" ] || missing="$missing --password"
    [ -z "$missing" ] || die "the database coordinates are required (CodeMaster has no built-in endpoint or credentials):$missing${DB_MISSING_HINT:-}"
}


# Checks that the daemon will actually be able to connect: psql SELECT 1
# with the given credentials. A connection refusal means the endpoint is
# dead; a password failure means the endpoint is alive but the credentials
# are wrong -- retrying cannot help, and the message says so instead of
# blaming "dead endpoint". For a managed container the check runs inside
# it; for --db none it runs on the host (psql required, else warned).
verify_storage() {
    attempts=${1:-3}
    if [ "$DB" != none ]; then
        i=0
        while [ $i -lt "$attempts" ]; do
            if "$RUNNER" exec -e PGPASSWORD="$DB_PASS" "$CONTAINER" \
                 psql -h localhost -U "$DB_USER" -d "$DB_DATABASE" -tAc 'SELECT 1' >/dev/null 2>&1; then
                log "storage verified: $DB_ENDPOINT accepts user '$DB_USER' (database '$DB_DATABASE')"
                return 0
            fi
            i=$((i + 1)); sleep 2
        done
        if [ -n "$VOL" ]; then
            die "PostgreSQL at $DB_ENDPOINT does not accept user '$DB_USER': an existing storage keeps the superuser password of its first initialization. Re-run install.sh and enter that password, or reset this instance (deletes every indexed project): $RUNNER rm -f $CONTAINER; $RUNNER volume rm $VOL"
        fi
        die "PostgreSQL at $DB_ENDPOINT does not accept user '$DB_USER': wrong credentials for your own instance; fix them and re-run install.sh"
    fi
    if ! have psql; then
        log "warning: psql not found, cannot verify storage credentials before daemon start"
        return 0
    fi
    host=${DB_ENDPOINT%:*}; port=${DB_ENDPOINT##*:}
    i=0
    while [ $i -lt "$attempts" ]; do
        if PGPASSWORD="$DB_PASS" psql -h "$host" -p "$port" -U "$DB_USER" -d "$DB_DATABASE" -tAc 'SELECT 1' >/dev/null 2>&1; then
            log "storage verified: $DB_ENDPOINT accepts user '$DB_USER' (database '$DB_DATABASE')"
            return 0
        fi
        i=$((i + 1)); sleep 2
    done
    die "cannot reach PostgreSQL at $DB_ENDPOINT: nothing is listening or the credentials are wrong; check: psql -h $host -p $port -U $DB_USER -d $DB_DATABASE"
}

start_postgres() {
    pick_db_mode
    ask_db_mode
    case "$DB" in
        compose|docker) have docker || die "docker not found"
            [ "$DOCKER_OK" = 1 ] || die "the docker CLI cannot reach a daemon (Docker Desktop keeps its socket at \$HOME/.docker/run/docker.sock; start it or enable the default-socket integration, run install.sh as the desktop user without sudo, or export DOCKER_HOST); or choose --db podman/none" ;;
        podman)  have podman || die "podman not found"
                 [ "$PODMAN_OK" = 1 ] || die "podman is installed but its service is not reachable; start it or choose --db none" ;;
        none)    ask_db_params
                 log "using your own PostgreSQL at $DB_ENDPOINT"; verify_storage; return ;;
    esac
    case "$DB" in docker|compose) RUNNER=docker ;; podman) RUNNER=podman ;; esac
    ask_db_params

    conflicting=$(other_container_on_port)
    [ -z "$conflicting" ] || die "container '$conflicting' already publishes 127.0.0.1:$DB_PORT; stop it ($RUNNER rm -f $conflicting) or pick another port"

    if [ -z "$DB_MEM" ]; then
        MEM_LINE=""
        MEM_FLAG=""
        log "the database container is started WITHOUT a memory limit; PostgreSQL will size shared_buffers from the host's RAM"
    else
        MEM_LINE="    mem_limit: \${PG_MEM_LIMIT:-$DB_MEM}"
        MEM_FLAG="--memory=$DB_MEM"
    fi

    if "$RUNNER" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
        log "container $CONTAINER already running; leaving it untouched"
        verify_storage
        return
    fi

    if [ "$DB" = compose ]; then
        mkdir -p "$HOME_DIR"
        cat > "$HOME_DIR/docker-compose.yml" <<EOF
services:
  postgres:
    image: $DB_IMAGE
    container_name: $CONTAINER
    environment:
      POSTGRES_USER: $DB_USER
      POSTGRES_PASSWORD: $DB_PASS
      POSTGRES_DB: $DB_DATABASE
    ports:
      - "127.0.0.1:$DB_PORT:5432"
    volumes:
      - postgres-data:/var/lib/postgresql/data
    restart: unless-stopped
$MEM_LINE
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $DB_USER -d $DB_DATABASE"]
      interval: 5s
      timeout: 3s
      retries: 20

volumes:
  postgres-data:
    name: $VOL
EOF
        log "wrote $HOME_DIR/docker-compose.yml"
        docker compose -f "$HOME_DIR/docker-compose.yml" -p "$PROJECT" up -d
    else
        if "$RUNNER" ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
            log "starting existing container $CONTAINER"
            "$RUNNER" start "$CONTAINER" >/dev/null
        else
            log "starting $CONTAINER via $RUNNER"
            # shellcheck disable=SC2086 # $MEM_FLAG is one option or empty, never a glob
            "$RUNNER" run -d --name "$CONTAINER" \
                -p "127.0.0.1:$DB_PORT:5432" \
                -v "$VOL:/var/lib/postgresql/data" \
                -e "POSTGRES_USER=$DB_USER" \
                -e "POSTGRES_PASSWORD=$DB_PASS" \
                -e "POSTGRES_DB=$DB_DATABASE" \
                --restart unless-stopped \
                $MEM_FLAG \
                "$DB_IMAGE" >/dev/null
        fi
    fi
    wait_ready
    verify_storage 5
}

# Records the coordinates the installer verified. This is not optional and not
# conditional on "non-default" values: the product has no built-in endpoint or
# credentials (ADR-0027), so a machine left without [storage] has a daemon that
# cannot start. Everything else in the file (comments, other sections) is
# preserved; only the [storage] section is replaced, and the previous file is
# kept as a timestamped backup when that replacement discards values.
write_storage_config() {
    mkdir -p "$HOME_DIR"
    cfg="$HOME_DIR/config.toml"
    block="[storage]
mode = \"server\"
engine = \"postgres\"
endpoint = \"$(toml_escape "$DB_ENDPOINT")\"
username = \"$(toml_escape "$DB_USER")\"
password = \"$(toml_escape "$DB_PASS")\"
namespace = \"$(toml_escape "$DB_NAMESPACE")\"
database = \"$(toml_escape "$DB_DATABASE")\"
"
    tmp="$cfg.new.$$"
    # umask before the file exists: the secret must never be visible in the
    # window between creation and chmod.
    ( umask 077
      # An existing file is *copied minus the replaced section*, never emptied:
      # a config without [storage] yet still has to keep [daemon],
      # [embeddings] and every comment it may hold.
      if [ -f "$cfg" ]; then
          storage_without_section "$cfg" > "$tmp"
      else
          : > "$tmp"
      fi
      printf '\n%s' "$block" >> "$tmp" ) || die "cannot write $tmp"
    chmod 600 "$tmp"
    if [ -f "$cfg" ] && grep -qE '^\[storage(\.[^]]*)?\][[:space:]]*$' "$cfg"; then
        backup="$cfg.bak-$(date -u +%Y%m%dT%H%M%SZ)"
        cp -p "$cfg" "$backup" && log "previous configuration kept in $backup"
    fi
    mv -f "$tmp" "$cfg" || die "cannot replace $cfg"
    # Read our own output back: a daemon that cannot parse its configuration is
    # the failure mode this installer exists to prevent, and "it wrote a file"
    # is not evidence that the file is usable.
    stored=$(awk '
        /^\[storage(\.[^]]*)?\][[:space:]]*$/ { in_storage = 1; next }
        /^[[:space:]]*\[/                       { in_storage = 0 }
        in_storage && /^[a-z_]+ = /              { found++ }
        END                                      { print found + 0 }
    ' "$cfg")
    [ "$stored" = 7 ] \
        || die "$cfg: [storage] holds $stored key(s), expected 7 (mode, engine, endpoint, username, password, namespace, database)"
    # Имя файла известно заранее, поэтому `ls` здесь безопаснее, чем переносимая
    # замена stat -c / stat -f между GNU и BSD.
    # shellcheck disable=SC2012
    mode=$(ls -l "$cfg" | awk '{print substr($1, length($1)-2)}')
    [ "$mode" = 600 ] || log "warning: $cfg has mode $mode, expected 600 (credentials inside)"
    log "wrote $cfg (mode 600): endpoint $DB_ENDPOINT, user $DB_USER, database $DB_DATABASE"
}

# Drops the [storage] section from a TOML file: the section ends at the next
# section header or at EOF. Anything else — comments included — is copied.
storage_without_section() { # SRC (stdout)
    awk '
        /^\[storage(\.[^]]*)?\][[:space:]]*$/ { in_storage = 1; next }
        /^[[:space:]]*\[/                       { in_storage = 0 }
        !in_storage                              { print }
    ' "$1"
}

# The [embeddings] counterpart: the section ends at the next header or EOF,
# everything else — comments included — is copied.
embeddings_without_section() { # SRC (stdout)
    awk '
        /^\[embeddings(\.[^]]*)?\][[:space:]]*$/ { in_embeddings = 1; next }
        /^[[:space:]]*\[/                         { in_embeddings = 0 }
        !in_embeddings                            { print }
    ' "$1"
}

# Drops the [communities] section from a TOML file: the section ends at the
# next header or at EOF. Anything else — comments included — is copied.
communities_without_section() { # SRC (stdout)
    awk '
        /^\[communities(\.[^]]*)?\][[:space:]]*$/ { in_communities = 1; next }
        /^[[:space:]]*\[/                         { in_communities = 0 }
        !in_communities                            { print }
    ' "$1"
}

# Writes [communities] (beads M28/T691): the seed and algorithm version are
# part of every stored assignment's identity, so they live in configuration,
# not in code. Idempotent: the old section is dropped, the new one appended.
write_communities_config() {
    cfg="$HOME_DIR/config.toml"
    block="[communities]
enabled = true
seed = 17
resolution = 1.0
algorithm_version = \"leiden-rbconfig-1\"
"
    tmp="$cfg.new.$$"
    ( umask 077
      if [ -f "$cfg" ]; then
          communities_without_section "$cfg" > "$tmp"
      else
          : > "$tmp"
      fi
      printf '\n%s' "$block" >> "$tmp" ) || die "cannot write $tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$cfg" || die "cannot replace $cfg"
    log "enabled community detection: [communities] seed=17, algorithm=leiden-rbconfig-1"
    return 0
}

# Asks for the essential embeddings settings (T173). The defaults are the
# reference stack this project is tested against — llama.cpp serving bge-m3
# with 1024-dim vectors — so pressing Enter through all three is a valid
# answer for that setup. Everything else (batching, token budgets, retries)
# stays at the model's defaults: the file is theirs to edit later.
# Non-interactive runs are never asked: the channel stays off, as before.
# Reuse mode (--merge-template, T204): an existing [embeddings] section is
# the installer's already-done work — asking there would offer to replace
# whole section, so the question is skipped and stated.
ask_embeddings_config() {
    interactive || return 0
    if [ "$MERGE_TEMPLATE" = 1 ] && has_embeddings_section; then
        log "embeddings: reused ([embeddings] present in $HOME_DIR/config.toml; not asked, not rewritten)"
        return 0
    fi
    printf 'Enable embedding-based semantic search (a local OpenAI-compatible server, e.g. llama.cpp)? [y/N]: '
    read -r ans
    case "${ans:-n}" in
        [yY]*) ;;
        *) return 0 ;;
    esac
    printf 'Embeddings base_url [http://127.0.0.1:8081/v1]: '; read -r ans
    EMB_URL=${ans:-http://127.0.0.1:8081/v1}
    printf 'Embeddings model [bge-m3]: '; read -r ans
    EMB_MODEL=${ans:-bge-m3}
    printf 'Embeddings dimensions [1024]: '; read -r ans
    EMB_DIM=${ans:-1024}
    case "$EMB_DIM" in ''|*[!0-9]*) EMB_DIM=1024 ;; esac
    write_embeddings_config
    return 0
}

# True when config.toml already carries an [embeddings] section header
# (reuse-scan companion of stored_value, same malformed-file silence).
has_embeddings_section() {
    [ -f "$HOME_DIR/config.toml" ] || return 1
    awk '
        /^\[/ { if ($0 == "[embeddings]") { found = 1; exit } }
        END { exit !found }
    ' "$HOME_DIR/config.toml"
}

# Replaces the [embeddings] section the way [storage] is replaced: the
# installer records what the user chose, preserves the rest of the file,
# and keeps the owner-only mode because the same file holds the password.
write_embeddings_config() {
    cfg="$HOME_DIR/config.toml"
    block="[embeddings]
enabled = true
provider = \"openai-compatible\"
base_url = \"$(toml_escape "$EMB_URL")\"
model = \"$(toml_escape "$EMB_MODEL")\"
dimensions = $EMB_DIM
"
    tmp="$cfg.new.$$"
    ( umask 077
      # Same preservation rule as [storage]: copy the file minus the old
      # [embeddings] section, never start from empty over an existing config.
      if [ -f "$cfg" ]; then
          embeddings_without_section "$cfg" > "$tmp"
      else
          : > "$tmp"
      fi
      printf '\n%s' "$block" >> "$tmp" ) || die "cannot write $tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$cfg" || die "cannot replace $cfg"
    log "enabled embeddings: $EMB_MODEL ($EMB_DIM dims) at $EMB_URL"
    return 0
}

# Grows config.toml into the full template of this build (T173): 'cm config
# init --from-environment' re-renders the file from the configuration model,
# keeping the loaded values ([storage], and [embeddings] when the user just
# enabled it), so every key the daemon reads is visible with its default
# instead of being guessed from docs. The old file goes to a timestamped
# backup (SPEC-5 policy). A template problem must never break a working
# installation: failure warns and leaves the coordinates file in place.
expand_config_template() {
    if [ ! -x "$PREFIX/cm" ]; then
        log "warning: 'cm' is not executable yet; $HOME_DIR/config.toml keeps only what the installer wrote"
        return 0
    fi
    if [ "$MERGE_TEMPLATE" = 1 ]; then
        # The merge is always attempted — it is exactly idempotent, so on a
        # converged file it reports "0 keys" instead of hiding behind the
        # doctor shortcut that governs the *storage* questions only.
        local_out=$("$PREFIX/cm" config init --merge-template 2>&1)
        if [ $? -eq 0 ]; then
            case "$local_out" in
            *"0 key"* | *"0 changes"*) printf 'cm-install: %s\n' "$local_out" ;;
            *)
                log "merged missing keys into $HOME_DIR/config.toml (existing values, comments and [storage] untouched)"
                printf '%s\n' "$local_out" | sed -n 's/^config: added /  + /p'
                ;;
            esac
        else
            log "warning: 'cm config init --merge-template' failed; the working config.toml is left as-is"
        fi
        return 0
    fi
    if "$PREFIX/cm" config init --from-environment --force >/dev/null 2>&1; then
        log "expanded $HOME_DIR/config.toml to the full template (every operator section, defaults inline; [admin] stays a commented debug note)"
    else
        log "warning: 'cm config init' failed; the working config.toml is left as-is"
    fi
    return 0
}

# Reads one key from the [storage] section of the installed config.toml
# (read-only: the installer asks with the current value as the default,
# T204). The value of a secret is never printed — only its presence gates
# the question. Malformed files simply answer empty.
stored_value() { # KEY (stdout)
    [ -f "$HOME_DIR/config.toml" ] || return 0
    awk -v key="$1" '
        /^\[/{ in_storage = ($0 == "[storage]") ; next }
        in_storage && $0 ~ "^" key "[ \t]*=" {
            sub("^[^=]*=[ \t]*", ""); gsub(/^"|"$/, ""); gsub(/\\\"/, "\""); print; exit
        }
    ' "$HOME_DIR/config.toml"
}

# TOML basic-string escaping. A password containing a quote or a backslash is
# not exotic: without this the generated file is unparsable and the failure
# shows up as a daemon that cannot read its own configuration.
toml_escape() { # VALUE (stdout)
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# --no-run has to record coordinates too, without touching any container: the
# daemon needs them the first time it is started by hand.
resolve_coordinates() {
    if [ "$DB" != none ]; then
        DB_PORT=${DB_PORT:-5432}
        DB_ENDPOINT=127.0.0.1:$DB_PORT
    fi
    DB_DATABASE=${DB_DATABASE:-codemaster}
    DB_MISSING_HINT=" (with --db none: --endpoint --user --password; otherwise --user --password)"
    require_credentials
    return 0
}

# ---------------------------------------------------------------- main
# State, skills and the daemon socket belong to ONE user. An installer run
# through sudo writes them into the root home, and every later `cm` by the real
# user then looks like a fresh unconfigured machine — it does not fall back to
# the database that was set up, it reports the daemon as unavailable. Root is a
# legitimate choice on a shared machine, so this warns and shows how to
# converge rather than refusing.
warn_privileged_run() {
    [ "$(id -u)" = 0 ] || return 0
    log "warning: running as root — CodeMaster state (config.toml, daemon socket, skills) goes to $HOME_DIR"
    log "  the daemon is reachable only by the user who owns that home; run 'cm' as the same user,"
    log "  or install per-user without sudo: sh install.sh --prefix \"$HOME/.local/bin\""
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != root ]; then
        log "  installing for $SUDO_USER instead of root: re-run without sudo, or pass --home and --prefix of that user"
    fi
    return 0
}

warn_privileged_run
preflight_runtimes
if [ -n "$LOCAL_BIN" ]; then
    SRC_DIR=$LOCAL_BIN
    # T271: prebuilt binaries carry whatever identity they were compiled with;
    # an empty CM_BUILD_COMMIT at build time means the frozen one. Say it once.
    log "note: --local-bin keeps the build-time identity; build with"
    log "      CM_BUILD_COMMIT=\$(git rev-parse HEAD) cargo build --release ..."
    log "      so cm --version and the skew guard name this revision"
elif [ "$FROM_SOURCE" = 1 ]; then
    install_from_source
else
    install_from_release
fi

pick_prefix
# Preserve the previous (SurrealDB-era) cm before install_binaries overwrites
# it: the SurrealDB -> PostgreSQL migration exports through the OLD binary (the
# new PG-only build cannot read SurrealDB). Only stashed when the current config
# still points at SurrealDB; the migration offers itself only in that case.
MIG_OLD_CM=""
if [ -x "$PREFIX/cm" ] && grep -qs 'engine *= *"surreal_db"' "$HOME_DIR/config.toml" 2>/dev/null; then
    MIG_OLD_CM="$HOME_DIR/.cm-surreal-pre-migrate"
    cp -p "$PREFIX/cm" "$MIG_OLD_CM" 2>/dev/null || { MIG_OLD_CM=""; rm -f "$MIG_OLD_CM" 2>/dev/null; }
fi
export MIG_OLD_CM
install_binaries
install_skills
export CODEMASTER_HOME="$HOME_DIR"

# --no-usage rides on the configuration, not on a shell-written section:
# `cm config init --from-environment` renders [usage] record=false from this
# variable (T200), so the schema stays single-sourced in cm-config (rule 3).
if [ "$NO_USAGE" = 1 ]; then
    export CODEMASTER_USAGE_RECORD=false
fi

# reuse-scan (T204): a config.toml whose every doctor check passes is the
# installer's already-done work, but only an explicit --keep-config (never
# touch the configuration) or --merge-template (grow it by missing keys,
# keep everything else) opts into it. Without those flags the installer
# behaves as before: it asks and re-renders, because a doctor-healthy file
# may still be the file the operator came to change. A failed doctor under
# --keep-config is an error, never a silent fallback to guessing.
if [ "$KEEP_CONFIG" = 1 ] && [ ! -f "$HOME_DIR/config.toml" ]; then
    die "--keep-config needs an existing $HOME_DIR/config.toml"
fi
if [ "$KEEP_CONFIG" = 1 ] || [ "$MERGE_TEMPLATE" = 1 ]; then
    if [ -x "$PREFIX/cm" ] && "$PREFIX/cm" doctor --json >/dev/null 2>&1; then
        STORAGE_REUSED=1
        log "storage: reused, 0 changes (config.toml confirmed by cm doctor)"
    elif [ "$KEEP_CONFIG" = 1 ]; then
        die "--keep-config: cm doctor does not confirm the existing configuration"
    fi
fi

# --- SurrealDB -> PostgreSQL migration (beads M28; TEMPORARY) ----------------
# When this install finds a SurrealDB holding indexed data, it offers to move
# that data into the PostgreSQL it just provisioned, verifies the move with the
# migration script's count-equality gate, and only then offers to stop and
# remove the SurrealDB container. The volume is NEVER removed automatically —
# it stays as a backup until the operator confirms PostgreSQL works.
#
# Runs BEFORE write_storage_config so the old cm still reads its SurrealDB
# coordinates when the migration exports from it. Entirely opt-in: a non-
# interactive run (--yes / no tty) does not migrate and does not remove.
# Temporary: delete this block, tools/migrate-surreal-to-pg.sh and
# crates/cm-storage/src/bin/migrate-surreal-data.rs after the one-version
# upgrade window closes.
migrate_surreal_to_pg() {
    MIG_SCRIPT="${MIG_SCRIPT:-tools/migrate-surreal-to-pg.sh}"
    MIG_HELPER="${MIG_HELPER:-target/debug/migrate-surreal-data}"
    [ -f "$MIG_SCRIPT" ] || return 0
    # The export runs through the PRESERVED SurrealDB-era cm stashed before
    # install_binaries replaced it; the freshly installed build is PG-only and
    # cannot read SurrealDB. Without the stash there is nothing to migrate.
    if [ -z "$MIG_OLD_CM" ] || [ ! -x "$MIG_OLD_CM" ]; then
        return 0
    fi
    # Detection: the previous config pointed at SurrealDB, or a surrealdb
    # container is up.
    _sur=0
    grep -qs 'engine *= *"surreal_db"' "$HOME_DIR/config.toml" 2>/dev/null && _sur=1
    if [ "$_sur" != 1 ] && command -v docker >/dev/null 2>&1; then
        docker ps --format '{{.Names}}' 2>/dev/null | grep -q surrealdb && _sur=1
    fi
    [ "$_sur" = 1 ] || return 0
    log ""
    log "SurrealDB with indexed data detected."
    if [ "$ASSUME_YES" = 1 ] || [ ! -t 0 ]; then
        log "  non-interactive: not migrating automatically."
        log "  to migrate by hand: sh tools/migrate-surreal-to-pg.sh"
        return 0
    fi
    printf 'Migrate the data into PostgreSQL now? [y/N] '
    read -r _ma
    case "$_ma" in [yY]*) ;; *) log "  skipped — SurrealDB untouched"; return 0 ;; esac
    "$MIG_OLD_CM" daemon start >/dev/null 2>&1 || true
    if ! command -v cargo >/dev/null 2>&1 || [ ! -x "$MIG_HELPER" ]; then
        log "  building the migration helper (one-time)…"
        cargo build -p cm-storage --bin migrate-surreal-data >/dev/null 2>&1 \
            || { log "  helper build failed — migration skipped"; return 0; }
    fi
    MIG_HELPER="$MIG_HELPER" OLD_CM="$MIG_OLD_CM" \
    PG_HOST="${MIG_PG_HOST:-127.0.0.1}" PG_PORT="${DB_PORT:-5432}" \
    PG_USER="${DB_USER:-postgres}" PG_PASS="${DB_PASS:-}" \
    PG_DATABASE="${DB_DATABASE:-codemaster}" \
        sh "$MIG_SCRIPT" || {
        log "migration incomplete — SurrealDB NOT removed; re-run tools/migrate-surreal-to-pg.sh"
        return 0
    }
    printf 'PostgreSQL verified. Stop+remove the SurrealDB container? (volume kept) [y/N] '
    read -r _mb
    case "$_mb" in
        [yY]*)
            if command -v docker >/dev/null 2>&1; then
                for _c in $(docker ps --format '{{.Names}}' 2>/dev/null | grep surrealdb); do
                    docker stop "$_c" >/dev/null 2>&1 && docker rm "$_c" >/dev/null 2>&1 \
                        && log "  removed SurrealDB container '$_c' (volume kept as backup)"
                done
            fi
            ;;
        *) log "  SurrealDB left running — remove it after confirming PostgreSQL works" ;;
    esac
}

if [ "$SKIP_RUN" = 1 ]; then
    log "--no-run: skipping PostgreSQL and daemon startup"
    if [ "$STORAGE_REUSED" != 1 ]; then
        pick_db_mode
        resolve_coordinates
        write_storage_config
    fi
    if [ "$KEEP_CONFIG" != 1 ]; then
        ask_embeddings_config
        expand_config_template
        [ "$WITH_COMMUNITIES" = 1 ] && write_communities_config
    fi
    # A skipped start must still catch the T256 trap: if a daemon from the
    # PREVIOUS build owns the socket, every new client talks to it and every
    # new feature looks broken. The CLI computes the verdict (`version_skew`
    # in daemon status); this only prints it — no parsing of versions here.
    SKEW=$("$PREFIX/cm" --json daemon status 2>/dev/null \
        | sed -n 's/.*"version_skew": *"\([^"]*\)".*/\1/p')
    if [ -n "$SKEW" ]; then
        log "warning: $SKEW"
        log "  fix: $PREFIX/cm daemon restart"
    fi
else
    if [ "$STORAGE_REUSED" != 1 ]; then
        start_postgres
        # Before write_storage_config rewrites [storage] to postgres, so the old
        # cm still reads its SurrealDB coordinates when the migration exports.
        migrate_surreal_to_pg
        write_storage_config
    fi
    # The embeddings questions precede the daemon start on purpose: the
    # daemon reads [embeddings] at startup, so a channel enabled here is
    # live from the first index, not only after a restart.
    if [ "$KEEP_CONFIG" != 1 ]; then
        ask_embeddings_config
        expand_config_template
        [ "$WITH_COMMUNITIES" = 1 ] && write_communities_config
    fi
    log "starting daemon"
    # One call, no private wait loop. `cm daemon start` owns the bounded wait for
    # the first health answer (SPEC-4) and, if the daemon dies, reports the
    # reason it logged together with the exit-status family (SPEC-3). The loop
    # that used to be here existed because the CLI gave up after 5 s on a fresh
    # database; it retried a failure that had already been decided, and its
    # timeout could not agree with the configuration.
    #
    # --restart-on-skew (beads T256): an upgrade that only replaced binaries
    # left the OLD daemon process owning the socket — the field session of
    # 2026-11-14 measured a 0.4.1 client against a 0.4.0 server and read it
    # as a regression of features that existed all along. An install IS the
    # consent to run the installed build: restart the stale process.
    "$PREFIX/cm" daemon start --restart-on-skew \
        || die "cm daemon start failed; the reason is printed above and recorded in $HOME_DIR/logs/daemon.log"
    "$PREFIX/cm" --json status || true
fi

# The snippet survives a copy-paste only with absolute coordinates: --prefix and
# --home accept relative paths, and a relative "command" would resolve against
# whatever directory the agent happens to start the server in.
ABS_PREFIX=$(cd "$PREFIX" 2>/dev/null && pwd) || ABS_PREFIX="$PREFIX"
ABS_HOME=$(cd "$HOME_DIR" 2>/dev/null && pwd) || ABS_HOME="$HOME_DIR"

# A non-default --home has to reach the adapter as well: install.sh wrote
# config.toml under $HOME_DIR, and cm-mcp reads that home from its environment.
# The line is emitted only when it differs from the default, so the common
# snippet stays the shortest correct one.
if [ "$ABS_HOME" = "${HOME%/}/.codemaster" ] || [ "$ABS_HOME" = "$(cd "$HOME" 2>/dev/null && pwd)/.codemaster" ]; then
    MCP_HOME_LINES=""
else
    MCP_HOME_LINES="
        \"environment\": { \"CODEMASTER_HOME\": \"$ABS_HOME\" },"
fi

cat <<EOF

CodeMaster installed. Next steps in a project directory:
  cd /path/to/repo
  cm init && cm index        # first full index
If the database already hosts several projects, index needs the target:
  cm index --project <UUID>  # UUID is printed by cm init
All configuration keys and defaults are inline in $HOME_DIR/config.toml;
  cm config explain          # prints what is actually in effect and from where

Anything unreachable? 'cm doctor' reads this machine — configuration, the
[storage] coordinates, the database port, the daemon and the binaries — and exits
non-zero only when something blocks work.

Registration targets for 'cm init --integration <agent>' (beads T342):
  opencode  claude  cursor  gemini-cli  deepseek-harness  (codex: advice only)
Each writes its own config in the agent's own format — strict JSON files are
merged key-by-key and never rewritten when they carry comments; the
deepseek-harness target appends one insert entry to the machine patch layer
\$DSH_HOME/cordis.patch.yml (default ~/.dsh). Everything applied is recorded
in the project's integration lock and taken back by
'cm init --integration-remove'.

Register the MCP server with the agent's own tool, which preserves unrelated
settings; for OpenCode that is:
  opencode mcp add codemaster -- $ABS_PREFIX/cm-mcp            # this project
  opencode mcp add codemaster --global -- $ABS_PREFIX/cm-mcp   # every project

The entry must read in the native V2 shape — a server name directly under
"mcp" and an "enabled" field are the V1 form, and "codemode": false is what
puts the cm tools in the model's native list instead of behind Code Mode:
  "mcp": {
    "servers": {
      "codemaster": {$MCP_HOME_LINES
        "type": "local",
        "command": ["$ABS_PREFIX/cm-mcp"],
        "cwd": ".",
        "codemode": false
      }
    }
  }

Verify from a project directory:
  opencode mcp list          # expect: codemaster  connected
  cm --json overview         # freshness, coverage and the next commands
Config reloads without a restart ('/reload' forces it). In a new session ask
the agent to list its "codemaster_" tools — with "codemode": false they are
named one by one. "cwd" decides which repository a question is about: the
adapter resolves the project from its own working directory, never by guess.
EOF
