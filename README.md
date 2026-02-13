# Debian Installation Script
Bash-based Debian 12 installation script with disk encryption.

### Limitations
- **BIOS/Legacy only**: This targets legacy BIOS (grub-pc). **UEFI is not supported** and the script will abort on UEFI systems.
- **Run on Debian/Ubuntu hosts**: Designed and lightly tested on **Debian 10+** and **Ubuntu 22.04+** as the preparation host. Other releases may work but are not guaranteed.
- **Destructive install**: The Debian Installer recipe uses full‑disk guided crypto (atomic). It **will erase the target disk** selected by the script’s detection logic.
- **Single disk, no RAID**: LUKS → LVM (`vg0`) → `root` (ext4). No RAID, no multiple disks.
- **Static IPv4, eth0 naming**: The installer and target use static IPv4 detected from the current system, and force classic interface naming (`eth0`). IPv6 is configured if detected; `/128` is coerced to `/64`.
- **Network assumptions**: Requires outbound HTTP to your Debian mirror and SSH reachability from your workstation. Some cloud/VPS firewalls may block the installer or initramfs SSH.
- **Not widely tested**: Only tested on a small set of VPS/KVM guests. Hardware diversity, exotic NICs, or atypical storage layouts may require adjustments.

### Purpose and how it works
- **Goal**: Reinstall the current machine into **Debian 12 (bookworm)** with **LUKS‑encrypted disk** and **LVM (ext4 root)**, booting in legacy BIOS, with remote control at both installer and early‑boot stages.
- **How**:
  - Reads settings from a YAML config (`install.yaml`).
  - Downloads official Debian netboot kernel/initrd.
  - Generates a preseed with your static networking, mirror, root password hash, and LUKS passphrase.
  - Repackages initrd to embed `preseed.cfg` and a `late.sh` that configures SSH keys, dropbear‑initramfs, networking, and GRUB defaults on the target.
  - Adds a GRUB menuentry for the installer and attempts a one‑time boot into it.
- **Result**: After rebooting into the installer, the system performs a guided encrypted install. The final system boots with **dropbear in initramfs** to allow **remote LUKS unlock** via your SSH key; then it continues to full userspace with OpenSSH for normal access.

### Disclaimer
- **What is protected**
  - Encrypted main disk (LUKS on the primary data partition): user data, logs, and the root filesystem are encrypted at rest.
  - Password‑protected unlock: without your passphrase/key, offline access to the block device yields only ciphertext.
  - Protects against: passive disk harvesting and offline forensic analysis of your VM image.
- **What is still exposed**
  - **Unencrypted `/boot`**: Kernel, initramfs, and bootloader are in plaintext. A malicious or compromised provider could replace them to capture your LUKS passphrase at boot (“evil‑maid” at the cloud‑provider level).
  - **Live system and memory**: After unlocking, everything in RAM and the running system is observable/controllable by a hostile hypervisor/provider.
  - **Metadata/traffic**: Providers observe traffic patterns, DNS, and any plaintext traffic unless you tunnel it.
- **Bottom line**
  - Your data at rest is protected from casual or offline access.
  - It does **not** protect against bootloader/kernel tampering or live memory inspection — both are in scope for a hostile provider.
  - If your adversary is powerful/motivated (provider/authorities), assume they can tamper at boot or runtime.

### SSH commands for each stage
1) Preparation (on the existing system)
- Create your config by copying `install.sample.yaml` to `install.yaml` and filling your own config fields.
- Run as root on your current Debian/Ubuntu host:
```bash
./install.sh install.yaml
```
- The script summarizes config and asks for confirmation, then writes GRUB entry and prepares the installer kernel/initrd.

2) Debian Installer (network‑console over SSH)
- After reboot, connect to the Debian Installer via SSH. The user is `installer`, password is `installer_password` from your YAML. Default port is 22.
```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null installer@<SERVER_IPV4>
```
- Follow any prompts; most steps are preseeded and should continue automatically.

3) Early‑boot unlock (dropbear in initramfs)
- On subsequent boots of the freshly installed system, unlock LUKS remotely via your SSH key on the configured port (`dropbear_port` in YAML). User is `root`.
```bash
ssh -p <DROPBEAR_PORT> -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@<SERVER_IPV4>
# Or run below if you disabled password login
# ssh -i <YOUR_PRIVATE_KEY_PATH> -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p <DROPBEAR_PORT> root@<SERVER_IPV4>

# then run below and enter your LUKS passphrase:
cryptroot-unlock
```
- After unlocking, the system continues booting to full userspace.

4) Normal login (after boot completes)
- Use your SSH public key (installed to `/root/.ssh/authorized_keys`) for SSH auth or the configured root password hash.
```bash
# Private key auth
ssh -i <YOUR_PRIVATE_KEY_PATH> -o IdentitiesOnly=yes root@<SERVER_IPV4>
# Password login
ssh root@<SERVER_IPV4>
```
Tips:
- If your provider changes networking on reboot, you may need to adjust firewall/security‑group rules to allow SSH to port 22 (installer) and your `dropbear_port` (early boot).
