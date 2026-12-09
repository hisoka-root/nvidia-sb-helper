# nvidia-sb-helper

Install and auto-update Nvidia drivers on Linux, with Secure Boot module signing handled for you.

Under Secure Boot, the kernel refuses to load unsigned modules, so a driver update that rebuilds the Nvidia module can silently leave you without a GPU driver. This script keeps drivers current and makes sure every rebuilt module is signed with a key your firmware trusts.

## Supported distros

| Distro | Driver source | Signing method |
|---|---|---|
| Fedora | RPM Fusion `akmod-nvidia` | akmods key (`kmodgenca`), enrolled via MOK |
| Ubuntu | `ubuntu-drivers` | Prebuilt modules signed by Canonical (no MOK needed) |
| Debian | `nvidia-driver` + DKMS | Own key, DKMS auto-signs |
| Arch (and derivatives) | `nvidia-dkms` (or `NVIDIA_ARCH_PKG`) | Own key, DKMS auto-signs |
| openSUSE | NVIDIA repo (add manually) | SUSE certificate imported via MOK |

## Quick start

```bash
git clone https://github.com/hisoka-root/nvidia-sb-helper.git
cd nvidia-sb-helper
chmod +x nvidia-sb-helper.sh

sudo ./nvidia-sb-helper.sh setup          # install driver + signing
sudo reboot                               # complete MOK enrollment (blue screen)
sudo ./nvidia-sb-helper.sh install-hook   # weekly auto-update + kernel hooks
```

On the first reboot after `setup`, choose **Enroll MOK → Continue → Yes** and enter the one-time password you set. This step is required by Secure Boot and can't be automated.

## Commands

| Command | What it does |
|---|---|
| `setup` | Install the driver and configure signing |
| `update` | Full system update, then rebuild and sign Nvidia modules for all installed kernels |
| `sign` | Sign any unsigned Nvidia modules (handles `.ko`, `.ko.xz`, `.ko.zst`, `.ko.gz`) |
| `enroll` | Create the signing key if needed and enroll it via MOK |
| `status` | Show distro, Secure Boot state, key enrollment, module version and signer |
| `install-hook` | Install a weekly systemd timer plus pacman/kernel-install signing hooks |

Add `--auto` for non-interactive use. Auto mode never prompts and never reboots. It logs anything that needs attention.

## Notes

- `update` runs a full system upgrade so kernel and driver versions stay in step.
- Logs go to `/var/log/nvidia-sb-helper.log`.
- Generated keys live in `/var/lib/nvidia-sb/` (Fedora uses `/etc/pki/akmods/`). Back up the private key and keep it root-only.
- Arch users can pick a different package, e.g. `NVIDIA_ARCH_PKG=nvidia-open-dkms sudo ./nvidia-sb-helper.sh setup`.
- Reboot after kernel updates, as the script will remind you.
- This changes bootloader trust and kernel modules. Test in a VM or on a non-critical machine first.

## Verifying releases

Release artifacts are signed with [cosign](https://github.com/sigstore/cosign) (keyless) from the release workflow. Since this script runs as root, verify before using:

```bash
sha256sum -c SHA256SUMS

cosign verify-blob \
  --bundle nvidia-sb-helper.sh.bundle \
  --certificate-identity-regexp 'https://github.com/hisoka-root/nvidia-sb-helper/\.github/workflows/release\.yml@refs/tags/v.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  nvidia-sb-helper.sh
```

## Development

- CI runs ShellCheck and shfmt, then smoke-tests `--version`, `--help` and `status` in Fedora, Debian, Ubuntu and Arch containers.
- CI can't exercise real Secure Boot, MOK enrollment or kernel modules. Test those in a VM with OVMF Secure Boot enabled.
- To release: bump `VERSION` in the script, commit, then `git tag vX.Y.Z && git push --tags`. The tag must match `VERSION` or the release job fails.

## License

[MIT](LICENSE)
