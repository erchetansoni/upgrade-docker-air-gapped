# Air-Gapped Ubuntu Docker CE — Install, Update & Upgrade

Safely install Docker CE from scratch, migrate from Ubuntu's distro `docker.io` packages to upstream Docker CE, or perform in-place Docker CE version upgrades on an air-gapped Ubuntu server without losing containers, images, volumes, or `/etc/docker` configs.

---

## Directory Structure

```text
docker-upgrade/
├── README.md
├── install_or_upgrade_docker.sh   # Interactive validator, installer, migrator & upgrader
└── offline-packages/              # Place downloaded *.deb files here
```

---

## Step 1: Check Target Server OS Codename & Architecture

On the target air-gapped Ubuntu server, check the Ubuntu codename and CPU architecture:

```bash
lsb_release -cs                 # e.g. resolute (26.04), noble (24.04), jammy (22.04)
dpkg --print-architecture       # e.g. amd64 or arm64
```

---

## Step 2: Download Offline `.deb` Packages (Online Machine)

Browse Docker's official static Ubuntu APT pool for your server's `<codename>` and `<arch>`:

```text
https://download.docker.com/linux/ubuntu/dists/<codename>/pool/stable/<arch>/
```

For example, for **Ubuntu 26.04 (`resolute`, `amd64`)**:
```text
https://download.docker.com/linux/ubuntu/dists/resolute/pool/stable/amd64/
```

Download **one matching version** of each package below into `docker-upgrade/offline-packages/`:

### Required Core Packages (Download All 5)
1. `containerd.io_<ver>~ubuntu.<rel>~<codename>_<arch>.deb` *(includes `containerd` and `runc`)*
2. `docker-ce-cli_<ver>~ubuntu.<rel>~<codename>_<arch>.deb`
3. `docker-ce_<ver>~ubuntu.<rel>~<codename>_<arch>.deb`
4. `docker-buildx-plugin_<ver>~ubuntu.<rel>~<codename>_<arch>.deb`
5. `docker-compose-plugin_<ver>~ubuntu.<rel>~<codename>_<arch>.deb`

### Recommended Optional Package (Download Unless Rootless Is Unneeded)
6. `docker-ce-rootless-extras_<ver>~ubuntu.<rel>~<codename>_<arch>.deb`

> [!NOTE]
> **Keep only one version per package** inside `offline-packages/`. If you download a newer version later, remove or archive the older `.deb` files first.
>
> **Extra packages in Docker's pool (do NOT blindly install on production servers):**
> The `pool/stable/` directory may also contain `docker-model-plugin`, `docker-offload-plugin`, `docker-sbx`, `docker-secrets-engine`, and `docker-secrets-engine-plugins`. Unless you specifically require them, skip downloading them (note that `docker-secrets-engine-plugins` modifies `/etc/docker/daemon.json` to enable `nri-opts` and installs a `docker-secrets-engine` user service). If any of those files are present in `offline-packages/`, the script skips them by default and asks before including them.

### Host System Prerequisites (Already Included in Standard Ubuntu Server)
For reference on minimal/custom images, the core `.deb` packages depend on these standard OS packages (already present on standard Ubuntu Server installations):
`libc6`, `libseccomp2`, `iptables`, `nftables`, `libsystemd0`, `init-system-helpers`, and `dbus-user-session` (if installing `docker-ce-rootless-extras`). The script automatically verifies all `Depends` and `Pre-Depends` before making any system changes.

---

## Step 3: Copy to the Air-Gapped Server (`scp`)

From the repository root (`Zabbix-demo/`) on your workstation:

### PowerShell (Windows)
```powershell
scp -r .\docker-upgrade chetan@172.20.64.101:/home/chetan/temp/
```

### Bash (Linux / macOS / WSL)
```bash
scp -r ./docker-upgrade chetan@172.20.64.101:/home/chetan/temp/
```

*(Replace `chetan@172.20.64.101` and `/home/chetan/temp/` with your target SSH user, host, and staging directory. For strict USB-only air gaps, copy the `docker-upgrade/` folder onto the USB drive and transfer it to the server.)*

---

## Step 4: Validate & Run Interactively on the Server

Connect with `-t` (allocates a TTY for interactive prompts and `sudo` password entry):

### Optional: Dry-Run Validation First (Zero System Changes)
Validates `.deb` archive integrity, architecture/codename match, all `Depends`/`Pre-Depends`, file collisions, and displays the exact install/migration/upgrade plan:

```bash
ssh -t chetan@172.20.64.101 "chmod +x /home/chetan/temp/docker-upgrade/install_or_upgrade_docker.sh && /home/chetan/temp/docker-upgrade/install_or_upgrade_docker.sh --dry-run"
```

*(If you edited the script on Windows and hit `\r` line-ending errors, run `sed -i 's/\r$//' /home/chetan/temp/docker-upgrade/install_or_upgrade_docker.sh` first.)*

### Interactive Install / Migrate / Upgrade
```bash
ssh -t chetan@172.20.64.101 "chmod +x /home/chetan/temp/docker-upgrade/install_or_upgrade_docker.sh && /home/chetan/temp/docker-upgrade/install_or_upgrade_docker.sh"
```

Or run directly inside an existing SSH session on the server:
```bash
cd /home/chetan/temp/docker-upgrade
chmod +x install_or_upgrade_docker.sh
./install_or_upgrade_docker.sh
```

---

## What the Script Automatically Handles

1. **Mode Detection:**
   - **Fresh Install:** No Docker installed yet -> installs selected `.deb`s, enables/starts `containerd` and `docker`, and offers to add your user to the `docker` group.
   - **Migrate (`docker.io` -> `docker-ce`):** Detects Ubuntu's `docker.io`, `docker-compose-v2`, `containerd`, and/or `runc` -> removes them **without `--purge`** (preserving `/var/lib/docker`, `/var/lib/containerd`, and `/etc/docker`), then installs Docker CE.
   - **In-Place Upgrade (`docker-ce` -> newer `docker-ce`):** Safely upgrades installed Docker CE packages and compares versions (`upgrade`, `reinstall`, or `downgrade` warning).
2. **Pre-Flight Safety Checks:**
   - Verifies clean `dpkg --audit` state and sufficient free disk space (`>= 1.5 GB` on `/`).
   - Validates `.deb` archive integrity (`dpkg-deb`), architecture/codename compatibility, every `Pre-Depends`/`Depends` clause against installed host packages + selected `.deb`s, and checks for file collisions with non-Docker packages.
3. **Backup & Graceful Container Handling:**
   - Saves package list (`dpkg -l`), `docker info`, `docker ps -a`, `/etc/docker`, and `/etc/containerd` into `docker-upgrade-backup-<timestamp>/` alongside an execution log `docker-upgrade-<timestamp>.log`.
   - Stops currently running containers cleanly (`docker stop -t 30`, stopping database containers last) while leaving previously stopped containers stopped.
   - Restarts `containerd.service`, `docker.socket`, and `docker.service`, restores only the containers that were running before the upgrade (starting DB/manager containers first), and verifies all of them report `Running=true`.

---

## CLI Options (Optional Non-Interactive / Custom Paths)

```text
./install_or_upgrade_docker.sh [OPTIONS]
  -d, --dir <path>      Custom directory containing .deb files (default: ./offline-packages)
  -n, --dry-run         Validate everything and print the plan without modifying the system
  --with-rootless       Include docker-ce-rootless-extras without prompting
  --without-rootless    Skip docker-ce-rootless-extras without prompting
  --include-extras      Include non-core plugins in offline-packages/ without prompting
  --no-extras           Skip non-core plugins without prompting
  -y, --yes             Skip confirmation prompts (defaults: rootless=yes, extras=no)
  -h, --help            Show help
```

---

## Important Safety Notes

> [!WARNING]
> **Never purge a residual `rc` `docker.io` package after migrating from Ubuntu `docker.io` to `docker-ce`.**
> Ubuntu's `docker.io` `postrm` purge script executes `/var/lib/docker/nuke-graph-directory.sh /var/lib/docker` and wipes `/var/lib/docker`. Leaving `docker.io` in `rc` state after `dpkg --remove` is harmless.

### Post-Upgrade Verification Commands
```bash
docker --version
docker compose version
docker buildx version
systemctl is-active containerd docker docker.socket
docker ps -a
```
