# Local HTTPS ingress qualification

## Candidate

The signed Macus qualification executable and bundled server came from
`5014f951b024ffb2a768b4323687de97ca224ee4`. They include guest payload
`aa7a4956ad649506df9f5e76900f0c8a209002273d664b0478965d6b8db8b0e4`,
the published `opsmaru_incus` 0.2.11 and its recorded cassette, and a private
`opsmaru_containers` 0.5.1 build with the native port files from
`5aa52efdde5d2d865f6c8f3cb37b28533bcf2c2e`. The nested engine image is
the published `docker-engine-29.10.0-2`. The package retained its compiled
LTS-2 catalog. A fresh state was created with the separately verified LTS-4
manifest and seed.

The ARM64 `exos-26.05-lts-4` dry run used appliance commit
`35a3c0b599b61c6a9d31a1d18b28a763c718918b`, exOS
`053d1230c8cf2f73d458a41f02dcf860e0cfda89`, and Caddy 2.11.7.
The archive and extracted disk SHA-256 values are
`4d254c2bcb2bcc1a4df0532d934cc80672286dfac1a8795254994105a6ed3d54`
and `aa3c90498fc59cc789cc0debdbb17a1a586dd23a7f73cdb42424ab542bee737d`.
Both passed local verification against the hosted evidence. Locked Nix
evaluation reported the same Stable image derivation as the base.
[ARM64 build](https://github.com/upmaru/macus-appliance/actions/runs/48376795670)
· [Archive attestation](https://github.com/upmaru/macus-appliance/attestations/78830008)

## Fixture and build checks

- exOS CI verified explicit Caddy activation, guest loopback TLS, private
  administration, stop and CA reuse across service restart.
- On the target Mac, the normal user received `EACCES` binding IPv4
  loopback 443. Binding IPv4 loopback 8444 succeeded.
- The isolated Macus checks passed 400 Swift, 229 Python and 688 server
  tests. The HTTPS fixtures covered certificate verification, SNI,
  incumbent listeners, stale generations and independent raw TCP sessions.
- The published dependency pin and macOS DNS integration remain release
  gates. The isolated HTTPS procedure supplies the name explicitly and
  uses a temporary public CA file on the Mac.

## Disposable Mac hardware

The December 10, 2026 run used one exOS LTS-4 VM, one public engine image
import, and the disposable `macus-docker` and `macus-containers` projects.
Caddy and the Mac HTTPS listener were inactive before owner opt-in. Two
published native HTTP workloads received different responses over trusted
`curl --resolve` connections to `127.0.0.1:8444`. The unknown workload
registration was refused, an HTTP Host and TLS SNI mismatch returned 421,
and the Mac LAN address refused 8444.

The full VM reboot retained the original native identities and web and
PostgreSQL data. The Caddy root certificate kept SHA-256
`5e1ad6af61b309d355512ac6bc745142a08540d8cb2bf45f0cf3d69166cb5fab`.
Disabling ingress removed HTTPS on both sides while the original open
PostgreSQL session and a new SQL connection continued through the native
Incus proxy at `127.0.0.1:55433`. OrbStack held the existing
`127.0.0.1:55432` listener throughout.

The runner resumed the same isolated state after discovering that the
initial Alpine helper lacked the expected HTTP applet. The replacement
workload used the previously qualified netcat fixture. The reports retain
each stopped attempt and its checksums.

The runner replaced the stopped VM's root and seed with the same attested
LTS-4 image and the production adoption seed for its existing ZFS pool. It
kept the data disk inode unchanged. The replacement's storage log confirmed
adoption of that pool. On its next boot, the replacement root served both
original web markers under the same CA and PostgreSQL read the original
volume. The earlier console-only adoption assertion missed the message
because the guest wrote it to its storage log.

The final stop completed normally. The runner cleared its workloads and
proxy devices, verified the remaining project inventories, unloaded both
scoped launchd jobs, and removed the disposable runtime and client state.
The evidence bundle retains the public CA, logs and reports. The final
report SHA-256 is
`b66ef6729b4f9b5e890fafa9174cdec7d4342683b18c9ba8bdf0cbb570867fc0`.
