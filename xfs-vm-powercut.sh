#!/usr/bin/env bash
#
#  xfs-vm-powercut.sh — reproduce "XFS root fails to mount after a power cut" in a VM
#  ==================================================================================
#
#  RHCOS (XFS root) boots on a simulated SSD with a volatile write cache. The guest
#  runs a container-image unpack storm plus fsync churn. Then the power is cut
#  (SIGKILL to the VM and the drive together), the VM boots again, and the script
#  records whether the root mounted.
#
#     guest XFS ── virtio-blk (write-cache=on, config-wce=on) ── NBD ── fakedrive ── disk.raw
#                  the guest sees a volatile cache, sends FLUSH/FUA      │
#                                                       RAM write cache, 4 KiB blocks,
#                                                       written back in random order
#
#  Drive models (--drive):
#    honest   FLUSH/FUA really reach the media before they are acknowledged. A cut
#             only loses data the guest never asked to make durable. This is a
#             correct drive, and XFS should survive every cut.         (control)
#    lying    FLUSH/FUA are acknowledged but ignored. Cached blocks reach the media
#             only on cache overflow or a slow background drain, in random order.
#             A cut loses writes the drive already confirmed as durable. This is
#             the suspected BlueField-3 / DRAM-less, no-PLP drive behaviour.
#    direct   no fakedrive; QEMU writes disk.raw with O_DIRECT. Reference run.
#
#  Single file, no extra tools to install: the simulated drive is a small
#  Python-stdlib program embedded below. The script starts it next to QEMU and
#  connects them over a local unix socket.
#
#  Actions:
#    --setup             1. download RHCOS, build the load-image disk, first boot -> golden image
#    --run [CYCLES]      2. power-cut campaign that reproduces the failure (default 20 cycles)
#    --boot              boot the current disk and watch it; Ctrl-C = power cut
#    --summary [RUNDIR]  print the results table of a run (default: latest)
#    --clean             kill VMs/drives left over by this script
#
#  Options (each also works as an environment variable, see SETTINGS):
#    --arch x86_64|aarch64     guest architecture (default: host). Non-native = TCG, slow.
#    --drive lying|honest|direct
#    --gui none|sdl|gtk|vnc    open a window on the VM console (default: none)
#    --cache-mb N              fake drive write-cache size (default: 256)
#    --stop-on-fail            stop the campaign at the first root that fails to mount
#    --keep-disk               do not restore the golden image between cycles
#    --workdir DIR
#
#  Examples:
#    ./xfs-vm-powercut.sh --setup
#    ./xfs-vm-powercut.sh --run 20                  # lying drive: root fails to mount
#    ./xfs-vm-powercut.sh --drive honest --run 10   # control: expect 10/10 mounted
#    ./xfs-vm-powercut.sh --gui vnc --boot
#
set -euo pipefail

###############################################################################
#  SETTINGS
###############################################################################

# --- general ------------------------------------------------------------------
WORKDIR=${WORKDIR:-$HOME/xfs-vm-powercut}
ARCH=${ARCH:-$(uname -m)}                 # x86_64 | aarch64
GUI=${GUI:-none}                          # none | sdl | gtk | vnc
VNC_DISPLAY=${VNC_DISPLAY:-47}            # vnc => 127.0.0.1:59$VNC_DISPLAY
SSH_PORT=${SSH_PORT:-2247}                # host port forwarded to guest :22
CORE_PASSWORD=${CORE_PASSWORD:-}          # optional console password for user "core"

# --- RHCOS image (resolved per architecture from the mirror's sha256sum.txt) ---
RHCOS_STREAM=${RHCOS_STREAM:-4.22-el10/latest}
RHCOS_MIRROR=${RHCOS_MIRROR:-https://mirror.openshift.com/pub/openshift-v4}

# --- VM -------------------------------------------------------------------------
VM_CPUS=${VM_CPUS:-4}
VM_MEM_MB=${VM_MEM_MB:-6144}
DISK_SIZE=${DISK_SIZE:-40G}

# --- simulated drive ------------------------------------------------------------
DRIVE=${DRIVE:-lying}                     # lying | honest | direct
CACHE_MB=${CACHE_MB:-256}                 # volatile write cache size
DRAIN_PCT=${DRAIN_PCT:-2}                 # % of the cache written back per second
EVICT_ORDER=${EVICT_ORDER:-random}        # random | fifo  (writeback order)

# --- load and campaign ----------------------------------------------------------
CYCLES=${CYCLES:-20}
LOAD_MIN=${LOAD_MIN:-20}                  # seconds of load before the cut:
LOAD_MAX=${LOAD_MAX:-90}                  #   random in [LOAD_MIN, LOAD_MAX]
LOAD_WORKERS=${LOAD_WORKERS:-6}           # fsync small-file churn workers in the guest
RESET_EACH_CYCLE=${RESET_EACH_CYCLE:-1}   # 1 = restore the golden image before each cycle
STOP_ON_FAIL=${STOP_ON_FAIL:-0}
KEEP_FAILED_DISK=${KEEP_FAILED_DISK:-auto} # keep a copy of each broken disk: auto = only if
                                          #   the filesystem has reflinks (copy is free)
BOOT_TIMEOUT=${BOOT_TIMEOUT:-420}
LOAD_IMAGES=(                             # pulled once at golden time, loaded in a loop
  registry.access.redhat.com/ubi9/ubi:latest
  registry.access.redhat.com/ubi9/python-311:latest
  registry.access.redhat.com/ubi9/nodejs-20:latest
  registry.access.redhat.com/ubi9/go-toolset:latest
  quay.io/centos/centos:stream10
  quay.io/fedora/fedora:latest
)

# --- architecture table -----------------------------------------------------------
apply_arch_settings() {
  local native=0
  [[ $ARCH == "$(uname -m)" && -e /dev/kvm ]] && native=1
  case $ARCH in
    aarch64)
      QEMU_SYSTEM=qemu-system-aarch64
      CONTAINER_ARCH=arm64
      GPU_DEVICE=virtio-gpu-pci
      SERIAL_TTY=ttyAMA0
      FIRMWARE=${FIRMWARE:-/usr/share/edk2/aarch64/QEMU_EFI.fd}
      FIRMWARE_ARGS=(-bios "$FIRMWARE")
      if (( native )); then MACHINE=virt,gic-version=host; else MACHINE=virt,gic-version=max; fi
      ;;
    x86_64)
      QEMU_SYSTEM=qemu-system-x86_64
      CONTAINER_ARCH=amd64
      GPU_DEVICE=virtio-vga
      SERIAL_TTY=ttyS0
      FIRMWARE_ARGS=()                    # SeaBIOS; RHCOS images boot BIOS or UEFI
      MACHINE=q35
      ;;
    *) die "unsupported ARCH=$ARCH (use x86_64 or aarch64)" ;;
  esac
  if (( native )); then
    QEMU=${QEMU:-$(command -v /usr/libexec/qemu-kvm || command -v "$QEMU_SYSTEM" || true)}
    ACCEL_ARGS=(-accel kvm -cpu host)
  else
    QEMU=${QEMU:-$(command -v "$QEMU_SYSTEM" || true)}
    ACCEL_ARGS=(-accel tcg -cpu max)
    log "note: $ARCH guest on a $(uname -m) host runs under TCG emulation (slow)"
  fi
  [[ -n $QEMU ]] || die "no QEMU for $ARCH (need /usr/libexec/qemu-kvm or $QEMU_SYSTEM)"
  RHCOS_URL=$RHCOS_MIRROR/$ARCH/dependencies/rhcos/$RHCOS_STREAM

  ADIR=$WORKDIR/$ARCH                      # per-architecture artifacts
  RHCOS_QCOW=$ADIR/rhcos-qemu.qcow2
  GOLDEN=$ADIR/golden.raw                  # provisioned RHCOS, clean shutdown
  IMGDISK=$ADIR/load-images.ext4           # read-only disk with container image archives
  DISK=$ADIR/disk.raw                      # the live "media" of the simulated drive
  KEY=$WORKDIR/id_vm
  IGN=$ADIR/config.ign
  RUNTIME=$WORKDIR/runtime
  SOCK=$RUNTIME/drive.sock
  FAKEDRIVE=$RUNTIME/fakedrive.py         # written from the copy embedded below
}

# Kernel / systemd lines that mean the root did not come up cleanly.
FAIL_RE='Metadata has LSN|log mount/recovery failed|log mount failed|Metadata CRC error|Metadata corruption detected|Corruption of in-memory data|xfs_do_force_shutdown|Internal error|Failed to mount sysroot|Failed to mount .*sysroot|dracut-emergency|Entering emergency mode|emergency shell|Cannot open access to console|Kernel panic'

###############################################################################
#  HELPERS
###############################################################################

log()  { printf '\033[2m%s\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
warn() { printf '\033[2m%s\033[0m \033[33m%s\033[0m\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
need() { local c; for c in "$@"; do command -v "$c" >/dev/null || die "missing command: $c"; done; }

ssh_vm() {
  ssh -i "$KEY" -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      core@127.0.0.1 "$@"
}

reflink_copy() { cp --reflink=auto --sparse=always "$1" "$2"; }

has_reflink() {   # can WORKDIR share extents (btrfs, XFS)? then disk copies cost nothing
  local t=$WORKDIR/.reflink-test
  echo x >"$t" && cp --reflink=always "$t" "$t.2" 2>/dev/null
  local r=$?; rm -f "$t" "$t.2"; return $r
}

DRIVE_PID=""; QEMU_PID=""
REBOOT_ARGS=(-no-reboot)   # a guest reboot ends QEMU (only setup allows reboots)

# Start the simulated drive. $1 = model (lying|honest|direct), $2 = drive log file.
start_drive() {
  mkdir -p "$RUNTIME"; rm -f "$SOCK"
  DRIVE_PID=""
  [[ $1 == direct ]] && return
  python3 -u "$FAKEDRIVE" --socket "$SOCK" --file "$DISK" --mode "$1" \
      --cache-mb "$CACHE_MB" --drain-pct "$DRAIN_PCT" --order "$EVICT_ORDER" >"$2" 2>&1 &
  DRIVE_PID=$!
  local _; for _ in $(seq 50); do [[ -S $SOCK ]] && return; sleep 0.1; done
  die "fakedrive did not start (see $2)"
}

# Window on the VM console: SDL/GTK if this QEMU has it, otherwise VNC on localhost.
gui_args() {
  GUI_ARGS=(-display none)
  [[ $GUI == none ]] && return
  local disp=$GUI
  if [[ $disp == sdl || $disp == gtk ]]; then
    if ! "$QEMU" -display help 2>/dev/null | grep -qx "$disp"; then
      warn "this QEMU ($QEMU) has no '$disp' display; falling back to VNC"; disp=vnc
    elif [[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
      warn "no DISPLAY/WAYLAND_DISPLAY; falling back to VNC"; disp=vnc
    fi
  fi
  GUI_ARGS=(-device "$GPU_DEVICE" -device qemu-xhci -device usb-kbd -device usb-tablet)
  if [[ $disp == vnc ]]; then
    GUI_ARGS+=(-display none -vnc "127.0.0.1:$VNC_DISPLAY")
    local port=$((5900 + VNC_DISPLAY))
    log "VNC on 127.0.0.1:$port — from your laptop: ssh -L $port:127.0.0.1:$port root@$(hostname -f) ; then open vnc://localhost:$port"
  else
    GUI_ARGS+=(-display "$disp")
  fi
}

# Boot the VM on the current drive. $1 = drive model, $2 = serial console log.
start_vm() {
  local model=$1 console=$2 rootdev
  if [[ $model == direct ]]; then
    rootdev="driver=raw,node-name=root0,cache.direct=on,file.driver=file,file.filename=$DISK,file.aio=native"
  else
    rootdev="driver=raw,node-name=root0,file.driver=nbd,file.server.type=unix,file.server.path=$SOCK"
  fi
  gui_args
  "$QEMU" -name xfs-powercut -machine "$MACHINE" "${ACCEL_ARGS[@]}" "${FIRMWARE_ARGS[@]}" \
    -smp "$VM_CPUS" -m "$VM_MEM_MB" \
    -blockdev "$rootdev" \
    -device virtio-blk-pci,drive=root0,write-cache=on,config-wce=on,bootindex=0 \
    -blockdev "driver=raw,node-name=imgs0,read-only=on,file.driver=file,file.filename=$IMGDISK" \
    -device virtio-blk-pci,drive=imgs0 \
    -fw_cfg name=opt/com.coreos/config,file="$IGN" \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 -device virtio-net-pci,netdev=n0 \
    -chardev file,id=con0,path="$console" -serial chardev:con0 \
    -monitor unix:"$RUNTIME/monitor.sock",server=on,wait=off \
    "${GUI_ARGS[@]}" "${REBOOT_ARGS[@]}" \
    >"$RUNTIME/qemu.log" 2>&1 &
  QEMU_PID=$!
  echo "$QEMU_PID $DRIVE_PID" >"$RUNTIME/pids"
}

# The power cut: CPU, RAM and the drive's volatile cache die at the same instant.
power_cut() {
  kill -9 ${DRIVE_PID:+"$DRIVE_PID"} ${QEMU_PID:+"$QEMU_PID"} 2>/dev/null || true
  [[ -n $QEMU_PID ]] && { wait "$QEMU_PID" 2>/dev/null || true; }
  [[ -n $DRIVE_PID ]] && { wait "$DRIVE_PID" 2>/dev/null || true; }
  DRIVE_PID=""; QEMU_PID=""; rm -f "$RUNTIME/pids"
}

# Orderly power-off: guest shuts down, then the drive writes its cache back.
power_off_clean() {
  ssh_vm sudo systemctl poweroff >/dev/null 2>&1 || true
  local _; for _ in $(seq 180); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 1; done
  kill -0 "$QEMU_PID" 2>/dev/null && die "VM did not power off"
  wait "$QEMU_PID" 2>/dev/null || true
  if [[ -n $DRIVE_PID ]]; then kill -TERM "$DRIVE_PID"; wait "$DRIVE_PID" 2>/dev/null || true; fi
  DRIVE_PID=""; QEMU_PID=""; rm -f "$RUNTIME/pids"; sync
}

# Wait for the boot outcome; prints OK | FAIL | TIMEOUT | DIED.
wait_boot() {
  local console=$1 timeout=$2 t0=$SECONDS
  while (( SECONDS - t0 < timeout )); do
    if grep -Eaq "$FAIL_RE" "$console" 2>/dev/null; then sleep 8; echo FAIL; return; fi
    if ssh_vm true 2>/dev/null; then echo OK; return; fi
    kill -0 "$QEMU_PID" 2>/dev/null || { echo DIED; return; }
    sleep 3
  done
  echo TIMEOUT
}

###############################################################################
#  SIMULATED DRIVE (embedded NBD server, Python 3 stdlib only)
###############################################################################

write_fakedrive() {
  mkdir -p "$RUNTIME"
  cat >"$FAKEDRIVE" <<'PY'
#!/usr/bin/env python3
"""fakedrive - NBD server that behaves like an SSD with a volatile write cache.

Writes are acknowledged once they are in an in-memory cache (4 KiB blocks). The
drive writes cached blocks back to the media file on its own schedule: on cache
overflow (down to 95%), and a background drain of --drain-pct % per second.
Writeback order is random (or fifo), like an FTL that does not preserve order.

  honest: FLUSH writes the whole cache back before it is acknowledged; FUA writes
          go straight to the media.
  lying : FLUSH and FUA are acknowledged and ignored.

SIGKILL = power cut (cache lost). SIGTERM = orderly shutdown (cache written back).
SIGUSR1 = log stats now (the script does this right before a cut).
"""
import argparse, os, random, signal, socket, struct, threading, time

BS = 4096
IHAVEOPT = 0x49484156454F5054
OPT_REPLY = 0x3E889045565A9
REQ_MAGIC, REPLY_MAGIC = 0x25609513, 0x67446698
OPT_EXPORT_NAME, OPT_ABORT, OPT_INFO, OPT_GO = 1, 2, 6, 7
REP_ACK, REP_INFO, REP_ERR_UNSUP = 1, 3, (1 << 31) | 1
READ, WRITE, DISC, FLUSH, TRIM, WRITE_ZEROES = 0, 1, 2, 3, 4, 6
FLAG_FUA = 1
TX_FLAGS = 1 | 4 | 8 | 32 | 64   # HAS_FLAGS SEND_FLUSH SEND_FUA SEND_TRIM SEND_WRITE_ZEROES


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


class Drive:
    def __init__(self, path, mode, cache_mb, drain_pct, order):
        self.fd = os.open(path, os.O_RDWR)
        self.size = os.fstat(self.fd).st_size
        self.mode, self.order, self.drain_pct = mode, order, drain_pct
        self.max_blocks = cache_mb * 1024 * 1024 // BS
        self.cache = {}                 # block -> bytes, not yet on media
        self.lock = threading.Lock()
        self.st = dict(writes=0, wbytes=0, on_media=0, flushes=0, fua=0)

    def _to_media(self, blocks):
        for b in sorted(blocks):
            d = self.cache.pop(b, None)
            if d is not None:
                os.pwrite(self.fd, d, b * BS)
                self.st["on_media"] += BS

    def _pick(self, n):
        keys = list(self.cache)
        return keys[:n] if self.order == "fifo" else random.sample(keys, min(n, len(keys)))

    def _evict_if_full(self):
        over = len(self.cache) - self.max_blocks
        if over > 0:
            self._to_media(self._pick(over + self.max_blocks // 20))

    def drain_tick(self):
        with self.lock:
            n = len(self.cache) * self.drain_pct // 100
            if n:
                self._to_media(self._pick(n))

    def writeback_all(self):
        self._to_media(list(self.cache))

    def stats(self):
        s = self.st
        return (f"cache={len(self.cache) * BS >> 20}MiB acked={s['wbytes'] >> 20}MiB "
                f"on_media={s['on_media'] >> 20}MiB writes={s['writes']} flushes={s['flushes']} "
                f"fua={s['fua']} mode={self.mode}")

    def read(self, off, n):
        buf = bytearray(os.pread(self.fd, n, off))
        buf.extend(bytes(n - len(buf)))
        if self.cache:
            for b in range(off // BS, (off + n - 1) // BS + 1):
                d = self.cache.get(b)
                if d is not None:
                    s, e = max(off, b * BS), min(off + n, b * BS + BS)
                    buf[s - off:e - off] = d[s - b * BS:e - b * BS]
        return buf

    def _block(self, b):
        d = self.cache.get(b)
        if d is not None:
            return bytearray(d)
        d = bytearray(os.pread(self.fd, BS, b * BS))
        d.extend(bytes(BS - len(d)))
        return d

    def write(self, off, data, fua):
        mv, end, pos = memoryview(data), off + len(data), off
        while pos < end:
            b = pos // BS
            s = pos - b * BS
            k = min(BS - s, end - pos)
            if k == BS:
                blk = bytes(mv[pos - off:pos - off + BS])
            else:
                blk = self._block(b)
                blk[s:s + k] = mv[pos - off:pos - off + k]
                blk = bytes(blk)
            self.cache.pop(b, None)     # re-insert so fifo order = age of last write
            self.cache[b] = blk
            pos += k
        self.st["writes"] += 1
        self.st["wbytes"] += len(data)
        if fua:
            self.st["fua"] += 1
            if self.mode == "honest":
                self._to_media(range(off // BS, (end - 1) // BS + 1))
        self._evict_if_full()

    def flush(self):
        self.st["flushes"] += 1
        if self.mode == "honest":
            self.writeback_all()


def recvall(c, n):
    buf = bytearray(n)
    mv, got = memoryview(buf), 0
    while got < n:
        k = c.recv_into(mv[got:], n - got)
        if not k:
            raise ConnectionError("client closed")
        got += k
    return buf


def handshake(c, size):
    c.sendall(b"NBDMAGIC" + struct.pack(">QH", IHAVEOPT, 1 | 2))
    (cflags,) = struct.unpack(">I", recvall(c, 4))
    while True:
        magic, opt, ln = struct.unpack(">QII", recvall(c, 16))
        if ln:
            recvall(c, ln)
        if magic != IHAVEOPT:
            raise ConnectionError("bad option magic")
        if opt == OPT_EXPORT_NAME:
            c.sendall(struct.pack(">QH", size, TX_FLAGS) + (b"" if cflags & 2 else bytes(124)))
            return
        if opt in (OPT_INFO, OPT_GO):
            info = struct.pack(">HQH", 0, size, TX_FLAGS)
            c.sendall(struct.pack(">QIII", OPT_REPLY, opt, REP_INFO, len(info)) + info)
            c.sendall(struct.pack(">QIII", OPT_REPLY, opt, REP_ACK, 0))
            if opt == OPT_GO:
                return
        elif opt == OPT_ABORT:
            raise ConnectionError("client aborted")
        else:
            c.sendall(struct.pack(">QIII", OPT_REPLY, opt, REP_ERR_UNSUP, 0))


def serve(c, d):
    handshake(c, d.size)
    while True:
        magic, flags, typ, handle, off, n = struct.unpack(">IHHQQI", recvall(c, 28))
        if magic != REQ_MAGIC:
            raise ConnectionError("bad request magic")
        data = recvall(c, n) if typ == WRITE else None
        err, payload = 0, b""
        if typ in (READ, WRITE, WRITE_ZEROES) and off + n > d.size:
            err = 22
        elif typ == READ:
            with d.lock:
                payload = d.read(off, n)
        elif typ == WRITE:
            with d.lock:
                d.write(off, data, flags & FLAG_FUA)
        elif typ == WRITE_ZEROES:
            with d.lock:
                p = off
                while p < off + n:
                    k = min(1 << 20, off + n - p)
                    d.write(p, bytes(k), flags & FLAG_FUA)
                    p += k
        elif typ == FLUSH:
            with d.lock:
                d.flush()
        elif typ == TRIM:
            pass                        # advisory
        elif typ == DISC:
            return
        else:
            err = 22
        c.sendall(struct.pack(">IIQ", REPLY_MAGIC, err, handle) + bytes(payload))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", required=True)
    ap.add_argument("--file", required=True)
    ap.add_argument("--mode", choices=["honest", "lying"], required=True)
    ap.add_argument("--cache-mb", type=int, default=256)
    ap.add_argument("--drain-pct", type=int, default=2)
    ap.add_argument("--order", choices=["random", "fifo"], default="random")
    ap.add_argument("--stats-every", type=float, default=10.0)
    a = ap.parse_args()
    d = Drive(a.file, a.mode, a.cache_mb, a.drain_pct, a.order)

    def orderly(*_):
        with d.lock:
            d.writeback_all()
        os.fsync(d.fd)
        log("orderly shutdown, cache written back: " + d.stats())
        os._exit(0)
    signal.signal(signal.SIGTERM, orderly)
    signal.signal(signal.SIGUSR1, lambda *_: log("STATS " + d.stats()))

    def background():
        last = time.time()
        while True:
            time.sleep(1)
            d.drain_tick()
            if time.time() - last >= a.stats_every:
                last = time.time()
                log("stats " + d.stats())
    threading.Thread(target=background, daemon=True).start()

    if os.path.exists(a.socket):
        os.unlink(a.socket)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(a.socket)
    srv.listen(1)
    log(f"fakedrive mode={a.mode} cache={a.cache_mb}MiB drain={a.drain_pct}%/s order={a.order}")
    while True:
        c, _ = srv.accept()
        try:
            serve(c, d)
        except ConnectionError as e:
            log(f"connection ended: {e}")
        finally:
            c.close()


main()
PY
}

###############################################################################
#  1. GOLDEN IMAGE
#     RHCOS qemu image -> raw disk -> first boot with Ignition (direct I/O, no
#     fakedrive) -> clean power-off -> golden.raw. Every cycle starts from it.
###############################################################################

# Guest-side load: what kubelet/CRI-O was doing on the DPU when it was cut.
guest_load_script() {
  cat <<'LOAD'
#!/bin/bash
# image unpack storm + fsync'd small-file churn + a streaming writer
set -u
D=/var/stress; mkdir -p "$D"; cd "$D" || exit 1
WORKERS=${WORKERS:-6}
# live status on the VM screen (tty1), for --gui
( exec >/dev/tty1 2>&1; printf '\033[2J\033[H'
  printf '\n  \033[1;33m*** XFS power-cut test: heavy disk load running ***\033[0m\n'
  printf '  the power will be cut without warning\n\n'
  t0=$SECONDS
  while :; do
    printf '  t+%3ss  dirty+writeback=%5s MiB  images=%s  files=%s\n' "$((SECONDS - t0))" \
      "$(awk '/^(Dirty|Writeback):/{s+=$2} END{print int(s/1024)}' /proc/meminfo)" \
      "$(podman images -q 2>/dev/null | wc -l)" "$(find "$D" -type f 2>/dev/null | wc -l)"
    sleep 2
  done ) &
( while :; do
    for f in /var/mnt/imgs/*.tar; do podman load -q -i "$f" >/dev/null 2>&1; done
    podman rmi -a -f >/dev/null 2>&1
  done ) &
for w in $(seq "$WORKERS"); do
  ( mkdir -p "w$w"; i=0
    while :; do
      i=$((i + 1)); f="w$w/f$((i % 3000))"
      head -c $(( (RANDOM % 64 + 1) * 4096 )) /dev/urandom >"$f.tmp"
      sync "$f.tmp"
      mv -f "$f.tmp" "$f"
      (( i % 5 == 0 ))  && rm -f "w$w/f$(( (i * 7919) % 3000 ))"
      (( i % 11 == 0 )) && ln -f "$f" "w$w/h$((i % 300))" 2>/dev/null
    done ) &
done
( while :; do dd if=/dev/zero of=big bs=1M count=768 conv=fsync status=none; rm -f big; done ) &
wait
LOAD
}

make_ignition() {
  local pwhash=""
  [[ -n $CORE_PASSWORD ]] && pwhash=$(openssl passwd -6 "$CORE_PASSWORD")
  PUB=$(cat "$KEY.pub") PWHASH=$pwhash SERIAL_TTY=$SERIAL_TTY LOAD_SH=$(guest_load_script) \
    python3 - "$IGN" <<'PY'
import base64, json, os, sys
def data(s): return "data:;base64," + base64.b64encode(s.encode()).decode()
user = {"name": "core", "sshAuthorizedKeys": [os.environ["PUB"]]}
if os.environ["PWHASH"]:
    user["passwordHash"] = os.environ["PWHASH"]
mount = ("[Unit]\nDescription=Container image archives for the load (read-only)\n"
         "[Mount]\nWhat=/dev/disk/by-label/imgs\nWhere=/var/mnt/imgs\nType=ext4\nOptions=ro\n"
         "[Install]\nWantedBy=multi-user.target\n")
cfg = {
  "ignition": {"version": "3.4.0"},
  # Kernel messages go to every console. /dev/console (systemd, emergency shell) is
  # the LAST console= argument, and it must be the screen so --gui shows the whole
  # failure. The x86_64 image already ships "console=tty0 console=ttyS0,115200n8"
  # (serial last), and Ignition only appends arguments that are missing, so drop
  # tty0 and append tty1 (the VT the screen shows at boot) at the end.
  "kernelArguments": {
    "shouldExist": [f"console={os.environ['SERIAL_TTY']},115200n8", "console=tty1"],
    "shouldNotExist": ["console=tty0"],
  },
  "passwd": {"users": [user]},
  "storage": {"files": [{"path": "/etc/xfs-load/load.sh", "mode": 0o755,
                         "contents": {"source": data(os.environ["LOAD_SH"] + "\n")}}]},
  "systemd": {"units": [{"name": "var-mnt-imgs.mount", "enabled": True, "contents": mount}]},
}
json.dump(cfg, open(sys.argv[1], "w"), indent=1)
PY
}

fetch_rhcos() {
  [[ -f $RHCOS_QCOW ]] && return
  local name sum
  read -r sum name < <(curl -sSfL "$RHCOS_URL/sha256sum.txt" |
                       awk -v a="$ARCH" '$2 ~ "^rhcos-4.*-qemu\\." a "\\.qcow2\\.gz$" {print; exit}')
  [[ -n ${name:-} ]] || die "no qemu image for $ARCH in $RHCOS_URL"
  log "downloading $name"
  curl -sSfL -o "$RHCOS_QCOW.gz" "$RHCOS_URL/$name"
  echo "$sum  $RHCOS_QCOW.gz" | sha256sum -c --quiet - || die "checksum mismatch for $name"
  gunzip -f "$RHCOS_QCOW.gz"
}

build_load_images_disk() {
  [[ -f $IMGDISK ]] && return
  log "fetching ${#LOAD_IMAGES[@]} $CONTAINER_ARCH container images for the guest load"
  local src=$ADIR/load-images.d i=0 ref
  rm -rf "$src"; mkdir -p "$src"
  for ref in "${LOAD_IMAGES[@]}"; do
    i=$((i + 1))
    skopeo copy -q --remove-signatures --override-arch "$CONTAINER_ARCH" \
      "docker://$ref" "oci-archive:$src/img$i.tar:${ref##*/}"
  done
  mkfs.ext4 -q -F -L imgs -d "$src" "$IMGDISK" "$(( $(du -sm "$src" | cut -f1) + 256 ))M"
  rm -rf "$src"
}

cmd_golden() {
  need python3 curl skopeo mkfs.ext4 qemu-img ssh-keygen openssl
  mkdir -p "$ADIR" "$RUNTIME" "$WORKDIR/runs"
  write_fakedrive
  fetch_rhcos
  build_load_images_disk
  [[ -f $KEY ]] || ssh-keygen -q -t ed25519 -N '' -C xfs-powercut -f "$KEY"
  make_ignition

  log "building a $DISK_SIZE raw disk from $(basename "$RHCOS_QCOW")"
  rm -f "$DISK"
  qemu-img convert -O raw "$RHCOS_QCOW" "$DISK"
  qemu-img resize -q -f raw "$DISK" "$DISK_SIZE"

  log "first boot with Ignition (direct I/O; Ignition reboots once to apply kernel arguments)"
  local console=$ADIR/golden-console.log
  : >"$console"
  start_drive direct /dev/null
  REBOOT_ARGS=()
  start_vm direct "$console"
  REBOOT_ARGS=(-no-reboot)
  local r; r=$(wait_boot "$console" 900)
  [[ $r == OK ]] || { power_cut; die "first boot: $r (see $console)"; }
  ssh_vm 'findmnt -no SOURCE,FSTYPE,OPTIONS /sysroot; ls /var/mnt/imgs; rpm-ostree status --booted | sed -n 3,5p' >&2
  ssh_vm 'findmnt -no FSTYPE /sysroot' | grep -qx xfs || { power_cut; die "root is not XFS"; }
  ssh_vm 'ls /var/mnt/imgs/*.tar >/dev/null' || { power_cut; die "load-image disk not mounted in the guest"; }
  ssh_vm 'sudo xfs_info /sysroot' >"$ADIR/golden-xfs_info.txt" 2>&1 || true
  power_off_clean
  reflink_copy "$DISK" "$GOLDEN"
  log "golden image ready: $GOLDEN"
}

###############################################################################
#  2. DAMAGE — POWER-CUT CAMPAIGN
#     per cycle: golden -> boot -> load -> wait -> POWER CUT -> boot -> classify
###############################################################################

classify_ok_boot() {   # sets RESULT/DETAIL from a boot that reached ssh
  local cd=$1
  # Corruption can surface after the mount, when damaged metadata is first read:
  # give the boot time to settle and walk the filesystem tree once.
  sleep 20
  ssh_vm 'sudo find / -xdev -printf "" 2>/dev/null; sudo podman images -q >/dev/null 2>&1; true' || true
  ssh_vm 'sudo journalctl -k -b --no-pager | grep -iE "xfs|recovery"' >"$cd/post-kernel-xfs.txt" 2>&1 || true
  grep -Ea "$FAIL_RE" "$cd/console-post.log" | tr -d '\r' >>"$cd/post-kernel-xfs.txt" || true
  ssh_vm 'sudo podman images -q | wc -l; sudo podman system check 2>&1 | tail -20' >"$cd/post-podman.txt" 2>&1 || true
  if grep -Eaq "$FAIL_RE" "$cd/post-kernel-xfs.txt"; then
    RESULT=MOUNTED_WITH_ERRORS
    DETAIL=$(grep -Eam1 "$FAIL_RE" "$cd/post-kernel-xfs.txt" | sed 's/.*kernel: //' | cut -c1-120)
  elif grep -q 'Ending recovery' "$cd/post-kernel-xfs.txt"; then
    RESULT=OK; DETAIL="log replay ok"
  else
    RESULT=OK; DETAIL="clean mount"
  fi
}

cmd_run() {
  local cycles=${1:-$CYCLES}
  [[ -f $GOLDEN ]] || die "no golden image for $ARCH — run: $0 --arch $ARCH --setup"
  [[ -f $RUNTIME/pids ]] && die "a VM from this script may still be running — run: $0 --clean"
  write_fakedrive
  local run; run=$WORKDIR/runs/$(date -u +%Y%m%dT%H%M%SZ)-$ARCH-$DRIVE
  mkdir -p "$run"; ln -sfn "$run" "$WORKDIR/runs/latest"
  {
    echo "arch=$ARCH drive=$DRIVE cache=${CACHE_MB}MiB drain=${DRAIN_PCT}%/s order=$EVICT_ORDER cycles=$cycles"
    echo "load=${LOAD_MIN}-${LOAD_MAX}s workers=$LOAD_WORKERS reset_each_cycle=$RESET_EACH_CYCLE vm=${VM_CPUS}cpu/${VM_MEM_MB}MiB"
    echo "qemu=$("$QEMU" --version | head -1)"
  } >"$run/params.txt"
  printf 'cycle\tload_s\tguest_dirty_MiB\tdrive_cache_MiB\tresult\tdetail\n' >"$run/results.tsv"
  trap 'power_cut; warn "interrupted"; exit 130' INT TERM
  [[ $RESET_EACH_CYCLE == 1 ]] || reflink_copy "$GOLDEN" "$DISK"
  log "campaign: $cycles cycles, arch=$ARCH drive=$DRIVE → $run"

  local keep_disk=$KEEP_FAILED_DISK
  if [[ $keep_disk == auto ]]; then
    if has_reflink; then keep_disk=1; else keep_disk=0
      log "no reflinks on $WORKDIR: broken disks are not kept (KEEP_FAILED_DISK=1 to force)"
    fi
  fi
  local c fails=0
  for ((c = 1; c <= cycles; c++)); do
    local cd; cd=$run/c$(printf %02d "$c"); mkdir -p "$cd"
    [[ $RESET_EACH_CYCLE == 1 ]] && reflink_copy "$GOLDEN" "$DISK"

    # boot and confirm a clean starting point
    start_drive "$DRIVE" "$cd/drive-pre.log"; start_vm "$DRIVE" "$cd/console-pre.log"
    local r; r=$(wait_boot "$cd/console-pre.log" "$BOOT_TIMEOUT")
    if [[ $r != OK ]]; then
      warn "c$c: pre-cut boot $r"
      printf '%d\t-\t-\t-\tPRE_%s\tsee console-pre.log\n' "$c" "$r" >>"$run/results.tsv"
      power_cut; reflink_copy "$GOLDEN" "$DISK"; continue
    fi

    # load
    ssh_vm "sudo systemd-run --quiet --unit xfs-load --setenv=WORKERS=$LOAD_WORKERS /bin/bash /etc/xfs-load/load.sh"
    local secs=$(( LOAD_MIN + RANDOM % (LOAD_MAX - LOAD_MIN + 1) ))
    log "c$c: load running, power cut in ${secs}s"
    sleep "$secs"
    local dirty cache
    dirty=$(ssh_vm "awk '/^(Dirty|Writeback):/{s+=\$2} END{print int(s/1024)}' /proc/meminfo" 2>/dev/null || echo "?")
    ssh_vm 'sudo podman images -q | wc -l; df -h /var | tail -1' >"$cd/pre-cut-state.txt" 2>&1 || true

    # POWER CUT
    [[ -n $DRIVE_PID ]] && { kill -USR1 "$DRIVE_PID" 2>/dev/null || true; sleep 0.3; }
    power_cut
    cache=$(grep -o 'STATS cache=[0-9]*' "$cd/drive-pre.log" | tail -1 | grep -o '[0-9]*$' || true)
    log "c$c: ⚡ POWER CUT  guest dirty+writeback=${dirty}MiB  acked-but-not-on-media=${cache:-0}MiB"
    sleep 2

    # boot after the cut, with an empty drive cache
    start_drive "$DRIVE" "$cd/drive-post.log"; start_vm "$DRIVE" "$cd/console-post.log"
    r=$(wait_boot "$cd/console-post.log" "$BOOT_TIMEOUT")
    RESULT=$r; DETAIL=""
    [[ $r != OK ]] && hold_for_viewer "$c"
    if [[ $r == OK ]]; then
      classify_ok_boot "$cd"
    else
      DETAIL=$(grep -Eam1 'LSN|CRC error|recovery failed|corruption|Failed to mount' "$cd/console-post.log" |
               tr -d '\r' | sed 's/^\[ *[0-9.]*\] //' | cut -c1-140)
    fi
    power_cut

    if [[ $RESULT != OK ]]; then
      fails=$((fails + 1))
      warn "c$c: ✗ $RESULT  $DETAIL"
      [[ $keep_disk == 1 ]] && reflink_copy "$DISK" "$cd/disk-after-cut.raw"   # evidence
      [[ $RESET_EACH_CYCLE == 1 ]] || reflink_copy "$GOLDEN" "$DISK"
    else
      log "c$c: ✓ root mounted ($DETAIL)"
    fi
    printf '%d\t%d\t%s\t%s\t%s\t%s\n' "$c" "$secs" "$dirty" "${cache:--}" "$RESULT" "$DETAIL" >>"$run/results.tsv"
    [[ $RESULT != OK && $STOP_ON_FAIL == 1 ]] && { warn "stop-on-fail"; break; }
  done
  trap - INT TERM
  cmd_summary "$run"
}

# With --gui, leave the failed boot on screen until the viewer is done with it.
hold_for_viewer() {
  [[ $GUI == none ]] && return
  warn "c$1: root did not mount — the VM is left running so you can look at it"
  if [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; then
    read -r -p "    press Enter to power it off and continue... " _ </dev/tty || true
  else
    warn "    (no terminal; holding 120s)"; sleep 120
  fi
}

cmd_summary() {
  local run=${1:-$WORKDIR/runs/latest}
  [[ -f $run/results.tsv ]] || die "no results in $run"
  echo; cat "$run/params.txt"; echo
  column -t -s $'\t' "$run/results.tsv"; echo
  awk -F'\t' 'NR>1 {n++; if ($5=="OK") ok++; else bad++}
              END {printf "cycles=%d  root mounted=%d  root failed=%d\n", n, ok, bad}' "$run/results.tsv"
  echo "evidence: $run"
}

cmd_boot() {
  [[ -f $DISK ]] || die "no disk — run --setup first"
  write_fakedrive
  local console=$RUNTIME/boot-console.log; : >"$console"
  start_drive "$DRIVE" "$RUNTIME/boot-drive.log"
  start_vm "$DRIVE" "$console"
  log "VM up (drive=$DRIVE). ssh: ssh -i $KEY -p $SSH_PORT core@127.0.0.1"
  log "Ctrl-C = power cut"
  trap 'power_cut; echo; warn "⚡ power cut"; exit 0' INT TERM
  tail -n +1 -f "$console" &
  wait "$QEMU_PID" || true
  kill %1 2>/dev/null || true
  power_cut
}

cmd_clean() {
  # shellcheck disable=SC2046  # the pid file holds two words on purpose
  [[ -f $RUNTIME/pids ]] && { kill -9 $(cat "$RUNTIME/pids") 2>/dev/null || true; rm -f "$RUNTIME/pids"; }
  pkill -9 -f -- '-name xfs-powercut' 2>/dev/null || true
  pkill -9 -f -- "fakedrive.py --socket $SOCK" 2>/dev/null || true
  log "cleaned"
}

###############################################################################
#  CLI
###############################################################################

usage() { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }

CMD="" ARGS=()
while (($#)); do
  case $1 in
    --arch)          ARCH=$2; shift 2 ;;
    --arch=*)        ARCH=${1#*=}; shift ;;
    --drive)         DRIVE=$2; shift 2 ;;
    --drive=*)       DRIVE=${1#*=}; shift ;;
    --gui)           GUI=$2; shift 2 ;;
    --gui=*)         GUI=${1#*=}; shift ;;
    --cache-mb)      CACHE_MB=$2; shift 2 ;;
    --workdir)       WORKDIR=$2; shift 2 ;;
    --stop-on-fail)  STOP_ON_FAIL=1; shift ;;
    --keep-disk)     RESET_EACH_CYCLE=0; shift ;;
    -h|--help)       usage 0 ;;
    --setup|setup|golden)  CMD=setup; shift ;;
    --run|run)             CMD=run; shift ;;
    --boot|boot)           CMD=boot; shift ;;
    --summary|summary)     CMD=summary; shift ;;
    --clean|clean)         CMD=clean; shift ;;
    *)               ARGS+=("$1"); shift ;;
  esac
done
[[ $DRIVE =~ ^(lying|honest|direct)$ ]] || die "--drive must be lying, honest or direct"
[[ $GUI =~ ^(none|sdl|gtk|vnc)$ ]] || die "--gui must be none, sdl, gtk or vnc"
[[ -n $CMD ]] || usage 2
apply_arch_settings

case $CMD in
  setup)        cmd_golden ;;
  run)          cmd_run "${ARGS[0]:-$CYCLES}" ;;
  boot)         cmd_boot ;;
  summary)      cmd_summary "${ARGS[0]:-}" ;;
  clean)        cmd_clean ;;
esac
