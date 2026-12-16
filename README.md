# t2-acs-kernel

A Linux kernel for **T2 MacBooks** (2018–2019 Intel MacBook Pros/Airs, iMacs, Mac minis) with one extra feature: the **`pcie_acs_override=`** boot parameter, so a GPU can be passed through to a VM (Proxmox / QEMU / VFIO) without taking the Thunderbolt/USB controllers with it.

This repo is a **thin overlay**. It does not contain the kernel or the T2 patches. It contains only what is new, plus a script that downloads everything else from its upstream source and builds `.deb` packages.

| Piece | Where it comes from |
|---|---|
| Linux source | [kernel.org](https://kernel.org) (stable tarball) |
| T2 hardware support (keyboard, fans, Touch Bar, Wi-Fi, APFS, …) | [t2linux/linux-t2-patches](https://github.com/t2linux/linux-t2-patches), fetched at build time |
| `pcie_acs_override=` | [`patches/0001-…`](patches/0001-PCI-Add-pcie_acs_override-boot-parameter.patch), **this repo** |
| Build / install scripts, base config | this repo |

## Why this exists

On a MacBookPro15,1 (and similar), the discrete GPU (Radeon Pro 560X) lands in the **same IOMMU group** as both Thunderbolt controllers, because the CPU's PCIe root ports (`00:01.0`, `00:01.1`, `00:01.2`) advertise no ACS (Access Control Services). VFIO can only hand a *whole* IOMMU group to a VM.

Proxmox therefore binds **every device in the group** to `vfio-pci` when the VM starts. That includes the Thunderbolt USB controllers, so everything plugged into the USB-C ports vanishes from the host, including a USB Ethernet dongle that may be the host's only network. Symptom: *start the VM → host drops off the network.*

The kernel option that fixes this (`pcie_acs_override`) has never been merged upstream, and the T2 kernel does not ship it. This repo adds it.

## What the patch does

`pcie_acs_override=downstream,multifunction` tells the kernel to **assume** ACS isolation on root/downstream ports and multifunction devices that do not advertise it. The IOMMU groups split into separate groups, and the GPU ends up alone.

Options (comma-separated, any order):

* `downstream` – treat root ports / downstream switch ports as ACS-capable
* `multifunction` – treat multifunction endpoints as ACS-capable
* `id:vvvv:dddd` – only for one vendor:device (up to 15), the most conservative choice

> [!WARNING]
> This changes how the kernel **groups** devices; it does **not** create real hardware isolation. Devices that were in one group can in principle do peer-to-peer DMA to each other without the IOMMU stopping it. That is a fair trade on a home lab where you trust the guests, and a bad one for untrusted multi-tenant VMs. Prefer the narrow `id:` form where possible.

The patch is a port of Alex Williamson's 2013 patch (updated by Mark Weiman for 5.6.9+), adapted to 6.18.

## Build

On a Debian 13 / Proxmox 9 host (root needed only to install build dependencies). It needs about 20 GB of disk and, on a laptop, a lot of patience: expect **1–2 hours** and very hot fans.

```sh
git clone https://github.com/TheBenMay/t2-acs-kernel.git && cd t2-acs-kernel
KVER=6.18.67 ./scripts/build.sh          # packages end up in build/out/
```

Variables (all optional):

| Variable | Default | Meaning |
|---|---|---|
| `KVER` | version in the t2linux patch set | Linux version to build |
| `T2_BRANCH` | `6.18` | branch of `linux-t2-patches` to use |
| `LOCALVERSION` | `-1-t2-acs` | suffix; installs *next to* your existing kernel |
| `JOBS` | ⅔ of the CPU threads | parallel compile jobs (lower it if the machine overheats) |
| `BASE_CONFIG` | `config/t2-base.config` | kernel config to start from |
| `PREPARE_ONLY=1` | off | fetch, patch and configure, but don't compile |
| `SKIP_DEPS=1` | off | don't `apt-get install` build dependencies |

**On versions:** the T2 patches are developed against one specific stable release (their `version` file, currently 6.18.65). `build.sh` applies every patch for real and stops with a clear message on a conflict; 6.18.67 was verified to apply cleanly. If a newer release breaks, build with `KVER` set to the release in `linux-t2-patches/version`. The base config is the one from the `6.18.67-1-t2-trixie` kernel from the [t2-ubuntu-repo](https://github.com/AdityaGarg8/t2-ubuntu-repo); debug info and BTF are turned off to cut build time and size.

## Install (safely)

```sh
sudo ./scripts/install.sh                # installs the .debs, then boots into them ONCE
sudo reboot
```

`install.sh` does **not** change your default kernel. It installs the new one next to the old one and boots it once. If the machine hangs or misbehaves, power-cycle it and choose the previous kernel from the GRUB menu (*Advanced options*). Because the version suffix sorts before `-t2-trixie`, the old kernel also stays the default across later `update-grub` runs.

> [!NOTE]
> Proxmox keeps `/boot` on LVM, where GRUB cannot write its environment block, so `grub-reboot` would never clear itself. On such systems `install.sh` also installs `t2-acs-clear-next-entry.service`, which clears the one-shot entry once the new kernel has booted successfully. Net effect: success → the next reboot returns to the old default; failure → you choose the old kernel in the GRUB menu.

After booting, check it worked:

```sh
uname -r                                  # 6.18.67-1-t2-acs
dmesg | grep -i 'ACS overrides'           # shows the warning once the option is active
```

When you are happy with it, make it the permanent default:

```sh
grub-set-default 'gnulinux-advanced-<uuid>>gnulinux-6.18.67-1-t2-acs-advanced-<uuid>'   # ids from /boot/grub/grub.cfg
```

## Use

1. Add the parameter and enable the IOMMU in `/etc/default/grub`, then `update-grub`:
   ```
   GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on iommu=pt pcie_acs_override=downstream,multifunction"
   ```
2. Check the GPU is now isolated from the Thunderbolt controllers:
   ```sh
   for d in 01:00.0 06:00.0 07:00.0 7c:00.0 7d:00.0; do echo $d $(readlink /sys/bus/pci/devices/0000:$d/iommu_group); done
   ```
   Every device should report a **different** group number. Without the override, they all share one group.
3. Bind the GPU to `vfio-pci` and pass it to the VM as usual:
   ```
   # /etc/modprobe.d/vfio.conf
   options vfio-pci ids=1002:67ef,1002:aae0 disable_vga=1
   softdep amdgpu pre: vfio-pci
   ```
4. **Give the guest a VBIOS (needed for macOS).** QEMU cannot read the option ROM of this laptop GPU (`Device ROM size is zero`), and macOS's AMD driver stops during startup without a VBIOS. The host firmware keeps a copy in the ACPI `VFCT` table. Extract it before the GPU is bound, or any time from `/sys/firmware/acpi/tables/VFCT`:
   ```sh
   python3 - <<'EOF'
   import struct
   d = open('/sys/firmware/acpi/tables/VFCT', 'rb').read()
   off = struct.unpack_from('<I', d, 36 + 16)[0]
   bus, dev, fn, ven, did, ssv, ssid, rev, ln = struct.unpack_from('<IIIHHHHII', d, off)
   img = d[off + 28: off + 28 + ln]
   assert img[:2] == b'\x55\xaa'
   open('/usr/share/kvm/polaris-560x.rom', 'wb').write(img)
   EOF
   ```
   ```sh
   qm set <vmid> --hostpci0 0000:01:00,pcie=1,x-vga=1,romfile=polaris-560x.rom
   ```
   The image is a legacy (x86) VBIOS. That is what the macOS driver needs, even though OVMF cannot use it for UEFI graphics.

Adjust the PCI IDs for your GPU. Once the GPU is bound to `vfio-pci` the host loses its own display on that GPU, including the **internal panel**, which is wired to the discrete GPU on these machines. Use SSH or the web UI from then on.

## Tested

On a **MacBookPro15,1** (i9-8950HK, Radeon Pro 560X) running Proxmox VE 9.3 with the 6.18.67 build:

* ✅ Builds cleanly (about an hour on 8 jobs); all t2linux patches apply.
* ✅ `pcie_acs_override=downstream,multifunction` splits the GPU and both Thunderbolt controllers into separate IOMMU groups.
* ✅ Starting a VM with `hostpci0: 0000:01:00,pcie=1,x-vga=1` no longer unbinds the Thunderbolt USB controllers, so a USB Ethernet dongle on the host keeps working.
* ✅ A macOS Tahoe (26.x) guest enumerates the GPU (`AMD Radeon Pro 460`, PCIe x4) and loads the native AMD kexts. The VM can be stopped and started repeatedly.
* ✅ With the VBIOS passed via `romfile=` (see *Use*, step 4), macOS Tahoe 26.7 loads the AMD driver fully: `AMD Radeon RX 560X`, 4 GB VRAM, **Metal 2**, two accelerators and the AMD framebuffers. Without `romfile=` the driver stops at startup and macOS lists the GPU with no accelerator.
* ❔ **Not verified:** picture on an attached monitor. macOS enumerates the display connections, but screen output was not inspected during testing.

## Known limits

* Built and tested for the **MacBookPro15,1**. Other T2 models should work but are untested.
* The patch removes the *grouping* obstacle. Whether a guest then drives the GPU correctly is a separate problem (display routing, guest drivers).
* Proxmox logs `failed to reset PCI device … Inappropriate ioctl` and `VFIO dma-buf not supported`. The Polaris GPU exposes no usable reset method here. Restarting the VM worked in testing, but if a guest ever leaves the GPU wedged, a host reboot is the fix.
* Out-of-tree T2 pieces (`apple-bce`, `apple-gmux`, `applesmc`, APFS) come from `linux-t2-patches` and track its quality.
* No signed kernel / Secure Boot support: T2 Macs cannot read UEFI Secure Boot certs under this kernel anyway.

## Layout

```
patches/    local kernel patches (applied after the t2linux set)
scripts/    build.sh, install.sh
config/     base kernel config (from the running t2 kernel)
```

## Licence and credits

The kernel and patches are **GPL-2.0**; the patch in `patches/` carries that licence. Credit: Alex Williamson (original ACS override), Mark Weiman (5.6.9+ update), the [t2linux](https://t2linux.org) project for the T2 patch set, and Aditya Garg's t2-ubuntu-repo for the base kernel config. Built `.deb` files are published as **release assets**, not committed. Source for any shipped binary is this repo plus the upstream sources named above.
