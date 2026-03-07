# Debian Installation Script
Bash-based Debian 12 reinstall script with LUKS encryption.

### Limitations
- **Boot mode support**: Supports both **UEFI** and **BIOS/Legacy** targets.
- **Run on Debian/Ubuntu hosts**: Intended to be prepared from an existing Debian/Ubuntu system.
- **Destructive install**: The installer uses whole-disk guided crypto and **erases the detected target disk**.
- **Single disk, no RAID**: Layout is LUKS → LVM (`vg0`) → `root` (ext4).
- **Static networking**: IPv4 is detected from the current system and interface naming is forced to `eth0`. IPv6 is configured when detected; `/128` is normalized to `/64`.
- **Network assumptions**: Requires outbound access to the configured Debian mirror and inbound SSH access for installer and unlock stages.

### Purpose and how it works
- **Goal**: Reinstall the current machine to **Debian 12 (bookworm)** with **LUKS + LVM + ext4 root**, while keeping remote access during install and early boot.
- **How**:
	- Reads settings from `install.yaml`.
	- Downloads the official Debian netboot kernel and initrd.
	- Generates a preseed with network, mirror, root password hash, and LUKS passphrase.
	- Repackages the initrd with `preseed.cfg` and `late.sh`.
	- Adds a one-time GRUB entry for the installer.
- **Result**: After reboot, Debian Installer runs mostly unattended. The installed system provides **key-only** initramfs unlock via dropbear and normal OpenSSH access after boot.

### Disclaimer
- **What is protected**
	- The root filesystem and user data are encrypted at rest.
	- Offline access to the encrypted disk requires the LUKS passphrase.
- **What is still exposed**
	- **Unencrypted `/boot`**: kernel, initramfs, and bootloader are not encrypted.
	- **Live system and memory**: a hostile provider or hypervisor can still inspect or tamper with a running system.
	- **Metadata/traffic**: network metadata remains visible unless you add your own tunneling.
- **Bottom line**
	- This protects data at rest.
	- It does **not** protect against boot-chain tampering or runtime inspection by a hostile provider.

### SSH commands for each stage
1) Preparation (on the existing system)
- Create your config by copying `install.sample.yaml` to `install.yaml` and filling in your values.
- Run as root on the current system:
```bash
./install.sh install.yaml
```

2) Debian Installer (network-console over SSH)
- After reboot, connect to Debian Installer as `installer` using `installer_password` from `install.yaml`:
```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null installer@<SERVER_IPV4>
```

3) Early-boot unlock (dropbear in initramfs)
- Connect as `root` on `dropbear_port` using your SSH key, then run `cryptroot-unlock`:
```bash
ssh -i <YOUR_PRIVATE_KEY_PATH> -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p <DROPBEAR_PORT> root@<SERVER_IPV4>

# then run:
cryptroot-unlock
```
- **Note**: initramfs dropbear is intentionally **key-only**. Password login is not enabled at this stage.

4) Normal login (after boot completes)
- After the system finishes booting, OpenSSH allows root login by **public key** or **password**:
```bash
# Public key auth
ssh -i <YOUR_PRIVATE_KEY_PATH> -o IdentitiesOnly=yes root@<SERVER_IPV4>

# Password auth
ssh root@<SERVER_IPV4>
```
