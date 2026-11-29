#!/usr/bin/env bash
# rivendell-setup.sh — provision a headless Rivendell server on Debian 13 (Trixie).
#
# Normally run *inside* a fresh container by install.sh, which prepends the
# answers it collected as exported RD_* variables. It can also be run directly
# on any Debian Trixie machine or VM:
#
#   sudo RD_DB_MODE=new RD_DB_PASS=secret bash rivendell-setup.sh
#
# It is non-interactive: everything comes from the RD_* variables below.

set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
umask 022

# ── Settings (override via environment) ─────────────────────────────────────
: "${RD_REPO_BASE:=https://repo.edgeradio.org.au/rivendell-trixie/}"
: "${RD_REPO_SUITE:=stable}"
: "${RD_VERSION:=latest}"                 # e.g. 4.5.0-1, or "latest"
: "${RD_PACKAGES:=rivendell rivendell-importers rivendell-webget rivendell-webapi}"
: "${RD_DMO:=yes}"                        # add deb-multimedia (builds use its ImageMagick 7)
: "${RD_DMO_KEYRING_URL:=http://www.deb-multimedia.org/pool/main/d/deb-multimedia-keyring/deb-multimedia-keyring_2024.9.1_all.deb}"

: "${RD_DB_MODE:=new}"                    # new | existing
: "${RD_DB_HOST:=localhost}"              # defaults match rd.conf-sample
: "${RD_DB_NAME:=Rivendell}"
: "${RD_DB_USER:=rduser}"
: "${RD_DB_PASS:=hackme}"                 # Rivendell's stock rd.conf credentials
: "${RD_DB_REMOTE:=yes}"                  # new DB: listen on the network for other stations
: "${RD_DB_UPGRADE:=no}"                  # existing DB: run rddbmgr --modify
: "${RD_GEN_AUDIO:=yes}"                  # new DB: generate test-tone carts
: "${RD_EXEMPLAR:=}"                      # existing DB: station to copy settings from

: "${RD_SYSTEM_PASSWORD:=letmein}"        # rd.conf [Identity] Password (match other stations)
: "${RD_UID:=150}"
: "${RD_GID:=150}"
: "${RD_AUDIO_DESC:=local}"               # for the summary only

: "${RD_JACK:=yes}"                       # caed starts jackd with the dummy driver
: "${RD_SSH:=yes}"
: "${RD_HOLD:=yes}"                       # apt-mark hold rivendell*
: "${RD_CONFIG_TOOL:=yes}"                # install rivendell-config admin TUI
: "${RD_CONFIG_TOOL_URL:=https://raw.githubusercontent.com/alastairtech/rivendell-arm/refs/heads/main/rivendell-config.sh}"
: "${RD_TZ:=}"
: "${RD_ROOT_PASSWORD:=}"
: "${RD_SSH_PUBKEY:=}"

RD_CONF=/etc/rd.conf
RD_CRED_FILE=/root/rivendell-credentials.txt
LOG=/var/log/rivendell-lxc-setup.log
WORK=$(mktemp -d /tmp/rivendell-setup.XXXXXX)
MYCNF="$WORK/my.cnf"

exec > >(tee -a "$LOG") 2>&1
trap 'rc=$?; echo; err "Setup failed (exit $rc) at line $LINENO: $BASH_COMMAND"; err "Full log: $LOG"; exit $rc' ERR
trap 'rm -rf "$WORK"' EXIT

# ── Output helpers ───────────────────────────────────────────────────────────
if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'; else B= G= Y= R= C= N=; fi
step() { printf '\n%s==> %s%s\n' "$C$B" "$*" "$N"; }
ok()   { printf '%s  ✓ %s%s\n' "$G" "$*" "$N"; }
warn() { printf '%s  ! %s%s\n' "$Y" "$*" "$N"; }
err()  { printf '%s  ✗ %s%s\n' "$R" "$*" "$N" >&2; }
die()  { err "$*"; exit 1; }

sql_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/''/g"; }

# mysql client using a temp defaults file so the password never hits argv.
write_mycnf() {
    local host="$1" user="$2" pass="$3"
    ( umask 077; printf '[client]\nhost=%s\nuser=%s\npassword="%s"\n' \
        "$host" "$user" "$(printf '%s' "$pass" | sed 's/\\/\\\\/g; s/"/\\"/g')" > "$MYCNF" )
}
rdsql() { mysql --defaults-extra-file="$MYCNF" -N -B "$RD_DB_NAME" -e "$1"; }

# INI setter for rd.conf (writes through the /etc/rd.conf symlink).
rdconf_set() {
    local section="$1" key="$2" value="$3" file
    file=$(readlink -f "$RD_CONF")
    RDC_S="[$section]" RDC_K="$key" RDC_V="$value" awk '
        BEGIN { s = ENVIRON["RDC_S"]; k = ENVIRON["RDC_K"]; v = ENVIRON["RDC_V"] }
        /^\[/ { if (in_s && !found) { print k"="v; found=1 } in_s = ($0 == s); if (in_s) seen=1 }
        in_s && index($0, k"=") == 1 { $0 = k"="v; found=1 }
        { print }
        END { if (in_s && !found) print k"="v; if (!seen) { print ""; print s; print k"="v } }
    ' "$file" > "$file.tmp" && cat "$file.tmp" > "$file" && rm -f "$file.tmp"
}

[ "$(id -u)" -eq 0 ] || die "Run as root."
. /etc/os-release
[ "${VERSION_CODENAME:-}" = trixie ] || warn "This is ${PRETTY_NAME:-unknown}, not Debian 13 (Trixie) — continuing anyway."

ARCH=$(dpkg --print-architecture)
STATION=$(hostname -s)
[ "$RD_REPO_BASE" = "${RD_REPO_BASE%/}" ] && RD_REPO_BASE="$RD_REPO_BASE/"

echo "${B}Rivendell headless setup${N} — station '${STATION}', ${ARCH}, $(date -Is)"

# ── 1. Base system ───────────────────────────────────────────────────────────
step "Base system"
apt-get update -q
apt-get install -y -q --no-install-recommends \
    ca-certificates curl gnupg gpgv xz-utils apt-utils procps iproute2 \
    rsyslog mariadb-client less nano
if [ -n "$RD_TZ" ] && [ -e "/usr/share/zoneinfo/$RD_TZ" ]; then
    ln -sf "/usr/share/zoneinfo/$RD_TZ" /etc/localtime
    echo "$RD_TZ" > /etc/timezone
    ok "Timezone: $RD_TZ"
fi
grep -q '^LANG=' /etc/default/locale 2>/dev/null || echo 'LANG=C.UTF-8' >> /etc/default/locale

if [ -n "$RD_ROOT_PASSWORD" ]; then
    printf 'root:%s\n' "$RD_ROOT_PASSWORD" | chpasswd && ok "Root password set"
fi
if [ "$RD_SSH" = yes ]; then
    apt-get install -y -q openssh-server
    systemctl enable --now ssh >/dev/null 2>&1 || true
    ok "OpenSSH server installed"
fi
if [ -n "$RD_SSH_PUBKEY" ]; then
    install -d -m 700 /root/.ssh
    grep -qxF "$RD_SSH_PUBKEY" /root/.ssh/authorized_keys 2>/dev/null \
        || printf '%s\n' "$RD_SSH_PUBKEY" >> /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    ok "SSH key added for root"
fi

# Pre-create the Rivendell accounts with fixed IDs. The package's postinst uses
# 150/151 too; creating them first lets RD_UID/RD_GID match other stations (and
# the host-side ID mapping) when they differ from the default.
getent group rivendell >/dev/null || groupadd -r -g "$RD_GID" rivendell
id rivendell >/dev/null 2>&1 || useradd -r -o -u "$RD_UID" -g rivendell -s /bin/false \
    -c "Rivendell radio automation system" -d /var/snd rivendell
getent group pypad >/dev/null || groupadd -r -g 151 pypad 2>/dev/null || groupadd -r pypad
id pypad >/dev/null 2>&1 || useradd -r -o -u 151 -g pypad -s /bin/false \
    -c "Rivendell PyPAD scripts" -d /dev/null pypad
ok "rivendell user: uid $(id -u rivendell), gid $(getent group rivendell | cut -d: -f3)"

mkdir -p /var/snd
if mountpoint -q /var/snd; then
    ok "Audio store /var/snd is a mount ($RD_AUDIO_DESC)"
    chown rivendell:rivendell /var/snd 2>/dev/null || true
    if su -s /bin/sh rivendell -c 'touch /var/snd/.rd-write-test && rm -f /var/snd/.rd-write-test'; then
        ok "rivendell can write to /var/snd"
    else
        warn "rivendell (uid $RD_UID) cannot write to /var/snd — check share permissions/ID mapping."
    fi
else
    chown rivendell:rivendell /var/snd
    chmod 2775 /var/snd
    ok "Audio store /var/snd (local)"
fi

# ── 2. Database server ───────────────────────────────────────────────────────
if [ "$RD_DB_MODE" = existing ]; then
    step "Checking existing database ${RD_DB_USER}@${RD_DB_HOST}/${RD_DB_NAME}"
    write_mycnf "$RD_DB_HOST" "$RD_DB_USER" "$RD_DB_PASS"
    rdsql "SELECT 1" >/dev/null || die "Cannot connect to ${RD_DB_HOST}:3306 as ${RD_DB_USER} (database ${RD_DB_NAME})."
    existing_schema=$(rdsql "SELECT DB FROM VERSION" 2>/dev/null) || die "'${RD_DB_NAME}' doesn't look like a Rivendell database (no VERSION table)."
    ok "Connected — schema version ${existing_schema}"
else
    step "Installing MariaDB"
    apt-get install -y -q mariadb-server
    if [ "$RD_DB_REMOTE" = yes ]; then
        printf '[mysqld]\nbind-address = 0.0.0.0\n' > /etc/mysql/mariadb.conf.d/60-rivendell.cnf
    else
        rm -f /etc/mysql/mariadb.conf.d/60-rivendell.cnf
    fi
    systemctl enable mariadb >/dev/null 2>&1
    systemctl restart mariadb
    # The database and user are created after the packages are installed (step
    # 7): the postinst runs `rddbmgr --modify` with rd.conf's stock credentials,
    # which are the same defaults, and must not touch the new database early.
    ok "MariaDB running$([ "$RD_DB_REMOTE" = yes ] && echo ' (listening on all interfaces)' || true)"
fi

# ── 3. Repositories ──────────────────────────────────────────────────────────
step "Package repositories"
if [ "$RD_DMO" = yes ]; then
    if ! dpkg -s deb-multimedia-keyring >/dev/null 2>&1; then
        curl -fsSL "$RD_DMO_KEYRING_URL" -o "$WORK/dmo-keyring.deb"
        dpkg -i "$WORK/dmo-keyring.deb" >/dev/null
    fi
    grep -rqs 'deb-multimedia.org' /etc/apt/sources.list /etc/apt/sources.list.d/ \
        || echo "deb http://www.deb-multimedia.org ${VERSION_CODENAME:-trixie} main non-free" \
           > /etc/apt/sources.list.d/deb-multimedia.list
    ok "deb-multimedia"
fi

REPO_SLUG=$(basename "${RD_REPO_BASE%/}")
REPO_KEY=/usr/share/keyrings/openrepo-${REPO_SLUG}.gpg
curl -fsSL "${RD_REPO_BASE}public.gpg" | gpg --batch --yes --dearmor -o "$REPO_KEY"
# Same entry rivendell-config.sh writes, so that tool and `apt upgrade` keep working.
echo "deb [arch=any signed-by=${REPO_KEY}] ${RD_REPO_BASE} ${RD_REPO_SUITE} main" \
    > "/etc/apt/sources.list.d/openrepo-${REPO_SLUG}.list"
apt-get update -q
ok "Rivendell repository (${REPO_SLUG})"

# ── 4. Fetch + verify Rivendell packages ─────────────────────────────────────
# The repo publishes every architecture under binary-any/, which APT doesn't
# resolve reliably, so read the signed index directly: InRelease (signature
# checked with gpgv) → Packages (SHA256 checked) → each .deb (SHA256 checked).
step "Fetching Rivendell packages"
dist="${RD_REPO_BASE}dists/${RD_REPO_SUITE}"
curl -fsSL "$dist/InRelease" -o "$WORK/InRelease"
gpgv --keyring "$REPO_KEY" --output "$WORK/Release" "$WORK/InRelease" 2>/dev/null \
    || die "Repository signature check failed for $dist/InRelease"
curl -fsSL "$dist/main/binary-any/Packages" -o "$WORK/Packages"
want=$(awk '/^SHA256:/{f=1;next} /^[A-Za-z]/{f=0} f && $3=="main/binary-any/Packages"{print $1}' "$WORK/Release")
[ -n "$want" ] && [ "$(sha256sum "$WORK/Packages" | cut -d' ' -f1)" = "$want" ] \
    || die "Packages index checksum mismatch."
ok "Signed index verified"

# One line per stanza: package version arch filename sha256
awk 'BEGIN{RS="";FS="\n"} {p=v=a=f=s=""; for(i=1;i<=NF;i++){
        if($i~/^Package: /)p=substr($i,10); else if($i~/^Version: /)v=substr($i,10);
        else if($i~/^Architecture: /)a=substr($i,15); else if($i~/^Filename: /)f=substr($i,11);
        else if($i~/^SHA256: /)s=substr($i,9)} print p, v, a, f, s}' "$WORK/Packages" > "$WORK/index"

if [ "$RD_VERSION" = latest ]; then
    RD_VERSION=$(awk -v A="$ARCH" '$1=="rivendell" && $3==A {print $2}' "$WORK/index" | sort -V | tail -1)
    [ -n "$RD_VERSION" ] || die "No 'rivendell' package for ${ARCH} in ${RD_REPO_BASE}."
fi
debs=()
for pkg in $RD_PACKAGES; do
    line=$(awk -v P="$pkg" -v V="$RD_VERSION" -v A="$ARCH" '$1==P && $2==V && ($3==A || $3=="all")' "$WORK/index" | head -1)
    if [ -z "$line" ]; then
        [ "$pkg" = rivendell ] && die "rivendell ${RD_VERSION} is not published for ${ARCH}."
        warn "$pkg ${RD_VERSION} (${ARCH}) not in repo — skipping"; continue
    fi
    read -r _ _ _ fname sum <<< "$line"
    out="$WORK/$(basename "$fname")"
    curl -fsSL "${RD_REPO_BASE}${fname}" -o "$out"
    [ "$(sha256sum "$out" | cut -d' ' -f1)" = "$sum" ] || die "Checksum mismatch for $(basename "$fname")"
    debs+=("$out")
    ok "$(basename "$fname")"
done

# Dry run first: catches packages built against the wrong release before
# anything is half-installed.
if ! apt-get install -s -y "${debs[@]}" > "$WORK/simulate" 2>&1; then
    err "Rivendell ${RD_VERSION} (${ARCH}) can't be installed on ${PRETTY_NAME:-this system} — unmet dependencies:"
    grep -E 'Depends:|but it is not|but .* is to be installed|unmet' "$WORK/simulate" | sed 's/^/      /' >&2 || cat "$WORK/simulate" >&2
    die "The package build doesn't match this release. Rebuild it for Debian ${VERSION_ID:-13} (${VERSION_CODENAME:-trixie}) and re-run."
fi
ok "Dependency check passed"

# ── 5. Install ───────────────────────────────────────────────────────────────
step "Installing Rivendell ${RD_VERSION}"
# /etc/rd.conf is deliberately left at the package default during install: the
# postinst runs `rddbmgr --modify` against whatever rd.conf points to, and that
# must never silently upgrade a shared database.
extra=(apache2)
[ "$RD_JACK" = yes ] && extra+=(jackd2)
apt-get install -y -q "${debs[@]}" "${extra[@]}"
dpkg-query -W -f='${Status}\n' rivendell 2>/dev/null | grep -qx 'install ok installed' \
    || die "rivendell package did not install cleanly."
systemctl stop rivendell >/dev/null 2>&1 || true
ok "Packages installed"

# ── 6. rd.conf ───────────────────────────────────────────────────────────────
step "Configuring /etc/rd.conf"
if [ ! -e "$RD_CONF" ]; then
    mkdir -p /etc/rivendell.d
    cp /usr/share/rivendell/rd.conf-sample /etc/rivendell.d/rd-default.conf
    ln -sf /etc/rivendell.d/rd-default.conf "$RD_CONF"
fi
rdconf_set mySQL Hostname  "$RD_DB_HOST"
rdconf_set mySQL Loginname "$RD_DB_USER"
rdconf_set mySQL Password  "$RD_DB_PASS"
rdconf_set mySQL Database  "$RD_DB_NAME"
rdconf_set Identity Password "$RD_SYSTEM_PASSWORD"
rdconf_set Identity Label "${STATION} (headless)"
chmod 644 "$(readlink -f "$RD_CONF")"
ok "Database: ${RD_DB_USER}@${RD_DB_HOST}/${RD_DB_NAME}"

# ── 7. Database (part 2): schema + station ──────────────────────────────────
step "Rivendell database"
IP=$(ip -4 -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
: "${IP:=127.0.0.1}"
st=$(sql_esc "$STATION")

clone_station() {
    local new="$1" ex="$2" t key cols
    local tables="STATIONS RDAIRPLAY RDAIRPLAY_CHANNELS RDPANEL RDPANEL_CHANNELS RDLIBRARY RDLOGEDIT LOG_MODES LOG_MACHINES SERVICE_PERMS DECKS DECK_EVENTS"
    # Same tables RDAdmin copies from an exemplar host, minus serial ports and
    # switchers (TTYS/MATRICES), which describe the exemplar's own hardware.
    for t in $tables; do
        key=STATION_NAME; [ "$t" = STATIONS ] && key=NAME
        cols=$(rdsql "SET SESSION group_concat_max_len=1048576;
            SELECT GROUP_CONCAT(CONCAT('\`',COLUMN_NAME,'\`') ORDER BY ORDINAL_POSITION)
              FROM information_schema.COLUMNS
             WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='$t'
               AND COLUMN_NAME<>'$key' AND EXTRA NOT LIKE '%auto_increment%'
               AND EXISTS (SELECT 1 FROM information_schema.COLUMNS c2
                            WHERE c2.TABLE_SCHEMA=DATABASE() AND c2.TABLE_NAME='$t' AND c2.COLUMN_NAME='$key');")
        [ -n "$cols" ] && [ "$cols" != NULL ] || continue
        rdsql "INSERT INTO \`$t\` (\`$key\`,$cols) SELECT '$(sql_esc "$new")',$cols FROM \`$t\` WHERE \`$key\`='$(sql_esc "$ex")';"
    done
    rdsql "UPDATE STATIONS SET SHORT_NAME='$(sql_esc "$new")', DESCRIPTION='Headless server $(sql_esc "$new")',
           IPV4_ADDRESS='$IP' WHERE NAME='$(sql_esc "$new")';"
    # Blank audio card/port rows, as RDStation::create makes for every host.
    local c p vals_c="" vals_p=""
    for c in $(seq 0 23); do
        vals_c+="${vals_c:+,}('$(sql_esc "$new")',$c)"
        for p in $(seq 0 23); do vals_p+="${vals_p:+,}('$(sql_esc "$new")',$c,$p)"; done
    done
    rdsql "INSERT IGNORE INTO AUDIO_CARDS (STATION_NAME,CARD_NUMBER) VALUES $vals_c;"
    rdsql "INSERT IGNORE INTO AUDIO_INPUTS (STATION_NAME,CARD_NUMBER,PORT_NUMBER) VALUES $vals_p;"
    rdsql "INSERT IGNORE INTO AUDIO_OUTPUTS (STATION_NAME,CARD_NUMBER,PORT_NUMBER) VALUES $vals_p;"
}

if [ "$RD_DB_MODE" = new ]; then
    u=$(sql_esc "$RD_DB_USER"); p=$(sql_esc "$RD_DB_PASS")
    mysql -e "CREATE DATABASE IF NOT EXISTS \`${RD_DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
              CREATE USER IF NOT EXISTS '${u}'@'localhost' IDENTIFIED BY '${p}';
              CREATE USER IF NOT EXISTS '${u}'@'%' IDENTIFIED BY '${p}';
              ALTER USER '${u}'@'localhost' IDENTIFIED BY '${p}';
              ALTER USER '${u}'@'%' IDENTIFIED BY '${p}';
              GRANT ALL PRIVILEGES ON \`${RD_DB_NAME}\`.* TO '${u}'@'localhost';
              GRANT ALL PRIVILEGES ON \`${RD_DB_NAME}\`.* TO '${u}'@'%';
              FLUSH PRIVILEGES;"
    write_mycnf localhost "$RD_DB_USER" "$RD_DB_PASS"
    ok "Database '${RD_DB_NAME}' and user '${RD_DB_USER}' ready"
    tables=$(rdsql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE();")
    if [ "${tables:-0}" -eq 0 ]; then
        args=(--create --station-name="$STATION")
        [ "$RD_GEN_AUDIO" = yes ] && args+=(--generate-audio)
        rddbmgr "${args[@]}"
        ok "New Rivendell database created (station '$STATION')"
    else
        rddbmgr --modify
        ok "Database already initialised — schema brought up to date"
    fi
else
    if [ "$RD_DB_UPGRADE" = yes ]; then
        rddbmgr --modify
        ok "Schema upgraded: $(rddbmgr 2>/dev/null | head -1 || true)"
    else
        ok "Schema left unchanged at version ${existing_schema} (RD_DB_UPGRADE=no)"
    fi
    if [ -n "$(rdsql "SELECT NAME FROM STATIONS WHERE NAME='$st';")" ]; then
        rdsql "UPDATE STATIONS SET IPV4_ADDRESS='$IP' WHERE NAME='$st';"
        ok "Station '$STATION' already registered — IP updated to $IP"
    else
        ex="$RD_EXEMPLAR"
        [ -n "$ex" ] || ex=$(rdsql "SELECT NAME FROM STATIONS ORDER BY NAME LIMIT 1;")
        [ -n "$ex" ] || die "No stations in the database to copy from."
        [ -n "$(rdsql "SELECT NAME FROM STATIONS WHERE NAME='$(sql_esc "$ex")';")" ] || die "Exemplar station '$ex' not found."
        clone_station "$STATION" "$ex"
        ok "Station '$STATION' registered (settings copied from '$ex')"
    fi
fi
rdsql "UPDATE STATIONS SET IPV4_ADDRESS='$IP' WHERE NAME='$st';"

if [ "$RD_JACK" = yes ]; then
    rdsql "UPDATE STATIONS SET START_JACK='Y', JACK_SERVER_NAME='',
           JACK_COMMAND_LINE='/usr/bin/jackd --no-realtime -d dummy -r 48000 -p 1024' WHERE NAME='$st';"
    ok "caed will start JACK (dummy driver, 48 kHz)"
fi

# ── 8. Services ──────────────────────────────────────────────────────────────
step "Starting services"
a2enmod -q cgid >/dev/null 2>&1 || true
[ -e /etc/apache2/conf-available/rd-bin.conf ] && a2enconf -q rd-bin >/dev/null 2>&1 || true
systemctl enable apache2 rivendell >/dev/null 2>&1
systemctl restart apache2
systemctl restart rivendell
sleep 3
if systemctl is-active -q rivendell; then ok "rivendell.service is running"
else warn "rivendell.service is not running — see: journalctl -u rivendell"; fi

if [ "$RD_HOLD" = yes ]; then
    # Only packages that are actually installed: `dpkg-query -W 'rivendell*'`
    # also lists ones apt merely knows about (e.g. rivendell-pypad:arm64 from
    # the repo index), which apt-mark refuses to hold.
    mapfile -t held < <(dpkg-query -W -f='${Status}\t${Package}\n' 'rivendell*' 2>/dev/null \
        | awk -F'\t' '$1 == "install ok installed" {print $2}' | sort -u)
    if [ "${#held[@]}" -gt 0 ] && apt-mark hold "${held[@]}" >/dev/null; then
        ok "Held at ${RD_VERSION}: ${held[*]}"
    else
        warn "Couldn't hold the Rivendell packages — run: apt-mark hold rivendell"
    fi
fi
if [ "$RD_CONFIG_TOOL" = yes ]; then
    if curl -fsSL "$RD_CONFIG_TOOL_URL" -o /usr/local/bin/rivendell-config; then
        chmod 755 /usr/local/bin/rivendell-config
        ok "rivendell-config admin tool installed"
    else warn "Couldn't download rivendell-config — skipped"; fi
fi

# ── 9. Summary ───────────────────────────────────────────────────────────────
{
    echo "Rivendell headless server — $(date -Is)"
    echo "Station:   $STATION ($IP)"
    echo "Version:   $RD_VERSION ($ARCH)"
    echo "Database:  ${RD_DB_USER}@${RD_DB_HOST}/${RD_DB_NAME}"
    echo "Audio:     /var/snd ($RD_AUDIO_DESC)"
    echo "Web API:   http://$IP/rd-bin/rdxport.cgi"
} > "$RD_CRED_FILE"
chmod 600 "$RD_CRED_FILE"

printf '\n%s%sRivendell is installed.%s\n' "$G" "$B" "$N"
sed 's/^/  /' "$RD_CRED_FILE"
echo "  (saved to $RD_CRED_FILE)"
echo "RIVENDELL_SETUP_OK ip=$IP station=$STATION"
