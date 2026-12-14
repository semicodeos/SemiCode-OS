#!/bin/bash
# Boot a SemiCode OS ISO in QEMU and run the in-image self-test.
#
#   ./scripts/boot-test.sh [ISO]      (default: builds/amd64/*.iso)
#
# The kernel, initrd and boot options are taken from the ISO's GRUB live
# entry and booted directly, adding semicode.selftest=1 to the command line, which starts
# semicode-selftest.service inside the live session. It runs the BUILDING.md
# checklist, prints results to the serial console and powers off. This
# script captures the serial log and exits 0 only if every check passed.
#
# Note: direct kernel boot skips GRUB, so this tests the live system, not
# the ISO's bootloader.
#
# Environment:
#   BOOT_TEST_TIMEOUT   seconds before giving up (default: 1200 with KVM,
#                       3600 without)
#   BOOT_TEST_MEMORY    guest RAM in MiB (default: 4096)
#   BOOT_TEST_CPUS      guest CPUs (default: 2)
#   BOOT_TEST_LOG       serial log path (default: builds/boot-test/serial.log)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

ISO="${1:-}"
if [ -z "$ISO" ]; then
    ISO=$(find "${PROJECT_ROOT}/builds/amd64" -maxdepth 1 -name '*.iso' -print -quit 2>/dev/null || true)
fi
if [ -z "$ISO" ] || [ ! -f "$ISO" ]; then
    echo "Error: no ISO found. Usage: $0 path/to/semicode-os.iso" >&2
    exit 2
fi

for tool in qemu-system-x86_64 xorriso; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: $tool is required (apt install qemu-system-x86 xorriso)" >&2
        exit 2
    fi
done

LOG="${BOOT_TEST_LOG:-${PROJECT_ROOT}/builds/boot-test/serial.log}"
MEMORY="${BOOT_TEST_MEMORY:-4096}"
CPUS="${BOOT_TEST_CPUS:-2}"
mkdir -p "$(dirname "$LOG")"
: >"$LOG"

WORK=$(mktemp -d)
QEMU_PID=""
# shellcheck disable=SC2317,SC2329  # invoked via trap
cleanup() {
    if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "==> ISO: $ISO"

# Boot exactly what the ISO's GRUB live entry boots: take the kernel, initrd
# and kernel options from the first linux/initrd lines in /boot/grub/grub.cfg.
if ! xorriso -osirrox on -indev "$ISO" -extract /boot/grub/grub.cfg "$WORK/grub.cfg" >/dev/null 2>&1; then
    echo "Error: /boot/grub/grub.cfg not found in the ISO. Top-level contents:" >&2
    xorriso -indev "$ISO" -lsd '/*' 2>/dev/null >&2 || true
    exit 1
fi
LINUX_LINE=$(grep -m1 -E '^[[:space:]]*linux[[:space:]]' "$WORK/grub.cfg" || true)
INITRD_LINE=$(grep -m1 -E '^[[:space:]]*initrd[[:space:]]' "$WORK/grub.cfg" || true)
read -r _ KERNEL_PATH GRUB_ARGS <<<"$LINUX_LINE" || true
read -r _ INITRD_PATH _ <<<"$INITRD_LINE" || true
if [ -z "${KERNEL_PATH:-}" ] || [ -z "${INITRD_PATH:-}" ]; then
    echo "Error: no linux/initrd lines in the ISO's /boot/grub/grub.cfg:" >&2
    cat "$WORK/grub.cfg" >&2
    exit 1
fi

# Keep GRUB's options, minus the splash screen and anything that needs GRUB
# variables (e.g. findiso=${iso_path}).
BOOT_ARGS=""
for arg in ${GRUB_ARGS:-}; do
    case "$arg" in
        quiet|splash|---|*'$'*) ;;
        *) BOOT_ARGS="${BOOT_ARGS:+$BOOT_ARGS }$arg" ;;
    esac
done

echo "==> Kernel: $KERNEL_PATH  Initrd: $INITRD_PATH"
echo "==> GRUB boot options: ${BOOT_ARGS:-(none)}"
if ! xorriso -osirrox on -indev "$ISO" \
        -extract "$KERNEL_PATH" "$WORK/vmlinuz" \
        -extract "$INITRD_PATH" "$WORK/initrd" >/dev/null 2>&1; then
    echo "Error: could not extract $KERNEL_PATH / $INITRD_PATH from the ISO" >&2
    exit 1
fi
chmod u+w "$WORK/vmlinuz" "$WORK/initrd"

ACCEL=(-accel tcg -cpu max)
DEFAULT_TIMEOUT=3600
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL=(-accel kvm -cpu host)
    DEFAULT_TIMEOUT=1200
    echo "==> Using KVM acceleration"
else
    echo "==> /dev/kvm not available: using software emulation (much slower)"
fi
TIMEOUT="${BOOT_TEST_TIMEOUT:-$DEFAULT_TIMEOUT}"

# noprompt: don't wait for "remove the disc and press ENTER" at poweroff.
# panic=10: reboot on kernel panic, which -no-reboot turns into QEMU exiting.
APPEND="${BOOT_ARGS} noprompt panic=10 console=tty0 console=ttyS0,115200n8 \
semicode.selftest=1 semicode.selftest.poweroff=1 systemd.show_status=1"

echo "==> Booting (timeout ${TIMEOUT}s, ${MEMORY} MiB, ${CPUS} CPUs); serial log: $LOG"
qemu-system-x86_64 \
    "${ACCEL[@]}" \
    -m "$MEMORY" -smp "$CPUS" \
    -kernel "$WORK/vmlinuz" -initrd "$WORK/initrd" -append "$APPEND" \
    -drive "file=${ISO},media=cdrom,readonly=on" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -display none -vga std \
    -serial "file:${LOG}" -monitor none \
    -no-reboot &
QEMU_PID=$!

# Wait for QEMU to exit (the self-test powers off) or for the result line.
START=$SECONDS
RESULT_SEEN_AT=""
while kill -0 "$QEMU_PID" 2>/dev/null; do
    # Fail fast if the boot is clearly dead rather than waiting for the timeout.
    if grep -qE 'Kernel panic - not syncing|\(initramfs\) ?$|BusyBox .* built-in shell|Unable to find a medium containing a live file system|skipping semicode-selftest\.service' "$LOG"; then
        echo "==> Boot failed (kernel panic, live medium not found, initramfs shell, or self-test unit skipped); stopping QEMU"
        break
    fi
    if [ -z "$RESULT_SEEN_AT" ] && grep -q 'SEMICODE-SELFTEST-RESULT:' "$LOG"; then
        RESULT_SEEN_AT=$SECONDS
        echo "==> Self-test finished after $((SECONDS - START))s; waiting for poweroff"
    fi
    # Give the guest 120s to power off after reporting, then stop it.
    if [ -n "$RESULT_SEEN_AT" ] && [ $((SECONDS - RESULT_SEEN_AT)) -ge 120 ]; then
        echo "==> Guest did not power off; stopping QEMU"
        break
    fi
    if [ $((SECONDS - START)) -ge "$TIMEOUT" ]; then
        echo "==> Timed out after ${TIMEOUT}s"
        break
    fi
    sleep 5
done
if kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
fi
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""

# Serial output uses CRLF line endings.
RESULTS=$(tr -d '\r' <"$LOG" | grep -E '^SEMICODE-SELFTEST' || true)

echo
echo "================ Self-test results ================"
if [ -n "$RESULTS" ]; then
    printf '%s\n' "$RESULTS"
else
    echo "(no self-test output)"
fi
echo "==================================================="

if printf '%s\n' "$RESULTS" | grep -q '^SEMICODE-SELFTEST-RESULT: PASS'; then
    echo "Boot test PASSED"
    exit 0
fi

echo "Boot test FAILED"
if ! printf '%s\n' "$RESULTS" | grep -qE '^SEMICODE-SELFTEST(-START|-INFO|:)'; then
    echo "The self-test never started. Last 60 lines of the serial log:"
    tr -d '\r' <"$LOG" | tail -n 60
fi
exit 1
