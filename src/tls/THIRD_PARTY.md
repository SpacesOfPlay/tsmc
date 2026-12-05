# Vendored: picotls-minc (TLS 1.3)

The files in this directory are a vendored subset of **picotls-minc**, a
minc-language port of [picotls](https://github.com/h2o/picotls) (TLS 1.3)
with [cifra](https://github.com/ctz/cifra) (AEAD + hash) and
[monocypher](https://monocypher.org/) (X25519 + Ed25519).

- Snapshot: `transminc @ 8f9335f1`, upstream picotls `3598470df012`,
  built 2026-12-03 (the upstream `VERSION` names its parent,
  `ed839bf1-dirty`). Merged against the 2026-10-19 snapshot
  (picotls-minc `de02c7a`, minc 0.9.18) as base. On Linux the shims
  reach the kernel through minc's `sys_*` builtins, so this snapshot
  needs minc 0.10.1.
- Upstream: the `picotls-minc` project by Mattias Ljungström / Spaces Of
  Play. Regenerated from C via transminc.

## Local changes, and why they have to be re-applied

picotls-minc is a **client**: it verifies a server's certificate and has
no server-side signing, no freestanding target and no entropy source
that fails loudly. Everything below is ours and does not exist upstream,
so an update is a three-way merge rather than a copy. The 2026-09-18
update nearly lost the first of these by copying a file wholesale.

| file | what is ours |
|---|---|
| `picotls_bridges_p256.mc` | `ecdsa_sign_cert_ctx_t` and the P-256 signing path -- what makes a TLS *server* possible |
| `p256_sign.mc` | the P-256 signer that path calls: a fixed-base table and its own field arithmetic |
| `picotls_bridges_rsa.mc` | `rsa_sign_cert_ctx_t`, the same for RSA keys |
| `picotls_bridges.mc` | `x25519_keygen`: a fresh key share's public key by `crypto_x25519_dirty_fast` on the clamped secret, the same key as the ladder in half the time. `mc_csprng_bytes`: a uefi/wasm arm over an installable source, `mc_csprng_fail()` on every failure upstream ignores, and a compile-time tripwire for an unhandled target. Upstream returns silently and leaves the buffer holding whatever it held, which is key material out of uninitialised memory |
| `uefi_libc.mc` | `puts` and `fwrite` for uefi, over the runtime's console: ext_libc's printf/fprintf write through them and it has no uefi arm. A whole file of ours, not a merge |
| `cifra_hw.mc` | the hardware AES-GCM behind cifra's `0002-hw-aes-gcm.patch`, from transminc's `ext/cifra_hw.mc`, ahead of it here: GHASH over sixteen powers with Karatsuba, counter blocks made in registers, and the 256-bit arm (VAES, VPCLMULQDQ) in an image built with `CIFRA_HW_256` for an -avx2 target |

Each is marked `LOCAL (tsmc)` in the source. Grep for that before
updating; a symbol that exists here and not upstream is the other
signal (`comm -23` over the type names finds the signing contexts).

To update: three-way merge against the *published snapshot nearest
below* this one -- an older base is safer than a newer one, because
changes both sides already have then appear identically rather than
looking like a revert.

## What is vendored (and what is not)

Only the transport-agnostic TLS core and its crypto backends are copied:

| file | role |
|------|------|
| `picotls_lib.mc` | picotls core: `ptls_new/handshake/receive/send/free` + cifra/monocypher crypto |
| `picotls_bridges.mc` | AEAD/hash/key-exchange vtables |
| `picotls_bridges_p256.mc` | ECDSA-P256 cert verify |
| `picotls_bridges_rsa.mc` | RSA-PSS cert verify |
| `picotls_shim.mc` | picotls-specific glue, plus the few libc helpers ext_libc lacks (`_picotls_*`) |
| `cfile_shim.mc` | libc `FILE` stand-ins |
| `picotls.mc` | **local** trimmed router (this repo) — imports only the above |

The libc layer is **not** vendored: since the 2026-10-23 snapshot
picotls-minc imports `ext_libc`, which the compiler ships in its `lib/`
(it is the same libc subset, folded into one module by the sokol
publish). The older `cstdlib_shim.mc` / `cvararg_shim.mc` copies were
dropped with it; keeping them would collide with `ext_libc` in any
program that also imports sokol. This ties the vendored code to the
compiler's `ext_libc`, so the minimum minc version here follows
picotls-minc's (`@minc_min_version` in its `build.mc` and `lib/picotls.mc`).

The upstream `net.mc`, `thread.mc`, and `pico_https.mc` (blocking sockets
+ HTTP helper) are **deliberately excluded**: tsmc owns its non-blocking
sockets and event loop and drives TLS purely through the in-memory buffer
API (`ptls_handshake`/`ptls_receive`/`ptls_send`).

Files other than `picotls.mc` are copied verbatim **except** for the local
additions marked `LOCAL ADDITION (tsmc)`. **Re-apply all of them after
re-exporting picotls-minc** (or add them upstream); everything else is
verbatim — refresh by re-copying the list above.

One local *removal*: a leftover debug print in `ed25519_pl_verify_cert_cb`
(`picotls_bridges.mc`), `eprint("ed25519_pl_verify_cert_cb returning 0")`,
was deleted — it fired on every successful handshake and polluted stderr.
Re-delete it on re-export.

Five local *added returns* in `picotls_lib.mc`, each marked `LOCAL (tsmc)`.
The generator drops the C epilogue `Exit: ... return ret;`, so these
functions fell off the end and returned an indeterminate value; minc now
rejects that. Restore them on re-export:

| function | added |
|----------|-------|
| `ptls_buffer__adjust_asn1_blocksize` | `return 0;` (unreachable, after `abort()`) |
| `buffer_encrypt_record` | `return ret;` |
| `client_handle_hello` | `return ret;` |
| `send_certificate_verify` | `return ret;` |
| `select_negotiated_group` | `return ret;` |

One local *hook* in `picotls_lib.mc`, marked `LOCAL (tsmc)`: cifra's
SHA-256 block function (`sha256_update_block`) and `cf_sha256_update`
run whole blocks through the compiler's `sha256_compress` (SHA-NI,
FEAT_SHA256) when `cpu_has_sha256()`, with `g_sha256_hw`,
`sha256_hw_on` and `sha256_hw_force` beside them; cifra's code stays the
fallback. `test/unit/test_sha256_hw.mc` holds the two paths to each
other and to the FIPS vectors. The permanent home is a cifra patch in
transminc's `ext/cifra/patches`, beside `0002-hw-aes-gcm.patch`;
re-apply the hook on re-export until then.

Not cosmetic: `client_handle_hello` ends with `ret = PTLS_ERROR_IN_PROGRESS`,
so returning it lets the client process the server's whole flight in one
`ptls_handshake` call instead of stopping after ServerHello.

- `ecdsa_p256_accept_verify_cert_cb` (`picotls_bridges_p256.mc`) and
  `rsa_pss_accept_verify_cert_cb` (`picotls_bridges_rsa.mc`): the pinned
  verify callbacks minus the SPKI-pin comparison (accept any cert, still
  verify the handshake signature), needed because the underlying
  `mc_*`/`*_pl_verify_sign` helpers are file-private.
- `mc_rsa_pub_modexp` (`picotls_bridges_rsa.mc`): a generic public
  `in^e mod n` primitive over the file-private bignum, used by the
  certificate-chain signature verifier (`src/tls_verify.mc`) for
  RSASSA-PKCS1-v1_5. The padding/DigestInfo check is done in the caller.
- ECDSA-P256 **server-side signing** (`picotls_bridges_p256.mc`):
  `ecdsa_p256_pl_sign_certificate` (the `sign_certificate` callback),
  `mc_ecdsa_sig_raw_to_der` (r‖s → DER), `mc_ecdsa_p256_sign_init` (nonce
  RNG), `ecdsa_sign_cert_ctx_t`, and `ecdsa_p256_raw_verify_cert_cb` (a
  raw-public-key verify). picotls-minc ships only Ed25519 signing. The
  signature is `p256_sign` (`p256_sign.mc`), a fixed-base-table signer
  about five times faster than micro-ecc's `uECC_sign`, whose output
  format it shares. Used by the TLS server (`src/tls_native.mc`).
- RSA-PSS **server-side signing** (`picotls_bridges_rsa.mc`):
  `rsa_pss_pl_sign_certificate` (the `sign_certificate` callback),
  `mc_rsa_pss_prepare` / `mc_rsa_privop_plain` / `mc_rsa_pss_sign`
  (PSS-encode then `EM^d mod n`), `emsa_pss_encode` (inverse of the
  existing verify), `rbn_powm_bytes` (a big-exponent modexp — the
  vendored `rbn_powm` only takes a `u64` public exponent), and
  `rsa_sign_cert_ctx_t`. CRT acceleration: `mc_rsa_privop_crt` (`EM^d mod
  n` via `p`/`q`/`dP`/`dQ`/`qInv`, ~4× faster, produces a byte-identical
  result) with the bignum helpers `rbn_add`, `rbn_mul_full`,
  `rbn_mod_reduce`, `rbn_modmul`. Used by the TLS server
  (`src/tls_native.mc`).

## Trusted root bundle (`ca_roots_data.mc`)

`ca_roots_data.mc` is **generated**, not part of picotls: it is the Mozilla
CA root set extracted via curl's `cacert.pem`
(<https://curl.se/docs/caextract.html>), emitted as one DER blob plus an
offset/length index by `tools/gen_ca_roots.sh`. Refresh periodically by
re-running that tool. The extraction convention and format are curl's (the
bundle is distributed under MPL-2.0); the certificates themselves belong to
their issuing CAs. The lookup logic lives in the hand-written
`src/ca_roots.mc`.

## Licensing

picotls © Kazuho Oku et al. (MIT). cifra © Joseph Birr-Pixton
(public-domain). monocypher © Loup Vaillant (CC0 / BSD-2). The minc port
is © Mattias Ljungström, Spaces Of Play UG. All permissively licensed and
vendorable with this attribution.

## Integration status

Verified to **compile and run a full TLS 1.3 handshake standalone** under
the project's minc (`test/tls/handshake_selftest.mc`). It is **not yet
wired into the `tsmc` binary** — see `doc/DESIGN_networking.md` §4 for the
one remaining blocker (a minc generic-type-parameter name collision) that
the TLS milestone must resolve first.
