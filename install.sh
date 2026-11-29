#!/usr/bin/env bash
# Rivendell LXC installer
#
# Creates a Debian 13 (Trixie) container and sets up a headless Rivendell
# server in it. Works on Proxmox VE, Incus, or any Linux host (installs LXC).
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/alastairtech/rivendell-lxc/main/install.sh)"
#
# Options:
#   -y, --unattended     don't ask anything; take answers from RD_*/CT_* env vars
#   --platform NAME      force proxmox | incus | lxc
#   -h, --help           show help
#
# Every question's default can be preseeded with the variable named in it,
# e.g.  CT_HOSTNAME=rd-server RD_DB_MODE=existing RD_DB_HOST=10.0.0.5 ./install.sh

set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# The dialogs use a few UTF-8 characters (… → ─); make sure lengths and
# whiptail's drawing treat them as one character each.
case "$(locale charmap 2>/dev/null)" in
    UTF-8) ;;
    *) locale -a 2>/dev/null | grep -qix 'c.utf-\?8' && export LC_CTYPE=C.UTF-8 ;;
esac

SCRIPT_VERSION="1.0.0"
: "${RD_LXC_RAW_BASE:=https://raw.githubusercontent.com/alastairtech/rivendell-lxc/main}"
: "${RD_REPO_BASE:=https://repo.edgeradio.org.au/rivendell-trixie/}"
: "${RD_REPO_SUITE:=stable}"
BACKTITLE="Rivendell LXC Installer v${SCRIPT_VERSION}"
UNATTENDED=0
PLATFORM="${PLATFORM:-}"
CT_CREATED=0

# ── Output helpers ───────────────────────────────────────────────────────────
if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; D=$'\e[2m'; N=$'\e[0m'; else B= G= Y= R= C= D= N=; fi
step() { printf '\n%s==> %s%s\n' "$C$B" "$*" "$N"; }
ok()   { printf '%s  ✓ %s%s\n' "$G" "$*" "$N"; }
info() { printf '%s    %s%s\n' "$D" "$*" "$N"; }
warn() { printf '%s  ! %s%s\n' "$Y" "$*" "$N"; }
err()  { printf '%s  ✗ %s%s\n' "$R" "$*" "$N" >&2; }
die()  { err "$*"; exit 1; }

on_error() {
    local rc=$?
    err "Failed (exit $rc) at line ${BASH_LINENO[0]}: ${BASH_COMMAND}"
    if [ "$CT_CREATED" = 1 ]; then
        warn "The container was left in place so you can inspect it:"
        case "$PLATFORM" in
            proxmox) info "pct enter $CT_ID      # remove with: pct destroy $CT_ID --purge" ;;
            incus)   info "incus shell $CT_NAME  # remove with: incus delete -f $CT_NAME" ;;
            lxc)     info "lxc-attach -n $CT_NAME  # remove with: lxc-destroy -f -n $CT_NAME" ;;
        esac
    fi
    exit "$rc"
}
trap on_error ERR

usage() {
    cat <<'EOF_USAGE'
Rivendell LXC installer — headless Rivendell on a Debian 13 (Trixie) container.

Usage: install.sh [-y|--unattended] [--platform proxmox|incus|lxc]

  -y, --unattended   don't ask anything; answers come from CT_*/RD_*/AUDIO_* variables
  --platform NAME    skip auto-detection
  -h, --help         this help

See README.md for every variable.
EOF_USAGE
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -y|--unattended) UNATTENDED=1 ;;
        --platform) PLATFORM="${2:?}"; shift ;;
        --platform=*) PLATFORM="${1#*=}" ;;
        -h|--help) usage ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

[ "$(id -u)" -eq 0 ] || die "Run as root (e.g. sudo bash install.sh)."

# ── Terminal size ────────────────────────────────────────────────────────────
# `tput lines` inside $(...) talks to a pipe and always says 24x80, so ask the
# terminal itself. TERM_ROWS/TERM_COLS override (handy for testing).
term_size() {
    local r="" c=""
    { read -r r c < <(stty size 2>/dev/null </dev/tty || true); } 2>/dev/null || true
    is_int "${TERM_ROWS:-}" && r=$TERM_ROWS
    is_int "${TERM_COLS:-}" && c=$TERM_COLS
    is_int "$r" && [ "$r" -gt 0 ] || r=${LINES:-24}
    is_int "$c" && [ "$c" -gt 0 ] || c=${COLUMNS:-80}
    ROWS=$r COLS=$c
}
# fit_items WIDTH tag desc [tag desc...] -> sets FIT[] with descriptions cut to
# fit a --menu of that width (an over-long row makes whiptail drop the borders).
fit_items() {
    local w="$1" max i d; shift
    max=$(( w - 10 )); FIT=()   # measured: whiptail needs 10 columns of chrome, scrollbar included
    while [ $# -gt 0 ]; do
        d="$2"; [ "${#d}" -gt "$max" ] && d="${d:0:max-1}…"
        FIT+=("$1" "$d"); shift 2
    done
}
clamp_w() { term_size; local w="$1"; [ "$w" -gt $((COLS - 4)) ] && w=$((COLS - 4)); [ "$w" -lt 40 ] && w=40; echo "$w"; }

# ── Prompt helpers (whiptail; skipped in unattended mode) ────────────────────
# ask VAR "Title" "Question" default
ask() {
    local var="$1" title="$2" text="$3" def="${!1:-${4:-}}" val
    if [ "$UNATTENDED" = 1 ]; then printf -v "$var" '%s' "$def"; return; fi
    val=$(whiptail --backtitle "$BACKTITLE" --title "$title" --inputbox "$text" 12 72 "$def" 3>&1 1>&2 2>&3) || cancelled
    printf -v "$var" '%s' "$val"
}
# ask_req: like ask but re-prompts until non-empty
ask_req() {
    ask "$@"
    while [ -z "${!1}" ]; do
        [ "$UNATTENDED" = 1 ] && die "$1 is required in unattended mode."
        whiptail --backtitle "$BACKTITLE" --title "$2" --msgbox "This can't be empty." 8 40
        ask "$@"
    done
}
# ask_pass VAR "Title" "Question" [allow_empty] [force]
# A preseeded password is kept unless "force" is given (editing from the review menu).
ask_pass() {
    local var="$1" title="$2" text="$3" allow_empty="${4:-no}" force="${5:-}" a b
    if [ "$UNATTENDED" = 1 ]; then
        [ -n "${!var:-}" ] || [ "$allow_empty" = yes ] || die "$var is required in unattended mode."
        return
    fi
    if [ -n "${!var:-}" ] && [ "$force" != force ]; then return; fi
    if [ -n "${!var:-}" ]; then
        text="${text}\n\n(A password is already set. Leave blank to $([ "$allow_empty" = yes ] && echo 'use the default above' || echo 'keep it').)"
    fi
    while true; do
        a=$(whiptail --backtitle "$BACKTITLE" --title "$title" --passwordbox "$text" 13 72 3>&1 1>&2 2>&3) || cancelled
        if [ -z "$a" ]; then
            [ "$allow_empty" = yes ] && break
            [ -n "${!var:-}" ] && return   # blank keeps the existing password
            whiptail --backtitle "$BACKTITLE" --title "$title" --msgbox "Password can't be empty." 8 40; continue
        fi
        b=$(whiptail --backtitle "$BACKTITLE" --title "$title" --passwordbox "Confirm password:" 10 72 3>&1 1>&2 2>&3) || cancelled
        [ "$a" = "$b" ] && break
        whiptail --backtitle "$BACKTITLE" --title "$title" --msgbox "Passwords didn't match." 8 40
    done
    printf -v "$var" '%s' "$a"
}
# ask_menu VAR "Title" "Question" default tag desc [tag desc...]
ask_menu() {
    local var="$1" title="$2" text="$3" def="${!1:-${4:-}}"; shift 4
    if [ "$UNATTENDED" = 1 ]; then printf -v "$var" '%s' "$def"; return; fi
    local n=$(( $# / 2 )) i longest=${#text} w h
    local d
    for (( i = 2; i <= $#; i += 2 )); do d="${!i}"; [ "${#d}" -gt "$longest" ] && longest=${#d}; done
    term_size
    h=$(( n + 8 )); [ "$h" -gt $(( ROWS - 2 )) ] && h=$(( ROWS - 2 ))
    [ $(( h - 8 )) -lt "$n" ] && n=$(( h - 8 )); [ "$n" -lt 3 ] && n=3
    w=$(clamp_w $(( longest + 10 ))); [ "$w" -lt 60 ] && w=$(clamp_w 60)
    fit_items "$w" "$@"
    local val
    val=$(whiptail --backtitle "$BACKTITLE" --title "$title" --notags --default-item "$def" \
        --menu "$text" "$h" "$w" "$n" "${FIT[@]}" 3>&1 1>&2 2>&3) || cancelled
    printf -v "$var" '%s' "$val"
}
# ask_yn VAR "Title" "Question" default(yes|no)
ask_yn() {
    local var="$1" title="$2" text="$3" def="${!1:-${4:-yes}}"
    if [ "$UNATTENDED" = 1 ]; then printf -v "$var" '%s' "$def"; return; fi
    local flag=(); [ "$def" = no ] && flag=(--defaultno)
    if whiptail --backtitle "$BACKTITLE" --title "$title" "${flag[@]}" --yesno "$text" 12 72; then
        printf -v "$var" yes
    else
        printf -v "$var" no
    fi
}
cancelled() {
    # Inside a review-menu editor this only leaves the editor (see run_editor).
    if [ "${IN_EDITOR:-0}" = 1 ]; then exit 1; fi
    clear; echo "Cancelled — nothing was changed."; exit 0
}
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }

# ── Package manager (generic hosts) ─────────────────────────────────────────
pm_install() {
    if command -v apt-get >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null
    elif command -v dnf >/dev/null; then dnf install -y -q "$@" >/dev/null
    elif command -v pacman >/dev/null; then pacman -S --needed --noconfirm "$@" >/dev/null
    elif command -v zypper >/dev/null; then zypper -n -q install "$@" >/dev/null
    else die "No supported package manager (apt, dnf, pacman, zypper). Install $* manually."; fi
}
pkg_name() {   # pkg_name <apt> <dnf> <pacman> <zypper>
    if command -v apt-get >/dev/null; then echo "$1"
    elif command -v dnf >/dev/null; then echo "$2"
    elif command -v pacman >/dev/null; then echo "$3"
    else echo "$4"; fi
}
apt_updated=0
pm_refresh() {
    [ "$apt_updated" = 1 ] && return
    if command -v apt-get >/dev/null; then apt-get update -q >/dev/null
    elif command -v pacman >/dev/null; then pacman -Sy >/dev/null; fi
    apt_updated=1
}

# ── Platform detection ───────────────────────────────────────────────────────
detect_platform() {
    if [ -n "$PLATFORM" ]; then :
    elif command -v pct >/dev/null && command -v pveversion >/dev/null; then PLATFORM=proxmox
    elif command -v incus >/dev/null && incus info >/dev/null 2>&1; then PLATFORM=incus
    elif command -v lxc-create >/dev/null; then PLATFORM=lxc
    else PLATFORM=none; fi
    case "$PLATFORM" in proxmox|incus|lxc|none) ;; *) die "Unknown platform '$PLATFORM'." ;; esac
}

ensure_host_tools() {
    command -v whiptail >/dev/null || { pm_refresh; pm_install "$(pkg_name whiptail newt libnewt newt)"; }
    command -v curl >/dev/null || { pm_refresh; pm_install curl; }
}

install_lxc() {
    step "Installing LXC"
    pm_refresh
    if command -v apt-get >/dev/null; then pm_install lxc lxc-templates dnsmasq-base bridge-utils uidmap
    elif command -v dnf >/dev/null; then pm_install lxc lxc-templates dnsmasq
    elif command -v pacman >/dev/null; then pm_install lxc dnsmasq
    else pm_install lxc dnsmasq; fi
    command -v lxc-create >/dev/null || die "LXC installation failed."
    systemctl enable lxc.service >/dev/null 2>&1 || true
    ok "LXC $(lxc-create --version 2>/dev/null) installed"
}

host_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        armv7l|armhf) echo armhf ;;
        *) uname -m ;;
    esac
}

host_tz() {
    timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC
}

list_bridges() {
    local b
    for b in /sys/class/net/*/bridge; do [ -d "$b" ] && basename "$(dirname "$b")"; done
    true
}

# ── Repo pre-flight: is there a build for this architecture? ────────────────
repo_versions() {
    curl -fsSL "${RD_REPO_BASE%/}/dists/${RD_REPO_SUITE}/main/binary-any/Packages" 2>/dev/null \
      | awk -v A="$1" 'BEGIN{RS="";FS="\n"} {p=v=a=""; for(i=1;i<=NF;i++){
            if($i~/^Package: /)p=substr($i,10); if($i~/^Version: /)v=substr($i,10);
            if($i~/^Architecture: /)a=substr($i,15)} if(p=="rivendell" && a==A) print v}' \
      | sort -rV || true
}

# ── ID mapping helpers (rivendell uid/gid passed straight through) ──────────
# Shared audio needs the container's rivendell user to be the *same* uid on
# the host (and so on the NFS/SMB server) as on your other stations, while the
# rest of the container stays unprivileged.
subid_root_range() {   # prints "start count" of root's main range in /etc/sub{u,g}id
    awk -F: '$1=="root" && $3>=65536 {print $2, $3; exit}' "$1" 2>/dev/null || true
}
ensure_subid() {   # ensure_subid <file> <start> <count>
    local f="$1" s="$2" c="$3"
    touch "$f"
    if ! awk -F: -v s="$s" -v c="$c" '$1=="root" && $2<=s && s+c<=$2+$3 {f=1} END{exit !f}' "$f"; then
        echo "root:$s:$c" >> "$f"
        SUBID_CHANGED=1
    fi
}
lxc_idmap_lines() {   # lxc_idmap_lines <prefix> <base> <size>
    local p="$1" base="$2" size="$3" u="$RD_UID" g="$RD_GID"
    printf '%su 0 %s %s\n'  "$p" "$base" "$u"
    printf '%su %s %s 1\n'  "$p" "$u" "$u"
    printf '%su %s %s %s\n' "$p" $((u+1)) $((base+u+1)) $((size-u-1))
    printf '%sg 0 %s %s\n'  "$p" "$base" "$g"
    printf '%sg %s %s 1\n'  "$p" "$g" "$g"
    printf '%sg %s %s %s\n' "$p" $((g+1)) $((base+g+1)) $((size-g-1))
}

# ── Questions ────────────────────────────────────────────────────────────────
collect_answers() {
    local arch; arch=$(host_arch)

    # Rivendell version — checked before anything else so we fail early.
    mapfile -t VERSIONS < <(repo_versions "$arch")
    [ "${#VERSIONS[@]}" -gt 0 ] || die "No Rivendell build for ${arch} in ${RD_REPO_BASE} (suite ${RD_REPO_SUITE})."

    if [ "$UNATTENDED" = 0 ]; then
        whiptail --backtitle "$BACKTITLE" --title "Rivendell LXC Installer" --yesno \
"This creates a Debian 13 (Trixie) container and installs a headless
Rivendell server in it.

  Host platform:   ${PLATFORM_LABEL}
  Architecture:    ${arch}
  Latest build:    ${VERSIONS[0]}

Continue?" 15 66 || cancelled
    fi

    ask_menu SETUP_MODE "Setup" "Choose a setup mode:" default \
        default  "Default settings  (review and change anything before installing)" \
        advanced "Advanced          (step through every setting first)"

    # Defaults
    : "${CT_HOSTNAME:=rivendell}"; : "${CT_CORES:=2}"; : "${CT_RAM:=2048}"; : "${CT_SWAP:=512}"
    : "${CT_DISK:=16}"; : "${CT_IP:=dhcp}"; : "${CT_GW:=}"; : "${CT_DNS:=}"
    : "${RD_VERSION:=${VERSIONS[0]}}"; : "${RD_DB_MODE:=new}"; : "${RD_DB_NAME:=Rivendell}"
    : "${RD_DB_USER:=rduser}"; : "${RD_DB_HOST:=}"; : "${RD_DB_REMOTE:=yes}"; : "${RD_GEN_AUDIO:=yes}"
    : "${RD_DB_UPGRADE:=no}"; : "${RD_EXEMPLAR:=}"; : "${RD_SYSTEM_PASSWORD:=letmein}"
    : "${AUDIO_MODE:=local}"; : "${RD_UID:=150}"; : "${RD_GID:=150}"
    : "${RD_JACK:=yes}"; : "${RD_SSH:=yes}"; : "${RD_HOLD:=yes}"; : "${RD_CONFIG_TOOL:=yes}"
    : "${RD_ADMIN_AGENT:=no}"; : "${RD_ADMIN_AGENT_CMD:=}"
    : "${RD_TZ:=$(host_tz)}"; : "${CT_ROOT_PASSWORD:=}"; : "${CT_SSH_KEY_FILE:=}"
    : "${RD_DB_PASS:=hackme}"   # Rivendell's stock rd.conf credentials: rduser / hackme / Rivendell

    platform_defaults

    if [ "$UNATTENDED" = 1 ]; then
        local problem; problem=$(answer_problem)
        [ -z "$problem" ] || die "$problem"
    else
        if [ "$SETUP_MODE" = advanced ]; then questions_all; fi
        review_menu
    fi
    finalise_answers
    print_summary
    if default_db_creds; then
        echo
        default_db_warning | sed 's/^/  ! /' | sed "s/^/${Y}/; s/\$/${N}/"
        echo
    fi
}

platform_defaults() {
    case "$PLATFORM" in
        proxmox)
            : "${CT_ID:=$(pvesh get /cluster/nextid)}"
            : "${CT_STORAGE:=$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active"{print $1; exit}')}"
            : "${CT_TEMPLATE_STORAGE:=$(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active"{print $1; exit}')}"
            : "${CT_BRIDGE:=vmbr0}"
            ;;
        incus)
            : "${CT_BRIDGE:=$(incus network list -f csv 2>/dev/null | awk -F, '$2=="bridge" && $3=="YES"{print $1; exit}')}"
            : "${CT_BRIDGE:=incusbr0}"
            ;;
        lxc)
            : "${CT_BRIDGE:=$(list_bridges | grep -v '^lxcbr' | head -1 || true)}"
            : "${CT_BRIDGE:=lxcbr0}"
            ;;
    esac
    CT_NAME="$CT_HOSTNAME"
}

# ── Per-setting editors (used by the advanced walkthrough and the review menu)
ask_int() {   # ask_int VAR "Title" "Question" [min]
    local min="${4:-1}"
    ask_req "$1" "$2" "$3"
    while ! is_int "${!1}" || [ "${!1}" -lt "$min" ]; do
        whiptail --backtitle "$BACKTITLE" --title "$2" --msgbox "Enter a whole number (at least $min)." 8 50
        ask_req "$1" "$2" "$3"
    done
}

edit_ctid() {
    ask_int CT_ID "Container" "Container ID:" 100
    while pct status "$CT_ID" >/dev/null 2>&1; do
        whiptail --backtitle "$BACKTITLE" --title "Container" --msgbox "Container $CT_ID already exists." 8 50
        ask_int CT_ID "Container" "Container ID:" 100
    done
}
pve_store_menu() {   # pve_store_menu VAR content "Question"
    local stores=() st
    while read -r st; do stores+=("$st" "$st"); done < <(pvesm status -content "$2" 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')
    if [ "${#stores[@]}" -gt 0 ]; then ask_menu "$1" "Storage" "$3" "${!1}" "${stores[@]}"
    else ask_req "$1" "Storage" "$3"; fi
}
edit_storage()  { pve_store_menu CT_STORAGE rootdir "Storage for the container's disk:"; }
edit_tstorage() { pve_store_menu CT_TEMPLATE_STORAGE vztmpl "Storage for the Debian template:"; }
edit_hostname() {
    ask_req CT_HOSTNAME "Container" "Hostname (also the Rivendell station name):"
    while ! [[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; do
        whiptail --backtitle "$BACKTITLE" --title "Container" --msgbox "Use letters, digits and hyphens only (no leading/trailing hyphen)." 8 70
        ask_req CT_HOSTNAME "Container" "Hostname (also the Rivendell station name):"
    done
    CT_NAME="$CT_HOSTNAME"
}
edit_cores() { ask_int CT_CORES "Resources" "CPU cores:"; }
edit_ram()   { ask_int CT_RAM "Resources" "Memory (MiB):" 512; }
edit_swap()  { ask_int CT_SWAP "Resources" "Swap (MiB):" 0; }
edit_disk()  { ask_int CT_DISK "Resources" "Disk size (GiB) — audio on a share doesn't count:" 4; }
edit_bridge() {
    local br=() b
    case "$PLATFORM" in
        incus) while read -r b; do br+=("$b" "$b"); done < <(incus network list -f csv 2>/dev/null | awk -F, '$2=="bridge"{print $1}') ;;
        *)     while read -r b; do br+=("$b" "$b"); done < <(list_bridges) ;;
    esac
    if [ "$PLATFORM" = lxc ] && ! printf '%s\n' "${br[@]}" | grep -qx lxcbr0; then
        br+=(lxcbr0 "lxcbr0 (NAT — created by lxc-net)")
    fi
    if [ "${#br[@]}" -gt 0 ]; then ask_menu CT_BRIDGE "Network" "Network bridge:" "$CT_BRIDGE" "${br[@]}"
    else ask_req CT_BRIDGE "Network" "Network bridge:"; fi
}
edit_ip() {
    local q="IPv4 address: 'dhcp' or CIDR (e.g. 192.168.1.50/24).\nOther stations need a stable address to reach this server."
    ask_req CT_IP "Network" "$q"
    while [ "$CT_IP" != dhcp ] && ! [[ "$CT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; do
        whiptail --backtitle "$BACKTITLE" --title "Network" --msgbox "Enter 'dhcp' or an address like 192.168.1.50/24." 8 60
        ask_req CT_IP "Network" "$q"
    done
    if [ "$CT_IP" != dhcp ]; then
        ask_req CT_GW "Network" "Gateway:" "${CT_GW:-$(echo "$CT_IP" | sed -E 's#\.[0-9]+/[0-9]+$#.1#')}"
        ask CT_DNS "Network" "DNS server(s), space separated (blank = gateway):" "${CT_DNS:-$CT_GW}"
    fi
}
edit_rootpw() { ask_pass CT_ROOT_PASSWORD "Access" "Root password for the container (blank = none; use the console):" yes force; }
edit_sshkey() {
    ask CT_SSH_KEY_FILE "Access" "SSH public key file for root (blank = none):" \
        "${CT_SSH_KEY_FILE:-$(ls /root/.ssh/id_*.pub 2>/dev/null | head -1 || true)}"
    while [ -n "$CT_SSH_KEY_FILE" ] && [ ! -r "$CT_SSH_KEY_FILE" ]; do
        whiptail --backtitle "$BACKTITLE" --title "Access" --msgbox "Can't read '$CT_SSH_KEY_FILE'." 8 60
        ask CT_SSH_KEY_FILE "Access" "SSH public key file for root (blank = none):"
    done
}
edit_tz() { ask RD_TZ "Time zone" "Time zone (e.g. Australia/Melbourne):"; }
edit_version() {
    local vs=() v
    for v in "${VERSIONS[@]}"; do vs+=("$v" "Rivendell $v"); done
    ask_menu RD_VERSION "Rivendell" "Version to install:" "$RD_VERSION" "${vs[@]}"
}
edit_db() {
    ask_menu RD_DB_MODE "Rivendell" "Is this a new Rivendell system, or joining an existing one?" "$RD_DB_MODE" \
        new      "New system — create a database in this container" \
        existing "Join an existing system — use its database server"
    if [ "$RD_DB_MODE" = new ]; then
        ask_req RD_DB_NAME "Database" "Database name:"
        ask_req RD_DB_USER "Database" "Database user:"
        ask_pass RD_DB_PASS "Database" "Password for ${RD_DB_USER} (blank = Rivendell's default, 'hackme'):" yes force
        [ -n "$RD_DB_PASS" ] || RD_DB_PASS=hackme
        ask_yn RD_DB_REMOTE "Database" "Let other stations connect to this database over the network?\n\n(MariaDB listens on all interfaces; '${RD_DB_USER}'@'%' is created.)"
        ask_yn RD_GEN_AUDIO "Database" "Generate test-tone carts in the new library?"
    else
        ask_req RD_DB_HOST "Database" "Database server (hostname or IP; port 3306):"
        ask_req RD_DB_NAME "Database" "Database name:"
        ask_req RD_DB_USER "Database" "Database user:"
        ask_pass RD_DB_PASS "Database" "Password for ${RD_DB_USER}@${RD_DB_HOST} (blank = Rivendell's default, 'hackme'):" yes force
        [ -n "$RD_DB_PASS" ] || RD_DB_PASS=hackme
        ask RD_EXEMPLAR "Station" "If '${CT_HOSTNAME}' isn't in the database yet it'll be added as a new\nstation. Copy its settings from which existing station?\n\n(blank = the first station alphabetically)"
        ask_yn RD_DB_UPGRADE "Database" "Upgrade the database schema if it's older than Rivendell ${RD_VERSION} needs?\n\nOnly say yes if every station on this database is being moved to ${RD_VERSION}."
        ask_req RD_SYSTEM_PASSWORD "Station" "Rivendell system password (rd.conf [Identity] Password).\nMust match your other stations:"
    fi
}
edit_audio() {
    ask_menu AUDIO_MODE "Audio storage" "Where should the audio store (/var/snd) live?" "$AUDIO_MODE" \
        local   "Inside the container's disk" \
        hostdir "A directory on this host (bind-mounted)" \
        nfs     "An NFS share (mounted on this host, passed through)" \
        smb     "An SMB/CIFS share (mounted on this host, passed through)"
    case "$AUDIO_MODE" in
        hostdir)
            ask_req AUDIO_HOSTDIR "Audio storage" "Host directory to use as /var/snd:" "${AUDIO_HOSTDIR:-/srv/rivendell/snd}"
            ;;
        nfs)
            ask_req NFS_SERVER "NFS" "NFS server (hostname or IP):" "${NFS_SERVER:-}"
            local exports=() e
            if command -v showmount >/dev/null; then
                while read -r e; do [ -n "$e" ] && exports+=("$e" "$e"); done \
                    < <(timeout 10 showmount -e --no-headers "$NFS_SERVER" 2>/dev/null | awk '{print $1}' || true)
            fi
            if [ "${#exports[@]}" -gt 0 ]; then
                ask_menu NFS_EXPORT "NFS" "Exports on ${NFS_SERVER}:" "${NFS_EXPORT:-${exports[0]}}" "${exports[@]}"
            else
                ask_req NFS_EXPORT "NFS" "Export path on ${NFS_SERVER}:" "${NFS_EXPORT:-/srv/snd}"
            fi
            ask NFS_OPTS "NFS" "Mount options:" "${NFS_OPTS:-defaults}"
            ;;
        smb)
            ask_req SMB_SERVER "SMB" "SMB server (hostname or IP):" "${SMB_SERVER:-}"
            ask_req SMB_SHARE "SMB" "Share name:" "${SMB_SHARE:-snd}"
            ask_req SMB_USER "SMB" "Username:" "${SMB_USER:-}"
            ask_pass SMB_PASS "SMB" "Password for ${SMB_USER}:" no force
            ask SMB_DOMAIN "SMB" "Domain/workgroup (blank = none):" "${SMB_DOMAIN:-}"
            ask SMB_VERS "SMB" "SMB protocol version (blank = negotiate):" "${SMB_VERS:-}"
            ;;
    esac
    if [ "$AUDIO_MODE" != local ]; then
        ask_int RD_UID "Audio storage" "UID of the 'rivendell' user. Must match your other stations\nand the file owner on the share (run 'id rivendell' on another station):"
        ask_int RD_GID "Audio storage" "GID of the 'rivendell' group:"
    fi
}
edit_jack() {
    ask_yn RD_JACK "Audio engine" "Run JACK with the dummy driver?\n\nA container has no sound card. With JACK, caed has an audio device so\nrdvairplayd and RDCatch play-out/record can run (e.g. into a streaming\nencoder). Say no for a pure database/import server."
}
edit_sshd()    { ask_yn RD_SSH "Extras" "Install an SSH server in the container?"; }
edit_hold()    { ask_yn RD_HOLD "Extras" "Hold the Rivendell packages at ${RD_VERSION} (recommended for production)?"; }
edit_cfgtool() { ask_yn RD_CONFIG_TOOL "Extras" "Install the rivendell-config admin tool in the container?"; }
edit_admin_agent() {
    ask_yn RD_ADMIN_AGENT "Rivendell Admin" "Connect this server to Rivendell Admin (the web interface)?\n\nAt the end of the install you'll be asked to paste the install command\nfrom Rivendell Admin: System → Rivendell connection → Create install\ncommand. It works once and expires after an hour, so create it then."
}

# Advanced mode: walk through every setting once, then review.
questions_all() {
    if [ "$PLATFORM" = proxmox ]; then edit_ctid; edit_storage; edit_tstorage; fi
    edit_hostname; edit_cores; edit_ram
    if [ "$PLATFORM" = proxmox ]; then edit_swap; fi
    if [ "$PLATFORM" != lxc ]; then edit_disk; fi
    edit_bridge; edit_ip; edit_rootpw; edit_sshkey; edit_tz
    if [ "${#VERSIONS[@]}" -gt 1 ]; then edit_version; fi
    edit_db; edit_audio; edit_jack; edit_sshd; edit_hold; edit_cfgtool; edit_admin_agent
}

# ── Validation + derived values ─────────────────────────────────────────────
# Prints the first problem found (nothing if the answers are usable).
answer_problem() {
    local v
    for v in CT_CORES CT_RAM CT_DISK CT_SWAP RD_UID RD_GID; do
        is_int "${!v}" || { echo "$v must be a number (got '${!v}')."; return; }
    done
    [[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || { echo "Invalid hostname '$CT_HOSTNAME'."; return; }
    if [ "$CT_IP" != dhcp ]; then
        [[ "$CT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || { echo "IP must be 'dhcp' or CIDR like 192.168.1.50/24."; return; }
        [ -n "$CT_GW" ] || { echo "A static IP needs a gateway."; return; }
    fi
    if [ "$RD_UID" -ge 65535 ] || [ "$RD_GID" -ge 65535 ]; then echo "The rivendell UID/GID must be below 65535."; return; fi
    if [ "$RD_DB_MODE" = existing ]; then
        [ -n "$RD_DB_HOST" ] || { echo "Joining an existing system needs the database server."; return; }
        [ -n "$RD_DB_PASS" ] || { echo "Joining an existing system needs the database password."; return; }
    fi
    case "$PLATFORM" in
        proxmox)
            is_int "$CT_ID" || { echo "Container ID must be a number."; return; }
            if pct status "$CT_ID" >/dev/null 2>&1; then echo "Container $CT_ID already exists."; return; fi
            [ -n "$CT_STORAGE" ] || { echo "No Proxmox storage for container disks found."; return; }
            [ -n "$CT_TEMPLATE_STORAGE" ] || { echo "No Proxmox storage for templates found."; return; }
            ;;
        incus) if incus info "$CT_NAME" >/dev/null 2>&1; then echo "Incus instance '$CT_NAME' already exists."; return; fi ;;
        lxc)   if lxc-info -n "$CT_NAME" >/dev/null 2>&1; then echo "LXC container '$CT_NAME' already exists."; return; fi ;;
    esac
    if [ -n "$CT_SSH_KEY_FILE" ] && [ ! -r "$CT_SSH_KEY_FILE" ]; then echo "SSH key file '$CT_SSH_KEY_FILE' isn't readable."; return; fi
    case "$AUDIO_MODE" in
        local|hostdir|nfs|smb) ;;
        *) echo "Audio storage must be local, hostdir, nfs or smb."; return ;;
    esac
    case "$AUDIO_MODE" in
        hostdir) [ -n "${AUDIO_HOSTDIR:-}" ] || echo "Choose a host directory for the audio store." ;;
        nfs) [ -n "${NFS_SERVER:-}" ] && [ -n "${NFS_EXPORT:-}" ] || echo "NFS needs a server and export path." ;;
        smb) [ -n "${SMB_SERVER:-}" ] && [ -n "${SMB_SHARE:-}" ] && [ -n "${SMB_USER:-}" ] || echo "SMB needs a server, share and username." ;;
    esac
    true
}

audio_desc() {
    case "$AUDIO_MODE" in
        local)   echo "local, inside the container" ;;
        hostdir) echo "host dir ${AUDIO_HOSTDIR:-}" ;;
        nfs)     echo "NFS ${NFS_SERVER:-}:${NFS_EXPORT:-}" ;;
        smb)     echo "SMB //${SMB_SERVER:-}/${SMB_SHARE:-}" ;;
        *)       echo "$AUDIO_MODE" ;;
    esac
}
db_desc() {
    if [ "$RD_DB_MODE" = new ]; then
        echo "$([ "$RD_DB_PASS" = hackme ] && echo 'DEFAULT PASSWORD, ' || true)new ${RD_DB_USER}@localhost/${RD_DB_NAME}$([ "$RD_DB_REMOTE" = yes ] && echo ', networked' || true)"
    else
        echo "$([ "$RD_DB_PASS" = hackme ] && echo 'DEFAULT PASSWORD, ' || true)join ${RD_DB_USER}@${RD_DB_HOST:-?}/${RD_DB_NAME}$([ "$RD_DB_UPGRADE" = yes ] && echo ', upgrade schema' || true)"
    fi
}
onoff() { [ "$1" = yes ] && echo on || echo off; }

finalise_answers() {
    CT_NAME="$CT_HOSTNAME"
    AUDIO_DESC=$(audio_desc)
    HOST_SND="${AUDIO_HOSTDIR:-/mnt/rivendell/${CT_NAME}-snd}"
}

# ── Default-credential warning ──────────────────────────────────────────────
default_db_creds() { [ "$RD_DB_PASS" = hackme ]; }
default_db_warning() {
    local exposure=""
    if [ "$RD_DB_MODE" = new ] && [ "$RD_DB_REMOTE" = yes ]; then
        exposure="The new database will also accept network logins as '${RD_DB_USER}'@'%', so anyone who can reach this container can read and change it."
    elif [ "$RD_DB_MODE" = existing ]; then
        exposure="The database on ${RD_DB_HOST} appears to be using these defaults too."
    fi
    printf '%s' "This setup uses Rivendell's default database credentials
(${RD_DB_USER} / ${RD_DB_PASS}). They are publicly known and are meant for
TESTING ONLY. Treat this server as insecure.

${exposure}

For production, set your own database password (Database in the review menu, or RD_DB_PASS)."
}
confirm_default_db() {
    whiptail --backtitle "$BACKTITLE" --title "Insecure database credentials" --defaultno \
        --yes-button "Continue anyway" --no-button "Go back" \
        --yesno "$(default_db_warning)" 18 76
}

# ── Review menu ──────────────────────────────────────────────────────────────
# Runs an editor in a subshell so Cancel (or Esc) anywhere inside it throws the
# half-made edit away; on success the new values are copied back.
run_editor() {
    local state; state=$(mktemp)
    if ( IN_EDITOR=1; "edit_$1"
         compgen -v | grep -E '^(CT_|RD_|AUDIO_|NFS_|SMB_)' | while read -r v; do declare -p "$v"; done \
           | sed 's/^declare /declare -g /' > "$state" ); then
        # shellcheck disable=SC1090
        . "$state"
    fi
    rm -f "$state"
}

# Rows are collected as (tag, label, value) or section headings, then laid out
# in two aligned columns once every label is known.
R_TAGS=(); R_LABELS=(); R_VALUES=(); R_LINE=()
rrow()    { R_TAGS+=("$1"); R_LABELS+=("$2"); R_VALUES+=("$3"); }
rsection(){ R_TAGS+=("#$1"); R_LABELS+=("$1"); R_VALUES+=(""); }
yesno_word() { [ "$1" = yes ] && echo on || echo off; }

review_rows() {
    R_TAGS=(); R_LABELS=(); R_VALUES=(); R_LINE=()
    rsection "Container"
    [ "$PLATFORM" = proxmox ] && rrow ctid "Container ID" "$CT_ID"
    rrow hostname "Hostname" "$CT_HOSTNAME"
    if [ "$PLATFORM" = proxmox ]; then
        rrow storage  "Disk storage"   "$CT_STORAGE"
        rrow tstorage "Template store" "$CT_TEMPLATE_STORAGE"
    fi
    rsection "Resources"
    rrow cores "CPU cores" "$CT_CORES"
    rrow ram   "Memory"    "${CT_RAM} MiB"
    [ "$PLATFORM" = proxmox ] && rrow swap "Swap" "${CT_SWAP} MiB"
    [ "$PLATFORM" != lxc ] && rrow disk "Disk" "${CT_DISK} GiB"
    rsection "Network & access"
    rrow bridge "Bridge" "$CT_BRIDGE"
    rrow ip     "IPv4"   "$([ "$CT_IP" = dhcp ] && echo DHCP || echo "$CT_IP via $CT_GW")"
    rrow sshd   "SSH server" "$(yesno_word "$RD_SSH")"
    rrow sshkey "SSH key" "${CT_SSH_KEY_FILE:-none}"
    rrow rootpw "Root password" "$([ -n "$CT_ROOT_PASSWORD" ] && echo set || echo 'none (console only)')"
    rrow tz     "Time zone" "$RD_TZ"
    rsection "Rivendell"
    rrow version "Version" "$RD_VERSION"
    if [ "$RD_DB_MODE" = new ]; then
        rrow db "Database" "new on this server$([ "$RD_DB_REMOTE" = yes ] && echo ', open to the network' || true)"
        rrow db "DB login" "${RD_DB_USER} @ ${RD_DB_NAME}"
    else
        rrow db "Database" "existing on ${RD_DB_HOST:-?}$([ "$RD_DB_UPGRADE" = yes ] && echo ', upgrade schema' || true)"
        rrow db "DB login" "${RD_DB_USER} @ ${RD_DB_NAME}"
    fi
    rrow db "DB password" "$([ "$RD_DB_PASS" = hackme ] && echo 'DEFAULT (insecure, testing only)' || echo set)"
    rrow audio "Audio store" "$(audio_desc)"
    [ "$AUDIO_MODE" != local ] && rrow audio "Audio owner" "rivendell ${RD_UID}:${RD_GID}"
    rrow jack "JACK (dummy)" "$(yesno_word "$RD_JACK")"
    rrow hold "Hold packages" "$(yesno_word "$RD_HOLD")"
    rsection "Extras"
    rrow cfgtool    "rivendell-config" "$(yesno_word "$RD_CONFIG_TOOL")"
    rrow adminagent "Rivendell Admin"  "$([ "$RD_ADMIN_AGENT" = yes ] && echo 'on (asks for the install command)' || echo off)"
    rsection ""
    rrow install "" ""
}

# layout_rows WIDTH -> items[] for whiptail: "  Label      value", headings flush left.
layout_rows() {
    local w="$1" i labw=0 maxv l v
    for (( i = 0; i < ${#R_TAGS[@]}; i++ )); do
        [[ "${R_TAGS[i]}" == \#* || "${R_TAGS[i]}" == install ]] && continue
        [ "${#R_LABELS[i]}" -gt "$labw" ] && labw=${#R_LABELS[i]}
    done
    maxv=$(( w - 10 - 2 - labw - 3 ))   # whiptail chrome, indent, label, gap
    items=()
    local rowmax=30
    for (( i = 0; i < ${#R_TAGS[@]}; i++ )); do
        case "${R_TAGS[i]}" in
            install|\#*) ;;
            *)
                v="${R_VALUES[i]}"; [ "${#v}" -gt "$maxv" ] && v="${v:0:maxv-1}…"
                printf -v l '  %-*s   %s' "$labw" "${R_LABELS[i]}" "$v"
                R_LINE[i]="$l"; [ "${#l}" -gt "$rowmax" ] && rowmax=${#l}
                ;;
        esac
    done
    # Headings are drawn as rules the width of the widest row ("── Name ─────").
    local rule="─" hd
    [ "${#rule}" = 1 ] || rule="-"   # not a UTF-8 locale: plain dashes
    for (( i = 0; i < ${#R_TAGS[@]}; i++ )); do
        case "${R_TAGS[i]}" in
            install) items+=(install ">> Install with these settings") ;;
            \#*)
                if [ -n "${R_LABELS[i]}" ]; then hd="${rule}${rule} ${R_LABELS[i]} "; else hd=""; fi
                while [ "${#hd}" -lt "$rowmax" ]; do hd+="$rule"; done
                items+=("${R_TAGS[i]}" "$hd")
                ;;
            *) items+=("${R_TAGS[i]}" "${R_LINE[i]}") ;;
        esac
    done
}

review_menu() {
    local choice="install" problem h list items text n longest i w
    while true; do
        review_rows
        # Width: enough for the widest row, within the terminal.
        layout_rows 999
        text="Select a setting to change it, then Install at the bottom:"
        longest=${#text}
        for (( i = 1; i < ${#items[@]}; i += 2 )); do [ "${#items[i]}" -gt "$longest" ] && longest=${#items[i]}; done
        w=$(clamp_w $(( longest + 10 ))); [ "$w" -lt 64 ] && w=$(clamp_w 64)
        layout_rows "$w"
        n=$(( ${#items[@]} / 2 ))
        term_size
        list=$n; h=$(( list + 8 ))
        if [ "$h" -gt $(( ROWS - 2 )) ]; then h=$(( ROWS - 2 )); list=$(( h - 8 )); fi
        [ "$list" -lt 4 ] && { list=4; h=12; }
        choice=$(whiptail --backtitle "$BACKTITLE — Rivendell ${RD_VERSION} on ${PLATFORM_LABEL}" --title "Ready to install" --notags \
            --ok-button "Select" --cancel-button "Quit" --default-item "$choice" \
            --menu "$text" "$h" "$w" "$list" "${items[@]}" 3>&1 1>&2 2>&3) || cancelled

        case "$choice" in
            \#*) ;;   # a section heading: nothing to edit
            install)
                problem=$(answer_problem)
                if [ -n "$problem" ]; then
                    whiptail --backtitle "$BACKTITLE" --title "Can't install yet" --msgbox "$problem" 10 70
                elif default_db_creds && ! confirm_default_db; then
                    choice=db
                else
                    return 0
                fi
                ;;
            jack)    RD_JACK=$([ "$RD_JACK" = yes ] && echo no || echo yes) ;;
            sshd)    RD_SSH=$([ "$RD_SSH" = yes ] && echo no || echo yes) ;;
            hold)    RD_HOLD=$([ "$RD_HOLD" = yes ] && echo no || echo yes) ;;
            cfgtool) RD_CONFIG_TOOL=$([ "$RD_CONFIG_TOOL" = yes ] && echo no || echo yes) ;;
            adminagent) RD_ADMIN_AGENT=$([ "$RD_ADMIN_AGENT" = yes ] && echo no || echo yes) ;;
            *)       run_editor "$choice" ;;
        esac
    done
}

print_summary() {
    printf '%s\n' \
        "Platform:   ${PLATFORM_LABEL}" \
        "Container:  ${CT_HOSTNAME}$([ "$PLATFORM" = proxmox ] && echo " (ID ${CT_ID}, ${CT_STORAGE})" || true), ${CT_CORES} CPU, ${CT_RAM} MiB$([ "$PLATFORM" != lxc ] && echo ", ${CT_DISK} GiB" || true)" \
        "Network:    ${CT_BRIDGE}, ${CT_IP}$([ "$CT_IP" != dhcp ] && echo " via ${CT_GW}" || true)" \
        "Rivendell:  ${RD_VERSION}$([ "$RD_HOLD" = yes ] && echo ' (held)' || true)" \
        "Database:   $(db_desc)" \
        "Audio:      ${AUDIO_DESC}$([ "$AUDIO_MODE" != local ] && echo " → /var/snd, rivendell ${RD_UID}:${RD_GID}" || true)" \
        "JACK:       $(onoff "$RD_JACK")    SSH: $(onoff "$RD_SSH")    Admin TUI: $(onoff "$RD_CONFIG_TOOL")" \
        "Rivendell Admin agent: $(onoff "$RD_ADMIN_AGENT")"
}

# ── Host-side audio storage ──────────────────────────────────────────────────
fstab_add() {   # fstab_add <mountpoint> <line>
    local mp="$1" line="$2"
    if awk -v m="$mp" '$2==m && $1!~/^#/{f=1} END{exit !f}' /etc/fstab; then
        warn "/etc/fstab already has an entry for $mp — leaving it as is."
    else
        printf '# rivendell-lxc: audio store for %s\n%s\n' "$CT_NAME" "$line" >> /etc/fstab
        systemctl daemon-reload 2>/dev/null || true
    fi
}

boot_order_opt() {   # make the share mount before containers autostart
    local u
    case "$PLATFORM" in proxmox) u=pve-guests.service ;; incus) u=incus-startup.service ;; lxc) u=lxc.service ;; esac
    systemctl cat "$u" >/dev/null 2>&1 && echo ",x-systemd.before=$u" || true
}

setup_host_audio() {
    [ "$AUDIO_MODE" = local ] && return
    step "Audio storage on the host ($AUDIO_DESC)"
    mkdir -p "$HOST_SND"
    case "$AUDIO_MODE" in
        hostdir)
            chown "$RD_UID:$RD_GID" "$HOST_SND"; chmod 2775 "$HOST_SND"
            ;;
        nfs)
            command -v mount.nfs >/dev/null || { pm_refresh; pm_install "$(pkg_name nfs-common nfs-utils nfs-utils nfs-client)"; }
            fstab_add "$HOST_SND" "${NFS_SERVER}:${NFS_EXPORT} ${HOST_SND} nfs ${NFS_OPTS},_netdev,nofail$(boot_order_opt) 0 0"
            ;;
        smb)
            command -v mount.cifs >/dev/null || { pm_refresh; pm_install cifs-utils; }
            local cred="/etc/rivendell-lxc/${CT_NAME}-smb.cred"
            install -d -m 700 /etc/rivendell-lxc
            ( umask 077; { echo "username=$SMB_USER"; echo "password=$SMB_PASS"; [ -n "$SMB_DOMAIN" ] && echo "domain=$SMB_DOMAIN"; } > "$cred" )
            local opts="credentials=${cred},uid=${RD_UID},gid=${RD_GID},file_mode=0664,dir_mode=2775,iocharset=utf8"
            [ -n "$SMB_VERS" ] && opts+=",vers=${SMB_VERS}"
            fstab_add "$HOST_SND" "//${SMB_SERVER}/${SMB_SHARE} ${HOST_SND} cifs ${opts},_netdev,nofail$(boot_order_opt) 0 0"
            ;;
    esac
    if [ "$AUDIO_MODE" = nfs ] || [ "$AUDIO_MODE" = smb ]; then
        mountpoint -q "$HOST_SND" || mount "$HOST_SND" || die "Couldn't mount the share at $HOST_SND — check the server, path and credentials (entry is in /etc/fstab)."
        mountpoint -q "$HOST_SND" || die "$HOST_SND isn't mounted."
        ok "Mounted at $HOST_SND (in /etc/fstab)"
    fi
    local owner; owner=$(stat -c %u "$HOST_SND")
    if [ "$owner" != "$RD_UID" ] && [ "$owner" != 0 ]; then
        warn "$HOST_SND is owned by uid $owner, but rivendell will be uid $RD_UID."
    fi
    if setpriv --reuid "$RD_UID" --regid "$RD_GID" --clear-groups \
            sh -c "touch '$HOST_SND/.rd-write-test' && rm -f '$HOST_SND/.rd-write-test'" 2>/dev/null; then
        ok "uid $RD_UID can write to the audio store"
    else
        warn "uid $RD_UID can't write to $HOST_SND yet — fix ownership/export options on the server."
    fi
}

# ── Container creation: Proxmox ─────────────────────────────────────────────
pve_create() {
    step "Debian 13 template"
    local tmpl
    tmpl=$(pveam list "$CT_TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | grep -E 'debian-13-standard_.*\.tar\.(zst|xz|gz)$' | sort -V | tail -1 || true)
    if [ -z "$tmpl" ]; then
        pveam update >/dev/null
        local name
        name=$(pveam available --section system | awk '{print $2}' | grep '^debian-13-standard_' | sort -V | tail -1 || true)
        [ -n "$name" ] || die "No debian-13-standard template available from pveam."
        info "Downloading $name..."
        pveam download "$CT_TEMPLATE_STORAGE" "$name" >/dev/null
        tmpl="${CT_TEMPLATE_STORAGE}:vztmpl/${name}"
    fi
    ok "$tmpl"

    step "Creating container $CT_ID"
    local net="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    [ "$CT_IP" != dhcp ] && net+=",gw=${CT_GW}"
    local args=(--hostname "$CT_HOSTNAME" --cores "$CT_CORES" --memory "$CT_RAM" --swap "$CT_SWAP"
        --rootfs "${CT_STORAGE}:${CT_DISK}" --net0 "$net" --unprivileged 1 --features nesting=1
        --onboot 1 --ostype debian --tags rivendell --timezone "${RD_TZ:-host}"
        --description "Rivendell ${RD_VERSION} headless server (rivendell-lxc)")
    [ -n "$CT_DNS" ] && args+=(--nameserver "$CT_DNS")
    [ -n "$CT_SSH_KEY_FILE" ] && args+=(--ssh-public-keys "$CT_SSH_KEY_FILE")
    pct create "$CT_ID" "$tmpl" "${args[@]}" >/dev/null
    CT_CREATED=1
    ok "Container $CT_ID created"

    if [ "$AUDIO_MODE" != local ]; then
        SUBID_CHANGED=0
        local base size; read -r base size < <(subid_root_range /etc/subuid) || true
        : "${base:=100000}" "${size:=65536}"
        ensure_subid /etc/subuid "$base" "$size"; ensure_subid /etc/subgid "$base" "$size"
        ensure_subid /etc/subuid "$RD_UID" 1;     ensure_subid /etc/subgid "$RD_GID" 1
        lxc_idmap_lines "lxc.idmap: " "$base" "$size" >> "/etc/pve/lxc/${CT_ID}.conf"
        pct set "$CT_ID" -mp0 "${HOST_SND},mp=/var/snd" >/dev/null
        ok "Audio store bind-mounted; rivendell ${RD_UID}:${RD_GID} mapped 1:1"
    fi

    pct start "$CT_ID"
    ok "Started"
}

# ── Container creation: Incus ────────────────────────────────────────────────
incus_create() {
    step "Creating Incus instance $CT_NAME"
    incus init images:debian/13 "$CT_NAME" \
        -c limits.cpu="$CT_CORES" -c limits.memory="${CT_RAM}MiB" -c boot.autostart=true \
        -d "root,size=${CT_DISK}GiB" >/dev/null
    CT_CREATED=1
    if incus network show "$CT_BRIDGE" 2>/dev/null | grep -q '^managed: true'; then
        incus config device add "$CT_NAME" eth0 nic network="$CT_BRIDGE" name=eth0 >/dev/null
    else
        incus config device add "$CT_NAME" eth0 nic nictype=bridged parent="$CT_BRIDGE" name=eth0 >/dev/null
    fi
    ok "Instance created on $CT_BRIDGE"

    if [ "$AUDIO_MODE" != local ]; then
        SUBID_CHANGED=0
        local base size; read -r base size < <(subid_root_range /etc/subuid) || true
        : "${base:=1000000}" "${size:=1000000000}"
        ensure_subid /etc/subuid "$base" "$size"; ensure_subid /etc/subgid "$base" "$size"
        ensure_subid /etc/subuid "$RD_UID" 1;     ensure_subid /etc/subgid "$RD_GID" 1
        if [ "$SUBID_CHANGED" = 1 ]; then
            info "Restarting Incus so it picks up /etc/subuid and /etc/subgid (running instances keep running)..."
            systemctl restart incus.service 2>/dev/null || systemctl restart incus 2>/dev/null \
                || warn "Couldn't restart Incus — restart it yourself if the instance won't start."
            sleep 3
        fi
        incus config set "$CT_NAME" raw.idmap "uid ${RD_UID} ${RD_UID}
gid ${RD_GID} ${RD_GID}"
        incus config device add "$CT_NAME" snd disk source="$HOST_SND" path=/var/snd >/dev/null
        ok "Audio store attached; rivendell ${RD_UID}:${RD_GID} mapped 1:1"
    fi
    incus start "$CT_NAME"
    ok "Started"
}

# ── Container creation: plain LXC ────────────────────────────────────────────
lxc_create() {
    if [ "$CT_BRIDGE" = lxcbr0 ]; then
        local f=/etc/default/lxc-net
        if [ -f "$f" ] && grep -q '^USE_LXC_BRIDGE=' "$f"; then sed -i 's/^USE_LXC_BRIDGE=.*/USE_LXC_BRIDGE="true"/' "$f"
        else echo 'USE_LXC_BRIDGE="true"' >> "$f"; fi
        systemctl enable --now lxc-net.service >/dev/null 2>&1 || systemctl restart lxc-net.service >/dev/null 2>&1 || true
        [ -d /sys/class/net/lxcbr0 ] || die "lxcbr0 didn't come up — check lxc-net.service, or use a host bridge."
        warn "lxcbr0 is NAT-only: other stations can't reach this container unless you add a host bridge or port forwards."
    fi
    [ -d "/sys/class/net/$CT_BRIDGE" ] || die "Bridge '$CT_BRIDGE' doesn't exist."

    step "Creating LXC container $CT_NAME"
    SUBID_CHANGED=0
    local base size; read -r base size < <(subid_root_range /etc/subuid) || true
    : "${base:=100000}" "${size:=65536}"
    ensure_subid /etc/subuid "$base" "$size"; ensure_subid /etc/subgid "$base" "$size"
    local conf; conf=$(mktemp)
    {
        echo "lxc.net.0.type = veth"
        echo "lxc.net.0.link = $CT_BRIDGE"
        echo "lxc.net.0.flags = up"
        echo "lxc.net.0.name = eth0"
        printf 'lxc.net.0.hwaddr = 00:16:3e:%02x:%02x:%02x\n' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256))
        if [ "$AUDIO_MODE" != local ]; then
            ensure_subid /etc/subuid "$RD_UID" 1; ensure_subid /etc/subgid "$RD_GID" 1
            lxc_idmap_lines "lxc.idmap = " "$base" "$size"
        else
            echo "lxc.idmap = u 0 $base $size"
            echo "lxc.idmap = g 0 $base $size"
        fi
    } > "$conf"
    lxc-create -n "$CT_NAME" -f "$conf" -t download -- -d debian -r trixie -a "$(host_arch)" >/dev/null
    rm -f "$conf"
    CT_CREATED=1
    local cfg; cfg="$(lxc-config lxc.lxcpath)/${CT_NAME}/config"
    {
        echo ""
        echo "# rivendell-lxc"
        echo "lxc.uts.name = $CT_HOSTNAME"
        echo "lxc.start.auto = 1"
        echo "lxc.cgroup2.memory.max = ${CT_RAM}M"
        if [ "$AUDIO_MODE" != local ]; then echo "lxc.mount.entry = ${HOST_SND} var/snd none bind,create=dir 0 0"; fi
    } >> "$cfg"
    ok "Container created ($cfg)"
    lxc-start -n "$CT_NAME"
    lxc-wait -n "$CT_NAME" -s RUNNING -t 30
    ok "Started"
}

# ── Running things inside the container ─────────────────────────────────────
ct_exec() {   # ct_exec cmd... (stdin passed through)
    case "$PLATFORM" in
        proxmox) lxc-attach -n "$CT_ID" --clear-env --set-var PATH=/usr/sbin:/usr/bin:/sbin:/bin -- "$@" ;;
        incus)   incus exec "$CT_NAME" -T -- "$@" ;;
        lxc)     lxc-attach -n "$CT_NAME" --clear-env --set-var PATH=/usr/sbin:/usr/bin:/sbin:/bin -- "$@" ;;
    esac
}
ct_write() {  # ct_write <path-in-container> < content
    ct_exec sh -c "umask 077; cat > '$1'"
}

configure_static_ip() {   # Proxmox handles this itself via net0
    [ "$CT_IP" = dhcp ] || [ "$PLATFORM" = proxmox ] || {
        step "Static IP $CT_IP"
        local dns_lines="" d
        for d in ${CT_DNS:-$CT_GW}; do dns_lines+="DNS=$d"$'\n'; done
        printf '[Match]\nName=eth0\n\n[Network]\nAddress=%s\nGateway=%s\n%s' "$CT_IP" "$CT_GW" "$dns_lines" \
            | ct_write /etc/systemd/network/eth0.network
        ct_exec sh -c 'chmod 644 /etc/systemd/network/eth0.network
            if [ -f /etc/network/interfaces ] && grep -q "iface eth0" /etc/network/interfaces; then
                sed -i "/iface eth0/,/^$/d; /auto eth0/d; /allow-hotplug eth0/d" /etc/network/interfaces; fi
            if [ ! -L /etc/resolv.conf ]; then : > /etc/resolv.conf; for d in '"${CT_DNS:-$CT_GW}"'; do echo "nameserver $d" >> /etc/resolv.conf; done; fi
            systemctl enable systemd-networkd >/dev/null 2>&1; systemctl restart systemd-networkd'
        ok "Configured"
    }
}

wait_for_network() {
    step "Waiting for the container's network"
    local i
    for i in $(seq 1 60); do
        if ct_exec getent hosts deb.debian.org >/dev/null 2>&1; then ok "Online"; return; fi
        sleep 2
    done
    die "The container has no working network/DNS after 2 minutes (bridge ${CT_BRIDGE}, ${CT_IP})."
}

get_setup_script() {
    local here; here="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd || true)"
    if [ -n "$here" ] && [ -f "$here/container/rivendell-setup.sh" ]; then
        cat "$here/container/rivendell-setup.sh"
    else
        curl -fsSL "${RD_LXC_RAW_BASE}/container/rivendell-setup.sh"
    fi
}

run_setup() {
    step "Setting up Rivendell inside the container"
    local env_file; env_file=$(mktemp); chmod 600 "$env_file"
    local k
    for k in RD_REPO_BASE RD_REPO_SUITE RD_VERSION RD_DB_MODE RD_DB_NAME RD_DB_USER RD_DB_PASS \
             RD_DB_REMOTE RD_DB_UPGRADE RD_GEN_AUDIO RD_EXEMPLAR RD_SYSTEM_PASSWORD RD_UID RD_GID \
             RD_JACK RD_SSH RD_HOLD RD_CONFIG_TOOL RD_TZ; do
        printf 'export %s=%q\n' "$k" "${!k:-}" >> "$env_file"
    done
    printf 'export RD_DB_HOST=%q\n' "$([ "$RD_DB_MODE" = new ] && echo localhost || echo "$RD_DB_HOST")" >> "$env_file"
    printf 'export RD_AUDIO_DESC=%q\n' "$AUDIO_DESC" >> "$env_file"
    printf 'export RD_ROOT_PASSWORD=%q\n' "$CT_ROOT_PASSWORD" >> "$env_file"
    [ -n "$CT_SSH_KEY_FILE" ] && [ "$PLATFORM" != proxmox ] && \
        printf 'export RD_SSH_PUBKEY=%q\n' "$(head -1 "$CT_SSH_KEY_FILE")" >> "$env_file"

    get_setup_script | ct_write /root/rivendell-setup.sh
    ct_write /root/rivendell-setup.env < "$env_file"
    rm -f "$env_file"

    # Run from a file, not stdin, so apt/dpkg can't swallow the script.
    local rc=0 out; out=$(mktemp)
    ct_exec bash -c 'set -a; . /root/rivendell-setup.env; set +a; bash /root/rivendell-setup.sh; rc=$?; rm -f /root/rivendell-setup.env; exit $rc' \
        </dev/null 2>&1 | tee "$out" || rc=$?
    SETUP_RESULT=$(grep -a '^RIVENDELL_SETUP_OK' "$out" | tail -1 || true)
    rm -f "$out"
    [ "$rc" = 0 ] && [ -n "$SETUP_RESULT" ] || die "Setup inside the container failed (log: /var/log/rivendell-lxc-setup.log in the container)."
}

# ── Rivendell Admin station agent ────────────────────────────────────────────
# Rivendell Admin shows `curl -fsSL <url>/api/agent/install/<token> | sudo bash`.
# Only that install link is taken from what's pasted (nothing else in it is
# run), then fetched and run as root inside the container.
admin_agent_url() {
    grep -oE 'https?://[^[:space:]|;&<>"'"'"'`]+/api/agent/install/[A-Za-z0-9_-]{16,}' <<< "$1" | head -1 || true
}

admin_agent_enter_hint() {
    case "$PLATFORM" in
        proxmox) echo "pct exec $CT_ID -- bash -c 'curl -fsSL <install link> | bash'" ;;
        incus)   echo "incus exec $CT_NAME -- bash -c 'curl -fsSL <install link> | bash'" ;;
        lxc)     echo "lxc-attach -n $CT_NAME -- bash -c 'curl -fsSL <install link> | bash'" ;;
    esac
}

run_admin_agent_install() {   # run_admin_agent_install <url> ; output to terminal + $AGENT_OUT
    step "Installing the Rivendell Admin agent"
    AGENT_OUT=$(mktemp)
    local rc=0
    ct_exec bash -c 'set -o pipefail; curl -fsSL "$1" | bash' _ "$1" </dev/null 2>&1 | tee "$AGENT_OUT" || rc=$?
    return "$rc"
}

install_admin_agent() {
    ADMIN_AGENT_STATUS="not selected"
    [ "${RD_ADMIN_AGENT:-no}" = yes ] || return 0
    ADMIN_AGENT_STATUS="not installed"
    local cmd="${RD_ADMIN_AGENT_CMD:-}" url w prompt
    prompt="Rivendell is installed. To connect it to Rivendell Admin:

  1. In Rivendell Admin open System → Rivendell connection
  2. Create install command (or the station's Install link)
  3. Copy the command and paste it below

It looks like:  curl -fsSL https://…/api/agent/install/… | sudo bash
It works once and expires after an hour. Choose Skip to do it later."

    while true; do
        if [ -z "$cmd" ]; then
            if [ "$UNATTENDED" = 1 ]; then
                warn "Rivendell Admin agent not installed: set RD_ADMIN_AGENT_CMD, or run later:"
                info "$(admin_agent_enter_hint)"
                return 0
            fi
            w=$(clamp_w 110)
            cmd=$(whiptail --backtitle "$BACKTITLE" --title "Rivendell Admin agent" \
                --ok-button "Install" --cancel-button "Skip" \
                --inputbox "$prompt" 16 "$w" "" 3>&1 1>&2 2>&3) || { ADMIN_AGENT_STATUS="skipped"; return 0; }
        fi
        url=$(admin_agent_url "$cmd")
        if [ -z "$url" ]; then
            if [ "$UNATTENDED" = 1 ]; then
                warn "RD_ADMIN_AGENT_CMD doesn't contain a Rivendell Admin install link (…/api/agent/install/<token>)."
                return 0
            fi
            whiptail --backtitle "$BACKTITLE" --title "Rivendell Admin agent" --msgbox \
                "That doesn't contain a Rivendell Admin install link.\n\nIt should include  …/api/agent/install/<token>" 10 70
            cmd=""; continue
        fi
        if [[ "$url" == http://* ]] && [ "$UNATTENDED" = 1 ]; then
            warn "The Rivendell Admin link uses plain http:// — the agent and its key travel unencrypted."
        elif [[ "$url" == http://* ]]; then
            whiptail --backtitle "$BACKTITLE" --title "Unencrypted link" --defaultno \
                --yes-button "Install anyway" --no-button "Go back" --yesno \
"This link uses plain http://, so the agent and its key would travel
unencrypted. Set PUBLIC_URL in Rivendell Admin to its https:// address
and create a new command if you can." 11 74 || { cmd=""; continue; }
        fi

        if run_admin_agent_install "$url"; then
            rm -f "$AGENT_OUT"
            ADMIN_AGENT_STATUS="installed"
            ok "Rivendell Admin agent installed"
            return 0
        fi
        ADMIN_AGENT_STATUS="failed"
        if [ "$UNATTENDED" = 1 ]; then
            warn "The Rivendell Admin agent install failed (output above). Run it again later with a new link:"
            info "$(admin_agent_enter_hint)"
            rm -f "$AGENT_OUT"; return 0
        fi
        local tail_out; tail_out=$(tail -n 12 "$AGENT_OUT" | sed 's/\x1b\[[0-9;]*m//g'); rm -f "$AGENT_OUT"
        if whiptail --backtitle "$BACKTITLE" --title "Agent install failed" \
                --yes-button "Paste a new command" --no-button "Skip" --yesno \
"The agent install didn't finish:

${tail_out}

Install links work only once, so create a new one in Rivendell Admin." 24 "$(clamp_w 100)"; then
            cmd=""; continue
        fi
        ADMIN_AGENT_STATUS="failed"
        return 0
    done
}

final_summary() {
    local ip enter
    ip=$(sed -n 's/.*ip=\([^ ]*\).*/\1/p' <<< "$SETUP_RESULT")
    case "$PLATFORM" in
        proxmox) enter="pct enter $CT_ID" ;;
        incus)   enter="incus shell $CT_NAME" ;;
        lxc)     enter="lxc-attach -n $CT_NAME" ;;
    esac
    printf '\n%s%s Rivendell server is ready %s\n\n' "$G$B" "✓" "$N"
    printf '  Station     %s\n' "$CT_HOSTNAME"
    printf '  Address     %s\n' "$ip"
    printf '  Shell       %s\n' "$enter"
    printf '  Web API     http://%s/rd-bin/rdxport.cgi\n' "$ip"
    if [ "$RD_DB_MODE" = new ]; then
        printf '  Database    %s@%s/%s\n' "$RD_DB_USER" "$ip" "$RD_DB_NAME"
    else
        printf '  Database    %s@%s/%s\n' "$RD_DB_USER" "$RD_DB_HOST" "$RD_DB_NAME"
    fi
    printf '  Audio       %s\n' "$AUDIO_DESC"
    [ "$RD_CONFIG_TOOL" = yes ] && printf '  Admin TUI   %s -- rivendell-config\n' "$enter"
    if [ "$RD_ADMIN_AGENT" = yes ]; then
        printf '  RD Admin    agent %s\n' "$ADMIN_AGENT_STATUS"
        if [ "$ADMIN_AGENT_STATUS" != installed ]; then
            info "To connect it later, create an install command in Rivendell Admin and run:"
            info "  $(admin_agent_enter_hint)"
        fi
    fi
    echo
    [ "$AUDIO_MODE" = nfs ] || [ "$AUDIO_MODE" = smb ] && \
        info "The share is mounted on this host at $HOST_SND (see /etc/fstab) and passed into the container."
    [ "$PLATFORM" = proxmox ] && [ "$AUDIO_MODE" != local ] && \
        info "Proxmox backups (vzdump) skip bind mounts, so /var/snd isn't in the container backup."
    [ "$RD_DB_MODE" = new ] && info "Add workstations in RDAdmin on any station pointed at this database."
    true
}

# ── Main ─────────────────────────────────────────────────────────────────────
main() {
    detect_platform
    if [ "$PLATFORM" = none ]; then
        ensure_host_tools
        if [ "$UNATTENDED" = 0 ]; then
            whiptail --backtitle "$BACKTITLE" --title "No container runtime" --yesno \
"Neither Proxmox, Incus nor LXC was found on this host.

Install LXC (from your distribution's packages) and continue?" 11 66 || cancelled
        fi
        install_lxc
        PLATFORM=lxc
    fi
    ensure_host_tools
    case "$PLATFORM" in
        proxmox) PLATFORM_LABEL="Proxmox VE $(pveversion | sed -n 's#^pve-manager/\([^/ ]*\).*#\1#p')" ;;
        incus)   PLATFORM_LABEL="Incus $(incus version 2>/dev/null | awk -F': *' '/Server version/{print $2}')" ;;
        lxc)     PLATFORM_LABEL="LXC $(lxc-create --version 2>/dev/null)" ;;
    esac
    PLATFORM_LABEL="${PLATFORM_LABEL% }"

    collect_answers
    [ "$UNATTENDED" = 0 ] && clear
    printf '%s%s%s\n' "$B" "$BACKTITLE" "$N"

    setup_host_audio
    case "$PLATFORM" in
        proxmox) pve_create ;;
        incus)   incus_create ;;
        lxc)     lxc_create ;;
    esac
    configure_static_ip
    wait_for_network
    run_setup
    install_admin_agent
    final_summary
}

main "$@"
