# Local QEMU Runtime

Run the full attestation flow on a Linux laptop with no Nitro hardware:

```text
client -> local HTTP relay -> AF_VSOCK loopback (CID 1) -> vhost-device-vsock -> QEMU nitro-enclave -> virtio-nsm (mock)
```

QEMU >= 9.1 ships a `nitro-enclave` machine type that boots an EIF directly
and emulates the Nitro Security Module via virtio-nsm. Everything runs in
Docker, so no host QEMU or nitro-cli install is needed. KVM (`/dev/kvm`) is
used when available and falls back to slow TCG emulation otherwise.

## What is real and what is mocked

| Piece                                | Local behavior                          |
|--------------------------------------|-----------------------------------------|
| EIF build + PCR measurements         | Real (`nitro-cli build-enclave` in Docker) |
| Enclave boot, vsock transport, NSM API | Real code paths                        |
| Attestation document PCRs and nonce  | Real values from the mock NSM           |
| Certificate chain and COSE signature | Zero-byte placeholders; cannot validate |

Because the mock NSM cannot sign, the client must be run with
`-insecure-skip-signature`. That flag exists only for this runtime; local
verification proves the plumbing works, not that the environment is trusted.

## vsock topology

The `nitro-enclave` machine type requires an external vhost-user-vsock
backend (`vhost-device-vsock` from rust-vmm, built from git main in the
runtime image). It runs with `forward-cid=1` and `forward-listen=5000`, so
all vsock traffic crosses the host's AF_VSOCK loopback (CID 1):

- The EIF bootstrap init sends its mandatory boot heartbeat (byte `0xB7`
  toward CID 3 port 9000); `forward-cid=1` redirects it to a socat echo
  listener in the container. Without the echo the init process exits and
  the kernel panics.
- The enclave's vsock listener on port 5000 is exposed on CID 1 port 5000
  by `forward-listen`, so the relay uses its normal AF_VSOCK dialer with
  `ENCLAVE_CID=1`.

`ENCLAVE_DIAL_DELAY_MS=2000` works around a race in forward-listen where
bytes written before the guest side of the forwarded connection is
established are dropped.

## Prerequisites

- Linux with Docker; KVM (`/dev/kvm`) strongly recommended
- `sudo modprobe vsock_loopback` (AF_VSOCK loopback transport)
- The enclave container runs with `--security-opt seccomp=unconfined`
  because Docker's default seccomp profile denies AF_VSOCK sockets

## Run it

Four terminals (or background the first two):

```sh
# 1. Build the enclave image and EIF (prints real PCR values)
make local-eif-build

# 2. Boot the enclave under QEMU (serial console attaches here)
make local-enclave-run

# 3. Start the relay, pointed at the hybrid vsock socket
make local-server-run

# 4. Request and verify an attestation document
make local-client-run
```

Expected client output ends with:

```text
verification: ok (INSECURE: signature and certificate chain not verified)
```

with the nonce echoed and PCR values matching the ones printed by
`make local-eif-build`.
