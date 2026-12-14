#!/usr/bin/env bash
# Install the built kernel packages and boot into them ONCE.
#
# The old kernel stays the GRUB default. If the new kernel misbehaves, power-cycle
# the machine and it boots the old one again. Make the new kernel the default
# only after you have verified it (see README).
#
#   sudo ./scripts/install.sh [dir-with-debs]
set -euo pipefail

DEBDIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/build/out}"
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

image_deb="$(ls "$DEBDIR"/linux-image-*.deb | grep -v dbg | head -1)"
release="$(dpkg-deb -f "$image_deb" Package | sed 's/^linux-image-//')"
echo "==> Installing $release"
dpkg -i "$DEBDIR"/linux-image-*.deb "$DEBDIR"/linux-headers-*.deb
update-grub

# GRUB one-shot boot: find the menu path of the new kernel.
cfg=/boot/grub/grub.cfg
submenu_id="$(sed -n "s/^submenu .*\$menuentry_id_option '\\(gnulinux-advanced-[^']*\\)'.*/\\1/p" "$cfg" | head -1)"
entry_id="$(sed -n "s/^[[:space:]]*menuentry .*Linux ${release//./\\.}'.*\$menuentry_id_option '\\(gnulinux-${release//./\\.}-advanced-[^']*\\)'.*/\\1/p" "$cfg" | head -1)"
if [ -z "$submenu_id" ] || [ -z "$entry_id" ]; then
  echo "Installed, but could not find the GRUB entry automatically." >&2
  echo "Pick '$release' from 'Advanced options' at boot, or use grub-reboot by hand." >&2
  exit 0
fi
grub-reboot "$submenu_id>$entry_id"

# GRUB cannot write its environment block when /boot is on LVM (Proxmox default),
# so it can't clear next_entry itself. Clear it from the new kernel once it has
# booted successfully, which restores the one-shot behaviour.
if [ "$(grub-probe -t abstraction /boot 2>/dev/null)" = lvm ]; then
  editenv="$(command -v grub-editenv)"
  cat > /etc/systemd/system/t2-acs-clear-next-entry.service <<EOF
[Unit]
Description=Clear GRUB next_entry after a successful boot of $release
ConditionKernelVersion=*$release*

[Service]
Type=oneshot
ExecStart=$editenv /boot/grub/grubenv unset next_entry

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable t2-acs-clear-next-entry.service
  echo "/boot is on LVM: installed t2-acs-clear-next-entry.service to emulate a one-shot boot."
  echo "If the new kernel fails to boot, choose the old one from the GRUB menu (Advanced options)."
fi
echo
echo "Done. The NEXT boot (and only the next) will use $release."
echo "Reboot when ready. Verify with:  uname -r  &&  dmesg | grep -i 'ACS overrides'"
