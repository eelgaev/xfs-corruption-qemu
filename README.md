# xfs-vm-powercut

Reproduce the BlueField-3 failure in a VM: the RHCOS XFS root won't mount after a
sudden power cut.

The script boots RHCOS in QEMU, with its root disk on a simulated SSD that has a
volatile write cache. It puts the disk under heavy write load, then pulls the plug.
On the next boot it checks whether the root came back.

```
$ ./xfs-vm-powercut.sh --setup
$ ./xfs-vm-powercut.sh --run 10
...
17:23:29 c1: ⚡ POWER CUT  guest dirty+writeback=324MiB  acked-but-not-on-media=253MiB
17:24:07 c1: ✗ FAIL  XFS (vda4): log mount/recovery failed: error -74
```

## What it reproduces

On the DPU, a host power cycle cuts power to the DPU with no warning. On the next
boot XFS log recovery fails, `sysroot.mount` fails, and RHCOS stops in the emergency
shell. In the VM, the next boot after a cut looks the same:

```
XFS (vda4): Torn write (CRC failure) detected at log block 0x968e. Truncating head block from 0x97f8.
XFS (vda4): failed to locate log tail
XFS (vda4): log mount/recovery failed: error -74
mount: /sysroot: cannot mount; probably corrupted filesystem on /dev/vda4.
Failed to mount sysroot.mount - /sysroot.
Entering emergency mode. Exit the shell to continue.
```

Some cuts mount after log replay and then report damaged metadata later on, for
example `Metadata corruption detected at xfs_inode_buf_verify`. The DPU had the same
"mounted but damaged" cases.

## How it works

```
guest XFS ── virtio-blk ── unix socket ── simulated drive ── disk.raw
             write-cache=on                RAM write cache,
             config-wce=on                 4 KiB blocks
```

- **The guest sees a drive with a volatile write cache.** The root disk is
  `virtio-blk` with `write-cache=on,config-wce=on`, so the guest kernel sends
  FLUSH/FUA the way it would to a real SSD.
- **The simulated drive is embedded in the script.** It is a short Python-stdlib
  program the script starts alongside QEMU. It acknowledges writes once they are in
  its RAM cache, then writes cached blocks to `disk.raw` in random order, like an
  FTL that doesn't keep write order. Blocks go out when the cache overflows, plus a
  slow background drain.
- **A power cut is `kill -9` on QEMU and the drive at the same instant.** Whatever
  was still in the drive's cache is gone. The host itself never crashes, so
  `disk.raw` holds exactly what the drive wrote back.
- **The load imitates kubelet/CRI-O at the moment of the DPU cuts.** A loop runs
  `podman load` and `podman rmi` over six container images, plus fsync'd
  small-file churn (write, rename, unlink, hardlink) and a streaming writer.

Why not QEMU alone: QEMU's cache is the host page cache, and that survives
`kill -9`. `cache.no-flush=on` only skips flushes, it never loses data. To lose
writes that were already acknowledged, they have to sit in memory that dies with
the VM. That is the simulated drive's job.

### Drive models (`--drive`)

| model | FLUSH / FUA | what a cut loses | expected result |
|---|---|---|---|
| `honest` | written to media before the ack | only data the guest never asked to make durable | root always mounts (control) |
| `lying` (default) | acked and ignored | writes the drive already confirmed as durable | root fails to mount in many cuts |
| `direct` | no simulated drive; QEMU writes `disk.raw` with O_DIRECT | nothing | root always mounts |

`lying` is how the BF-3 drive appears to behave: KIOXIA BG4, DRAM-less, volatile
write cache, no power-loss protection. On the DPU, Linux sends the flushes and XFS
still finds metadata newer than its log.

## Requirements

Run on a Linux host, as any user who can open `/dev/kvm` (root is not needed). You need:

- `qemu-kvm` (or `qemu-system-<arch>`) and `/dev/kvm`
- `python3`, `skopeo`, `curl`, `qemu-img`, `mkfs.ext4`, `ssh-keygen`, `openssl`
- edk2 firmware for aarch64 (`/usr/share/edk2/aarch64/QEMU_EFI.fd`)
- about 15 GB free disk. Images are sparse. Each cycle restores the golden image,
  which is free on btrfs/XFS (reflinks) and a ~6 GB copy on ext4.
- network access to `mirror.openshift.com`, `registry.access.redhat.com` and `quay.io`

Tested with RHCOS 4.22.27 (RHEL 10.2) on:

- CentOS Stream 10 aarch64, `qemu-kvm` 10.1 (`virt` machine, edk2)
- CachyOS x86_64, `qemu-system-x86_64` 11.1 (`q35` machine, SeaBIOS)

## Usage

```bash
./xfs-vm-powercut.sh --setup                 # 1. build the golden image
./xfs-vm-powercut.sh --run 20                # 2. 20 power cuts on the lying drive
./xfs-vm-powercut.sh --drive honest --run 10 # control run
./xfs-vm-powercut.sh --summary               # results table of the latest run
./xfs-vm-powercut.sh --clean                 # kill a VM/drive left behind
```

### 1. `--setup`: golden image

1. Downloads the RHCOS `qemu` qcow2 for the architecture from the mirror, and
   verifies its sha256.
2. Uses `skopeo` to fetch the load's container images into a small read-only ext4
   disk. That disk is the "registry", and it sits outside the simulated drive.
3. Writes an Ignition config. It adds the ssh key, the guest load script, and
   kernel arguments that put the console on both serial and screen.
4. Boots once with direct I/O. Ignition runs, and the boot is checked: the root is
   XFS and the image disk is mounted. Then the VM powers off cleanly and the disk
   is saved as `golden.raw`.

### 2. `--run [N]`: damage

Each cycle does the following:

1. Restores `golden.raw` (unless `--keep-disk`).
2. Boots on the simulated drive and waits for ssh.
3. Starts the load and waits a random 20–90 s.
4. Records the guest's Dirty+Writeback and the drive's acked-but-not-written-back
   data, then cuts the power.
5. Boots again with an empty drive cache and classifies the result:
   - `FAIL`: XFS or mount errors on the console; the root didn't mount.
   - `MOUNTED_WITH_ERRORS`: the root mounted, then reported corruption.
   - `OK`: log replay or clean mount, no errors after walking the filesystem.
6. On failure, keeps a copy of the broken disk for offline inspection
   (`KEEP_FAILED_DISK`; by default only when reflinks make the copy free).

Results go to `runs/<timestamp>-<arch>-<drive>/`:

```
params.txt          settings of the run
results.tsv         one row per cycle
cNN/console-pre.log  console-post.log   serial console of both boots
cNN/drive-pre.log    drive-post.log     simulated drive stats (STATS line = at the cut)
cNN/post-kernel-xfs.txt                 kernel XFS lines after the cut
cNN/disk-after-cut.raw                  the damaged disk (failures only)
```

### Watching it happen: `--gui`

```bash
./xfs-vm-powercut.sh --gui sdl --run 3
```

Each boot opens a window on the VM screen. While the load runs, the screen shows
a live status: seconds since start, dirty+writeback MiB, images, files. At the cut
the window disappears. The next boot opens a new window, and you watch XFS fail and
RHCOS drop into the emergency shell. When a root fails to mount, the script leaves
that VM running and waits for Enter, so you can look at the screen for as long as
you need.

- `--gui sdl` / `--gui gtk` need a QEMU built with that display, and a local
  `DISPLAY`. Over ssh, use `ssh -X`.
- RHEL/CentOS `qemu-kvm` has neither, so the script falls back to VNC on
  `127.0.0.1:5947` and prints the ssh tunnel command to use:
  ```bash
  ssh -L 5947:127.0.0.1:5947 root@<host>   # then open vnc://localhost:5947
  ```
- `--boot` boots the current disk and leaves it running. Ctrl-C cuts the power.

## macOS (Apple Silicon)

`xfs-vm-powercut-macos.sh` is a separate copy of the script for Macs. It has
the same actions, options, drive models and results layout, and the simulated
drive is byte-for-byte the same.

```bash
brew install qemu skopeo
./xfs-vm-powercut-macos.sh --setup
./xfs-vm-powercut-macos.sh --run 10
./xfs-vm-powercut-macos.sh --gui cocoa --run 3   # native window, watch it happen
```

How it differs from the Linux script:

| | Linux | macOS |
|---|---|---|
| hypervisor | KVM | Apple Hypervisor (`-accel hvf`) |
| guest | x86_64 or aarch64 | aarch64 only (Apple Silicon) |
| firmware | distro edk2 / SeaBIOS | Homebrew `share/qemu/edk2-aarch64-code.fd` |
| window | `--gui sdl\|gtk\|vnc` | `--gui cocoa\|vnc` |
| load images | read-only ext4 disk (`mkfs.ext4`) | copied into the guest at `--setup` (no `mkfs.ext4` on macOS) |
| golden restore | reflink or full copy | APFS clone (`cp -c`), instant |
| shell | bash 4+ | the system bash 3.2 works |

UTM is not used. It ships QEMU as app frameworks, without a `qemu-system-aarch64`
command, so the script uses Homebrew's QEMU instead.

## Settings

Every setting is a variable at the top of the script, and each can be overridden
from the environment, e.g. `CACHE_MB=64 LOAD_MAX=30 ./xfs-vm-powercut.sh --run 5`.

| setting | default | meaning |
|---|---|---|
| `ARCH` / `--arch` | host | `x86_64` or `aarch64`. Non-native runs under TCG, which is slow |
| `DRIVE` / `--drive` | `lying` | `lying`, `honest` or `direct` |
| `GUI` / `--gui` | `none` | `none`, `sdl`, `gtk` or `vnc` |
| `CACHE_MB` / `--cache-mb` | 256 | size of the simulated drive's volatile write cache |
| `DRAIN_PCT` | 2 | percent of the cache written back per second |
| `EVICT_ORDER` | `random` | writeback order: `random` or `fifo` |
| `LOAD_MIN` / `LOAD_MAX` | 20 / 90 | seconds of load before the cut |
| `LOAD_WORKERS` | 6 | fsync churn workers in the guest |
| `VM_CPUS` / `VM_MEM_MB` / `DISK_SIZE` | 4 / 6144 / 40G | VM size |
| `RESET_EACH_CYCLE` / `--keep-disk` | 1 | restore the golden image before every cycle |
| `STOP_ON_FAIL` / `--stop-on-fail` | 0 | stop at the first failure |
| `KEEP_FAILED_DISK` | `auto` | keep each broken disk: `1`, `0`, or `auto` (only with reflinks) |
| `RHCOS_STREAM` | `4.22-el10/latest` | mirror directory to take the RHCOS image from |
| `CORE_PASSWORD` | empty | optional console password for `core` |
| `WORKDIR` / `--workdir` | `~/xfs-vm-powercut` | everything lives here |

## Notes

- The script never runs `xfs_repair`, so a failed disk stays exactly as the cut
  left it.
- It doesn't use libvirt and never touches existing VMs. Its QEMU process is named
  `xfs-powercut`, and the guest's ssh is forwarded to `127.0.0.1:2247`.
- The XFS geometry matches the DPU: `crc=1`, `reflink=1`, `rmapbt=1`, and a log of
  16384 blocks.
- This is a model of the drive, not the real thing. It shows XFS fails this way when
  a drive drops acknowledged writes, and that it survives when the drive is honest.
  It doesn't prove the BG4 does exactly this.
