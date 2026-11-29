# Rivendell LXC

A one-line installer, in the style of the Proxmox community scripts, that builds a
**headless Rivendell server** in a **Debian 13 (Trixie)** container. It uses the
`rivendell-trixie` packages from `repo.edgeradio.org.au`.

It works out which host it's on and does the right thing:

| Host | What it uses |
|---|---|
| **Proxmox VE** | `pct` with the `debian-13-standard` template, unprivileged, `nesting=1` |
| **Incus** | `images:debian/13` |
| **Anything else** | Installs LXC from your distro (apt, dnf, pacman or zypper), then uses the `download` template |

## Quick start

Run on the **host** as root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/alastairtech/rivendell-lxc/main/install.sh)"
```

Or from a checkout:

```bash
git clone https://github.com/alastairtech/rivendell-lxc && cd rivendell-lxc
sudo ./install.sh
```

You can choose:

- **Default settings**: start from sensible defaults and go straight to the
  review screen. The defaults are a new Rivendell system with MariaDB and the
  audio store inside the container, DHCP, 2 CPU / 2 GiB RAM / 16 GiB disk.
- **Advanced**: step through every setting first, then review.

### The review screen

Before anything is created you get a **Ready to install** menu. It lists every
setting with its current value:

```
 ── Container ─────────────────────────────────
   Container ID       105
   Hostname           rivendell
 ── Resources ─────────────────────────────────
   CPU cores          2
   Memory             2048 MiB
 ...
 ── Rivendell ─────────────────────────────────
   Database           new on this server, open to the network
   DB password        DEFAULT (insecure, testing only)
 ...
 ──────────────────────────────────────────────
 >> Install with these settings
```

- **Editing:** select a line to change it. On/off options flip straight away.
  For settings with several questions (database, audio store), **Cancel**
  anywhere puts that setting back the way it was.
- **Installing:** checks everything first. If something's missing or clashes
  (e.g. the container ID is taken), you get a message and stay on the menu.
- **Quit** leaves without changing anything.

## What gets installed in the container

- Rivendell (`rivendell`, `-importers`, `-webget`, `-webapi`), with no desktop
  - The `rivendell` service runs caed, ripcd, rdcatchd, rdpadd, rdvairplayd and rdrepld.
  - Apache with CGI serves `rdxport.cgi` / `webget.cgi` under `/rd-bin/`.
- MariaDB for a new system, listening on the network so other stations can use
  it (optional).
- JACK with the **dummy** driver (optional). A container has no sound card, so
  this gives caed an audio device for rdvairplayd and RDCatch play-out/record.
  Say no for a pure database/import server.
- OpenSSH, and the [`rivendell-config`](https://github.com/alastairtech/rivendell-arm)
  admin TUI at `/usr/local/bin/rivendell-config`.
- The Rivendell packages are held with `apt-mark hold` (optional).
- The [Rivendell Admin](https://github.com/alastairtech/rivendell-admin) station
  agent (optional, off by default). With **Rivendell Admin** switched on, after
  the install finishes you're asked to paste the install command from Rivendell
  Admin (*System → Rivendell connection → Create install command*, or a station's
  *Install link*).
  - **Why at the end:** the command works once and expires after an hour, so
    create it at that point.
  - **What runs:** only the install link (`…/api/agent/install/<token>`) is taken
    from what you paste; nothing else in it runs. It's fetched and run as root
    in the container.
  - **Plain `http://` links:** you're warned first.
  - **If it fails:** you can paste a new command or skip.
  - **Skipping:** the final summary shows how to connect it later.

A summary is written to `/root/rivendell-credentials.txt` (mode 600), and the full log
is at `/var/log/rivendell-lxc-setup.log`.

### Package safety

- The repo's `InRelease` signature is checked with `gpgv`. The `Packages` index
  and every `.deb` are checked against its SHA-256 sums.
- A dry-run `apt-get install -s` runs before anything is installed. If a build
  doesn't match Trixie, the setup stops and lists the unmet dependencies instead
  of leaving a half-installed system.

## Joining an existing system

Pick **Join an existing system** and give the database host, name, user and password.
The database must be on port 3306, because `rd.conf` has no port setting.

- **Station registration**: if the container's hostname isn't already a station,
  it's added by copying an existing station's settings, as RDAdmin's *Add Host*
  does. Pick the station with `RD_EXEMPLAR`; it defaults to the first one
  alphabetically. Serial ports and switchers aren't copied, since they describe
  the other station's hardware.
- **Schema upgrades** only happen if you say so (`RD_DB_UPGRADE=yes`).
  - The package's own install script runs `rddbmgr --modify` against whatever
    `rd.conf` points to.
  - So the installer writes the real `rd.conf` only *after* the packages are
    installed. This means installing can't silently upgrade a shared database.
- **System password**: set `RD_SYSTEM_PASSWORD` (`rd.conf` → `[Identity] Password`)
  to the same value as your other stations.

## Audio storage

| Choice | How it works |
|---|---|
| `local` | `/var/snd` is on the container's own disk. |
| `hostdir` | A host directory is bind-mounted at `/var/snd`. |
| `nfs` / `smb` | The share is mounted **on the host** (added to `/etc/fstab` with `_netdev,nofail`, and ordered before containers autostart), then bind-mounted at `/var/snd`. SMB credentials go in `/etc/rivendell-lxc/<name>-smb.cred` (mode 600). |

The container stays **unprivileged**. Only the `rivendell` user and group are
mapped 1:1 to the host:

- **UID/GID**: 150/150 by default, the same IDs the Rivendell package uses.
- **Proxmox / LXC**: done with `lxc.idmap`.
- **Incus**: done with `raw.idmap`.
- **Host prerequisite**: `/etc/subuid` and `/etc/subgid` get `root:150:1` added.
  On Incus that means a one-off restart of the Incus daemon; running instances
  keep running.

As a result, files on the share are owned by the same UID as on your other stations.
If your other stations use a different UID, set `RD_UID`/`RD_GID` (run
`id rivendell` on one of them to check).

> Proxmox backups (vzdump) skip bind mounts, so back up the audio share separately.

## Unattended installs

Every question can be preseeded with an environment variable. Add `-y` to skip
all prompts:

```bash
CT_HOSTNAME=rd-server CT_IP=192.168.1.50/24 CT_GW=192.168.1.1 \
RD_DB_MODE=existing RD_DB_HOST=192.168.1.10 RD_DB_PASS=secret \
AUDIO_MODE=nfs NFS_SERVER=192.168.1.10 NFS_EXPORT=/volume1/snd \
SETUP_MODE=advanced ./install.sh -y
```

| Variable | Default | Notes |
|---|---|---|
| `SETUP_MODE` | `default` | `default` or `advanced`. Preseeded values apply in both modes. |
| `CT_ID` | next free | Proxmox only |
| `CT_HOSTNAME` | `rivendell` | Also the Rivendell station name |
| `CT_CORES` / `CT_RAM` / `CT_SWAP` / `CT_DISK` | `2` / `2048` / `512` / `16` | MiB, MiB, GiB. Swap is Proxmox only; disk is ignored on plain LXC. |
| `CT_STORAGE` / `CT_TEMPLATE_STORAGE` | first active | Proxmox only |
| `CT_BRIDGE` | `vmbr0` / first managed Incus bridge / first host bridge or `lxcbr0` | `lxcbr0` is NAT-only |
| `CT_IP` / `CT_GW` / `CT_DNS` | `dhcp` | CIDR for a static address |
| `CT_ROOT_PASSWORD` | none | |
| `CT_SSH_KEY_FILE` | none | Public key for root |
| `RD_VERSION` | latest for your architecture | e.g. `4.5.0-1` |
| `RD_DB_MODE` | `new` | `new` or `existing` |
| `RD_DB_HOST` / `RD_DB_NAME` / `RD_DB_USER` / `RD_DB_PASS` | – / `Rivendell` / `rduser` / `hackme` | Defaults are Rivendell's stock `rd.conf` values |
| `RD_DB_REMOTE` | `yes` | New DB: listen on all interfaces |
| `RD_GEN_AUDIO` | `yes` | New DB: generate test-tone carts |
| `RD_DB_UPGRADE` | `no` | Existing DB: run `rddbmgr --modify` |
| `RD_EXEMPLAR` | first station | Existing DB: station to copy settings from |
| `RD_SYSTEM_PASSWORD` | `letmein` | `rd.conf [Identity] Password` |
| `AUDIO_MODE` | `local` | `local`, `hostdir`, `nfs` or `smb` |
| `AUDIO_HOSTDIR` | `/srv/rivendell/snd` | For `hostdir`. Shares mount at `/mnt/rivendell/<name>-snd`. |
| `NFS_SERVER` / `NFS_EXPORT` / `NFS_OPTS` | – / – / `defaults` | |
| `SMB_SERVER` / `SMB_SHARE` / `SMB_USER` / `SMB_PASS` / `SMB_DOMAIN` / `SMB_VERS` | | |
| `RD_UID` / `RD_GID` | `150` / `150` | |
| `RD_JACK` / `RD_SSH` / `RD_HOLD` / `RD_CONFIG_TOOL` | `yes` | |
| `RD_ADMIN_AGENT` | `no` | Install the Rivendell Admin station agent at the end |
| `RD_ADMIN_AGENT_CMD` | – | The install command from Rivendell Admin, for unattended runs. Without it you're prompted, or with `-y` shown how to do it later. |
| `RD_TZ` | host's zone | |
| `RD_REPO_BASE` / `RD_REPO_SUITE` | `https://repo.edgeradio.org.au/rivendell-trixie/` / `stable` | |
| `RD_LXC_RAW_BASE` | this repo on GitHub | Where `container/rivendell-setup.sh` is fetched from when it isn't next to `install.sh` |

## Without a container

`container/rivendell-setup.sh` is the part that runs inside the container. It also
works on its own on any Debian 13 machine or VM:

```bash
sudo RD_DB_MODE=new bash container/rivendell-setup.sh
```

## Layout

```
install.sh                    host side: detection, questions, container, ID mapping, mounts
container/rivendell-setup.sh  container side: repos, verified packages, DB, rd.conf, services
```
