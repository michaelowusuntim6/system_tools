#!/usr/bin/env bash
#
# Appended to that base is an inventory of packages actually present on the
# Pop!_OS 26.04 host this was generated on (audited 2026-12-12), so they can be
# restored on a fresh Ubuntu-based installation:
#   apt (manually installed only), flatpak (apps), snap (non-runtime apps),
#   pipx, pip (global + user) and npm (global).
# Pop!_OS-exclusive packages (pop-*, system76-*, cosmic-*, kernelstub,
# linux-system76, zipper.app) were filtered out, as were packages already
# covered by the base Android build environment. Standalone .deb apps, custom
# local binaries and local git repositories were deliberately not included.
#
# FAULT TOLERANCE: this script intentionally does NOT use `set -e`. No missing,
# renamed or conflicting package on the target system will ever abort a run.
# Every package is attempted individually and every failure is appended to
# ~/migration_failed_packages.log as "<manager>: <package>".

set -o pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Configuration (all overridable from the environment)
# ---------------------------------------------------------------------------
LATEST_MAKE_VERSION="${LATEST_MAKE_VERSION:-4.3}"
STATE_DIR="${STATE_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/pop-to-ubuntu-migrate}"
FAILED_LOG="${FAILED_LOG:-${HOME:-/tmp}/migration_failed_packages.log}"
GITHUB_CLI_KEYRING="${GITHUB_CLI_KEYRING:-/usr/share/keyrings/githubcli-archive-keyring.gpg}"
ADB_UDEV_RULES="${ADB_UDEV_RULES:-/etc/udev/rules.d/51-android.rules}"
REPO_URL="${REPO_URL:-https://storage.googleapis.com/git-repo-downloads/repo}"
UDEV_RULES_URL="${UDEV_RULES_URL:-https://raw.githubusercontent.com/M0Rf30/android-udev-rules/master/51-android.rules}"
FLATHUB_REPO_URL="${FLATHUB_REPO_URL:-https://dl.flathub.org/repo/flathub.flatpakrepo}"
# Guide settings (all overridable; empty JAVA_HOME_PATH means auto-detect).
JAVA_HOME_PATH="${JAVA_HOME_PATH:-}"
BIN_DIR="${BIN_DIR:-${HOME:-/tmp}/bin}"
WORK_DIR="${WORK_DIR:-${HOME:-/tmp}/android/lineage}"
GIT_EMAIL="${GIT_EMAIL:-you@example.com}"
GIT_NAME="${GIT_NAME:-Your Name}"
ZRAM_ALGO="${ZRAM_ALGO:-zstd}"
ZRAM_PERCENT="${ZRAM_PERCENT:-200}"
ZRAM_PRIORITY="${ZRAM_PRIORITY:-100}"
# Robustness settings (all overridable; empty checksum means "verify if known")
RUN_LOG="${RUN_LOG:-${HOME:-/tmp}/setup_run.log}"
MIN_FREE_MB="${MIN_FREE_MB:-2048}"
MAKE_SHA256="${MAKE_SHA256:-}"
REPO_SHA256="${REPO_SHA256:-}"
# Known-good SHA-256 for the default make-4.3.tar.gz from ftp.gnu.org.
KNOWN_MAKE_4_3_SHA256='e05fdde47c5f7ca45cb697e973894ff4f5d79e13b750ed57d7b66d8defc78e19'

DRY_RUN=0
FORCE=0
DO_UPGRADE=1
DO_MAKE=1
DO_GH=1

TEMP_DIRS=()
TEMP_FILES=()
COMPLETED_SECTIONS=()

# ---------------------------------------------------------------------------
# Logging helpers -- none of these ever exit the script
# ---------------------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_BLUE=$'\033[1;34m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_RED=$'\033[1;31m'
    C_RESET=$'\033[0m'
else
    C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_RESET=''
fi

log()  { printf '\n%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s  OK%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%swarn:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }

# Append a failed package exactly as "<manager>: <pkg>" and keep going.
log_failure() {
    local manager=$1 package=$2
    printf '%s: %s\n' "$manager" "$package" >> "$FAILED_LOG"
    warn "$manager: '$package' could not be installed; logged and skipped"
}

# Verify a downloaded file against an expected SHA-256. A missing sha256sum or
# a missing expected hash is a warning, never a reason to abort.
verify_sha256() {
    local file=$1 expected=$2 label=$3 actual
    if ! command -v sha256sum >/dev/null 2>&1; then
        warn "sha256sum is unavailable; cannot verify $label"
        return 0
    fi
    actual=$(sha256sum "$file" 2>/dev/null || true)
    actual=${actual%% *}
    if [[ -z $expected ]]; then
        warn "No expected SHA-256 for $label; skipping verification"
        return 0
    fi
    if [[ $actual != "$expected" ]]; then
        printf 'checksum: %s\n' "$label" >> "$FAILED_LOG" 2>/dev/null || true
        warn "$label checksum mismatch (expected $expected, got ${actual:-none}); skipping"
        return 1
    fi
    ok "$label checksum verified"
    return 0
}

# Mirror everything this script prints into a full run log (not just failures).
start_run_log() {
    local dir
    dir=$(dirname "$RUN_LOG" 2>/dev/null || true)
    [[ -n $dir ]] && mkdir -p "$dir" 2>/dev/null || true
    if ! : > "$RUN_LOG" 2>/dev/null; then
        warn "Could not open $RUN_LOG for writing; continuing without a full run log"
        return 0
    fi
    exec > >(tee -a "$RUN_LOG") 2>&1
    ok "Full run log: $RUN_LOG"
    return 0
}

# Non-fatal pre-flight check: warn when there is too little room for an upgrade.
check_disk_space() {
    local avail min=${MIN_FREE_MB:-2048}
    local IFS=$' \t\n'
    if ! command -v df >/dev/null 2>&1; then
        warn "df is unavailable; skipping the free-space check"
        return 0
    fi
    read -r _ _ _ avail _ <<< "$(df -Pm / 2>/dev/null | tail -n 1)"
    [[ $avail =~ ^[0-9]+$ ]] || { warn "Could not determine free space on /; continuing"; return 0; }
    if (( avail < min )); then
        warn "Only ${avail} MB free on / (minimum recommended: ${min} MB); upgrades may fail"
    else
        ok "Free space on /: ${avail} MB (minimum ${min} MB)"
    fi
    return 0
}

cleanup() {
    local item
    for item in "${TEMP_DIRS[@]:-}"; do
        if [[ -n $item ]]; then
            rm -rf "$item"
        fi
    done
    for item in "${TEMP_FILES[@]:-}"; do
        if [[ -n $item ]]; then
            rm -f "$item"
        fi
    done
    return 0
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Privilege / apt helpers
# ---------------------------------------------------------------------------
if (( EUID == 0 )); then
    SUDO=()
else
    if command -v sudo >/dev/null 2>&1; then
        if [[ -n ${SUDO_ASKPASS:-} ]]; then
            SUDO=(sudo -A)
        else
            SUDO=(sudo)
        fi
    else
        warn "sudo was not found; root-owned operations will be skipped"
        SUDO=()
    fi
fi

run_root() { "${SUDO[@]}" "$@"; }

# Required non-interactive / conflict-safe apt flags. --force-overwrite is
# needed when a Pop!_OS-managed file also belongs to an Ubuntu package.
APT_OPTS=(
    -y
    --fix-missing
    -o "Dpkg::Options::=--force-confdef"
    -o "Dpkg::Options::=--force-confold"
    -o "Dpkg::Options::=--force-overwrite"
    -o Acquire::Retries=5
    -o Acquire::http::Timeout=60
    -o Acquire::https::Timeout=60
)

apt_cmd() {
    run_root env DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" "$@"
}

# Install ONE apt package, logging failures instead of stopping.
apt_install_one() {
    local package=$1 status
    if dpkg-query -W -f='${Status}' "$package" 2>/dev/null \
            | grep -q '^install ok installed$'; then
        return 0
    fi
    if apt_cmd install "$package" >/dev/null 2>&1; then
        return 0
    fi
    status=$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)
    if [[ $status == 'install ok installed' ]]; then
        return 0
    fi
    log_failure apt "$package"
    return 0
}

retry() {
    local tries=$1 attempt=1
    shift
    while :; do
        if "$@"; then
            return 0
        fi
        (( attempt >= tries )) && break
        warn "Attempt ${attempt}/${tries} failed: $*"
        sleep 3
        ((attempt++))
    done
    return 1
}

# ---------------------------------------------------------------------------
# Resumable phase tracking (never blocks execution)
# ---------------------------------------------------------------------------
phase_file() { printf '%s/%s' "$STATE_DIR" "$1"; }
phase_done() { [[ -f "$(phase_file "$1")" ]]; }

mark_phase() {
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$(phase_file "$1")" 2>/dev/null || true
}

reset_state() {
    if [[ -d $STATE_DIR ]]; then
        rm -rf "$STATE_DIR" || true
        ok "Cleared saved state in $STATE_DIR"
    else
        info "No saved state in $STATE_DIR to clear"
    fi
}

# run_phase <name> <description> <function> [args...]
run_phase() {
    local name=$1 description=$2
    shift 2
    if (( FORCE )) || ! phase_done "$name"; then
        log "Phase: $description"
        local rc=0
        "$@" || rc=$?
        if (( rc == 0 )); then
            mark_phase "$name"
            COMPLETED_SECTIONS+=("completed: $description")
        else
            warn "Section '$name' returned $rc; continuing with the next section"
            COMPLETED_SECTIONS+=("warnings: $description")
        fi
    else
        info "Skipping '$name' (already done; use --force to rerun)"
        COMPLETED_SECTIONS+=("already done: $description")
    fi
    return 0
}

# ---------------------------------------------------------------------------
# OS detection -- no lsb-core/lsb_release dependency, and non-fatal
# ---------------------------------------------------------------------------
DISTRO_NAME='unknown'
DISTRO_ID='unknown'
DISTRO_VERSION=''
DISTRO_MAJOR=0
FAMILY='unknown'
UBUNTU_EQUIVALENT=0

detect_os() {
    local os_release=/etc/os-release
    if [[ ! -r $os_release ]]; then
        warn "$os_release is unreadable; assuming a Ubuntu-compatible target"
        return 0
    fi
    # shellcheck source=/dev/null
    . "$os_release"

    DISTRO_NAME=${NAME:-unknown}
    DISTRO_ID=${ID,,}
    DISTRO_VERSION=${VERSION_ID:-}
    DISTRO_MAJOR=${DISTRO_VERSION%%.*}
    [[ $DISTRO_MAJOR =~ ^[0-9]+$ ]] || DISTRO_MAJOR=0

    case $DISTRO_ID in
        ubuntu|pop)
            FAMILY=ubuntu
            UBUNTU_EQUIVALENT=$DISTRO_MAJOR
            ;;
        linuxmint)
            FAMILY=ubuntu
            case $DISTRO_MAJOR in
                18)        UBUNTU_EQUIVALENT=16 ;;
                19|20)     UBUNTU_EQUIVALENT=20 ;;
                21)        UBUNTU_EQUIVALENT=22 ;;
                *)         UBUNTU_EQUIVALENT=24 ;;
            esac
            ;;
        debian)
            FAMILY=debian
            UBUNTU_EQUIVALENT=$DISTRO_MAJOR
            ;;
        *)
            if [[ " ${ID_LIKE:-} " == *" ubuntu "* ]]; then
                FAMILY=ubuntu
                UBUNTU_EQUIVALENT=$DISTRO_MAJOR
            elif [[ " ${ID_LIKE:-} " == *" debian "* ]]; then
                FAMILY=debian
                UBUNTU_EQUIVALENT=$DISTRO_MAJOR
            else
                warn "Unrecognised distribution ($DISTRO_NAME); continuing anyway"
            fi
            ;;
    esac
}

# ---------------------------------------------------------------------------
# BASE SETUP -- package candidates from android_build_env.sh (preserved)
# ---------------------------------------------------------------------------
BASE_PACKAGES=(
    software-properties-common apt-utils
    autoconf automake bc bison build-essential ccache clang cmake gawk
    gcc g++ gcc-multilib g++-multilib gperf libc6-dev libc6-dev-i386
    lib32stdc++6 libcap-dev libdw-dev libelf-dev libexpat1-dev libgmp-dev libmpc-dev
    libmpfr-dev libssl-dev libtool libunwind-dev libzstd-dev expat
    ninja-build p7zip-full patch pkg-config re2c texinfo
    axel lzip lz4 liblz4-dev liblz4-tool lzma liblzma-dev lzop
    unzip zip zlib1g-dev lib32z1-dev
    libncurses-dev libncurses5-dev libncursesw5-dev lib32ncurses-dev
    lib32ncurses5-dev libtinfo-dev libtinfo5 libtinfo6
    libsdl1.2-dev libsdl2-dev
    libxml2 libxml2t64 libxml2-16 libxml2-dev libxml2-utils
    libxml-simple-perl libswitch-perl xsltproc
    python3 python3-dev python-is-python3 python3-pyelftools
    python2.7 python-all-dev
    adb fastboot git git-lfs gnupg htop imagemagick maven ncftp
    pngcrush pngquant schedtool squashfs-tools subversion w3m
)

# Availability check kept from the base script: legacy package names that
# no longer exist on 24.04+ are skipped quietly instead of being logged as
# migration failures.
pkg_installable() {
    local pkg=$1 policy providers provider
    policy=$(LC_ALL=C apt-cache policy "$pkg" 2>/dev/null) || return 1

    if grep -q 'Candidate: (none)' <<<"$policy"; then
        providers=$(LC_ALL=C apt-cache showpkg "$pkg" 2>/dev/null \
            | sed -n '/^Reverse Provides:/,$p' \
            | awk 'NR > 1 { print $1 }' \
            | sort -u)
        for provider in $providers; do
            [[ $provider == "$pkg" ]] && continue
            if ! LC_ALL=C apt-cache policy "$provider" 2>/dev/null \
                    | grep -q 'Candidate: (none)'; then
                return 0
            fi
        done
        return 1
    fi
    grep -q 'Candidate:' <<<"$policy"
}

# ---------------------------------------------------------------------------
# APPENDED INVENTORY -- audited on Pop!_OS 26.04 (2026-12-12)
# ---------------------------------------------------------------------------

# apt: `apt-mark showmanual` (manually installed only), minus Pop!_OS-exclusive
# packages and minus everything already listed in BASE_PACKAGES above.
AUDITED_APT_PACKAGES=(
    adduser android-sdk-libsparse-utils apt apt-file base-files base-passwd
    bash bash-completion bsdutils ca-certificates chrony console-setup
    console-setup-linux coreutils coreutils-from-uutils cron cron-daemon-common
    curl dash dbus dbus-bin dbus-daemon
    dbus-session-bus-common dbus-system-bus-common dbus-user-session debconf debconf-i18n
    debianutils deepai-code-desktop dhcpcd-base diffutils distro-info
    distro-info-data dmsetup docker.io dosfstools dpkg
    dracut e2fsprogs eject etckeeper ethtool ffmpeg
    findutils flex fontconfig fonts-noto-core gcc-16-base
    gdb gh gir1.2-girepository-3.0 gir1.2-glib-2.0 gnu-coreutils
    google-cloud-cli gpgv grep gzip hostname
    hunspell-en-au hunspell-en-ca hunspell-en-gb hunspell-en-us hunspell-en-za
    hyphen-en-ca hyphen-en-gb hyphen-en-us init init-system-helpers
    iotop iproute2 iputils-ping iso-codes jq kbd
    keyboard-configuration kmod krb5-locales language-pack-en language-pack-gnome-en
    less lib32z1 libacl1 libapparmor1 libapt-pkg7.0
    libatomic1 libattr1 libaudit-common libaudit1 libblkid1
    libbpf1 libbsd0 libbz2-1.0 libc-bin libc-gconv-modules-extra
    libc6 libcap-ng0 libcap2 libcap2-bin libcom-err2
    libcrypt1 libcryptsetup12 libdb5.3t64 libdbus-1-3 libdebconfclient0
    libdevmapper1.02.1 libedit2 libelf1t64 libestr0 libexpat1
    libext2fs2t64 libfastjson4 libffi8 libfribidi0 libgcc-s1
    libgcrypt20 libgirepository-2.0-0 libglib2.0-0t64 libglib2.0-data libgmp10
    libgnutls30t64 libgpg-error-l10n libgpg-error0 libgssapi-krb5-2 libhogweed6t64
    libidn2-0 libjson-c5 libk5crypto3 libkeyutils1 libkmod2
    libkrb5-3 libkrb5support0 liblocale-gettext-perl liblz4-1 liblzma5
    libmd0 libmnl0 libmount1 libncursesw6 libnetplan1
    libnettle8t64 libnewt0.52 libnss-systemd libp11-kit0 libpam-cap
    libpam-modules libpam-modules-bin libpam-runtime libpam-systemd libpam0g
    libpcre2-8-0 libpopt0 libproc2-0 libpython3-stdlib libpython3.14-minimal
    libpython3.14-stdlib libreadline8t64 libreoffice-help-en-gb libreoffice-help-en-us libreoffice-l10n-en-gb
    libreoffice-l10n-en-za libseccomp2 libselinux1 libsemanage-common libsemanage2
    libsepol2 libslang2 libsmartcols1 libsqlite3-0 libss2
    libssl3t64 libstdc++6 libsystemd-shared libsystemd0 libtasn1-6
    libtext-charwidth-perl libtext-iconv-perl libtext-wrapi18n-perl libtirpc-common libtirpc3t64
    libudev1 libunistring5 libuuid1 libxtables12 libxxhash0
    libyaml-0-2 libzstd1 linux-sysctl-defaults lld lldb lm-sensors
    locales login login.defs logrotate logsave
    lsb-release make mawk media-types mount
    mythes-en-au mythes-en-us ncurses-base ncurses-bin netbase
    netcat-openbsd netplan-generator netplan.io networkd-dispatcher ntfs-3g
    openjdk-17-jdk openjdk-21-jdk openssl openssl-provider-legacy openssh-server passwd perl-base
    poppler-data procps python-apt-common python3-apt python3-cffi-backend
    python3-dbus python3-gi python3-linkify-it python3-markdown-it python3-mdurl
    python3-minimal python3-netplan python3-pip python3-pygments python3-rich
    python3-uc-micro python3-venv python3-yaml python3.14 python3.14-minimal
    readline-common rsync rsyslog rust-coreutils screen sed
    sensible-utils shared-mime-info sshfs sudo sudo-common sudo-rs
    sysstat systemd systemd-boot systemd-cryptsetup systemd-hwe-hwdb systemd-resolved
    systemd-sysv sysvinit-utils tar timeshift tmux tree tzdata
    ubuntu-keyring ubuntu-pro-client ubuntu-pro-client-l10n ucf udev
    util-linux vim vim-common vim-tiny wamerican wbritish
    wget whiptail winetricks xdg-user-dirs xkb-data xxd
    zlib1g
)

# flatpak: `flatpak list --app --columns=application` (apps only, no runtimes).
FLATPAK_APPS=(
    ai.jan.Jan
    com.google.Chrome
    com.visualstudio.code
    org.gnome.Loupe
    org.videolan.VLC
)

# snap: `snap list` minus core/base/gnome/gtk runtimes. snapd was not installed
# on the audited host, so the resulting application list is empty.
SNAP_APPS=(
)

# pipx: `pipx list` applications.
PIPX_APPS=(
    huggingface-hub
)

# pip: union of `pip list --format=freeze` and `pip list --user` (names only;
# versions are intentionally not pinned because target Python versions differ).
# Pop/system integration packages (kernelstub, Repolib) and the pip/pipx
# bootstrappers themselves were excluded.
PIP_PACKAGES=(
    Brlapi Jinja2 Markdown MarkupSafe
    PyGObject PyJWT PyYAML Pygments
    aptdaemon argcomplete attrs autocommand
    babel bcrypt bleach blinker
    certifi charset-normalizer click command-not-found
    cryptography cupshelpers dasbus dbus-python
    defer distro fastjsonschema filelock
    fsspec ghp-import httplib2 idna
    inflect iniconfig jaraco.context jaraco.functools
    jaraco.text joblib jsonschema jsonschema-specifications
    jupyter_core jupytext kaggle kagglesdk
    language-selector launchpadlib lazr.restfulclient lazr.uri
    linkify-it-py livereload louis lunr
    markdown-it-py mdit-py-plugins mdurl mergedeep
    mkdocs mkdocs-get-deps more-itertools mpmath
    nbformat networkx nltk numpy
    oauthlib packaging pathspec platformdirs
    pluggy protobuf psutil pyasyncore
    pycairo pycups pyelftools pyinotify
    pyparsing pytest python-apt python-dateutil
    python-debian python-dotenv python-gnupg python-slugify
    pyxdg pyyaml_env_tag referencing regex
    requests rich rpds-py setproctitle
    setuptools six sympy systemd-python
    text-unidecode torch tornado tqdm
    traitlets typeguard typing_extensions tzdata
    ubuntu-drivers-common ubuntu-pro-client uc-micro-py ufw
    urllib3 userpath wadllib watchdog
    webencodings wheel xdg xkit
    zipp
)

# npm: `npm list -g --depth=0`. Excluded: `colab-cli` (a link to a local
# repository, not a registry package) and `npm` itself (node bootstrap).
NPM_PACKAGES=(
    omniroute
)

# Guide-specified AOSP packages (LineageOS 23.2 / AOSP build guide). Anything
# already covered by the base or the audited inventory is skipped; anything
# unavailable on the target release is skipped with an informational message.
GUIDE_PACKAGES=(
    git git-core gnupg flex gh bison
    build-essential zip curl rsync
    zlib1g-dev gcc-multilib g++-multilib
    libc6-dev-i386 libncurses-dev libncurses5-dev libncursesw5-dev
    lib32z1 lib32stdc++6 libssl-dev liblz4-tool
    bc libxml2-utils xsltproc unzip fontconfig
    python3 python3-pip python3-venv python-is-python3
    ccache lzop schedtool openssl
    clang lld lldb axel jq
    android-sdk-libsparse-utils
    openjdk-17-jdk
    zram-tools
)

APT_PACKAGES=()
GUIDE_INSTALL=()

build_package_list() {
    local package
    local -A seen=()
    APT_PACKAGES=()
    GUIDE_INSTALL=()

    # Base packages first; remember them so the other lists are deduplicated.
    for package in "${BASE_PACKAGES[@]}"; do
        seen[$package]=1
        if pkg_installable "$package"; then
            APT_PACKAGES+=("$package")
        else
            info "Base package '$package' is not available on this release; skipping"
        fi
    done

    for package in "${AUDITED_APT_PACKAGES[@]}"; do
        if [[ -n ${seen[$package]+x} ]]; then
            continue
        fi
        seen[$package]=1
        if pkg_installable "$package"; then
            APT_PACKAGES+=("$package")
        else
            info "Audited package '$package' is not available on this release; skipping"
        fi
    done

    for package in "${GUIDE_PACKAGES[@]}"; do
        if [[ -n ${seen[$package]+x} ]]; then
            continue
        fi
        seen[$package]=1
        if pkg_installable "$package"; then
            GUIDE_INSTALL+=("$package")
        else
            info "Guide package '$package' is not available on this release; skipping"
        fi
    done
}

# ---------------------------------------------------------------------------
# BASE PHASES (identical behaviour to android_build_env.sh, but non-fatal)
# ---------------------------------------------------------------------------

bootstrap_apt() {
    log "Repairing broken system packages"
    run_root dpkg --configure -a || warn "dpkg --configure -a reported a problem; continuing"
    apt_cmd -f install || warn "apt could not repair all broken packages; continuing"

    log "Refreshing package lists"
    retry 3 apt_cmd update || warn "Could not refresh package lists; continuing with cached metadata"
    return 0
}

upgrade_system() {
    if (( ! DO_UPGRADE )); then
        info "System upgrade disabled (--no-upgrade)"
        return 0
    fi
    log "Upgrading installed packages (this can take a while)"
    if ! apt_cmd full-upgrade; then
        warn "full-upgrade failed; falling back to a conservative upgrade"
        apt_cmd upgrade || warn "upgrade also failed; continuing"
    fi
    return 0
}

install_apt_packages() {
    local package
    log "Installing ${#APT_PACKAGES[@]} apt packages individually (failures are logged)"
    for package in "${APT_PACKAGES[@]}"; do
        apt_install_one "$package"
    done
    ok "apt package pass finished"
    return 0
}

install_gh() {
    if (( ! DO_GH )); then
        info "GitHub CLI setup disabled (--no-gh)"
        return 0
    fi
    if command -v gh >/dev/null 2>&1; then
        info "GitHub CLI already installed: $(gh --version 2>/dev/null | head -n1)"
        return 0
    fi

    apt_install_one gh
    if command -v gh >/dev/null 2>&1; then
        return 0
    fi

    log "GitHub CLI not found in the repositories; adding the upstream repository"
    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
    run_root mkdir -p "$(dirname "$GITHUB_CLI_KEYRING")" || true
    retry 3 curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        | run_root tee "$GITHUB_CLI_KEYRING" >/dev/null 2>&1 || true
    run_root chmod go+r "$GITHUB_CLI_KEYRING" 2>/dev/null || true
    printf 'deb [arch=%s signed-by=%s] https://cli.github.com/packages stable main\n' \
        "$arch" "$GITHUB_CLI_KEYRING" \
        | run_root tee /etc/apt/sources.list.d/github-cli.list >/dev/null 2>&1 || true
    retry 3 apt_cmd update >/dev/null 2>&1 || true
    apt_install_one gh
    return 0
}

setup_udev() {
    if [[ -s $ADB_UDEV_RULES ]] && (( ! FORCE )); then
        info "ADB udev rules already present at $ADB_UDEV_RULES"
    else
        log "Installing ADB udev rules"
        retry 3 curl -fsSL "$UDEV_RULES_URL" \
            | run_root tee "$ADB_UDEV_RULES" >/dev/null 2>&1 \
            || warn "Could not download the ADB udev rules; keeping any existing file"
    fi

    run_root chmod 644 "$ADB_UDEV_RULES" 2>/dev/null || true
    run_root chown root:root "$ADB_UDEV_RULES" 2>/dev/null || true

    if command -v udevadm >/dev/null 2>&1; then
        run_root udevadm control --reload-rules 2>/dev/null \
            || warn "Could not reload udev rules"
        run_root udevadm trigger 2>/dev/null \
            || warn "Could not trigger udev devices"
    else
        warn "udevadm not found; rules will apply after the next reboot"
    fi
    ok "ADB udev rules are configured"
    return 0
}

version_ge() {
    local required=$1 current=$2
    [[ $(printf '%s\n%s\n' "$required" "$current" | sort -V | head -n1) == "$required" ]]
}

install_make() {
    if (( ! DO_MAKE )); then
        info "GNU make source build disabled (--no-make)"
        return 0
    fi

    local current=''
    if command -v make >/dev/null 2>&1; then
        current=$(make --version 2>/dev/null | awk 'NR == 1 { print $NF }')
    fi
    if [[ -n $current ]] && version_ge "$LATEST_MAKE_VERSION" "$current"; then
        info "GNU make $current already satisfies >= $LATEST_MAKE_VERSION; skipping"
        return 0
    fi

    log "Building GNU make $LATEST_MAKE_VERSION (found: ${current:-none})"
    local tmp tarball base=https://ftp.gnu.org/gnu/make
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/android-build-make.XXXXXX" 2>/dev/null) || {
        warn "Could not create a temporary directory for make; skipping"
        return 0
    }
    TEMP_DIRS+=("$tmp")
    tarball="make-${LATEST_MAKE_VERSION}.tar.gz"

    if command -v axel >/dev/null 2>&1; then
        (cd "$tmp" && axel -a -n 10 "$base/$tarball") \
            || warn "Could not download make with axel; skipping source build"
    else
        retry 3 curl -fsSL -o "$tmp/$tarball" "$base/$tarball" \
            || warn "Could not download make with curl; skipping source build"
    fi

    [[ -s "$tmp/$tarball" ]] || { warn "make tarball is missing; skipping"; return 0; }

    local expected_sha=$MAKE_SHA256
    if [[ -z $expected_sha && $LATEST_MAKE_VERSION == '4.3' ]]; then
        expected_sha=$KNOWN_MAKE_4_3_SHA256
    fi
    verify_sha256 "$tmp/$tarball" "$expected_sha" "$tarball" || return 0

    tar -xzf "$tmp/$tarball" -C "$tmp" 2>/dev/null || { warn "Could not extract make sources"; return 0; }
    (
        cd "$tmp/make-${LATEST_MAKE_VERSION}" \
            && ./configure --prefix=/usr/local \
            && ./build.sh
    ) || { warn "Could not build make; keeping the existing version"; return 0; }

    if run_root install -m 0755 \
            "$tmp/make-${LATEST_MAKE_VERSION}/make" /usr/local/bin/make 2>/dev/null; then
        ok "Installed GNU make $(make --version 2>/dev/null | awk 'NR == 1 { print $NF }')"
    else
        warn "Could not install the newly built make"
    fi
    return 0
}

install_repo() {
    local dest=/usr/local/bin/repo
    if [[ -x $dest ]] && (( ! FORCE )); then
        info "repo already installed at $dest; skipping"
        return 0
    fi

    log "Installing the repo tool"
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/repo.XXXXXX" 2>/dev/null) || {
        warn "Could not create a temporary file for repo; skipping"
        return 0
    }
    TEMP_FILES+=("$tmp")
    if ! retry 3 curl -fsSL -o "$tmp" "$REPO_URL"; then
        warn "Could not download repo; skipping"
        return 0
    fi
    verify_sha256 "$tmp" "$REPO_SHA256" 'repo' || return 0
    if [[ ! -s $tmp ]] || ! grep -q 'repo' "$tmp"; then
        warn "Downloaded repo script looks invalid; skipping"
        return 0
    fi
    if run_root install -m 0755 "$tmp" "$dest" 2>/dev/null; then
        ok "Installed repo at $dest"
    else
        warn "Could not install repo"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# GUIDE SETTINGS -- AOSP/LineageOS build host configuration (all non-fatal)
# ---------------------------------------------------------------------------

# Append a line to ~/.profile only when it is not already there (idempotent).
append_profile_line() {
    local line=$1 profile="${HOME:-/tmp}/.profile"
    grep -Fqx "$line" "$profile" 2>/dev/null && return 0
    printf '%s\n' "$line" >> "$profile" 2>/dev/null \
        || warn "Could not update $profile with: $line"
    return 0
}

install_guide_packages() {
    local package
    log "Installing ${#GUIDE_INSTALL[@]} guide-specified AOSP packages individually"
    for package in "${GUIDE_INSTALL[@]}"; do
        apt_install_one "$package"
    done
    ok "Guide package pass finished"
    return 0
}

setup_java() {
    local jdk_path='' arch java_ver='' candidate
    arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
    apt_install_one openjdk-17-jdk

    if [[ -n $JAVA_HOME_PATH && -d $JAVA_HOME_PATH ]]; then
        jdk_path=$JAVA_HOME_PATH
    else
        # Prefer 17 explicitly: other JDKs may be installed and win the alternatives.
        for candidate in \
            "/usr/lib/jvm/java-17-openjdk-${arch}" \
            /usr/lib/jvm/java-17-openjdk-amd64 \
            /usr/lib/jvm/java-17-openjdk; do
            if [[ -d $candidate ]]; then
                jdk_path=$candidate
                break
            fi
        done
        if [[ -z $jdk_path ]] && command -v javac >/dev/null 2>&1; then
            jdk_path=$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")" 2>/dev/null || true)
        fi
    fi

    if [[ -n $jdk_path && -d $jdk_path ]]; then
        export JAVA_HOME="$jdk_path"
        export PATH="$JAVA_HOME/bin:$PATH"
        append_profile_line "export JAVA_HOME=\"$jdk_path\""
        append_profile_line 'export PATH="$JAVA_HOME/bin:$PATH"'
        info "JAVA_HOME=$JAVA_HOME"
    else
        warn "Could not locate the OpenJDK 17 home; set JAVA_HOME manually"
    fi

    if command -v java >/dev/null 2>&1; then
        java_ver=$(java -version 2>&1 | head -n1)
        info "Active Java: $java_ver"
        if [[ $java_ver != *'"17.'* ]]; then
            warn "Active Java is not 17; try: sudo update-alternatives --config java"
            if [[ -n $jdk_path && -x $jdk_path/bin/java ]]; then
                if run_root update-alternatives --set java "$jdk_path/bin/java" >/dev/null 2>&1; then
                    ok "Switched default java to $jdk_path/bin/java"
                else
                    warn "Could not switch default java automatically"
                fi
                if [[ -x $jdk_path/bin/javac ]]; then
                    run_root update-alternatives --set javac "$jdk_path/bin/javac" >/dev/null 2>&1 || true
                fi
                info "Java after alternatives: $(java -version 2>&1 | head -n1)"
            fi
        fi
    else
        warn "java is unavailable; openjdk-17-jdk may not have installed"
    fi
    return 0
}

setup_work_dirs() {
    if mkdir -p "$BIN_DIR" "$WORK_DIR" 2>/dev/null; then
        ok "Working directories ready: $BIN_DIR, $WORK_DIR"
    else
        warn "Could not create $BIN_DIR and/or $WORK_DIR; continuing"
    fi
    return 0
}

install_repo_user() {
    local dest="$BIN_DIR/repo" tmp
    if [[ -x $dest ]] && (( ! FORCE )); then
        info "repo already present at $dest"
    else
        mkdir -p "$BIN_DIR" 2>/dev/null || true
        tmp=$(mktemp "${TMPDIR:-/tmp}/repo-user.XXXXXX" 2>/dev/null) || {
            warn "Could not create a temporary file for $dest; continuing"
            append_profile_line 'export PATH="$HOME/bin:$PATH"'
            return 0
        }
        TEMP_FILES+=("$tmp")
        if retry 3 curl -fsSL -o "$tmp" "$REPO_URL" \
                && verify_sha256 "$tmp" "$REPO_SHA256" 'repo' \
                && [[ -s $tmp ]] && grep -q 'repo' "$tmp"; then
            if install -m 0755 "$tmp" "$dest" 2>/dev/null; then
                ok "Installed repo at $dest"
            else
                warn "Could not install repo at $dest; continuing"
            fi
        elif [[ -x /usr/local/bin/repo ]]; then
            cp /usr/local/bin/repo "$dest" 2>/dev/null \
                && chmod 0755 "$dest" 2>/dev/null \
                && ok "Copied repo from /usr/local/bin to $dest" \
                || warn "Could not copy repo into $dest; continuing"
        else
            warn "Could not download repo; continuing"
            log_failure repo "$dest"
        fi
    fi
    append_profile_line 'export PATH="$HOME/bin:$PATH"'
    export PATH="$BIN_DIR:$PATH"
    if command -v repo >/dev/null 2>&1; then
        info "repo: $(repo --version 2>&1 | head -n1)"
    else
        warn "repo is not on PATH yet; open a new shell or add $BIN_DIR to PATH"
    fi
    return 0
}

configure_git_identity() {
    local email name
    command -v git >/dev/null 2>&1 || { warn "git is unavailable; skipping identity setup"; return 0; }
    email=$(git config --global user.email 2>/dev/null || true)
    name=$(git config --global user.name 2>/dev/null || true)
    if [[ -z $email ]]; then
        git config --global user.email "$GIT_EMAIL" 2>/dev/null \
            && ok "Set git user.email=$GIT_EMAIL" \
            || warn "Could not set git user.email"
    else
        info "Keeping existing git user.email=$email"
    fi
    if [[ -z $name ]]; then
        git config --global user.name "$GIT_NAME" 2>/dev/null \
            && ok "Set git user.name=$GIT_NAME" \
            || warn "Could not set git user.name"
    else
        info "Keeping existing git user.name=$name"
    fi
    return 0
}

setup_zram() {
    local cfg swaps
    apt_install_one zram-tools
    run_root modprobe zram >/dev/null 2>&1 || true

    cfg=$(mktemp "${TMPDIR:-/tmp}/zramswap.XXXXXX" 2>/dev/null) || {
        warn "Could not create a zram config file; continuing"
        return 0
    }
    TEMP_FILES+=("$cfg")
    printf 'ALGO=%s\nPERCENT=%s\nPRIORITY=%s\n' \
        "$ZRAM_ALGO" "$ZRAM_PERCENT" "$ZRAM_PRIORITY" > "$cfg"
    if run_root install -m 0644 "$cfg" /etc/default/zramswap 2>/dev/null; then
        ok "Wrote /etc/default/zramswap (ALGO=$ZRAM_ALGO PERCENT=$ZRAM_PERCENT)"
    else
        warn "Could not write /etc/default/zramswap; continuing"
    fi

    if command -v systemctl >/dev/null 2>&1; then
        run_root systemctl enable --now zramswap.service >/dev/null 2>&1 \
            || run_root systemctl restart zramswap.service >/dev/null 2>&1 \
            || warn "Could not enable/start zramswap.service; a reboot may be needed"
    else
        warn "systemctl is unavailable; zram will apply after a reboot"
    fi

    swaps=$(grep -c '^/dev/zram' /proc/swaps 2>/dev/null || true)
    if [[ ${swaps:-0} -gt 0 ]]; then
        ok "zram is active ($swaps device(s) in /proc/swaps)"
    else
        warn "zram is not active yet; reboot or run: sudo systemctl enable --now zramswap.service"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# APPENDED PHASES -- each manager installed one package at a time
# ---------------------------------------------------------------------------

ensure_flatpak() {
    if ! command -v flatpak >/dev/null 2>&1; then
        apt_install_one flatpak
    fi
    if command -v flatpak >/dev/null 2>&1; then
        flatpak remote-add --if-not-exists --noninteractive flathub "$FLATHUB_REPO_URL" \
            >/dev/null 2>&1 || warn "Could not add the flathub remote; continuing"
    else
        warn "flatpak is unavailable; skipping the flatpak section"
    fi
    return 0
}

install_flatpak_apps() {
    local app
    command -v flatpak >/dev/null 2>&1 || { info "flatpak unavailable; no apps to install"; return 0; }
    log "Installing ${#FLATPAK_APPS[@]} flatpak apps individually"
    for app in "${FLATPAK_APPS[@]}"; do
        if flatpak install -y flathub "$app" >/dev/null 2>&1; then
            continue
        fi
        if flatpak install -y "$app" >/dev/null 2>&1; then
            continue
        fi
        log_failure flatpak "$app"
    done
    ok "flatpak app pass finished"
    return 0
}

install_snaps() {
    local app runtime
    # Runtime snaps (core*, gnome-*, gtk*, snapd, bare, base) are excluded by
    # the audit and are never reinstalled by this script.
    if ! command -v snap >/dev/null 2>&1; then
        apt_install_one snapd
    fi
    if ! command -v snap >/dev/null 2>&1; then
        info "snap is unavailable and no application snaps were audited; skipping"
        return 0
    fi
    log "Installing ${#SNAP_APPS[@]} snap apps individually"
    for app in "${SNAP_APPS[@]}"; do
        runtime=''
        case $app in
            core|core[0-9]*|base|bare|snapd|gnome-*|gtk*|gtk-common-themes)
                runtime=1
                ;;
        esac
        [[ -n $runtime ]] && continue
        snap install "$app" >/dev/null 2>&1 || log_failure snap "$app"
    done
    ok "snap app pass finished"
    return 0
}

ensure_pipx() {
    if ! command -v pipx >/dev/null 2>&1; then
        apt_install_one pipx
    fi
    if command -v pipx >/dev/null 2>&1; then
        pipx ensurepath >/dev/null 2>&1 \
            || warn "pipx ensurepath failed; add $HOME/.local/bin to PATH manually"
        export PATH="$HOME/.local/bin:$PATH"
        if [[ -f $HOME/.profile ]] && ! grep -q '\.local/bin' "$HOME/.profile" 2>/dev/null; then
            printf '\n# Added by setup.sh\nexport PATH="$HOME/.local/bin:$PATH"\n' \
                >> "$HOME/.profile" 2>/dev/null || true
        fi
    else
        warn "pipx is unavailable; skipping the pipx section"
    fi
    return 0
}

install_pipx_apps() {
    local app
    command -v pipx >/dev/null 2>&1 || { info "pipx unavailable; no apps to install"; return 0; }
    log "Installing ${#PIPX_APPS[@]} pipx apps individually"
    for app in "${PIPX_APPS[@]}"; do
        pipx install "$app" >/dev/null 2>&1 \
            || pipx install --force "$app" >/dev/null 2>&1 \
            || log_failure pipx "$app"
    done
    ok "pipx app pass finished"
    return 0
}

install_pip_packages() {
    local package
    if ! command -v python3 >/dev/null 2>&1; then
        warn "python3 is unavailable; skipping the pip section"
        return 0
    fi
    if ! python3 -m pip --version >/dev/null 2>&1; then
        apt_install_one python3-pip
    fi
    if ! python3 -m pip --version >/dev/null 2>&1; then
        warn "pip is unavailable; skipping the pip section"
        return 0
    fi

    log "Installing ${#PIP_PACKAGES[@]} pip packages individually (--break-system-packages)"
    for package in "${PIP_PACKAGES[@]}"; do
        python3 -m pip install --break-system-packages --ignore-installed "$package" \
            >/dev/null 2>&1 || log_failure pip "$package"
    done
    ok "pip package pass finished"
    return 0
}

install_npm_packages() {
    local package
    if ! command -v npm >/dev/null 2>&1; then
        apt_install_one npm
    fi
    if ! command -v npm >/dev/null 2>&1; then
        warn "npm is unavailable; skipping the npm section"
        return 0
    fi
    log "Installing ${#NPM_PACKAGES[@]} npm packages individually (--force)"
    for package in "${NPM_PACKAGES[@]}"; do
        npm install -g --force "$package" >/dev/null 2>&1 \
            || log_failure npm "$package"
    done
    ok "npm package pass finished"
    return 0
}

# ---------------------------------------------------------------------------
# Final summary
# ---------------------------------------------------------------------------
print_summary() {
    local entry failed=0
    if [[ -f $FAILED_LOG ]]; then
        failed=$(grep -c ':' "$FAILED_LOG" 2>/dev/null || true)
        [[ $failed =~ ^[0-9]+$ ]] || failed=0
    fi

    log "Migration summary"
    printf '\n  %s\n' "Sections:"
    for entry in "${COMPLETED_SECTIONS[@]:-}"; do
        [[ -n $entry ]] && printf '    - %s\n' "$entry"
    done

    printf '\n  %s\n' "Inventory restored:"
    printf '    apt: %d (guide extras: %d) | flatpak: %d | snap: %d | pipx: %d | pip: %d | npm: %d\n' \
        "${#APT_PACKAGES[@]}" "${#GUIDE_INSTALL[@]}" "${#FLATPAK_APPS[@]}" \
        "${#SNAP_APPS[@]}" "${#PIPX_APPS[@]}" "${#PIP_PACKAGES[@]}" "${#NPM_PACKAGES[@]}"

    printf '\n  %s\n' "Skipped/failed packages: ${failed:-0}"
    info "Please check $FAILED_LOG for any skipped packages."
    if (( failed > 0 )); then
        info "Contents (first 20 lines):"
        head -n 20 "$FAILED_LOG" 2>/dev/null | sed 's/^/    /'
    fi
    printf '\n'
}

# ---------------------------------------------------------------------------
# CLI (all options are optional; the default is a full migration)
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: setup.sh [options]

Restore the Android build environment and the Pop!_OS package inventory on a
fresh Ubuntu-based system. Failures never abort the run; they are recorded in
~/migration_failed_packages.log.

Options:
  -f, --force         Rerun sections that were already completed
  -n, --dry-run       Print the detected OS and the planned package lists
      --no-upgrade    Do not run apt full-upgrade
      --upgrade       Run apt full-upgrade (default)
      --no-gh         Skip GitHub CLI setup
      --no-make       Skip building GNU make from source
      --reset-state   Forget completed sections and exit
  -h, --help          Show this help

Environment overrides:
  FAILED_LOG            Failure log path (default: ~/migration_failed_packages.log)
  STATE_DIR             Resumable state directory
  LATEST_MAKE_VERSION   Minimum GNU make version (default: 4.3)
  JAVA_HOME_PATH        Override detected JDK home (default: auto-detect)
  BIN_DIR / WORK_DIR    repo install dir / LineageOS work dir
  GIT_EMAIL / GIT_NAME  Defaults used only when git identity is unset
  ZRAM_ALGO             zram compression algorithm (default: zstd)
  ZRAM_PERCENT          zram size as % of RAM (default: 200)
  ZRAM_PRIORITY         zram swap priority (default: 100)
  RUN_LOG               Full run log path (default: ~/setup_run.log)
  MIN_FREE_MB           Minimum free MB on / before upgrading (default: 2048)
  MAKE_SHA256           Expected SHA-256 of the make tarball (pinned for 4.3)
  REPO_SHA256           Expected SHA-256 of the repo launcher (default: none)
EOF
}

parse_args() {
    while (( $# )); do
        case $1 in
            -f|--force)       FORCE=1 ;;
            -n|--dry-run)     DRY_RUN=1 ;;
            --no-upgrade)     DO_UPGRADE=0 ;;
            --upgrade)        DO_UPGRADE=1 ;;
            --no-gh)          DO_GH=0 ;;
            --no-make)        DO_MAKE=0 ;;
            --reset-state)    reset_state; exit 0 ;;
            -h|--help)        usage; exit 0 ;;
            *)
                warn "Unknown option: $1 (try --help)"
                shift
                ;;
        esac
        shift
    done
    return 0
}

print_plan() {
    log "DRY RUN - no changes will be made"
    info "OS: $DISTRO_NAME (ID=$DISTRO_ID, version=$DISTRO_VERSION, family=$FAMILY)"
    info "State directory: $STATE_DIR"
    info "Failure log: $FAILED_LOG"
    info "System upgrade: $( (( DO_UPGRADE )) && echo yes || echo no )"
    printf '\n  apt packages (%d):\n    %s\n' "${#APT_PACKAGES[@]}" "${APT_PACKAGES[*]:-}"
    printf '\n  guide-only apt packages (%d):\n    %s\n' "${#GUIDE_INSTALL[@]}" "${GUIDE_INSTALL[*]:-}"
    printf '\n  flatpak apps (%d):\n    %s\n' "${#FLATPAK_APPS[@]}" "${FLATPAK_APPS[*]:-}"
    printf '\n  snap apps (%d):\n    %s\n' "${#SNAP_APPS[@]}" "${SNAP_APPS[*]:-}"
    printf '\n  pipx apps (%d):\n    %s\n' "${#PIPX_APPS[@]}" "${PIPX_APPS[*]:-}"
    printf '\n  pip packages (%d):\n    %s\n' "${#PIP_PACKAGES[@]}" "${PIP_PACKAGES[*]:-}"
    printf '\n  npm packages (%d):\n    %s\n' "${#NPM_PACKAGES[@]}" "${NPM_PACKAGES[*]:-}"
    return 0
}

main() {
    parse_args "$@"
    detect_os
    build_package_list

    if (( DRY_RUN )); then
        print_plan
        return 0
    fi

    start_run_log
    check_disk_space

    : > "$FAILED_LOG" 2>/dev/null || warn "Could not initialise $FAILED_LOG"

    log "Pop!_OS to Ubuntu migration on $DISTRO_NAME $DISTRO_VERSION"
    info "Resumable state: $STATE_DIR"
    info "Failure log: $FAILED_LOG"
    info "Full run log: $RUN_LOG"

    # --- preserved Android build environment base ---
    run_phase apt-repair "Repair and refresh apt" bootstrap_apt
    run_phase apt-upgrade "Upgrade installed packages" upgrade_system
    run_phase apt-base "Install Android build dependencies" install_apt_packages
    run_phase gh "Install/verify GitHub CLI" install_gh
    run_phase udev "Configure ADB udev rules" setup_udev
    if (( DO_MAKE )); then
        run_phase make "Build GNU make ${LATEST_MAKE_VERSION} if needed" install_make
    fi
    run_phase repo "Install the repo tool" install_repo

    # --- guide settings: Java 17, directories, ~/bin/repo, git, zram ---
    run_phase guide-apt "Install guide-specified AOSP packages" install_guide_packages
    run_phase java "Install OpenJDK 17 and configure JAVA_HOME" setup_java
    run_phase dirs "Create ~/bin and ~/android/lineage" setup_work_dirs
    run_phase repo-user "Install repo into ~/bin and update PATH" install_repo_user
    run_phase git-identity "Configure global git identity" configure_git_identity
    run_phase zram "Configure and enable zram swap" setup_zram

    # --- appended Pop!_OS inventory ---
    run_phase flatpak-manager "Ensure flatpak and flathub are available" ensure_flatpak
    run_phase flatpak-apps "Restore flatpak applications" install_flatpak_apps
    run_phase snap-apps "Restore snap applications" install_snaps
    run_phase pipx-manager "Ensure pipx and its PATH are configured" ensure_pipx
    run_phase pipx-apps "Restore pipx applications" install_pipx_apps
    run_phase pip "Restore pip (global/user) packages" install_pip_packages
    run_phase npm "Restore npm global packages" install_npm_packages

    print_summary
    return 0
}

main "$@"
