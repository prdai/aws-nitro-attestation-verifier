#!/bin/sh
# Entrypoint for the local QEMU enclave runtime container.
#
# Starts vhost-device-vsock, then boots the EIF under QEMU's nitro-enclave
# machine type. The daemon exposes two unix sockets in /vsock (bind-mounted
# to the host):
#   vhost.sock - vhost-user control channel consumed by QEMU
#   vm.sock    - hybrid vsock endpoint; the relay connects here and sends
#                "CONNECT <port>" to reach the enclave's vsock listener
set -eu

EIF_PATH="${EIF_PATH:-/eif/enclave.eif}"
GUEST_CID="${GUEST_CID:-16}"
ENCLAVE_PORT="${ENCLAVE_PORT:-5000}"
ENCLAVE_MEMORY="${ENCLAVE_MEMORY:-1024M}"
VSOCK_DIR="${VSOCK_DIR:-/vsock}"

rm -f "$VSOCK_DIR/vhost.sock"

# The EIF bootstrap init connects to CID 3 port 9000, sends a heartbeat byte
# (0xB7), and exits unless it is echoed back (nitro-cli normally answers).
# With forward-cid=1 the daemon redirects guest-initiated connections to the
# host's AF_VSOCK loopback, so an echo listener there stands in for
# nitro-cli. Requires the vsock_loopback kernel module on the host and a
# container run with AF_VSOCK allowed (see Makefile local-enclave-run).
socat "VSOCK-LISTEN:9000,fork" EXEC:cat &
HEARTBEAT_PID=$!

# forward-listen exposes the enclave's vsock port on the host loopback
# (CID 1), which is where the relay connects. AF_VSOCK is kernel-global, so
# listeners inside this container are visible to host processes.
vhost-device-vsock \
  --vm "guest-cid=${GUEST_CID},forward-cid=1,forward-listen=${ENCLAVE_PORT},socket=${VSOCK_DIR}/vhost.sock" &
VHOST_PID=$!
trap 'kill $VHOST_PID $HEARTBEAT_PID 2>/dev/null || true' EXIT

# Wait for the vhost-user socket before starting QEMU.
for _ in $(seq 1 50); do
  [ -S "${VSOCK_DIR}/vhost.sock" ] && break
  sleep 0.1
done

if [ -c /dev/kvm ]; then
  ACCEL="--enable-kvm -cpu host"
else
  echo "WARNING: /dev/kvm not available, falling back to TCG emulation (slow)" >&2
  ACCEL="-cpu max"
fi

exec qemu-system-x86_64 \
  -M nitro-enclave,vsock=chid,id=local-enclave \
  -chardev "socket,id=chid,path=${VSOCK_DIR}/vhost.sock" \
  -kernel "$EIF_PATH" \
  -m "$ENCLAVE_MEMORY" \
  $ACCEL \
  -nographic
