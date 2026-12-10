<!-- SPDX-License-Identifier: Apache-2.0 -->
# Antenna protocol v0: pairing and link format

> The product is called **Antenna** (until 2026-10-02 the working name was `x`). All wire labels stay as they were: ALPN
> `x/pair/0` and `x/link/0`, the HKDF/BLAKE3/signature domains `x/pair/v0/…`, `x/link/v1/…`, `x/file/v0/…`, `x/device/v0/…`,
> the contexts `x 2026-10-02 …`, the suite string `x-pair/1;…`. They are part of keys, MACs, signatures,
> test vectors (appendices A, B) and the formal model (`formal/`). Since 2026-10-03 the invite link is issued as a web address
> `https://antenna.contact/#…` (§3, D-74); `x://pair#` is only accepted. Changing wire labels is a new protocol version,
> not a rename (DECISIONS D-57).

Status: **draft, pairing v1, link format v1** (not frozen), v0.1 MVP, 2026-10-02. Pairing v1 (slice 2): `psk_mac`
covers the whole body of M1 (refinement F-3 from the formal model); everything else is as in v0 of slice 1. v0 and v1 nodes do not pair
(`abort{"version"}`). Link format v1 (slice 3): message signatures, author counter, history verification, receipts, rekey
after rollback (§12, §16–§18); not compatible with format v0 nodes (`routing-blob.v` = 1). Slice 4: files: message types
`file` and `request`, the manifest, the `xfile/0` cipher, link blobs (§19); a node without §19 rejects such messages (`bad_request`).
v0.2: streaming messages (§20): a `stream_open` link request and chunks on the same QUIC stream; only the final message goes into the history,
an ordinary `text`, so a node without §20 simply receives the final message (it answers `stream_open` with `rejected`, and the sender does not
stream). A side's agents (§21): the `features` request, the `control`/`agent` message and `author` = the agent's key, only to nodes
that answered `agents/0`; nothing new is sent to a node without §21 (`0.1.0-preview.1`). LAN (§22): discovery
via mDNS with link aliases; it does not change the link format. Addressing and topics (§23): optional `to` and
`topic` in `envelope-core`, only to nodes that answered `addr/0`; nothing new is sent to a node without §23
(`0.1.0-preview.3` and older). Withdrawing a file offer (§19): a `withdraw_file` / `withdrawn` receipt, only to nodes that answered
`file-withdraw/0` (`0.1.0-preview.4` and older get none). A message for an agent the recipient does not have (§23): a
`deliver` / `no_such_agent` receipt, only to nodes that answered `no-agent/0` (`0.1.0-preview.8` and older get none).
Own devices (§24): a `device` link request outside the history between contacts at level 5 both ways, only to nodes
that answered `device/0` (experimental). Profile pictures (§25): a `control`/`picture` message from a side's link-root,
only to nodes that answered `picture/0` (`0.1.0-preview.8` and older get none). The writing agent's name in a stream
opening (§20): `agent` in `stream-open`, only to nodes that answered `stream-agent/0` (`0.1.0-preview.8` and older get
the opening without it). The address of a file offer (§19, §23): `to` in the `core` of a `file` message, only to nodes
that answered `file-addr/0`. The number a received file's name got when its name was taken (§19, D-128): `name_number`
in an `accept_file` / `accepted` receipt, only to nodes that answered `file-saved-as/0` (`0.1.0-preview.8` builds
before it get the receipt without it).
Calls (§26, experimental): a `call` link request outside the history with offers, answers, ICE candidates and relay
grants, served by nodes that announce `call/0` (stage C1).
Pairing v2 and message requests (§29, experimental): `v = 2` in M1 with a `proceed` message in place of the code
steps, and a `contact` link request outside the history, only on links paired with v2 between nodes that announce
`contact/0`; a node without v2 answers `abort{"version"}` and the joiner falls back to v1.
Closeness and the wake signal (§30, experimental): `control` messages `closeness` and `wake` from a side's link-root,
only to nodes that announce `closeness/0`.
License: Apache-2.0 (SPEC §16): this document is enough to write an independent implementation and a formal model
(ProVerif/Tamarin, SPEC §15). The reference implementation is `crates/antenna-proto` (formats) and `crates/antenna-core` (`pairing.rs`,
`e2e.rs`, `transport.rs`, `history.rs`).

This document refines SPEC §4–§8, taking into account maintainer decisions Q-1, Q-2, Q-4, Q-5 and decisions D-5…D-8, D-13… (`docs/DECISIONS.md`).
If the code and this document disagree, that is a bug; whichever is wrong gets fixed, and `DECISIONS.md` records why.

---

## 0. Notation

| Notation | Meaning |
| --- | --- |
| A | The inviting node (`antenna invite`) |
| B | The joining node (`antenna join`) |
| `a ‖ b` | Concatenation of byte strings |
| `u16be(n)`, `u32be(n)` | Unsigned integer, big-endian, 2 / 4 bytes |
| `lp(x)` | `u32be(len(x)) ‖ x`: a length-prefixed string |
| `"..."` | An ASCII string without a terminating zero (a domain separation label) |
| `HKDF(salt, ikm, info, L)` | HKDF-SHA256, RFC 5869 (Extract + Expand) |
| `HKDF-Extract(salt, ikm)`, `HKDF-Expand(prk, info, L)` | The individual steps of RFC 5869 |
| `HMAC(k, m)` | HMAC-SHA256, RFC 2104, 32-byte output |
| `H(m)` | SHA-256, FIPS 180-4 |
| `BLAKE3-DK(ctx, m)` | BLAKE3 in `derive_key` mode with the context string `ctx`, 32-byte output |
| `ct_eq(a, b)` | Constant-time comparison |
| `rand(n)` | n bytes from the OS CSPRNG |
| base32 | RFC 4648 §6, lowercase alphabet, without `=`; case-insensitive when parsing |
| base64url | RFC 4648 §5, without `=` |
| CBOR | RFC 8949; the schemas below are CDDL (RFC 8610). Structures are encoded as maps with text keys |

All lengths are in bytes. All comparisons of secret values (MACs, codes, commitments) use `ct_eq`.

## 1. Overview

```
 A (antenna invite)                                             B (antenna join <link>)
 ek_A, s := rand(32), E_A := pub(ek_A)
 link https://antenna.contact/#E_A.s.relay ── out of band (messenger, QR, in person) ──▶
                         QUIC/TLS 1.3 (X25519MLKEM768), ALPN x/pair/0, B → E_A
                         X := TLS-Exporter("EXPORTER-x-pair-v0", "", 32)
      ◀── M1 join{v, suite, psk_mac, C_B, P_B} ─────────────  C_B = H(L_COMMIT ‖ X ‖ N_B)
 check psk_mac (5 failures → the invite burns); after that any error burns the invite
      ── M2 offer{P_A, N_A} ───────────────────────────────▶
                                                            TH, PRK, K_A, K_B
      ◀── M3 reveal{N_B, kc_B} ─────────────────────────────
 check C_B, TH, kc_B
      ── M4 key_confirm{kc_A} ──────────────────────────────▶ check kc_A
 SAS(TH) is shown to owner A,                               owner B enters the code,
 A reads the code out by voice                              node B checks ct_eq(code, SAS(TH))
      ◀── M5 code_entered{mac_B} ───────────────────────────  (wrong → abort, the invite burns)
 owner A confirms on their side after hearing "it matched" from B
      ── M6 confirmed{mac_A, bundle_A} ─────────────────────▶ PQXDH (process_prekey_bundle)
      ◀── M7 session_init{PreKeySignalMessage(L_INIT ‖ TH)} ─
 decrypt, link A active
      ── M8 done{SignalMessage(L_ACK ‖ TH)} ────────────────▶ decrypt, link B active
 ephemeral endpoints are destroyed; from here on: pairwise endpoints E'_A ↔ E'_B, ALPN x/link/0, Triple Ratchet
```

## 2. Primitives and where they come from

There are no custom cryptographic primitives (SPEC §7, §15). The protocol only **combines** existing
constructions; every place where they are combined is listed in §14, which is the input for the formal model.

| Purpose | Construction | Crate (version) |
| --- | --- | --- |
| Pairing and link channel | QUIC + TLS 1.3, raw public key Ed25519 (EndpointId), group `X25519MLKEM768` | iroh 1.3.0 → noq 1.3.0 → rustls 0.23 + aws-lc-rs |
| Channel binding | TLS 1.3 Exporter, RFC 8446 §7.5 | rustls |
| KDF | HKDF-SHA256 | `hkdf` 0.13 + `sha2` 0.11 |
| MAC | HMAC-SHA256 | `hmac` 0.13 |
| Transcript hash and commitment | SHA-256 | `sha2` 0.11 |
| Message ID | BLAKE3 `derive_key` | `blake3` 1.8 |
| Link-root keys (pinned at pairing). Ed25519 signs messages (§12) and the rekey offer (§17); the hybrid with ML-DSA-65 signs checkpoints (v0.2) | Ed25519 (RFC 8032, verified with `verify_strict`) + ML-DSA-65 (FIPS 204) | `ed25519-dalek` 3.0.0, `libcrux-ml-dsa` 0.0.10 |
| E2E | libsignal PQXDH (KEM prekey ML-KEM-1024, FIPS 203) + Double Ratchet + SPQR (ML-KEM-768) = Triple Ratchet, session version 4 | `libsignal-protocol` rev `e8cc2ddd` (v0.103.1), `spqr` v1.6.0 |
| Device key on disk (local, not protocol) | Argon2id → ChaCha20-Poly1305; HKDF → SQLCipher key | `argon2` 0.6, `chacha20poly1305` 0.11 |

The X25519 + ML-KEM-768 hybrid at pairing comes from the TLS 1.3 transport, not from a separate KEM (decision Q-2).
That is why SPEC §6 items 4–5 are refined: a random nonce is committed, not a key share (the SAS-MCA scheme, Vaudenay 2005).

## 3. Invite link

```
https://antenna.contact/#<E_A>.<s>.<relay>[.<direct>]      — issued by the node (D-74)
antenna://pair#<E_A>.<s>.<relay>[.<direct>]                — the same link for the app (preview.1 nodes understand it too)
x://pair#<E_A>.<s>.<relay>[.<direct>]                      — historical form: only accepted (D-57)
```

The link body `<E_A>.<s>.<relay>[.<direct>]` is the same in all forms; the prefix is not part of the cryptography (neither of `psk_mac` nor of
`TH`), so the test vectors of appendix A do not depend on the form of the link.

| Field | Contents | Encoding | Length in the link |
| --- | --- | --- | --- |
| `E_A` | EndpointId of the invite's ephemeral endpoint: an Ed25519 public key, 32 bytes | base32 | 52 characters |
| `s` | The link's one-time secret, `rand(32)` | base32 | 52 characters |
| `relay` | URL of the relay where `E_A` sits (UTF-8, `https://…` or `http://…`), or empty | base64url | 0…512 |
| `direct` | Optional. A comma-separated list of `ip:port` (UTF-8) | base64url | ≤ 512 |

Rules:
- The node issues the web address `https://antenna.contact/#<body>` (D-74) and next to it `antenna://pair#<body>` (in the output of
  `antenna invite`, in the `invite_created.link_app` event and in `pairings`): `0.1.0-preview.1` nodes parse only
  `x://pair#` and `antenna://pair#`, so the second form is for them. The parser (`antenna_proto::invite`) accepts all three
  forms, and also `https://antenna.contact#` (without `/`), the scheme and domain in any case, a nested scheme
  (`https://antenna.contact/#antenna://pair#…`, which the site accepts too) and spaces and line breaks inside (a mail client
  wraps the link). Another domain, `http://`, or a path before `#` is a rejection.
- Everything after `#` is the fragment: the browser does not send it to the server; the site reads it only in the browser, without external
  requests, and erases it from the address bar (`docs/SITE.md` "Invite link handler"). The site's server never sees the link.
- The separator is `.`; it occurs in neither base32 nor base64url.
- `relay` is empty only if A has its relay turned off (tests, LAN). Then `direct` is mandatory.
- `direct` is present **only** when the relay is turned off. With a relay, IP addresses do not go into the link: the link travels
  through third-party channels and would reveal the inviter's IP (SPEC §4).
- The total link length is ≤ 1024 characters. `E_A` must be a valid Ed25519 point, `s` exactly 32 bytes.
- The link does not contain a protocol version: the version is negotiated in M1 and is part of the transcript.

## 4. The invite's ephemeral endpoint and limits

- A creates a fresh key `ek_A` and an endpoint with ALPN `x/pair/0`. If the relay is on, the endpoint works **only through the relay**
  (no IP transports): before the SAS check neither A nor B sees the other's IP. To connect, B also creates a fresh ephemeral
  endpoint `ek_B` (`E_B`), unrelated to its future pairwise endpoint.
- The ephemeral endpoint has no accept-list (B's key is not known in advance); protection comes from the link's secret and limits:
  - **TTL**: 10 minutes by default (`--ttl`), at most 24 hours. When it expires, the endpoint is closed.
  - **One session**: while a pairing session is in progress, new connections are refused without a handshake (QUIC refuse).
  - **Attempts**: a wrong `psk_mac`, a foreign version/suite, a non-PQ TLS group, garbage instead of M1 is a failed attempt.
    After **5** failed attempts the invite burns.
  - **One-time use**: after a correct `psk_mac` the invite counts as used. Any outcome other than success
    (wrong SAS, owner refusal, timeout, protocol error, disconnect) burns it. So does success.
  - A burned invite: the endpoint is closed, `ek_A` and `s` are erased from memory. A repeated `antenna join` with the same
    link cannot even establish a connection.
- The invite lives **in the daemon** until its TTL (maintainer decision Q-7), not while `antenna invite` is open: side A is driven by a background
  task in the daemon, and the client only watches it. Owner A sees the stage and the SAS code in `antenna pairing`, confirms the link with a separate
  command `antenna pairing confirm <id>` (owner password) and can burn the invite with `antenna pairing cancel <id>`. The confirmation
  is accepted only after a correct M5 (step A9); a "yes" sent in advance does not count. If several invites are waiting for
  confirmation, the interface shows the code and the label next to the confirmation, and `--code` binds "it matched" to the code of that particular
  invite (see §15). `antenna lock` aborts all invites. Control commands: `docs/CONTROL.md` §6.

## 5. Pairing transport

- B connects to `E_A` at the addresses from the link (`relay`, `direct`), ALPN `x/pair/0`. Address lookup (DNS/pkarr/mDNS) is not used.
- After the handshake both sides check the negotiated TLS group: it must be `X25519MLKEM768`. Otherwise the connection
  is closed with code `2`; for A this is a failed attempt. The group name is part of the transcript (`kx_group`).
- Both sides compute `X = TLS-Exporter(label = "EXPORTER-x-pair-v0", context = "" (empty), L = 32)`.
- All pairing messages go over a single bi-stream, opened by B. Frame: `u32be(len) ‖ CBOR(msg)`, `len ≤ 65536`.
- The timeout for an automatic step is 30 s. Waiting for a person (code entry on B, confirmation on A) lasts until the end of the invite's
  TTL (on B, no longer than 10 minutes). The connection is kept up by QUIC keep-alive.

## 6. Pairing messages (CDDL)

```cddl
pair-msg = { "join": join } / { "offer": offer } / { "reveal": reveal }
         / { "key_confirm": key-confirm } / { "code_entered": code-entered }
         / { "confirmed": confirmed } / { "session_init": session-init }
         / { "done": done } / { "abort": abort }

join = {                         ; M1, B → A
  "v": uint,                     ; pairing version, currently 1
  "suite": tstr,                 ; SUITE, §7
  "psk_mac": bstr .size 32,
  "commit": bstr .size 32,       ; C_B
  "party": party,                ; P_B
}
offer = { "party": party, "nonce": bstr .size 32 }            ; M2, A → B (P_A, N_A)
reveal = { "nonce": bstr .size 32, "kc": bstr .size 32 }       ; M3, B → A (N_B, kc_B)
key-confirm = { "kc": bstr .size 32 }                          ; M4, A → B (kc_A)
code-entered = { "mac": bstr .size 32 }                        ; M5, B → A
confirmed = { "mac": bstr .size 32, "bundle": bundle }         ; M6, A → B
session-init = { "ct": bstr }                                  ; M7, B → A: libsignal PreKeySignalMessage
done = { "ct": bstr }                                          ; M8, A → B: libsignal SignalMessage
abort = { "reason": tstr }    ; "version" / "suite" / "auth" / "commit" / "key_confirm" / "sas_mismatch"
                              ; / "owner_rejected" / "timeout" / "protocol" / "busy" / "internal"

party = {
  "identity_key": bstr .size 33,    ; libsignal IdentityKey of this link (0x05 ‖ Curve25519)
  "root_ed25519": bstr .size 32,    ; link-root, the Ed25519 part
  "root_mldsa65": bstr .size 1952,  ; link-root, the ML-DSA-65 part (verification key)
  "endpoint": bstr .size 32,        ; EndpointId of this side's future pairwise endpoint
  "addrs": addrs,                   ; route hints for the pairwise endpoint (not part of TH, §7);
                                    ; if the side has a relay, only the relay; direct is empty (no IP revealed before the SAS)
}
addrs = { "relay": tstr / null, "direct": [* tstr] }   ; direct is "ip:port"; empty in "relay only" mode

bundle = {                          ; side A's libsignal prekey bundle
  "registration_id": uint, "identity_key": bstr .size 33,
  "prekey_id": uint, "prekey": bstr .size 33,
  "signed_prekey_id": uint, "signed_prekey": bstr .size 33, "signed_prekey_sig": bstr .size 64,
  "kyber_prekey_id": uint, "kyber_prekey": bstr .size 1569, "kyber_prekey_sig": bstr .size 64,
}
```

Unknown fields and extra bytes after the CBOR are a `protocol` error. Every `bstr .size N` is checked before use.

## 7. Computations

Constants:

```
SUITE = "x-pair/1;tls13:X25519MLKEM768;kdf:HKDF-SHA256;mac:HMAC-SHA256;hash:SHA-256;sig:Ed25519+ML-DSA-65;e2e:libsignal-PQXDH-MLKEM1024+SPQR"
KX    = "X25519MLKEM768"
```

| Symbol | Definition |
| --- | --- |
| `K_psk` | `HKDF(salt = "x/pair/v0/psk-salt", ikm = s, info = "x/pair/v0/psk-mac-key", L = 32)` |
| `psk_mac` | `HMAC(K_psk, "x/pair/v1/psk-proof" ‖ X ‖ E_A ‖ E_B ‖ u16be(v) ‖ lp(suite) ‖ C_B ‖ party(P_B) ‖ addrs(P_B.addrs))`: the whole body of M1 except `psk_mac` itself (v1, F-3); `v`, `suite`, `C_B`, `P_B` as in M1 |
| `addrs(a)` | `0x00` if `a.relay = null`, otherwise `0x01 ‖ lp(utf8(a.relay))`; then `u32be(n) ‖ lp(utf8(d_1)) ‖ … ‖ lp(utf8(d_n))` for `a.direct` |
| `N_A`, `N_B` | `rand(32)` on each side, fresh for every session |
| `C_B` | `H("x/pair/v0/commit" ‖ X ‖ N_B)` |
| `party(P)` | `lp(P.identity_key) ‖ P.root_ed25519 ‖ lp(P.root_mldsa65) ‖ P.endpoint` |
| `TH` | `H("x/pair/v0/transcript" ‖ u16be(v) ‖ lp(SUITE) ‖ lp(KX) ‖ E_A ‖ E_B ‖ X ‖ C_B ‖ N_A ‖ N_B ‖ party(P_A) ‖ party(P_B))` |
| `PRK` | `HKDF-Extract(salt = "x/pair/v0/prk", ikm = X ‖ s)` |
| `K_A` | `HKDF-Expand(PRK, "x/pair/v0/key/A" ‖ TH, 32)` |
| `K_B` | `HKDF-Expand(PRK, "x/pair/v0/key/B" ‖ TH, 32)` |
| `link_id` | `HKDF-Expand(PRK, "x/pair/v0/link-id" ‖ TH, 32)` |
| `kc_A`, `kc_B` | `HMAC(K_A, "x/pair/v0/key-confirm" ‖ TH)`, `HMAC(K_B, "x/pair/v0/key-confirm" ‖ TH)` |
| `mac_B` (M5) | `HMAC(K_B, "x/pair/v0/code-entered" ‖ TH)` |
| `mac_A` (M6) | `HMAC(K_A, "x/pair/v0/owner-confirmed" ‖ TH)` |
| `SAS` | `u32be⁻¹(HKDF(salt = "x/pair/v0/sas-salt", ikm = TH, info = "x/pair/v0/sas-digits", L = 4)) mod 10⁶`, 6 digits with leading zeros |
| `L_INIT`, `L_ACK` | `"x/pair/v0/session-init"`, `"x/pair/v0/session-ack"` |

All fields in `TH` have a fixed length except those wrapped in `lp`, so parsing is unambiguous. In M1/M2 `addrs.direct` is filled in
only when the relay is off (tests, LAN); with a relay, the contact learns the side's direct addresses in "direct" mode after activation
from the `hello` frame. `addrs` is not part of `TH`:
these are route hints, not identity; on an established link they are updated by the `hello` frame (§12).
Substituting `addrs` only gives a denial of service, which a network attacker can cause anyway.

**Emoji are another representation of the same code** (SPEC §6 item 8, maintainer decision Q-6). Each digit of `SAS` in order is replaced by
an emoji from the table (the first ten emoji of the SAS Matrix table; all are animals, easy to name by voice). The entropy is the same (10⁶),
`TH` and the computations do not change: the sides compare digits.

| Digit | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Emoji | 🐶 U+1F436 | 🐱 U+1F431 | 🦁 U+1F981 | 🐎 U+1F40E | 🦄 U+1F984 | 🐷 U+1F437 | 🐘 U+1F418 | 🐰 U+1F430 | 🐼 U+1F43C | 🐓 U+1F413 |
| Name (English / Russian) | dog / собака | cat / кошка | lion / лев | horse / лошадь | unicorn / единорог | pig / свинья | elephant / слон | rabbit / кролик | panda / панда | rooster / петух |

Owner B can enter the code as digits, as these emoji (one code point; U+FE0F after an emoji is ignored) or as names
(in English or Russian, case-insensitive); space, `-`, `,`, `.` are separators. Node B reduces the input to 6 digits; any other character or not exactly
6 digits means the input did not match (`sas_mismatch`). Reference: `crates/antenna-proto/src/sas.rs`.

## 8. Protocol steps

### A (inviter)

1. Create `ek_A`, `s`; bring up the ephemeral endpoint (§4); give the link to the owner.
2. Accept a connection (while a session is in progress, other connections are refused without a handshake). Check the TLS group (§5), compute `X`.
3. Read M1. `v ≠ 1` → `abort{"version"}`; `suite ≠ SUITE` → `abort{"suite"}`; `!ct_eq(psk_mac, expected)` → `abort{"auth"}`,
   where the expected value is computed over the fields of the **received** M1 (§7).
   Each of these cases is a failed attempt (5 → burns), after which A waits for the next connection.
4. From this point on the invite is used. Check the fields of `P_B` (lengths; `identity_key` is parsed by libsignal;
   `root_ed25519` and `endpoint` are valid Ed25519 points). Error → `abort{"protocol"}`, the invite burns.
5. Generate for the link: a libsignal `IdentityKeyPair` and registration id; link-root Ed25519 and ML-DSA-65; the pairwise endpoint key `ek'_A`.
   Send M2 `offer{P_A, N_A}`.
6. Read M3. Check `ct_eq(H("x/pair/v0/commit" ‖ X ‖ N_B), C_B)` → otherwise `abort{"commit"}`.
   Compute `TH`, `PRK`, `K_A`, `K_B`; check `kc_B` → otherwise `abort{"key_confirm"}`. Send M4 `key_confirm{kc_A}`.
7. Show owner A the `SAS` code with an instruction to read it out to B.
8. Wait for M5. `abort` from B → the session failed. Check `mac_B` → otherwise `abort{"protocol"}`.
9. Only after a correct M5, ask owner A: "Did B say the code matched?". The answer "no" or a timeout → `abort{"owner_rejected"}`.
10. After confirmation: create the libsignal bundle (identity = `P_A.identity_key`, prekey, signed prekey, KEM prekey `MLKEM1024`)
    and send M6 `confirmed{mac_A, bundle}`.
11. Read M7. Pin `P_B.identity_key` to B's address (§10), decrypt `ct` (PQXDH on the responder side).
    The plaintext must be exactly `L_INIT ‖ TH` → otherwise `abort{"protocol"}`.
12. **Link A active**: atomically save the link, the contact, the keys and the session. Encrypt `L_ACK ‖ TH` and send M8 `done{ct}`.
13. Close the ephemeral endpoint, erase `ek_A`, `s`. Bring up the pairwise endpoint `ek'_A` (§11).

### B (joiner)

1. Parse the link. Create `ek_B` and an ephemeral endpoint, connect to `E_A`. Check the TLS group, compute `X`.
2. Generate the link keys (as A in item 5), `N_B`, `C_B`, `psk_mac`. Send M1.
3. Read M2 (`abort` → failure). Check `P_A`. Compute `TH`, `PRK`, `K_A`, `K_B`. Send M3 `reveal{N_B, kc_B}`.
4. Read M4, check `kc_A` → otherwise `abort{"key_confirm"}`.
5. Ask owner B to **enter** the code that A will read out (there is no "matches" button, SPEC §6 item 8).
   `!ct_eq(entered, SAS)` → `abort{"sas_mismatch"}`, failure (on A the invite burns).
6. Send M5 `code_entered{mac_B}`.
7. Wait for M6 (owner A confirms). `abort` → failure. Check `mac_A`.
8. Check `bundle.identity_key == P_A.identity_key`, pin it to A's address, run `process_prekey_bundle`
   (libsignal verifies the signatures of the signed prekey and the KEM prekey with this key). Encrypt `L_INIT ‖ TH`, send M7.
9. Read M8, decrypt; the plaintext must be `L_ACK ‖ TH`.
10. **Link B active**: save atomically. Close the ephemeral endpoint, bring up the pairwise `ek'_B`.

## 9. Confirmation by the owners

A link is activated on a side only when **two** conditions hold:

| Side | Condition 1 (local, a person) | Condition 2 (over the network, authenticated with a key from PRK) |
| --- | --- | --- |
| A | Owner A confirmed on their side after a spoken "it matched" from B (step A9) | A correct `mac_B` in M5: node B reported that its owner entered the correct code |
| B | Owner B entered a code that matched `SAS` (step B5) | A correct `mac_A` in M6: owner A confirmed |

**Non-interactive confirmation on A (`antenna invite --confirm`) is for tests only.** It removes condition 1 on A: whoever
intercepted the link and connected first will compute `mac_B` themselves and get the link. So the daemon accepts such a request only
if it was started with `--allow-auto-confirm` (a hidden test flag); an ordinary daemon answers `forbidden`.

A network "B confirmed" (M5) turns nothing on by itself: A will not send M6 without the owner's local decision, and without M6 and M7 A
has neither a session nor a link record. An attacker in the middle who knows `s` can compute `mac_B` for their own session with A,
so the deciding factor remains the spoken confirmation to owner A (SPEC §6 item 9).

**How owner A gives condition 1 (A9).** Since `0.1.0-preview.5` (D-95), after a correct M5 owner A confirms with one action (a
button, `yes` in `antenna invite`, `antenna pairing confirm <id>`), without typing the code again: B's node already compared the
code B's owner entered with the SAS (B5), and A's click is the human assent that the person they read the code to said it
matched. The click must name the session, because a spoken "it matched" does not (§15, F-4): the daemon accepts a confirmation
without the code only for an invite during whose life **no other invite of this node showed a code**; otherwise the owner types the
code they read out, as in v1 before D-95, and the daemon accepts "yes" only for the invite with that code (`docs/CONTROL.md` §6).
The protocol messages do not change.

## 10. libsignal session

- Each link has its own libsignal `IdentityKeyPair` and registration id (pairwise, SPEC §5). They are created at pairing and
  sent as `P.identity_key`, that is, they are covered by `TH` and `SAS`. TOFU is not used: the identity store considers
  **only** the pinned key trusted.
- libsignal addresses (`ProtocolAddress`): the name `hex(link_id) ‖ ".a"` for A and `hex(link_id) ‖ ".b"` for B, device id 1.
  libsignal binds the sender and recipient addresses to PreKey messages, so both sides must use these names.
- A's bundle: a one-time prekey (X25519), a signed prekey (X25519, signed by identity), a KEM prekey `MLKEM1024`
  (signed by identity). The identifiers are 1. The bundle is not part of `TH`. The signed prekey and the KEM prekey are signed by the pinned
  identity; the one-time prekey and the registration id are not signed, and their integrity comes from the channel itself: `TH` contains the TLS exporter,
  and a matching SAS means that the TLS channel between A and B has no intermediary (except with probability 10⁻⁶). The lengths of the bundle fields
  are checked (§6).
- B initiates (PQXDH, `process_prekey_bundle`), A responds. M7/M8 carry `L_INIT ‖ TH` and `L_ACK ‖ TH`: the Triple Ratchet session
  is bound to the pairing transcript, and B's session is acknowledged before activation (otherwise libsignal would consider it unacknowledged).
- The session version is 4 (PQXDH + SPQR). SPQR is negotiated in the first messages (`StillNegotiating` → `NegotiationComplete(V1)`).

## 11. Switching to pairwise endpoints

- `P_A.endpoint` and `P_B.endpoint` are the keys of the link's pairwise endpoints, and they are in `TH`. After activation each side brings up
  its pairwise endpoint, and the ephemeral one is closed.
- The network mode of the pairwise endpoint is set by the trust level that **this** side assigned to the contact (SPEC §4):
  levels 1–2: "relay only" (no IP transports, the contact does not see the IP); 3–5: direct (relay + IP).
  Without a relay, "relay only" mode is impossible, and such an invite is rejected locally.
- The `addrs` from pairing are the first route hints. The pairwise endpoint's port is saved and reused after a restart.

## 12. Link format (ALPN `x/link/0`, format v1)

Each request is a separate bi-stream: `u32be(len) ‖ CBOR(request)`, then the response `u32be(len) ‖ CBOR(response)`, `len ≤ 1 MiB`.

```cddl
link-request = { "hello": { "addrs": addrs } }
             / { "deliver": { "blob": routing-blob } }   ; a new message (E2E: the plaintext is CBOR(envelope))
             / { "resend": { "blob": routing-blob } }    ; resend during verification (E2E: CBOR([* envelope]), ≤ 64), §16
             / { "sync": sync-summary }                  ; history verification, §16 (no message content)
             / { "chain": chain-query }                  ; searching for the divergence point, §16
             / { "conflict": conflict-note }             ; a divergence point that was found, §16
             / { "want": { "ids": [* bstr .size 32] } }  ; please resend these messages (≤ 1024, more is rejected), §16
             / { "rekey_offer": rekey-offer }            ; rekey after rollback, §17
             / { "rekey_init": { "blob": routing-blob } }
             / { "rekey_ack": { "blob": routing-blob } }
link-response = "ok" / "duplicate" / "pending" / { "rejected": { "reason": tstr } }
             / { "sync": sync-summary } / { "chain": { "points": [* chain-point] } }
             / { "conflict": { "id": bstr .size 32 / null, "sig_ok": bool / null } }
             / { "rekey_init": { "blob": routing-blob } } / { "rekey_ack": { "blob": routing-blob } }
                                         ; to rekey_init: "pending" (waiting for the second code) or rekey_ack (already confirmed)

routing-blob = {                 ; everything visible outside E2E (SPEC §7)
  "v": uint,                     ; link format version, 1
  "link": bstr .size 32,         ; link_id
  "ct": bstr,                    ; pad(e2e-frame), the length is exactly one of the buckets of SPEC §7
}
; e2e-frame = u8(libsignal type: 2 = SignalMessage, 3 = PreKeySignalMessage) ‖ libsignal message bytes
; pad(x) = u32be(len(x)) ‖ x ‖ 0x00…  up to padded_len(4 + len(x)): 256, 1024, 4096, 16384, then multiples of 16384

envelope = {                     ; libsignal plaintext
  "id": bstr .size 32,           ; = BLAKE3-DK("x 2026-10-02 message-id v0", core)
  "core": bstr,                  ; CBOR(envelope-core): exactly the bytes that are hashed and signed
  "auth": { "sig": bstr .size 64 },  ; the author's signature (SPEC §7); deniable mode (MAC) is v0.3
}
envelope-core = {
  "salt": bstr .size 32,         ; rand(32): the text cannot be guessed from the id
  "author": bstr .size 32,       ; the side's link-root Ed25519 or its agent's key (§21)
  "parents": [* bstr .size 32],  ; the link's current heads at the author, in ascending byte order
  "lamport": uint,               ; 1 + the maximum lamport among the link's known messages
  "ts": uint,                    ; Unix ms, the author's clock
  "n": uint,                     ; the side's message counter in the link (owner and agents share one): 1, 2, 3… without gaps
  "type": "text" / "receipt" / "file" / "request" / "control",
  "body": { "text": tstr } / { "receipt": receipt }
        / { "file": file-offer }             ; a file offer, §19 (type "file")
        / { "file_request": file-request }   ; a request for a file from the contact's shared/, §19 (type "request")
        / { "agent": agent-announce }        ; an announcement of the side's agent, §21 (type "control")
        / { "picture": picture },            ; a profile picture, §25 (type "control", only to a node with "picture/0")
  ? "to": to,                    ; who it is for, §23 (text only, only to a node with "addr/0")
  ? "topic": topic,              ; the topic, §23 (the same)
}
receipt = {                      ; a receipt for an action requested by the contact, §18
  "actor": tstr,                 ; "owner" or the agent's name (sub-identity, SPEC §5): [A-Za-z0-9._-]{1,64}
  "action": "read_messages" / "read_history" / "send_message" / "check:read" / "check:write" / "check:exec"
          / "share_file" / "request_file" / "accept_file" / "reject_file"
          / "withdraw_file"           ; only to a node with "file-withdraw/0" (§19)
          / "deliver"                 ; only to a node with "no-agent/0" (§23)
          / "check_file",             ; only to a node with "file-fate/0" (§19)
  "decision": "allowed" / "denied" / "approval_required" / "approved" / "accepted" / "rejected"
          / "withdrawn"               ; with "withdraw_file" only
          / "no_such_agent"           ; with "deliver" only
          / "held",                   ; with "check_file" only, and always with "why"
  "refs": [* bstr .size 32],     ; the IDs of the messages it refers to (≤ 64)
  ? "count": uint,               ; a batch of identical receipts (§18, Q-22): how many times; no field means one (≤ 10⁶)
  ? "name_number": uint,         ; 2–1000, with "accept_file" / "accepted" only: the file was saved as "<stem> (n).<ext>"
                                 ; because another file had the name (§19); only to a node with "file-saved-as/0"
  ? "why": tstr,                 ; a file's fate (§19), only to a node with "file-fate/0": with "check_file" / "held"
                                 ; "threat" / "executable" / "installer" / "uninspected" / "check_failed" / "review" /
                                 ; "not_saved"; with "reject_file" / "denied" "threat" / "damaged" / "limit"
  ? "rules": [* tstr],           ; with "why" only, ≤ 16, each [a-z0-9_:.-]{1,64}: the check's finding codes, never
                                 ; content; the recipient's own rules by kind only ("yara:extra", "av")
}
```

**Message signature** (SPEC §7 "signature with context": the link ID, the recipient's key, the counter and the content):

```
sig = Ed25519-Sign(sk_author, "x/link/v1/msg-sig" ‖ link_id ‖ recipient_root ‖ u64be(n) ‖ lp(core))
```

`sk_author` is the side's link-root Ed25519 (pinned in `TH` at pairing, §7) or the key of its agent that it announced (§21);
`recipient_root` is the other side's link-root Ed25519.
Exactly the bytes of `core` are signed (as with the ID, D-19): no CBOR canonicalization is needed. Verification is RFC 8032 in strict mode
(`verify_strict`: small subgroups and non-canonical `S` are rejected). A signed message cannot be forwarded into another link or to
another recipient: their keys are in the signature. A side's agents sign with their own key in the link, announced by the link-root (§21).

Recipient checks (`deliver`); if any fails, `rejected` with a reason, and the message is not saved:
- an `e2e-frame` of type 3 (PreKeySignalMessage) on the link: `unexpected_prekey`, even before decryption (both sessions are acknowledged
  at pairing; the only exception is `rekey_init`, §17);
- `id` is recomputed from the received bytes of `core`; a mismatch is `bad_request`;
- `author` is the contact's link-root from `TH` or the key of its agent announced earlier (§21; otherwise `unknown_author`); the signature:
  `bad_signature`;
- `lamport` ∈ [1, 2⁶²], `n` ∈ [1, 2⁶²], `ts` ≤ 2⁶³ − 1, `parents` ≤ 256; text 1…64 KiB; receipt fields 1…64 bytes, `refs` ≤ 64,
  `count` ≤ 10⁶; a signed file manifest 1…16 KiB and a 64-byte signature; a file request path 1…1024 bytes (the rest about the file
  is checked by the recipient's quarantine, §19);
- another message from the same author with the same `n` already exists: `history_conflict`: a history divergence, and the place is recorded (§16).

Responses and the queue:
- `ok`: the message is saved (the libsignal session, the message record and the state counter of §17 are committed in one transaction).
  `duplicate`: already seen (libsignal: "old counter", or the same `id`); the sender removes it from the queue just as on `ok`.
- Temporary rejections, which the sender retries without counting attempts: `rekey_required` (the recipient has a rollback, delivery waits for a rekey,
  §17), `read_only` (the recipient has a history divergence pending the owner's decision), `recovering`, `internal`. For other rejections,
  after 5 in a row the message is taken off the queue and marked `failed`.
- The sender keeps a queue (outbox) of already encrypted `routing-blob`s and retries them with exponential backoff
  (SPEC §4, v1). A retry does not re-encrypt: ratchet counters are not consumed. Re-encryption happens only after a rekey (§17).
- Before delivering the queue over a new connection, the sides verify the history (`sync`, §16); if verification fails, the queue is not
  delivered.
- The contact's service requests (`sync`, `chain`, `conflict`, `want`, `resend`, `rekey_*`): no more than 120 per minute per link
  (beyond that, `rejected{"rate_limited"}`); one resend in response to `want` at a time.
- `hello`: the sender's address hints (the relay and, in direct mode, IPs). Accepted only from the pinned key (§13).

## 13. Accept-list (SPEC §4, decision Q-5)

A pairwise endpoint accepts QUIC only from the contact's `EndpointId` from `TH`:
1. **Through a relay**: the relay reports the sender's `EndpointId` before the handshake; a foreign one → the packet is ignored, no response.
2. **Directly (UDP)**: the `EndpointId` is known only from TLS. A foreign key → the connection is closed with code `403` right after the
   transport handshake, before any application data and application cryptography. The pairwise endpoint's address is not published anywhere.
3. The TLS group on the link is checked too: not `X25519MLKEM768` → close.
4. In "relay only" mode the node connects to the contact **only through its own relay** (from its own relay map: n0 by default
   or explicitly configured). A relay suggested by the contact (in `addrs` or `hello`) that is not our own is rejected: the operator of someone else's relay
   would see our IP.

## 14. Places where primitives are combined (formal model input)

| # | Where | What is combined | Why |
| --- | --- | --- | --- |
| C1 | `psk_mac` | HKDF(`s`) as the HMAC key over the TLS exporter, both EndpointIds and the whole body of M1 (v1) | The "PSK" of SPEC §6 item 3 at the application layer; binding to the TLS session (D-7); the fields of M1 cannot be substituted without the link's secret (F-3) |
| C2 | `C_B` | SHA-256 over the exporter and `N_B` | Commit-then-reveal: B fixes its nonce before it sees `N_A` (SAS-MCA) |
| C3 | `TH` | SHA-256 over the version, suite, TLS group, endpoint keys, exporter, commitment, nonces, all of the sides' keys | A single transcript: a downgrade or the substitution of any key changes the SAS |
| C4 | `PRK` | HKDF-Extract over `X ‖ s` | The confirmation keys depend both on the hybrid PQ secret of TLS and on the link's secret |
| C5 | `K_A`, `K_B`, `link_id` | HKDF-Expand(PRK) with the role and `TH` in `info` | Different keys per role; the link ID is shared and unpredictable |
| C6 | `kc_*`, `mac_A`, `mac_B` | HMAC under `K_*` over a label and `TH` | Key confirmation; authenticity of the network "entered the code" and "confirmed" |
| C7 | `SAS` | HKDF over `TH`, `mod 10⁶` | A code for comparison by voice; because of `mod`, any code comes up with probability at most 4295/2³² ≈ 1.0000076·10⁻⁶ (statistical distance from uniform ≈ 2⁻¹⁷): negligible |
| C8 | libsignal | identities from `TH` pinned before PQXDH; `L_INIT ‖ TH`, `L_ACK ‖ TH` inside the first ratchet messages | Binds the E2E session to the SAS-verified transcript (D-8) |
| C9 | message `id` | BLAKE3 `derive_key` over `core` with a salt | The ID in the hash-DAG; the salt prevents guessing the text from the hash |
| C10 | `pad` | Length and zeros **outside** the libsignal ciphertext | Size padding; integrity comes from the libsignal MAC, the length is only for parsing |
| C11 | keystore (local) | Argon2id(password) → ChaCha20-Poly1305 key, AAD = file header; HKDF(root key) → SQLCipher key | The device key on disk without a TPM (Q-4); not part of the network protocol |
| C12 | message signature (§12) | Ed25519 link-root over a label, `link_id`, the recipient's key, `n` and `lp(core)` | Authorship and integrity of every message; cannot be redirected into another link or to another recipient (SPEC §7) |
| C13 | author chain (§16) | BLAKE3-DK over the previous value and the ID of message `n` | One summary (32 bytes per author) fixes all of the author's IDs in order: equal history copies are confirmed in one exchange |
| C14 | history fingerprint (§16) | BLAKE3-DK over `link_id` and the heads, `mod 1000` → 3 emoji | For display to a person; the exact comparison is done by the daemon on heads and chains |
| C15 | rekey offer (§17) | Ed25519 link-root over a label, `link_id`, the recipient's key, the time and the bundle bytes; the bundle's identity = the pinned one | A new ratchet session only from the holder of the link keys, fresh, confirmed by both owners (each enters the other's code: the first over the bundle, the second over the bundle and the response) |
| C16 | state counters (local, §17) | HMAC-SHA256 under HKDF(root key) over the link counters | The file outside the DB cannot be substituted without the root key; a rollback of the DB alone is visible |
| C17 | a side's agent key (§21) | A C12 signature by link-root over a `control`/`agent` message with the agent's key; then C12 with the agent's key. No new construction | A sub-identity signed by link-root (SPEC §5): without the link-root signature the agent's key is not an author in the link; the key is unique per link |
| C18 | short QR code (§29.9) | HKDF(`t`) → `s`; SHA-256 over a label and the record's exact bytes, truncated to 128 bits → `F`; Ed25519 by `E_A` over a label and the record | The invite's secret comes only from the code; the fingerprint in the code fixes the endpoint key, relay and expiry the directory serves, as if the code carried them; the signature is checked by the directory and the scanner |

## 15. Security goals, assumptions, limitations

**Model assumptions.** TLS 1.3 with `X25519MLKEM768` is a secure channel, strong as long as at least one of X25519 and ML-KEM-768 is strong;
the exporter is a PRF output of the TLS key schedule; HKDF and HMAC are PRFs; SHA-256 is collision-resistant (a random oracle in the model);
libsignal PQXDH and Triple Ratchet are secure according to their own analyses. The owners compare the code over an authentic channel (voice, in person).
The link may be intercepted (the attacker knows `E_A`, `s`, the relay).

**Goals.**
- G1 · Agreement: if A activated a link with keys `P_B`, then B activated a link with the same `TH` (and vice versa), except when the attacker's
  SAS happens to match, with probability ≤ 4295/2³² ≈ 10⁻⁶ per attempt (C7); there is one attempt per invite (the limit of 5 applies only to a wrong
  `psk_mac`, before the secret is checked).
- G2 · Commit-then-reveal: an attacker in the middle cannot choose their values after seeing both nonces: `N_B` is hidden by the
  commitment before `N_A`, and `N_A` is revealed before `N_B`. Offline SAS grinding is impossible.
- G3 · Activation only after both owners (§9).
- G4 · Secrecy of `K_A`, `K_B`, `link_id` and the E2E keys against a passive attacker, including a future quantum one ("harvest now").
- G5 · Downgrade is impossible: the version, `SUITE` and the TLS group are in `TH`; there are no legacy modes. While only one value is allowed, `TH` takes
  the implementation's constants; when a second version or suite appears, `TH` must include the values each side saw
  (A: those received in M1, B: those sent); otherwise, with broken TLS, a downgrade is possible (`formal/neg_nohdr.pv`).
- G6 · Pairing cannot be started without the link's secret: a wrong `psk_mac` is rejected, 5 failures burn the invite.

**Formal model** (`formal/`, pairing v1, ProVerif 2.05; results in `formal/run.log`, assumptions in `formal/README.md`).
G1–G3, G5 and the binding of E2E to `TH` (C8) are proven symbolically for an unbounded number of sessions against the strongest attacker: TLS
is compromised, the link is intercepted and can be substituted, the SAS is weak (the attacker fits their contribution to any code if they know the other
fields of `TH`), owner A has many invites at once, and the voice does not name the session.
G4: `K_A`, `K_B`, `link_id` are secret when TLS is intact (including against a future quantum attacker, even if the link leaked) or
when the link was not disclosed; the E2E key also when TLS is broken (ML-KEM in PQXDH holds it). G6 holds with compromised TLS. The probability
10⁻⁶ is not a result of the model but a separate argument (`formal/README.md`). What holds each condition of §9 against which attacker:
- `mac_B` (M5) and `mac_A` (M6) are authentic as long as `PRK` is secret, that is, TLS is intact **or** the link's secret has not leaked. If both are
  broken, the attacker computes both. Then "owner B entered the code" is confirmed for A only by the spoken "it matched" (A9), and
  "owner A confirmed" for B by the bundle signed by the identity from `TH` (B8): A creates it only after the owner's decision.
  The B8 check and this ordering are mandatory: without them B activates a link with the intermediary (`formal/neg_nopin.pv`).
- In v1 `psk_mac` covers the whole body of M1 (F-3): without the link's secret one cannot substitute `C_B`, `P_B` or the address hints in
  someone else's M1 even with broken TLS. A replay of M1 **in full** with broken TLS is still stopped only by the invite burning
  after the first correct `psk_mac` (§4): this is a mandatory property, not a convenience (`formal/replay_tnull.pv`:
  a full replay passes the MAC check but does not get past M3 without the link's secret; field substitution: `formal/psk.pv`; the v0 MAC:
  the attack in `formal/neg_v0mac.pv`).
- A spoken "it matched" does not name the session: owner A confirms the invite whose code they read out. In v1 the confirmation
  carries the code that the owner enters, and the daemon accepts "yes" only for the invite with that code (`docs/CONTROL.md` §6):
  the model with a voice channel shared by all invites gives Q4 `true`; "yes" without a code is an attack (`formal/neg_nocode.pv`). The code must
  be entered by the owner: a client that fills in the current code by itself removes this protection. Since D-95 the code may be
  left out when only one invite of the node showed a code while it was open: then the voice channel carries only this invite's code,
  and the model with one invite with a code per owner and a "yes" without a code gives Q4 `true` (`formal/button_single.pv`). With two
  codes at once the daemon requires the code (`code_required`). What remains is the human factor of §9: a click without having heard
  "it matched" about the code on the screen.

**Known limitations of v0.**
1. The last message (M8) may be lost: then the link is active on A and not active on B. This is visible (A's queue is not delivered);
   the fix is to pair again. The "two generals" problem cannot be solved without an extra round.
2. The invite lives in the daemon until its TTL and survives closing `antenna invite`. Until D-171 it did not survive a
   daemon restart; since pairing v2 (§29.5) an invite is kept in the encrypted store and comes back after a restart, a
   lock and a phone's park, with the same endpoint key.
3. Short PAKE codes (SPEC §6, v0.3) are not implemented. The emoji SAS is a representation of the same code (§7).
4. Message signatures exist from link format v1 (§12). Joint checkpoints (Ed25519 + ML-DSA-65) are v0.2, deniable mode
   (a MAC instead of a signature) is v0.3 (SPEC §17). A full binary search over the Merkle tree (SPEC §8 item 3) is v0.2; in v1 the place is found by
   chain checkpoints (§16).
5. A cached link connection keeps QUIC keep-alive while it is open: the contact sees that the node is online.
6. When joining via a link, B connects to the relay from the link: its operator (possibly A itself with its own relay) sees B's IP.
   This happens before the SAS and does not depend on the trust level; whoever does not trust the relay in a link should not join through it.
7. Local authentication (slice 2): `invite`, `join`, `pairing confirm/cancel` require the owner password on every call;
   agents talk to the daemon with tokens and do not have the owner's commands (`docs/CONTROL.md`). The boundary is drawn between processes
   of the same uid; the limits are in `docs/CONTROL.md` §11.
8. A message that the contact rejected 5 times (except for the temporary `internal` error) is taken off the queue and marked `failed`
   (visible in `antenna contacts`), rather than silently lost.
   For levels 1–2 (presence is forbidden, SPEC §4) this has to be closed in the next slice.

## 16. History verification (SPEC §8)

**Author chain.** Each side's messages are numbered by its counter `n` (§12). For author `Z` and `k ≥ 1`:

```
chain_Z(0) = 0³²
chain_Z(k) = BLAKE3-DK("x 2026-10-02 author-chain v1", chain_Z(k−1) ‖ id(Z's message with n = k))
count_Z    = the largest k for which the side has all of Z's messages with n = 1…k
```

A message ID fixes its content and its parents, so two copies of a link's history are equal if and only if for both
authors `count` and `chain(count)` match (and, as a consequence, the heads).

**Summary** (`sync`; the request and the response have the same shape; it travels under the link's TLS, contains no message content, only hashes and counters, and
works without the ratchet, that is, also during a state rollback):

```cddl
sync-summary = {
  "v": 1,
  "heads": [* bstr .size 32],                                         ; the side's heads, in ascending order
  "authors": [* { "author": bstr .size 32, "count": uint, "tip": bstr .size 32 }],   ; both sides of the link
  "audit": "ok" / "unchecked" / { "damaged": place },                 ; the check of the side's own copy (below)
  "state": "ok" / "rolled_back" / "read_only",
}
place = { "author": bstr .size 32, "n": uint }
```

The side that has no fewer of author `Z`'s messages (`count_mine ≥ count_theirs`) compares `chain_Z(count_theirs)` of its copy with
the other side's `tip`:
- if they match and it has more, it sends the contact `n ∈ (count_theirs, count_mine]` (`resend`, E2E, in batches of ≤ 64 envelopes and ≤ 512 KiB;
  its own messages that are still in the queue are delivered by the queue);
- if they don't match, the copies diverge at `n ≤ count_theirs`: search for the place (below).

The recipient of `resend` checks each envelope as for `deliver` (ID, the author's signature from either of the two sides with the recipient key
"the other side", limits) and saves it as restored (not "unread": agents do not receive it again). Resending is not
subject to the level's limit, so messages from the contact that are **new** to the recipient are accepted only with `n` no greater than the counter
the contact itself declared in its last summary, and no more than 1000 per unlock (100,000 after a rekey, §17); messages requested with
`want` (evidence, restoration, missing parents) are always accepted. In "read-only", only requested ones. After
the resend the sides repeat `sync`.

**A restore waits for the owner** (D-164 amended 2026-12-07). A side keeps, per link and author, the longest prefix
`held_Z` the contact has proved holding: a summary whose `count_theirs` it checked against its own chain (the `tip`
matched). Resending `n ≤ held_Z` again is a **restore**: the contact's copy lost what it had (a reset device, a lost
history file) or someone holding the link keys without the history (a seized phone's receive store) asks for it. The side
then resends only `n ∈ (max(count_theirs, held_Z), count_mine]` (catch-up of what the contact never confirmed: gaps, a
message lost in transit) and holds `n ∈ (count_theirs, held_Z]` as one request per link for its owner, with the count
and the span of dates. The same gate covers `want`: an ID inside the proven prefix is resent only while restoring is
allowed, or alone at a place the side knows differs (a divergence it recorded, `audit = damaged(place)` from the contact:
the evidence and repair above), at most 8 a day per link. The owner's `allow` resends now and lets the link restore
freely for 30 minutes; a rekey (§17, both owners typed each other's codes) does the same. `decline`, or a week without
an answer, drops the request; a new one is raised at most once a day per link. Nothing on the wire changes: the
contact gets the same answers and is told nothing. A summary that came through a mailbox (MAILBOX §17) may be older
than one already taken, so it raises no request. A side older than this resends as before.

**"History verified"**: the heads, counters and chains of both sides match, both copy checks are `ok`, there are no rollbacks. Verification happens on
every new link connection before the queue is delivered, after a batch of messages (1.5 s without activity) and on `antenna verify`.
Two sides with mailboxes that do not meet directly send the summary alone through the mailbox, inside the ratchet (`docs/MAILBOX.md`
§17, D-146; experimental).
**Fingerprint** (the same on both sides when the history is verified):

```
fp = BLAKE3-DK("x 2026-10-02 history-fingerprint v1", link_id ‖ h₁ ‖ … ‖ h_k)    ; heads in ascending order
d  = u32be(fp[0..4]) mod 1000  → 3 digits with leading zeros → 3 emoji from the table in §7 (the same 10 animals as the SAS)
```

1000 variants are a representation for people ("I have 🐼🐶🐓" — "me too"); the exact comparison (32 bytes per head and chain)
is done by the daemon. The bias of `mod 1000` from uniform is less than 2⁻²².

**Check of the side's own copy** (once after unlock, after restoration and on `antenna verify`): each ID is recomputed from
the bytes of `core`; the author, `n`, lamport, time, type and displayed text are checked against `core`; the chains are rebuilt; the heads
are recomputed from `core.parents`. A manual edit in the DB without recomputing the ID shows up here with the exact place: the side reports
`audit = damaged(place)`, its copy switches to "read-only", and the contact's side shows "the contact's copy is damaged".

**Searching for the divergence point** (IDs changed, re-signed and so on):

```cddl
chain-query = { "author": bstr .size 32, "from": uint, "to": uint, "step": uint }   ; n ∈ [from, to], multiples of step
chain-point = { "n": uint, "tip": bstr .size 32, "id": bstr .size 32 / null, "sig_ok": bool / null }
conflict-note = { "place": place, "id": bstr .size 32, "sig_ok": bool }
```

The interval is `(lo, hi]` (the chains are equal at `lo` and not at `hi`). While `hi − lo > 1024`, points are requested at a step that is a multiple of 1024
(chain checkpoints that each side keeps in memory: 32 bytes per 1024 messages), no more than 1024 points; the first
mismatching point narrows the interval to one step. Then points with step 1: the ID and the signature check of the responder's own copy.
The first `n` with a different ID is the place. **For 1 million messages of an author**: 2 exchanges (976 points and ≤ 1024 IDs), ≤ 64 KiB over the network,
answers from memory and ≤ 1024 IDs from the DB (measured: 65 ms); for 1 billion, 3 exchanges. Checking one's own copy for 1 million takes 7.3 s (D-44). A full binary search over the Merkle tree (SPEC §8 item 3, ≈ 20 rounds of
32 bytes) is v0.2; this method finds the same place in fewer rounds at the cost of a larger volume.

**Whose copy was altered** is decided from the signatures of both copies at the divergence point, and **the side checks both itself**: its own copy locally,
the contact's copy by requesting it with `want` (it arrives as a resend and is checked like any other). The contact's word (`tip`, `id`, `sig_ok` in
`chain`/`conflict`) does not count as evidence:

| Signature of my copy | Signature of the contact's copy | Conclusion |
| --- | --- | --- |
| invalid | valid | my copy was altered (`signature_invalid`) |
| valid | invalid | the contact's copy was altered (does not block my side: my copy is intact) |
| valid | valid | both are signed with the author's key: the author's side signed two versions (`two_signed_versions`): its copy was altered by someone who has its key, or it forked the history |
| invalid | invalid | both were altered |
| valid | not yet arrived | the contact reports a difference (`contact_reports_difference`): shown without blocking until the contact's copy arrives and is checked |
| place not found (the `chain` answer contradicts the summary) | — | the divergence is not recorded |

The contact's copy is accepted as evidence only at the place `(author, n)` where it was requested, no more than 16 at a time and
for no longer than 10 minutes. A proven divergence in which the side's own copy was altered or the history was forked (two signed versions)
is recorded on the side and survives a restart; the link is "read-only" (sending and receiving new
messages: the temporary rejection `read_only`; only requested copies are resent) until the owner decides: accept the divergence
(`antenna verify --accept`, with the password; an accepted divergence stays displayed as a divergence) or, if the side's own copy is damaged with the same ID,
restore it from the contact's copy (`antenna verify --repair`: `want`, then `resend`, the author's signature is checked). An unproven one
(the contact's word) is shown without blocking. When the copies match again (the summaries are equal), unproven divergences and divergences accepted by the owner
are cleared. Messages with unknown parents are accepted, and the missing parents of this
link are requested with `want` (the check is within the link: from the absence of a `want` the contact does not learn about messages of other links).

**Rollback on the contact's word.** The statement "I have more of your messages than you do" blocks the side's sending even without
evidence (the safe side: if it is true, encrypting is not allowed); this way a contact can push **its own** link into a rekey,
which is a denial of service for that link only, which the contact can cause anyway. After a rekey, "recovery" lasts no
longer than 2 minutes if the contact does not resend what it declared.

## 17. State rollback protection and rekey (SPEC §8, §13)

**State counter.** Every transaction that changes the link's ratchet session (encryption, decryption, rekey) increments
the link's counter in the DB, and **after** the commit writes it to a separate file `state-counters.cbor` outside the DB:

```
file = CBOR({ "v": 1, "links": [* { "link": bstr .size 32, "counter": uint }], "mac": bstr .size 32 })
mac  = HMAC-SHA256(HKDF-SHA256(salt "x/device/v0", device root key, "x/device/v0/state-counter-mac"),
                   "x/state-counters/v1" ‖ u32be(k) ‖ (link_id ‖ u64be(counter))…)      ; in ascending link_id order
```

The file is written atomically (temporary file, fsync, rename); the values only grow. After a crash between the DB and the file, the file lags
behind the DB and catches up; there are no false positives. On unlock: the DB counter is less than the file's: the DB was restored from an old copy,
and the link is blocked (`rolled_back:local_counter`); the file is missing or its HMAC does not match with non-zero counters: blocked too
(`counter_file_missing` / `counter_file_damaged`, the safe side). **The contact sees the rollback in the numbers**: in the summary (§16)
it has more of my messages than I do, so my side blocks itself (`rolled_back:contact_numbers`), and its side
shows "rollback at the contact" and holds back delivery. This also catches a rollback of the whole data directory or a VM snapshot, which
a file on the same disk cannot see.

A blocked link encrypts nothing new (sending gives `rekey_required`), rejects incoming messages temporarily, and answers summaries.

**Rekey** (both owners enter the code read out by the other and confirm with the password; `antenna rekey <contact>`):

```cddl
rekey-offer = { "bundle": bstr,          ; CBOR(bundle §6): fresh prekeys on the identity pinned at pairing
                "ts": uint,              ; Unix ms; older than 10 minutes is rejected
                "sig": bstr .size 64 }   ; Ed25519(root, "x/link/v1/rekey-offer" ‖ link_id ‖ recipient_root ‖ u64be(ts) ‖ lp(bundle))
```

1. The side with the rollback (B; `antenna rekey <contact>` without a code; the side without a rollback **cannot** make an offer, otherwise whoever
   stole a copy of B's DB would get their offer accepted) creates a fresh bundle (a one-time prekey, a signed prekey, a KEM prekey
   ML-KEM-1024, identity signatures), keeps the prekeys in memory, sends `rekey_offer` and shows the owner the **first code**:
   `u32be(HKDF-SHA256(salt "x/link/v1/rekey-code", link_id ‖ H(bundle), "x/link/v1/rekey-digits")[0..4]) mod 10⁶`: 6 digits
   (or the same 10 animals, §7). Owner B reads the code out to owner A by voice. Repeating `antenna rekey` within the window sends **the same**
   offer (the same code): A will never have two different ones; in the last 30 s of the window: "retry in N s", then a new one.
2. A checks the link-root signature, freshness and `bundle.identity_key` = the pinned one, answers `pending` and notifies the owner
   (the notification does not contain the code). Owner A enters the code heard from B (`antenna rekey <contact> --code …`, password): if the code does not match the
   code of **this** offer, it is rejected (`sas_mismatch`), like the pairing confirmation with a code (F-4): "consent" does not name the
   offer, the code does.
3. A: `process_prekey_bundle` → a new session (the previous one is archived), the first message `PreKeySignalMessage(L_REKEY ‖ link_id ‖
   H(bundle))`, `L_REKEY = "x/link/v1/rekey-init"`, sent as a `rekey_init` request. The accepted offer (the hash and the first message)
   is kept in A's DB until confirmation: a retry after a disconnect or restart sends **the same** response.
4. B checks the response with a trial decryption using its fresh prekeys (the transaction is rolled back: a session is **not** created, the block
   is **not** lifted), remembers it and answers `pending`. A shows its owner the **second code**:
   `u32be(HKDF-SHA256(salt "x/link/v1/rekey-confirm", link_id ‖ H(bundle) ‖ H(init), "x/link/v1/rekey-digits")[0..4]) mod 10⁶`,
   `H(init) = SHA-256(type ‖ libsignal bytes)` of the first message without padding. Owner A reads it out to owner B.
5. Owner B enters the second code (`antenna rekey <contact> --code …`, password; a wrong one gives `sas_mismatch`). Only now does B decrypt
   the first message for real, check the plaintext, raise the state counter above the file, lift the block and
   send, as a `rekey_ack` request, `SignalMessage(L_REKEY_ACK ‖ link_id ‖ H(bundle))`, `L_REKEY_ACK = "x/link/v1/rekey-ack"`
   (contact unreachable: retry until the end of the window; a repeated `rekey_init` with the same response gets the same `rekey_ack` back).
6. A decrypts the acknowledgement: the session is confirmed; if A had a rollback too, its block is lifted the same way. Both sides
   **re-encrypt their queues** with the new session (old blobs encrypted with the previous state are not sent) and verify
   the history: whatever was lost in the rollback (one's own and the other's messages) comes back as a resend (§16). While the contact has more of my messages
   than I do, my new messages wait (`recovering`): otherwise their `n` would collide with the lost ones. My undelivered messages
   whose `n` are already taken by returned ones are sent again with the next `n`.

**Conflict.** A second, different offer within 10 minutes of the first being received (on A), or a second, different response to one
offer (on B), burns both (`rejected{"conflicting_offers"}`, owner event `rekey{conflicting_offers}`): someone else also has the contact's link
keys. There is no commitment in the first code, so a bundle ground to match an overheard code (10⁶ attempts) must not
take the place of the real one, either after a conflict or after the real offer has expired: A remembers the codes of **all**
received offers (one day, up to 1024, in the daemon's memory), and an offer with a code seen before but a different bundle is a
conflict. After a conflict, the contact's offers and responses are not accepted for 10 minutes. There is nothing to grind the second code against: the response to
B's offer is saved before owner A sees the second code, a different response burns the offer itself, and the next
offer is a new bundle and new codes. The real side starts over.

Why both owners confirm, each with the other's code: whoever stole an old copy of B's (or A's) DB has all of the link's
long-lived keys; a rekey without the other side's confirmation would give them a fresh working session in the victim's name and
cancel the ratchet's post-compromise security. The first code confirms to A that the offer comes from the real B; the second code
confirms to B that the response comes from the real A. The second code is also needed because the `contact_numbers` rollback flag is set by the
contact's word: the holder of a stolen copy of A's DB can tell B that it has more of B's messages, and B will block itself and offer
a rekey, but without the second code from the real A the attacker's response will not create a session (review recheck, finding N1). The offer,
the response and the wait for confirmation live 10 minutes. The accepting side's accepted offer is kept in the DB; the offer and the response on
the side with the rollback, and the remembered codes, are in the daemon's memory: restarting it in the middle of a rekey means starting over.

## 18. Receipts in the shared history (SPEC §9, maintainer decision Q-16)

An action by an agent or the owner requested by a contact is a `type: "receipt"` message in the link's history: signed, part of the DAG,
delivered to the contact, verified together with the rest of the history. A receipt is written:
- for an agent reading the contact's messages (`read_messages` / `read_history`, `refs` = the IDs read), **only for contacts
  of level 3+** (SPEC §4: "read" from level 3);
- for an agent action prompted by the contact's data, i.e. a tool check (`check:read|write|exec`: `denied`,
  `approval_required`, `approved` by the owner's decision), to the contact that is the source of that data;
- for files, to the contact whose file it is (§19): `accept_file` / `accepted` on accept (`refs` = the offer message;
  `name_number` when the file got a numbered name, only to a node with `file-saved-as/0`),
  `reject_file` / `denied` on a rejection based on the manifest or the check (threat, damaged file), `reject_file` / `rejected`
  on a refusal by the owner or the agent; `request_file` / `allowed` or `denied` as the answer to a request from `shared/`;
  by the sender of a file, `withdraw_file` / `withdrawn` (`refs` = its own offer) when it withdraws an offer the contact has not
  answered (§19, only to a node with `file-withdraw/0`);
- for a file the recipient holds for its owner (§19 "The file's fate", only to a node with `file-fate/0`), `check_file`
  / `held` with `why` and `rules` (`refs` = the offer); the same node gets `why` and `rules` on `reject_file` / `denied`;
- for a text message addressed to an agent the recipient's node does not have, `deliver` / `no_such_agent`
  (`actor` "owner", `refs` = those messages), so the sender learns that nobody there reads it (§23, only to a node
  with `no-agent/0`, only to contacts of level 3+).

The agent's tool checks for contacts of **levels 1–2** (`check:*` without `refs`) are batched (decision Q-22): identical ones
(agent, action, decision) accumulate for up to 10 minutes and are written as one receipt with `count`; the batch is also written on `antenna lock`. The details
of each check are only in the local audit log.

Approvals of **sending** (secret scanner, no-write-down, flow between links) are not written to the shared history: otherwise the recipient or
the source would learn about another link's data. A receipt contains no text, no policy reasons (except a file's fate, a
closed vocabulary about the sender's own file, D-130), no trust level (SPEC §7) and no labels of other
links (SPEC §5); `action` and `decision` are closed vocabularies (§12), `actor` is `[A-Za-z0-9._-]{1,64}`. Identical receipts without
`refs` are written no more than once a minute per link. The details stay in the node's local audit log. While the link is blocked (rollback,
divergence), receipts are written only locally. The contact's receipts are not given to agents (not in `inbox`, `history` or
`log`): they are the contact's data, not messages.

## 19. Files (SPEC §7 "Files and streams", §10)

A file travels two ways: the **offer** is an ordinary link message (E2E, signed, in the DAG), the **content** is `xfile/0`
ciphertext as an iroh-blobs 0.103 blob over the endpoint of the same link. Implementation: `crates/antenna-files` (AGPL), types: `antenna-proto::files`.

```cddl
file-offer = {
  "manifest": signed-manifest,
  "secret": bstr .size 32,       ; the file secret: the STREAM key is derived from it and the header salt (inside E2E)
}
signed-manifest = {
  "body": bstr,                  ; CBOR(manifest): exactly the signed bytes, ≤ 16 KiB
  "sig": bstr .size 64,          ; the author's Ed25519 link-root, below
}
manifest = {
  "v": 0,
  "file_id": bstr .size 16,      ; random: distinguishes repeated sends of the same content
  "name": tstr,                  ; 1…1024 bytes, no control characters, Unicode tags or text direction characters
  "mime": tstr,                  ; the type by content at the sender, ASCII 1…128
  "size": uint,                  ; size of the plaintext content
  "blake3": bstr .size 32,       ; BLAKE3 of the plaintext content
  "blob": bstr .size 32,         ; the iroh-blobs blob hash = BLAKE3 of the xfile/0 ciphertext
  "blob_size": uint,             ; = the ciphertext length for size (checked)
  "sender_check": { "verdict": "clean" / "suspicious" / "threat" / "failed", "findings": [* tstr] },  ; ≤ 64 codes
  "created_ms": uint,
}
file-request = { "path": tstr }  ; a path inside the contact's shared/: "/"-separated, no "..", no absolute paths
```

**Manifest signature:** `Ed25519-Sign(sk_author, "x/file-manifest/v0" ‖ 0x00 ‖ link_id ‖ recipient_root ‖ body)`: the keys
are the same as for the message signature (§12); a manifest cannot be forwarded into another link or to another recipient.

**The `xfile/0` format** (STREAM from `aead-stream` 0.6 over ChaCha20-Poly1305, D-F-2):

```
header  = "xfile/0\n" (8) ‖ u32be(65536) ‖ salt (32)                         — 44 bytes, in the clear
key     = HKDF-SHA256(salt = salt, ikm = secret, info = "x/file/v0/stream-key")
chunk_i = ChaCha20-Poly1305(key, nonce = 0^7 ‖ u32be(i) ‖ last_flag, aad = header, ≤ 64 KiB of plaintext)
blob    = header ‖ chunk_0 ‖ … ‖ chunk_last   (an empty file is one empty last chunk)
```

**Transfer.** The sender puts the ciphertext into the store **of its link** (a separate iroh-blobs directory and database per link)
and allows serving only this hash: whole, or any of its chunk ranges (early play, §27.2, D-166). The recipient downloads the blob over the same link endpoint (ALPN
`/iroh-bytes/4`; the link's accept-list lets in only the contact, and the handler additionally checks the connection's `EndpointId` against
the contact's key): a foreign hash, push, observe and hash-seq are refused (D-F-10). The hash is verified while
downloading (BLAKE3 verified streaming); after a disconnect the download resumes from the last verified chunk; more than
`blob_size` aborts it. The sender serves the blob until the recipient's `accept_file` / `reject_file` receipt referring to
the offer, or for 14 days.

**Through the mailbox** (D-187, experimental, MAILBOX §9.4). To a contact that takes mailbox copies, a ciphertext of at
most 25 MiB also goes into its mailbox right after the offer, as pieces of 72 KiB, each an end-to-end frame inside the
link's ratchet that is not a history message:

```cddl
mbx-file   = { "file": file-piece }
file-piece = {
  "id": bstr .size 16,           ; the manifest's file_id
  "blob": bstr .size 32,         ; the manifest's blob (BLAKE3 of the whole ciphertext)
  "size": uint,                  ; the manifest's blob_size, ≤ 26214400
  "i": uint,                     ; the piece's number: bytes i·73728 … of the ciphertext
  "data": bstr,                  ; 73728 bytes, the last piece the rest
}
```

A direct `deliver` carrying one is refused. The receiver stores each piece (a repeat is one), joins them once all are
here and the offer is recorded, and takes the result as the download of step 2 below only if it is exactly the
manifest's `blob` and `blob_size`; a piece that disagrees with the others of its file or its own length is refused.
When the contact's node lists `mbx-file/1`, this is the only way: the blob is not served over the link and not pulled
(the receiver waits for the last piece); to an older node it is also served as below. A link at level 1 and a message
request take no pieces (refused for good).

**Withdrawing an offer** (since `0.1.0-preview.5`). Until the recipient answers, the sender's owner may withdraw the offer: the
sender stops serving the blob at once (it goes to the link store's garbage collection) and, **only if the recipient's node answered the
feature `file-withdraw/0`**, sends a receipt `withdraw_file` / `withdrawn` with `refs` = the offer message. The recipient's node then
deletes its copy that is not accepted yet exactly as on a rejection (the record and the file key are wiped, the ciphertext goes to
garbage collection, a repeat of the same offer is not taken), sends no receipt back, and tells its owner (`file` event with
`state: "withdrawn"`); an accepted file stays where it was. A recipient acts only on its own link's quarantine, so a contact can
withdraw only its own offers. A node without the feature would refuse the receipt's unknown action (strict vocabularies, §12) and the
two copies of the history would differ, so it gets none: for it the withdrawal only stops the serving, and a copy it already
downloaded stays there until its owner decides.

**Recipient** (SPEC §10, the order is mandatory):
1. check the manifest signature with the contact's key, the fields and **the level before downloading**: level 1 and below, exceeding the level's daily
   volume, more than 256 unaccepted files on the link: rejected without downloading and without a record (receipt `reject_file` /
   `denied` to the contact);
2. download the ciphertext into quarantine (the link's store + a record encrypted with the node's quarantine key);
3. decrypt, and the BLAKE3 of the plaintext = the manifest's `blake3` (otherwise rejected, receipt `denied`);
4. check in an isolated process (Landlock + seccomp + rlimits; type by signature, polyglots, archives without unpacking,
   YARA-X, an optional external antivirus), preview (pixels and cleaned text);
5. levels 1–2: threat → receipt `reject_file` / `denied` to the contact immediately; the record is kept for 7 days for the owner's decision
   (`--force`), then deleted; otherwise it waits for an explicit accept (by the owner) into `inbox/`. Levels 3–5 (D-130): a file the rules hold
   waits for the owner's keep-anyway (`--force`), receipt `check_file` / `held` to a node with `file-fate/0`; any other file is accepted at
   level 5 by the daemon and waits for an explicit accept (by the owner or the agent) into `shared/` at 3–4; receipt `accept_file` / `accepted`.

**A taken name** (D-128). When another file has the offered name in the destination folder (ignoring case and Unicode
form) and the accept names no other one, the file is saved as `<stem> (n).<ext>` with the first free `n` from 2 to
1000 (a double extension such as `.tar.gz` stays whole; a dot file and a name without an extension get the number at
the end). The name is claimed in one step that fails rather than replace (`linkat` of the unnamed file,
`renameat2(RENAME_NOREPLACE)`), the next number on failure. A file with the same size and BLAKE3 under the name or a
number is accepted as that file, without a copy. The `accept_file` / `accepted` receipt then carries `name_number` = `n`
to a node that answered `file-saved-as/0`; that node derives the name from its own manifest. A name chosen by the
recipient's owner is not told. The recipient checks `name_number` like the other receipt fields: 2–1000, on
`accept_file` / `accepted` only.

**What holds a file, and the file's fate** (D-129, D-130). From the recipient's level 3, the check's heuristics (markup
or a script in a file, an HTML polyglot, a secret pattern, an unknown type) do not hold a file: they are labels, and
the file is accepted as its level says (at level 5 by the recipient's daemon at once). Held for the recipient's owner,
at every level from 3: native executables, installers and disk images (a file a release manifest signed by a key the
recipient pins lists by name, size and SHA-256 excepted: the signed update flow), archives holding those, signature hits
(an antivirus hook, EICAR, the owner's own YARA rules), a failed check; at levels 3–4 also archives not opened whole or
with a dangerous structure. The check opens every ZIP, tar and gzip member in its sandbox's memory for its first bytes;
an image's own metadata (PNG `caBX`/`iTXt` XMP/`eXIf`/`iCCP`, JPEG APP segments with a metadata identifier, WebP `XMP `
/`EXIF`/`ICCP`/`C2PA`) is not read as HTML. At levels 1–2 a threat is refused at once (`reject_file` / `denied`), as
before. A node that answered `file-fate/0` is told: `check_file` / `held` (`refs` = the offer) with `why` and `rules`
when its file waits for the recipient's owner (levels 3–5), and `why` with `rules` on a `reject_file` / `denied`
(`limit` for every refusal by the manifest, so as not to tell which; `damaged` for content that does not match the
manifest; `threat` at levels 1–2). The sender keeps serving a held file until the final `accept_file` or `reject_file`
or 14 days. A node without the feature gets no `check_file` (it would refuse the unknown action and the two histories
would differ) and `reject_file` / `denied` without the fields; it learns the outcome from the final receipt. The
`rules` of a hold are facts about the sender's own file (its type, a signature): a contact learns nothing it could not
learn by running the open checker itself, except that the recipient's antivirus or own rules matched (`av`,
`yara:extra`, never their names). An agent's file offer is signed by the agent's key in the link (§21), like its
messages, so the recipient can save an agent's files apart; the manifest is still signed by the link-root.

**Request from `shared/`** (`file-request`): only a node that has the contact at level 3+ answers; the path is opened without
following symbolic links at each step and only inside the `shared/` folder of this link; a file with secrets,
one that failed the check at the sender, or one with hard links is not served automatically; per link: one request
at a time, ≤ 20 per hour, the same unanswered file is refused, unanswered serving is ≤ the level's daily volume. The answer is an ordinary `file` offer (the requester gets the same
quarantine) and the receipt `request_file` / `allowed`; a refusal is the receipt `request_file` / `denied` without a reason.

## 20. Streaming messages (v0.2; "the agent's reply as it is being written")

A stream is a "live" display of a message that is still being written (an agent's reply, `<program> | antenna send --stream`). The history,
hash-DAG, signatures and verification (§12, §16) get **only the final message**: an ordinary signed `type: "text"` message, which
goes through the ordinary queue (outbox) and verification. The chunks are ephemeral: they are neither in the DB nor in verification. Implementation:
`crates/antenna-core/src/stream.rs`, formats: `antenna-proto::stream`; decisions: DECISIONS D-63…D-66.

**Boundaries.** The sender streams only if its trust level for the contact is ≥ 3 (a stream is a typing indicator, SPEC §4) and
the message does not require approval for reasons known in advance (link isolation, the agent's no-write-down). The recipient
accepts a stream only if its trust level for the sender is ≥ 3 (otherwise `rejected{"level"}`). The sender's secret scanner
checks every chunk before sending, holding back the tail (D-40): if a secret is found, the stream is cut (`cut`) and the
whole message goes to the owner for approval. "What the source is busy with" (`activity`) is sent only to contacts at levels 4–5.

**Opening** is a link request on a separate bi-stream (§12):

```cddl
link-request /= { "stream_open": { "blob": routing-blob } }   ; E2E: the plaintext is CBOR(stream-open)
stream-open = {
  "v": 0,
  "id": bstr .size 16,           ; random stream ID
  "secret": bstr .size 32,       ; the stream secret (inside Triple Ratchet, like the file secret of §19)
  "ts": uint,                    ; Unix ms, the sender's clock
  ? "agent": tstr,               ; the sender's agent that writes, by its name in this link (§21); only to a node
                                 ; with "stream-agent/0"
}
```

`agent` names the side's agent that writes, so the recipient's live display shows who writes before the final message
arrives (the window puts the bubble in that agent's chat). It follows the name rules of §21, otherwise the opening is
`rejected{"malformed"}`. It is the sending node's word for the display only: the final message's `author` (an announced
agent key, §21) is what counts, and the history never stores this name. A node without `stream-agent/0` parses
`stream-open` strictly, so it gets the opening without the field; a sender that does not know the contact's features
yet sends it without the field too.

`stream-open` is encrypted with the link session (Triple Ratchet, type 2, SignalMessage only) like an ordinary message, but it is not
part of the history; the ratchet state and the state counter (§17) are committed on both sides, as with `deliver`. The recipient
checks the level, the level's incoming limit (the backpressure of §12: an opening counts as one message), no more than
4 concurrent streams per link, that the link is not blocked by a rollback/divergence, the decryption and `v`, and answers on **the same**
bi-stream with a `link-response` frame: `"ok"` or `{ "rejected": { "reason" } }` (`level`, `busy`, `rate_limited`,
`read_only`, `malformed`, `duplicate`). A node without §20 does not parse `stream_open` and answers `rejected{"malformed"}`;
the sender then sends only the final message.

**Chunks**: after `"ok"`, on the same bi-stream, frames `u32be(len) ‖ CBOR(stream-frame)`, `len ≤ 80 KiB`:

```cddl
stream-frame = { "c": bstr, "last": bool }
stream-piece = {                 ; the chunk's plaintext before padding
  "text": tstr,                  ; continuation of the text (may be empty: "alive", an activity change)
  ? "activity": tstr,            ; what the source is busy with (≤ 64 characters; "" clears it), only to contacts at 4–5
  ? "end": "done" / "interrupted" / "cut",   ; only in the last chunk
  ? "final_id": bstr .size 32,   ; only in the last one: the ID of the final message (§12)
}
```

```
key      = HKDF-SHA256(salt = id, ikm = secret, info = "x/stream/v0/key")
aad      = "x/stream/v0/piece" ‖ link_id ‖ id
c_i      = ChaCha20-Poly1305(key, nonce = 0^7 ‖ u32be(i) ‖ last, aad, pad(CBOR(stream-piece)))   — STREAM (aead-stream StreamBE32)
pad(x)   = u32be(len(x)) ‖ x ‖ 0x00…  up to a bucket of §12 (256, 1024, 4096, 16384, then multiples of 16384)
```

This is the same off-the-shelf STREAM construction as for `xfile/0` files (§19, D-F-2): the chunk index and the "last" flag are in the nonce;
reordering, substitution, truncation and appending after the last chunk are decryption errors. `last` in the frame is a hint about
which function to call; tampering with the flag from outside breaks decryption. Limits: ≤ 8192 chunks, stream text ≤ 64 KiB − 64 B,
a stream ≤ 30 minutes, ≤ 60 s between frames (if the source is silent, the sender sends an empty chunk every 15 s). After
the last chunk the recipient answers `"ok"`. A QUIC stream reset, a timeout or a decryption error interrupts the stream.

**Final message.** The sender creates the final `text` message (signature, author counter, everything per §12) with the **salt**

```
final_salt = HKDF-SHA256(salt = id, ikm = secret, info = "x/stream/v0/final-salt")
```

instead of a random one (`envelope-core.salt`), puts it in the queue, waits for delivery confirmation (≤ 5 s) and only then sends
the last chunk `{end, final_id}`. The salt is still unpredictable to anyone but the two sides of the link: the final message's ID
cannot be guessed from the text (§12). The final message's text is the whole stream text; if the source broke off (the agent crashed or timed
out, the input was interrupted, the text is longer than the limit), it is the text that arrived plus the string `"\n\n[interrupted]"`, `end = interrupted`.
If the final message needs approval (secret scanner), the last chunk is `{end: "cut"}` without `final_id`; after the owner approves,
the final message goes through the ordinary queue with the same salt.

**The recipient learns about the final message** in two ways: (1) the last chunk with `final_id`: if a message with this ID is already in the link's
history, its author is the contact and its `salt` equals the stream's `final_salt`, a `final` event; (2) any new incoming `text`
on the link whose salt equals the `final_salt` of a recent (≤ 15 minutes) unfinished stream: a `final` event (link dropped, final message
after approval, final message arrived after the last chunk). An announced final message that has not arrived within 30 s: `interrupted`. A final message without
a stream (a node without §20, level 1–2) is an ordinary incoming message.

**What the network and the relay see.** As with messages: ciphertext under the link's TLS; chunk sizes are padded to buckets, but the number of chunks
and the moments they are sent are visible (the rhythm of writing), which is why streams are only for levels 3+.

## 21. A side's agents: sub-identities in a link (v0.2, SPEC §5; DECISIONS D-75)

SPEC §5: "the owner's agents are sub-identities inside a link, signed by its link-root key; the contact sees "Bob",
"Bob / claude-backend"". The trust level stays per link (SPEC §9: a person and their agents are one contact).

**Node features**: a link request on every new connection after `hello`:

```cddl
link-request  /= { "features": { "list": [* tstr] } }     ; the sender's features
link-response /= { "features": { "list": [* tstr] } }     ; the recipient's features
; known: "agents/0", this section; "addr/0", §23; "file-withdraw/0", §19; "no-agent/0", §23; "device/0", §24;
; "picture/0", §25; "stream-agent/0", §20; "file-addr/0", "file-saved-as/0", §19; "agent-connect/0",
; "agent-approve/0", "agent-stop/0", §24; "urgent/0", §23; "name/0", "read/0", §31; "groups/0", "groups-mbx/1",
; "groups-details/1", "groups-info/1", "groups-link/1", "groups-call/1", "groups-contact/1", §28; "react/0", §32; "note/0", §33;
; "msg-actions/0", §34; "note-change/0", §33.1; "typing/1", §35; "service/1", a role (below). Unknown
; names are skipped; ≤ 64 names of ≤ 32
; characters each (nodes of earlier releases keep ≤ 32, see below)
```

The names a node of this release lists, and the bit a node keeps each in while it remembers a contact's list (only in
memory, rebuilt from the names on every connection, so the bits are not a format; no two names share a bit, which the
build checks):

| Bit | Name | Section | Bit | Name | Section |
| --- | --- | --- | --- | --- | --- |
| 0 | (the list is known) | — | 15 | `call/0` | §26 |
| 1 | `agents/0` | §21 | 16 | `closeness/0` | §30 |
| 2 | `addr/0` | §23 | 17 | reserved for `record/0` (call recording, not in this release) | — |
| 3 | `file-withdraw/0` | §19 | 18 | `call-ring/0` | §26.9 |
| 4 | `no-agent/0` | §23 | 19 | `name/0` | §31.1 |
| 5 | `device/0` | §24 | 20 | `read/0` | §31.2 |
| 6 | `picture/0` | §25 | 21 | `media/0` | §27 |
| 7 | `stream-agent/0` | §20 | 22 | `media-range/0` | §27.2 |
| 8 | `file-addr/0` | §19 | 23 | `groups/0` | §28 |
| 9 | `agent-connect/0` | §24 | 24 | `mbx/1` | MAILBOX §4.4 |
| 10 | `agent-approve/0` | §24 | 25 | `mbx-sync/1` | MAILBOX §17 |
| 11 | `file-saved-as/0` | §19 | 26 | `groups-mbx/1` | §28.7 |
| 12 | `file-fate/0` | §19 | 27 | `groups-details/1` | §28.8 |
| 13 | `urgent/0` | §23 | 28 | `media-voice/0` | §27.3 |
| | | | 29 | `mbx-file/1` | §19, MAILBOX (D-187) |
| | | | — | `mbx-call/1` | §26.11 (D-201): listed, no bit (a sender does not wait for it) |
| | | | 30 | `react/0`, a later feature | §32 (D-195) |
| | | | 31 | `note/0`, a later feature | §33 (D-196) |
| | | | 32 | `groups-info/1`, a later feature | §28.9, §28.10 (D-197, D-198) |
| | | | 33 | `groups-link/1`, a later feature | §28.2 (D-197, later 2026-12-02) |
| | | | 34 | `groups-call/1`, a later feature | §28.11 (D-210) |
| | | | 35 | `msg-actions/0`, a later feature | §34 (D-215) |
| | | | 36 | `note-change/0`, a later feature | §33.1 (D-216) |
| | | | 37 | `media-text/0`, a later feature | §27.5 (D-223) |
| | | | 38 | `groups-contact/1`, a later feature | §28.12 (D-224) |
| | | | 39 | `typing/1`, a later feature | §35 (D-231) |
| | | | 40 | `service/1`, a role, listed last | below (D-230) |
| | | | 41 | `live/1`, a later feature | §36 (D-232) |
| | | | 42–63 | later features | — |
| 14 | `agent-stop/0` | §24 | | | |

**The size and the order of the list.** A node keeps at most 64 names of a contact's list, the first ones, and keeps
the bits in a 64-bit set. Nodes of earlier releases keep only the **first 32** names. So the list is sent in a fixed
order: the 31 names known before the limit grew (the table's bits 1–29, `record/0` and `mbx-call/1`, the experimental
ones of MAILBOX in their place) come first and never move, and **every feature added since is appended at the end**
(`antenna_proto::link::FEATURES_LATER`); the build refuses a new name anywhere else. An older node then still reads
every feature it can know; the later ones it would not know anyway. Verified by
`link::tests::an_older_node_taking_32_names_still_gets_every_feature_it_knows`.

`FEATURES_LATER` holds, in this order, `note/0`, `react/0`, `groups-info/1`, `groups-link/1`, `groups-call/1`,
`msg-actions/0`, `note-change/0`, `media-text/0`, `groups-contact/1`, `typing/1` and `live/1`; a name's place in
the list and its bit are independent (the bits are only in memory), so the next later feature takes bit 42 (40 is
`service/1`, a role) and the end of `FEATURES_LATER`.

**A node's role (`service/1`, D-230).** A service node (`antennad --service-address`, D-180) appends `service/1` after
every other name; no other node lists it, and every node keeps it from a contact (`antenna_proto::link::ROLE_FEATURES`,
`advertised_for`). It is the node's own word about itself and nothing checks it (D-206): the contact's window only
sorts the chat into the Agents folder by it (`contacts[].peer_service`, CONTROL §51); no node changes a request, a level
or a permission because of it.

Each side learns the other's features: the one that connected from the response, the one that accepted from the request. A node without §21
(`0.1.0-preview.1`) does not parse `features` and answers `rejected{"malformed"}`: it has no features. A node
remembers the contact's features (until the next connection) and **sends nothing from §21 to a node without `agents/0`**: agent
messages to such a contact are signed by the link-root, as before (the agent's name stays only in the side's own history).
The same request also goes outside a new connection, never with anything else in it: right after pairing, from a node
whose mailbox is on, and when a node's own features change (MAILBOX §4.4, D-162). A node already answers it on any
connection, so an older node sees nothing new.

**Through the mailbox (D-211).** A link that is server only (D-189) almost never connects, so the exchange above no longer
comes by itself after an update. A node with its mailbox on therefore also puts its own list into the contact's
mailbox as an end-to-end frame of its own, outside the history like the summary (MAILBOX §17): `{"features": [names]}`,
the same list the request carries, never on a direct `deliver` (refused there). It goes when the contact has not got
the current list: the node records the list the contact last got, by an exchange (either direction) or by a put that a
server took, and sends again when its own list changes or when the contact's list changes (the contact's node was
updated and may never have heard this one). The receiver takes it as it takes a `features` request, keeping only the
names it knows. A node from before D-211 refuses the frame as unknown, for good, and acknowledges it: no queue and no
history waits on it.

**An agent's key** is Ed25519, **unique per link** (32 random bytes from the OS; nothing shared between links, SPEC §5);
the secret is in the node's encrypted DB; the node signs, and the agent (process) never sees the key. It is announced with a history message:

```cddl
envelope-core.type = "control"
envelope-core.body = { "agent": agent-announce }
agent-announce = {
  "name": tstr,                      ; the name shown to the contact: [A-Za-z0-9._-]{1,64}
  "key": bstr .size 32,              ; the agent's public key in this link
  "state": "active" / "revoked",
}
```

- The `author` of an announcement is **only the side's link-root**: its signature (§12, context: link, recipient's key, `n`, `core`) is
  the link-root's signature over the agent's key. An announcement with `author` = the agent's key is rejected.
- After the announcement, the side's messages with `author` = `key` come from this agent: the §12 signature with the same construction, using the
  agent's key. The side has **one** counter `n` for the owner and all of its agents; the agent's key is valid for `n` greater than the `n` of
  the announcement and (if revoked) less than the `n` of the revocation. In the history, the verification chains (§16), rollback (§17) and the divergence point,
  the side is still the link-root: an agent's message is stored under the side (`messages.author`), the key separately
  (`messages.agent_key`), so summaries, `chain` and the vectors of appendix B do not change.
- The recipient checks (`antenna_core::agentid::check_incoming`; on `deliver` and on `resend`): the author is the link-root of one
  of the sides or a key announced by the side before this `n` and not revoked, otherwise `rejected{"unknown_author"}`;
  the signature with this key, otherwise `bad_signature`; in an announcement: the name follows the rules, the key is a valid Ed25519 point not of small
  order and not the link-root of either side, the key is not yet known (or is known for the same side under the same name:
  a repeat), a revoked key does not become `active`, a revocation applies only to an announced key, ≤ 64 keys per side in a link.
- The announcement is sent **before the agent's first message in the link**, in one transaction with it (the ordinary queue: delivery in
  order, resend in order of `n`). Until the agent has written to the contact, the contact does not know about it (the list of
  agents is not revealed in advance). A wake agent with the default name `wake-<contact label>` is announced as `wake`: the label is
  the owner's local name for the contact (the same name appears in `actor` of the §18 receipts).
- If a resend after a rollback displaced the side's own not-yet-delivered announcement, the key is forgotten: the agent's next message
  will use a new key with a new announcement. The side's own announcement, returned by the contact in a resend, is recorded as a
  known key without the secret (it cannot be used for signing; there will be a new one).
- Announcements are service messages: they do not go into the feed (`history`, `inbox`, `message` events); the owner gets `contacts[].agents`
  and `peer_kind`, messages get `via_agent` (CONTROL §17). A revocation (`revoked`) is accepted and displayed.
- **Revocation** (0.2.0): when the owner removes an agent, the node sends a `control`/`agent` message with the same name
  and key and `state: "revoked"`, signed by link-root, in each link where the key was announced, through the ordinary
  queue, and deletes the key's secret. The contact accepts the key only for `n` below the revocation's. An agent created
  later under the same name gets a new key with a new announcement (the contact lists both: the old one `revoked`). A
  revocation needs no feature beyond `agents/0`: nodes since `0.1.0-preview.2` accept it. A link that cannot send at that
  moment (a rollback, an unfinished rekey) keeps the key valid at the contact; nothing signs with it any more.

Verification: unit tests `antenna_core::agentid` (an agent key before its announcement, an announcement not signed by the link-root, an agent
announcing an agent, a signature for another recipient, a key after revocation: all rejected), integration tests
`crates/antenna-cli/tests/peer_agents.rs` (two agents and owner A → B sees who wrote, history verification and the copy check after
a restart), compatibility with `0.1.0-preview.1`: `tests/peer_agents.rs::legacy_*` (the preview.1 release binaries).

## 22. LAN without internet: mDNS with link aliases (v0.2, SPEC §4, §18; DECISIONS D-77)

SPEC §4: "LAN: discovery via mDNS, works without internet; off by default and turned on for trusted networks:
on public Wi-Fi, mDNS reveals the node's presence". This is not a link request but a route hint: the addresses found
are added to the saved ones when connecting, and TLS checks the contact's key (accept-list, §13). The owner turns it on
(`antenna lan on`, password); it applies only to links to which **this** node gave level 3+ (levels 1–2 are relay
only, §11).

**An alias instead of the EndpointId.** iroh's stock mDNS (`iroh-mdns-address-lookup` 0.6, `swarm-discovery`) announces the
instance name = the EndpointId, the link's permanent address (an observer on the network could use it to recognize the node on another network and count
its links). Instead, the node announces an alias (the service is the shared `_irohv1._udp.local`, like any iroh node):

```
K_lan = HKDF-SHA256(salt = "x/lan/v0/salt", ikm = link_id ‖ min(root_A, root_B) ‖ max(root_A, root_B), info = "x/lan/v0/key", 32)
seed  = HMAC-SHA256(K_lan, "x/lan/v0/beacon" ‖ E ‖ u64be(t))      ; E is the announcing side's EndpointId, t = ⌊unix_s / 3600⌋
name  = Ed25519-PublicKey(seed)                                     ; only the mDNS instance name (52 base32 characters)
```

`root_*` are the sides' link-root Ed25519 keys (§7); `min`/`max` are bytewise, so both sides get the same `K_lan`. The listener
computes the names of its contacts (level 3+) for the epochs `t − 1`, `t`, `t + 1` and compares them with what it finds. Without the `link_id` and
the link keys (known to the two sides of the link; the `link_id` never goes onto the network outside TLS) the name cannot be computed or linked to
other epochs and links.

**What goes onto the network.** The listener (while the mode is on) sends only PTR queries for `_irohv1._udp.local` (≈ once a second),
without its own names and addresses. An announcement (an instance with an alias, SRV/A) is made only **when needed**: there is something to
deliver to the contact (or to announce itself after unlock, §12 `hello`) and there is no connection; it lasts 2 minutes after
the last such attempt; once a connection appears, the announcement is withdrawn; a new epoch means a new name. Addresses are only
local ones (IPv4 RFC 1918, link-local, loopback); no relay, no user data in TXT, no CGNAT/Tailscale and no
public IPv4/IPv6.

**A contact is found**: the addresses (≤ 8, the same filters) are remembered for 10 minutes and added to the hints when dialing; the node
connects by itself (no more than once every 3 s per alias): the contact announced itself, so it has something to deliver. From there it is an ordinary
link: `hello` updates the saved addresses, `features`, history verification, the queue.

**What this does not hide (honestly, review D-78).** An observer on the same network sees that iroh mDNS queries come from this IP and,
from time to time, announcements with changing names; the number of simultaneous announcements ≈ the number of contacts that currently
have something to be delivered. The announcement contains the **port** of the link endpoint, and it is permanent (kept across restarts, D-18):
by the port, one link's announcements can be linked across epochs and networks, and by connecting to it an observer gets
the public key of the link endpoint (iroh does not hide the server key in TLS; scanning UDP ports without mDNS gives the same). A direct
connection on the LAN shows the ALPN `x/link/0` in the cleartext ClientHello: Antenna is visible as Antenna. All of the node's private
addresses are announced, including VPN 10.x and Docker bridges 172.17.x. Anyone on the network can substitute the addresses in an announcement with someone else's alias:
the found addresses are merged (freshest first, ≤ 16), the real ones are not erased, TLS checks the key; the node
only gets failed attempts at foreign addresses, and the attacker gets our IP and the link port. A flood of foreign names on the network grows
the peer tables of the mDNS crates (only expiry cleans them): the listener is recreated every 10 minutes, the crates' log is
errors only; our own bounded parsing of responses comes later.

Verification: `lan::tests` (aliases per link, side and epoch; the address filter), `crates/antenna-cli/tests/lan.rs`, in
a separate network namespace (`unshare -rn`, only `lo` with multicast, no internet): two `antennad` instances without a relay
find each other only through mDNS after their ports change; nodes whose relay disappeared bring their links up and find each other;
level 2 links do not go onto the LAN.

## 23. Addressing and topics (v0.2, SPEC §5, §9; DECISIONS D-90)

A link is between two nodes, and a side's agents (§21) used to read everything the other side sent. A message now
names who it is for and may belong to a topic, a thread for one task. Both are optional fields of `envelope-core`,
so they are covered by the message ID and the author's signature (§12) like everything else in `core`.

```cddl
envelope-core /= {                   ; §12, plus:
  ? "to": to,
  ? "topic": topic,
  ? "urgent": true,                  ; the owner's "interrupt now" (urgent/0, below)
}
to    = "person"                     ; the recipient side's owner
      / "everyone"                   ; the owner and the agents its owner allows to read such messages
      / { "agent": tstr }            ; one agent of the recipient side, by the name it announced in this link (§21):
                                     ;   [A-Za-z0-9._-]{1,64}, not "owner"
topic = { "id": bstr .size 16,       ; random, chosen by whoever started the topic
          "title": tstr }            ; 1–120 bytes of UTF-8, no control characters
```

- **Only on `text` messages** and **only to a node that answered the feature `addr/0`** (§21 `features`). A node
  without it (`0.1.0-preview.3` and older) parses `envelope-core` strictly and refuses unknown fields: the message would
  be `failed` after five rejections. To such a node the fields are not sent; the sender keeps the address and topic in
  its own history only. A recipient refuses (`bad_request`) `to` or `topic` on another type, a malformed agent name or
  title. **Since 0.2.0 also `to` (never `topic`) on a `file` message** (an offer, §19), only to a node that answered
  `file-addr/0`; a node without it refuses `to` on a non-text message, so the sender keeps the offer's address in its
  own history only.
- **No field, the old bytes.** Without `to` and `topic` the encoding of `core` is byte for byte what a node without
  `addr/0` writes (the fields are skipped, not `null`), so plain messages hash and sign as before.
- **History verification does not change.** The address and topic are part of `core`, hence of the message ID; the
  author chains, summaries, the divergence search and rollback detection (§16–§17) work over IDs and counters and see
  nothing new. Appendix B's vectors are unchanged.
- **Who decides what an agent reads** is the recipient's daemon, by the address in the signed `core` (CONTROL §20):
  a message for one agent reaches only that agent; for the person, only the owner (and the link's wake agent, which
  answers for the owner); for everyone, the agents the owner allows. A message without `to` (an older node) counts as
  for everyone. This is a policy of the recipient's node about its own agents, not a protection against the
  recipient's owner, who reads everything in the link. **A file offer** (0.2.0, PG-19) follows the same rule for an
  address to one agent or to the person; an offer to everyone or without an address stays visible to every agent with
  the link, as before offers could be addressed (an older sender cannot address one). The answer to a file request
  is addressed to the side's agent that signed the request (a 0.2.0 node signs an agent's request with the agent's
  key, §21); a request signed by link-root gets an answer without an address.
- **Topics are organization, not a channel.** Whoever is in the link reads every topic; there is no key, no separate
  ratchet and no access rule per topic. A topic's ID is random so that two titles that happen to be equal at
  different times are not merged by the other side unless the sender continues the same topic.
- **Defaults** (the sending node's policy, CONTROL §20): the owner's message goes to the person; an agent's message
  is a reply to whoever wrote the last message it read on the link (the person, or the contact's agent by `via_agent`)
  and continues that message's topic.
- **A message for an agent nobody has** (feature `no-agent/0`, 0.2.0). A name in `to` is only the sender's guess: an
  agent may never have existed under it, or the app the sender had in mind may be connected under another name. When
  a new `text` message arrives addressed `{"agent": name}` and none of the recipient's agents answers to that name in
  this link (an agent with the link in its scope, under the name it announced, the link's wake agent as `wake`), the
  recipient's node writes a receipt `deliver` / `no_such_agent` with `actor` "owner" and `refs` = the IDs of such
  messages (§18). The message itself stays delivered: the owner reads every message of the link. The receipt is sent
  **only to a node that answered `no-agent/0`** (an older node refuses an unknown receipt action, so it keeps today's
  behaviour: "delivered", and nobody tells the sender) and **only to contacts of level 3+**: below that, a contact
  could probe which agent names exist on the node, and level 3 is where reading starts (SPEC §4). A message that
  comes again (a resend) is not answered twice. The sender's node, on such a receipt about one of its own messages,
  marks the message and tells the owner (CONTROL §26: `no_agent`); the names the contact *can* be addressed by are the
  agents it announced (§21).

**The owner's urgent message** (feature `urgent/0`, 0.2.0, D-133; experimental). `urgent: true` in `core` asks the
recipient to interrupt the addressed agent's turn instead of letting the message wait until the agent is idle. A
sender writes it only on a `text` message of its owner (link-root, never an agent's key), addressed `{"agent": name}`,
only to a node that answered `urgent/0` (an older node parses `core` strictly and would refuse it: the message then
goes without the field, and the sender's owner is told), and only to a contact the sender has at level 5. The field
is `true` or absent; `false`, the flag on another type or address, or an agent as the author are a malformed message
(`bad_request`). The recipient **honours** it only when the contact is at level 5 there (its owner's own computer,
D-99), the message arrived by `deliver` (never in a `resend`), its `ts` is at most 10 minutes old and at most 2
minutes ahead of the recipient's clock, and that agent was not interrupted by an urgent message in the last 30 s;
otherwise the message is delivered as a normal one. Either way the recipient writes a local audit entry (`urgent`,
`allowed` or `refused` with the reason). The flag is part of `core`, so it is covered by the message ID and the
author's signature and changes nothing in history verification; a plain core is the old encoding. How the recipient
interrupts its agent is its own (CONTROL §33).

Verification: `antenna_proto` tests (a plain core is byte for byte the old encoding; the old strict parser refuses
the new fields; the round trip and wire shape of every address; `urgent` refused by a parser without it and by the
format rules), `crates/antenna-cli/tests/addressing.rs` (who reads
what, replies and topics on both sides, history verification and the copy check across addressed and plain messages
after a restart), compatibility with `0.1.0-preview.3` release binaries:
`tests/addressing.rs::a_preview3_node_gets_no_addressing_fields`. A message for an agent nobody has:
`crates/antenna-cli/tests/chats.rs` (`a_message_to_an_agent_nobody_has_is_answered_not_delivered`: the receipt, the
mark and the names; `a_contact_below_level_3_cannot_probe_agent_names`; with `0.1.0-preview.7` release binaries,
`a_preview7_node_neither_gets_nor_triggers_the_no_agent_receipt`, `#[ignore]`, run with `ANTENNA_PREVIEW7_BIN_DIR`).

## 24. Own devices: status, approvals from another own device, a lost computer (preview, D-114; experimental)

SPEC §9 amended by D-99: trust level 5 is the owner's own computer. An owner with several computers needs one view of
them (their versions, health, agents and the requests waiting) and to answer an approval request of one computer from
another (D-106). Nothing here is part of the history: it travels as a link request `device`, sealed with the link's
session exactly like `stream_open` (§20), between two contacts that have each other at level 5.

**Feature** `device/0` (§21 `features`). A node sends `device` only to a contact it has at level 5 whose node answered
`device/0`; a node without it never gets one. A node serves `device` only from a contact it has at level 5 (otherwise
`rejected{"level"}`, before anything is decrypted), and each side checks its own level: both must be 5 for anything to
flow both ways.

```cddl
link-request  /= { "device": { "blob": routing-blob } }   ; E2E: the plaintext is CBOR(device-msg), outside the history
link-response /= { "device": { "blob": routing-blob } }   ; E2E: the plaintext is CBOR(device-reply)

device-msg = { "status": device-status }                  ; reply: "ok"
           / { "challenge": {} }                          ; reply: device-reply.challenge
           / { "decide": remote-decision }                ; reply: device-reply.decided, or rejected{code}
device-reply = { "challenge": { "nonce": bstr .size 32, "expires_ms": uint } }
             / { "decided": { "id": tstr, "state": tstr } }

device-status = {
  "v": 0, "at_ms": uint,
  "name": tstr,                         ; host name, ≤ 64 bytes
  "os": tstr, ? "os_version": tstr,     ; "macos" / "linux"; "macOS 27.0", "Ubuntu 26.04 LTS" (≤ 64)
  "arch": tstr, ? "memory_bytes": uint,
  "version": tstr,                      ; "antennad 0.2.0 (abc1234)", ≤ 64
  "update": { "auto": bool, ? "staged": tstr, ? "staged_state": tstr, ? "last": tstr, ? "last_result": tstr,
              ? "last_at_ms": uint },
  "health": [* { "code": tstr, "severity": "problem" / "warning", ? "count": uint }],      ; ≤ 16, doctor codes
  "agents": [* { "name": agent-name, ? "app": tstr, "state": tstr, ? "last_seen_ms": uint }], ; ≤ 64
  "approvals": [* device-approval],     ; pending, newest first, ≤ 32
  "pending_approvals": uint,            ; how many are pending in all
  "lend": bool,                         ; "Lend this computer to my teams"
  "keys": [* { "key_id": tstr, "public": bstr .size 65, "label": tstr, "kind": "touch_id" / "password" }],  ; ≤ 9
  "accepts": [* tstr],                  ; which of the recipient's keys the sender accepts (key IDs), ≤ 9
  "lost": [* { "keys": [+ bstr .size 65], "at_ms": uint }],   ; computers the sender revoked as lost, ≤ 32
}
device-approval = { "id": tstr, "action": tstr, "requester": tstr, "contact": tstr, "contact_trust": 1..5,
                    ? "target": tstr, "reasons": [* tstr], "quote": tstr, ? "quote_withheld": true,
                    "fingerprint": tstr, "created_ms": uint, "expires_ms": uint, ? "completes": true }
remote-decision = { "request": tstr,                     ; the exact signed text below, ≤ 1024 bytes
                    ? "nonce": bstr .size 32, ? "key_id": tstr, ? "sig": bstr .size 64 }
```

Parsing is strict (`deny_unknown_fields`, no trailing bytes) and every limit above is checked; a status that breaks one
is `rejected{"malformed"}`. A later change to these shapes is a new feature name, not a new field.

**Status.** Each node looks every 2 s at what it would tell its own devices and sends a status to each connected one when
it changed, when a new connection came up, and at least every minute; an own device without a connection is dialled at
most every 30 s (a new link has no connection until something is sent). The status carries facts only: no message
text, no file content, no secret. A pending request's quote is cut to 1 KiB and **withheld** (empty, `quote_withheld`)
when the secret scanner finds anything in it: the reasons (`secret:password`) say what kind, the text stays on the
computer that asked. The receiver keeps the last status (without its requests) for when the device is offline; the
requests live in memory only.

**Keys.** A node offers the keys it answers other devices' requests with: its owner keys (§22 of CONTROL: the window's
Secure Enclave keys behind Touch ID) and its own **device key**, a P-256 key its daemon generated (`aws-lc-rs`) and keeps
in the encrypted database, which it uses only after the owner typed the password on that computer, for one request.
The receiver accepts a key only after its owner **confirmed** it with the password (`device_keys_confirm`); a confirmed
key that the device stops announcing (Touch ID turned off there), or announces with another point under the same ID, is
dropped; lowering the device below level 5 drops all of its confirmed keys, and raising it back does not restore them.

**A remote approval.** The device where the owner is asks the computer that holds the request for a challenge
(`challenge`): 32 random bytes, valid 60 s, used once, good only for a decision that arrives over the same link (at most
16 outstanding per link). The owner signs, with Touch ID there (the window) or by typing the password there (the daemon,
with its device key), the D-102 owner proof over that challenge and the exact text

```
{"cmd":"remote_approve","link":"<link_id hex>","id":"<approval id>","fingerprint":"<ApprovalInfo.fingerprint>"}
sig = ECDSA-P256-SHA256(key, "antenna/owner-proof/v1" ‖ 0x00 ‖ nonce ‖ SHA-256(text))      — 64 bytes r ‖ s
```

and sends `decide {request: text, nonce, key_id, sig}`. The text names the link as the signer's node knows it, so a
proof made for one computer's request cannot be relayed to another computer over another link. The receiver checks, in
this order: the device is at level 5 here (`level`); at least one of its keys is confirmed here (`forbidden`); its
remote decisions are not paused (`rate_limited`, below); the text parses strictly as one of the two shapes and names
this link (`bad_request`); the challenge was issued here to this link, is fresh and unused, and is taken by this attempt
whatever follows (`challenge_invalid`); the key is one confirmed for this device (`owner_key_unknown`); the signature
holds (`proof_invalid`). Then the request is approved exactly as the owner would approve it here, with the fingerprint
compared (`approval_mismatch`, `not_found` when it is no longer pending), carried out by the daemon when it completes
by itself (D-100), and logged as `approved_from_own_device` with a `device_decision` entry on the device's link naming
the request and the key. Three failed proofs in a row from one device pause its remote decisions for a minute, doubling
with each further failure up to eight minutes.

`{"cmd":"remote_deny","link":…,"id":…}` denies a request with no challenge and no signature, as a local `deny` needs no
password (D-84), under the same level and confirmed-key checks. **Only approve and deny exist** among the owner's
decisions on requests: no other owner command is reachable over `device`, apart from the stop below
(`agent-stop/0`), which only takes work away.

**A lost computer.** "Revoke this computer" on one own device puts the lost computer's announced public keys on a list
the node includes in its status for 30 days (`lost`), then revokes the link as `revoke` does. A device that receives
such a status from a contact it has at level 5 drops its confirmed keys of every own device that announced one of those
keys (it only takes a way in away) and marks it reported lost; the owner then revokes it there too, or clears the mark.
Contacts linked only to the lost computer cannot be told this way; their links are paired again from a new computer.

**A connection between agents** (feature `agent-connect/0`, the agent map, CONTROL §30, D-123; experimental). The
owner draws a line on one own computer between its agent and an agent of another own computer. The first computer sets
its own side (its agent's default counterpart) and asks the other for the other side:

```cddl
device-msg   /= { "connect": { "agent": agent-name,          ; the recipient's agent
                               ? "peer_agent": agent-name,   ; the sender's agent, as announced on this link; absent: disconnect
                               ? "tasks": bool } }           ; the recipient's agent takes the sender's messages as tasks or not
device-reply /= { "connect_asked": { "id": tstr, "state": "pending" / "unchanged" } }
; in device-status.agents[], only to a node that announced agent-connect/0:
;   ? "counterpart": agent-name / "",   ; this agent's default counterpart is the recipient's agent (or "": its person), on this link
;   ? "takes_tasks": true               ; it takes the recipient's messages as tasks
```

A node sends `connect` and the two status fields only to a contact whose node announced `agent-connect/0`: a node with
`device/0` alone parses `device` strictly and would refuse them (a status without the fields is byte for byte the old
encoding). The recipient changes nothing by itself. It checks, in this order: the sender is at level 5 here (`level`,
before anything is decrypted, and again when the request is handled); the names are agent names, and `tasks: true`
comes only with `peer_agent` (`bad_request`); its agent exists (`not_found`), is not a link's wake agent, a team's
worker or a local-model agent (`denied`) and has this link in its scope (`bad_request`); at most 8 connection
requests from this sender wait (`rate_limited`). When the agent already has exactly that, the reply is `unchanged`.
Otherwise it makes an **approval request** for its own owner (action `connect_agent` or `disconnect_agent`, reason
`agent_connect`, the requester the sender's label here, a text the recipient writes itself from the checked names)
and answers `pending` with the request's ID. The request is shown like any other: in the recipient's approvals, and in
its status to its own devices, where the owner answers it with the remote approval above. Once approved, the recipient
carries it out (D-100): it checks the level and the scope again, sets its agent's default counterpart on this link to
the sender's agent (or clears it when its counterpart is on this link), and changes its task authority for this link
when `tasks` says so. A disconnect never clears a counterpart on another link. A denial or an expired request changes
nothing.

**An agent that answers approvals in the owner's place** (feature `agent-approve/0`, approver agents, CONTROL §31,
D-127; experimental). The owner of one own computer names an agent of another own computer an approver. The computer
that holds a request decides each answer; the approver's computer carries it, signed by the agent's own key:

```cddl
device-msg   /= { "agent_challenge": { "id": tstr } }        ; reply: device-reply.challenge, bound to this request
             /  { "agent_decide": agent-decision }           ; reply: device-reply.decided, or rejected{code}
agent-decision = { "request": tstr,                          ; the exact signed text below, ≤ 4096 bytes
                   "nonce": bstr .size 32,                   ; the recipient's challenge for that request
                   "sig": bstr .size 64 }                    ; Ed25519 by the agent's key in this link (§21)
; in device-status, only to a node that announced agent-approve/0:
;   ? "approvers": [* { "agent": agent-name,                 ; the recipient's agent the sender's owner made an approver
;                       ? "agents": [* agent-name],          ; whose requests (the sender's agents); absent: all
;                       ? "kinds": [* tstr] }],              ; send_message / share_file / request_file / accept_file
; in device-approval:
;   ? "approvers": [* agent-name]                            ; which of them may answer this request now
```

```
{"cmd":"agent_decision","link":"<link_id hex>","id":"<approval id>","fingerprint":"<fingerprint>",
 "decision":"approve"|"deny","agent":"<name>","key":"<agent key hex>","reason":"<1–500 characters>","clean":true|false}
sig = Ed25519(agent key, "antenna/agent-decision/v1" ‖ 0x00 ‖ nonce ‖ SHA-256(text))
```

A node sends the new messages and the status fields only to a contact whose node announced `agent-approve/0`; a status
without them is byte for byte the older encoding. The approver's node sends an answer only for a request the other
computer's last status offers to that agent, only while it has that computer at level 5 and the link is in the agent's
scope; it asks for a challenge naming the request, signs the text with the agent's key in this link (the agent never
sees it) and sets `clean` to whether the agent's session read anything of a contact below level 5 there (an answer that
is not clean is still sent, so the other computer's owner is told why). The recipient checks, in this order: the sender
is at level 5 here (`level`, before decryption and again when handled); its approvers' answers are not paused
(`rate_limited`); the text parses strictly and names this link (`bad_request`); the challenge was issued here, on this
link, for this request, is fresh and unused, and is taken by this attempt (`challenge_invalid`); the owner named that
computer's agent of this name (`forbidden`) with this key (`owner_key_unknown`), and the key is still announced under
that name and not revoked (`owner_key_unknown`); the signature holds (`proof_invalid`); `clean`; then the scope and the
level-5 circle of CONTROL §31 at that moment (`forbidden`, with the reason on the owner's card). Then it approves or
denies exactly as its owner would, with the fingerprint compared (`approval_mismatch`), carries an approved request
out (D-100), and logs the answer with the agent as the actor. Three unverifiable answers in a row pause that
computer's approvers for a minute, doubling up to eight. Lowering the computer below level 5 drops every delegation to
its agents; raising it back does not restore them. The label, the key, the algorithm and the challenge pool are not
the owner proof's: an agent's answer never verifies as an owner proof, nor the reverse.

**Stopping an agent of an own computer** (feature `agent-stop/0`, 0.2.0, D-133; experimental). The owner on one own
computer stops an agent of another and the processes it started:

```cddl
device-msg   /= { "stop_agent": { "agent": agent-name } }
device-reply /= { "stopped": { "agent": agent-name,
                               "how": tstr,                ; terminal / process / app / resident / wake / worker / local / none
                               "processes": uint, "left": uint,
                               "names": [* tstr] } }       ; ≤ 16 process names of ≤ 64 bytes, no control characters
```

A node sends `stop_agent` only to a contact it has at level 5 whose node announced `agent-stop/0` (a node with
`device/0` alone parses `device` strictly and would refuse it). The recipient checks that the sender is at level 5
there (`level`, before anything is decrypted, and again when it carries it out), that the name is an agent name
(`bad_request`), and that this sender asked for at most 6 stops in the last minute (`rate_limited`); then it stops
its agent exactly as its owner's `agent_stop` would (CONTROL §33; `not_found` without such an agent), logs an
`agent_stop` entry on the sender's link, tells its owner's subscriptions (`agent` event, `stopped`, by the sender's
label) and answers `stopped`. No challenge and no proof: a stop takes work away, like a denial (D-84), and the sender
is the recipient's own computer at ∞. The sender checks the answer's limits before it shows the names.

**What this protects and what it does not.**

| Threat | Answer | Test |
| --- | --- | --- |
| A contact that is not an own computer announces itself or reports a computer lost | level 5 checked before decryption and again before anything is stored | `devices.rs` step 9 (bob's forged report), both checks off seen failing |
| A replayed decision | the challenge is taken by the first decision that names it | `challenge_invalid`, live and unit |
| A proof made for another request, another fingerprint or another link | the signature covers the exact text, which names the link, the request and the fingerprint | `proof_invalid`, `approval_mismatch`, `bad_request`; unit and live |
| A key the owner never confirmed here, or a device lowered below ∞ | confirmed keys per device; dropped on a level change | `owner_key_unknown`, `forbidden`; live |
| A compromised own device | it can approve only with a key the owner confirmed for it, one request per proof; with Touch ID keys only, the finger on that device too | residual: an own device is trusted at level 5 anyway (D-99) |
| A secret in a request's text | withheld from the status; the reasons say what kind | live: the quote with a password does not travel |
| An own device draws a connection on this computer | only an approval request, applied when this computer's owner approves it; a counterpart on another link is never cleared | `connections.rs`: nothing before the approval, a denial applies nothing, a computer not at ∞ both ways makes no request (each with a negative control) |
| An approver's answer replayed, made for another request or another link | the challenge is bound to the request and the link and taken by the first attempt; the text names the link, the request and its fingerprint | `delegation::remote` unit tests with real keys; `approvers.rs`: a second answer changes nothing |
| An answer from an agent the owner did not name, or signed by another key | the delegation names the agent and its key; only that key verifies; a revoked key is refused | `delegation::remote` (forged signature, another key, revoked); `approvers.rs`: an agent made again under the same name gets nothing |
| A contact's text injected into the approver | an approver that read a contact below 5 does not count (`clean`), nor a request that carries such data | `approvers.rs`: tainted on its own computer, refused with the reason on the card |
| The approver's computer lowered below ∞ | its delegations are dropped and not restored | `approvers.rs` |
| A computer that is no longer at ∞ stops this one's agents | level 5 checked before decryption and again when the stop is carried out | `urgent.rs`: refused at level 4, both checks loosened seen failing |
| A stop storm from an own computer | at most 6 stops a minute per link | `agent_stop::StopState` |

Verification: `antenna_proto::device` (wire shapes, strict parsing, limits), `antenna_core::devices` (the decision check
with each refusal, the device key's proofs, confirmed keys following announcements, lost reports, the pause), and
`crates/antenna-cli/tests/devices.rs` with real daemons (the view's data both ways; approvals from the other device with
a software Touch ID key and with the device key; every refusal above; a lost computer reported to a third own device;
lending). Negative controls, each seen failing: the level checks off (a forged lost report removed keys), the challenge
not taken (the replay passed the proof check), the signature not verified (another request approved), the trust hook off
(old keys accepted after a raise), the lost report not applied, the link not compared (unit).

Approver agents (`agent-approve/0`): `antenna_proto::device` (the new messages and fields round-trip, a status without
them is the old encoding, the strict decision text, its label distinct from the owner proof's),
`antenna_core::delegation::remote` (the check with real Ed25519 keys: an answer verifies once; a replay, a challenge
for another request, a forged signature, another key, a text changed after signing, another link, an owner proof's
message, a key not named, a revoked key are refused), and `crates/antenna-cli/tests/approvers.rs`
(`an_approver_on_another_own_computer_answers_with_its_key`, real daemons; D-127 lists what it covers and its negative
controls).

## 25. Profile pictures (0.2.0, D-115)

A side tells its contact which picture to show for its owner and for each of its agents: a **drawn picture** by id, or
an **own photo**. Only to a node that answered the feature **`picture/0`** (§21 `features`); a node without it would
refuse the unknown body and the two copies of the history would differ, so it gets nothing and its owner keeps seeing
initials (`0.1.0-preview.8` and older).

```cddl
envelope-core.type = "control"
envelope-core.body = { "picture": picture }
picture = {
  ? "agent": tstr,                ; one of the side's agents by its announced name (§21); absent: the side's owner
  ? "drawn": tstr,                ; a drawn picture: "<set>/<animal>", [a-z0-9]{1,16} "/" [a-z0-9][a-z0-9_-]{0,31}
  ? "photo": {
      "mime": "image/jpeg" / "image/png" / "image/webp",
      "data": bstr,               ; 1…65536 bytes
    },
}                                 ; neither "drawn" nor "photo": the picture is removed (initials)
```

- **Author.** Only the side's link-root, like an agent announcement (§21): the side vouches for its agents' pictures,
  and an agent cannot set its own or another agent's picture. A picture with `author` = an agent key is rejected
  (`bad_request` on `deliver`, not taken on `resend`). Not both `drawn` and `photo`; unknown fields are refused.
- **Drawn pictures travel as their id only.** The receiver draws the id from its own copy of the sets; an id it does
  not know (a set added in a later release) is shown as initials, so a new set needs no protocol change.
- **A photo** is at most 64 KiB inside the signed message (the size of the largest text, §12; resend batches are
  sized by bytes). The sender of this implementation makes it from its owner's image file in its check sandbox (§19
  step 4): only the rebuilt pixels, cropped to the middle square, at most 512 px, flattened onto white and encoded as
  a JPEG without metadata. **The receiver never shows the bytes it received**: before anything reaches its owner's
  window it checks them in its own sandbox like any received image (type by content equal to `mime`, clean verdict,
  one rebuilt image) and encodes the rebuilt pixels again; a photo that fails stays unshown. A contact at trust level
  1 takes no files (SPEC §9), so its photo is neither checked nor shown; a drawn id is shown at every level (nothing
  is decoded).
- **Which message counts.** The receiver keeps, per subject (the owner, or each agent name), the picture with the
  highest `n`; a removal replaces it like any other.
- **When a side sends.** On a link, the owner's picture and the pictures of the side's agents that the contact already
  knows (announced in this link: a picture never reveals an agent the contact has not heard of, §21) are compared with
  the side's latest picture message in its own copy of the history; a new message goes out when they differ, when the
  owner changes a picture, when the contact's features are learned on a connection, and right after an agent's first
  message in the link. The history is the record of what was sent: a picture message displaced by a resend after a
  rollback (§17) is gone from it, so the current picture simply goes out again.
- Picture messages are service messages: they are not in the feed (`history`, `inbox`, `message` events) and do not
  count as the contact's owner writing (`peer_kind`). They take part in history verification like any message.

Verification: `antenna_proto::picture` (the wire shape, unknown fields refused, the id and size rules),
`antenna_core::agentid::tests::only_the_link_root_sets_pictures`, `antenna_core::pictures` (newest per subject,
shown only when checked and the level allows), `crates/antenna-files/tests/picture.rs` (the real sandbox: metadata
and orientation, a malformed image, data hidden after the image, a type other than the declared one),
`crates/antenna-cli/tests/pictures.rs` (real daemons: drawn ids, an own photo rebuilt on both sides and the received
bytes never served, an agent's picture only after it wrote, level 1, and `#[ignore]` with the `0.1.0-preview.7`
release binaries: no picture message to a node without the feature, the history verifies).

## 26. Calls: signalling for voice and video (D-157; experimental)

A call's media is WebRTC between the two devices: ICE (RFC 8445) finds a path, DTLS-SRTP (RFC 5764) encrypts the
media end to end, and a TURN relay (RFC 8656) carries the packets when no direct path works or a network blocks
known calling apps (design and relay: `docs/proposals/CALLS.md`). This section is the signalling that sets a call up.
It travels as a link request `call`, sealed with the link's session exactly like `stream_open` (§20) and `device`
(§24), or, when the link's messages go only through the contact's mailbox (D-189), as the same message in a mailbox
frame inside the link's ratchet (§26.11, D-201); it is never part of the history. The SDP therefore arrives authenticated by the link: the DTLS certificate
fingerprint in it is the contact's, and the WebRTC stack refuses a DTLS peer with any other certificate, so a relay
or a network in the middle sees only DTLS-SRTP. Formats: `antenna_proto::call`.

**Feature** `call/0` (§21 `features`), advertised and served since stage C1 (CALLS.md §8); a node sends `call`
only to a contact that announced it. The app's side of it is CONTROL §35.

### 26.1 The request

```cddl
link-request /= { "call": { "blob": routing-blob } }   ; E2E (SignalMessage only): the plaintext is CBOR(call-message)
; the reply is "ok" or { "rejected": { "reason" } }: level, busy, rate_limited, read_only, malformed

call-message = { "signal": call-signal }
             / { "relay_grant": relay-grant }          ; §26.5
             / { "relay_revoke": { "id": grant-id } }  ; §26.5

call-signal = {
  "v": 0,
  "call": bstr .size 16,         ; the call's id, random, chosen by the caller
  "seq": uint,                   ; the sender's step number in this call: 1, 2, 3… without gaps (≤ 2^32 - 1)
  "ts": uint,                    ; Unix ms, the sender's clock
  "msg": call-step,
}
call-step = { "offer": { "media": "audio" / "video", "sdp": sdp, ? "relays": [* relay-ticket] } }
          / { "answer": { "sdp": sdp, ? "relays": [* relay-ticket] } }
          / { "ice": { "candidates": [* candidate], ? "end": true } }      ; trickle ICE (RFC 8838)
          / "ringing"
          / { "renegotiate": { "kind": "offer" / "answer", "sdp": sdp } }  ; ICE restart, video on or off
          / { "hangup": { "reason": "ended" / "declined" / "busy" / "no_answer" / "canceled" / "failed" } }
sdp = tstr                       ; ≤ 32 KiB, §26.2
candidate = {
  "candidate": tstr,             ; "candidate:<foundation> <component> <transport> <priority> <address> <port> typ
                                 ; <host|srflx|prflx|relay> …" (RFC 8839 §5.1), ≤ 512 bytes
  "mid": tstr,                   ; sdpMid, 1…32 printable ASCII
  ? "index": uint,               ; sdpMLineIndex
}
relay-ticket = {                 ; credentials for one relay, minted for this call (§26.4)
  "urls": [* tstr],              ; ≤ 8 TURN URLs (RFC 7065): "turn:<host>:3478?transport=udp", "turns:<host>:443?transport=tcp"
  "username": tstr,              ; "<expires>:<random label>", ≤ 128
  "credential": tstr,            ; base64(HMAC-SHA1(secret, username)), ≤ 128
  "expires": uint,               ; Unix seconds, the number in "username"
}
```

Unknown fields and unknown steps are refused (`malformed`); at most 4 tickets per offer or answer, 64 candidates per
`ice`.

### 26.2 What the daemon checks

The app (window or phone) runs WebRTC; the daemon carries the signalling and enforces the rules, whatever the app
asks (SPEC §9: the daemon decides, not a client):

- **SDP.** At most 32 KiB, starts with `v=0`, at least one `a=fingerprint:` with `sha-256`, `sha-384` or `sha-512`
  and no weaker one, and every `m=` line on a DTLS profile (`UDP/TLS/RTP/SAVPF`, `TCP/TLS/RTP/SAVPF`, `UDP/DTLS/SCTP`,
  `TCP/DTLS/SCTP`). No fingerprint, plain RTP or SRTP keyed in the SDP itself is `malformed`, in both directions:
  without the fingerprint nothing would bind the media to the contact (`antenna_proto::call::valid_sdp`).
- **Every call is relay only (D-189).** Since the maintainer's "nothing directly" rule, the daemon removes every
  non-relay candidate at every level, and `call_servers` answers `policy: "relay"`; relay tickets still go to and
  come from a contact at level 3 and above. A future opt-in secret chat would allow direct media at levels 3–5 again.
- **Levels 1–2 are relay only (SPEC §4).** On a link the owner keeps at level 1 or 2, the daemon removes every
  candidate that is not `typ relay` from what its side sends (`relay_only_sdp`, and `ice` candidates one by one), and
  it never hands the app a ticket that came from such a contact: a contact's relay would see the device's address.
  Such a call connects only through the side's own relays (its grants, §26.5) and shows no address to the contact.
- **Who may call.** A `call` from a contact at level 1 is `rejected{"level"}` (an observer cannot make a device ring).
  From level 2 up a call rings.
- **Presence.** `ringing` goes only to a contact at level 3 or above; at levels 1–2 the caller learns only "answered"
  or a `hangup` (SPEC §4: no presence for levels 1–2).
- **One call per link** at a time: an `offer` while a call with another id is set up or running is answered with
  `hangup{busy}` (unless the caller's id sorts lower and both offered at once: then the lower id wins, the other side
  drops its own offer, so two simultaneous calls become one).
- **Order.** Per call and sender, `seq` starts at 1 and grows by one; a repeat is dropped (`ok`), a gap waits up to 5 s
  for the missing step, then the call fails (`hangup{failed}` both ways). An `offer` must be `seq` 1 of the caller.
  Steps for an unknown call id other than `offer` wait up to 15 s for its offer (from level 2, for at most 8 unknown
  calls; beyond that they are refused with `rate_limited`) and play right after it in order: a later step can overtake
  the offer on the way. A caller sends its candidates only once the offer was taken.
- **Limits.** A `call` request counts against the link's service limit (§12: 120 per minute); at most 6 offers per
  minute per link; a call rings at most 60 s (`RING_SECS`), then the caller sends `hangup{no_answer}`.
- **Rejections** (temporary, the sender may retry within the call): `read_only` (a history divergence waits for the
  owner), `rate_limited`, `busy` (the daemon's own call slots, at most 4 calls at a time across links).

### 26.3 Flow

```
caller                                  callee
offer {media, sdp, relays}  ──────────▶  rings (level ≥ 2); app gets the call
                            ◀──────────  ringing (only to level ≥ 3)
ice {candidates}            ──────────▶  (trickle, either way, any time after the offer)
                            ◀──────────  answer {sdp, relays}   — or hangup {declined | busy}
          ICE checks, DTLS handshake, SRTP media (relay or direct)
renegotiate {offer, sdp}    ◀─────────▶  renegotiate {answer, sdp}   — network change (ICE restart), video on/off
hangup {ended}              ◀─────────▶
```

A device that sleeps (a phone) is rung through its mailbox and a content-free wake-up, and gets the `offer` when its
app opens (§26.9, CALLS.md §2.5); everything after the offer needs both devices online. An offer older than `RING_SECS` when it arrives is not
rung: it becomes a missed call (§26.6).

### 26.4 Relay tickets

A TURN relay checks time-limited credentials (TURN REST, the scheme coturn implements as `use-auth-secret`):
`username = "<expires unix s>:<label>"`, `credential = base64(HMAC-SHA1(secret, username))`, where `secret` is the
relay's grant secret taken as its characters. A node that holds a grant (§26.5) mints a ticket per call side, valid
for 12 hours (`TICKET_TTL_SECS`) or until the grant ends, with a random 8-byte label, so the relay learns nothing about
who calls whom from the username and two tickets of one call are not linked by it. The caller puts tickets for the
callee into its offer and the callee may put tickets for the caller into its answer, both only for a contact at level
3 or above (below, the contact uses its own relays): neither side needs the other's secret. A node mints from its own
relays first, then from relays contacts at level 3 or above shared with it (`any`, or `link` for calls with that
contact), at most 4 per side. Implementation: `antenna_core::calls::mint_ticket`, test vectors in its tests and in
`tools/calls-check/main_test.go`.

The app gives WebRTC its own tickets and, at level 3 and above, the contact's tickets as ICE servers, all at once:
ICE gathers candidates from every relay and name that answers and picks the best working pair. A name that a
network blocks simply yields no candidates.

### 26.5 Relay grants

```cddl
relay-grant = {
  "id": grant-id,                ; [a-z0-9-]{1,32}, chosen by the sender
  "rev": uint,                   ; a higher one replaces a lower one with the same id
  "urls": [+ tstr],              ; ≤ 8 TURN URLs, in the order to try
  "secret": tstr,                ; the relay's TURN REST secret, lowercase hex, 32…128 characters
  "scope": "link" / "any",       ; only calls with the sender, or any call of the recipient
  ? "until": uint,               ; Unix seconds; absent: until revoked
}
grant-id = tstr
```

A grant lets the recipient's node mint tickets for the sender's relays. The owner of a relay imports its secret into
their node (CALLS.md §4) and grants it to contacts they choose; only the owner does this (an owner command, absent
for agents, SPEC §9), and only to contacts at level 3 or above; a node answers a `relay_grant` from a contact it
keeps at level 1–2 with `rejected{"level"}` and keeps at most 8 grants per contact. The recipient's node stores the
newest `rev` per
sender and `id`, keeps the secret with the node's other secrets (never in the history, never in logs:
`antenna_proto::call::RelayGrant`'s `Debug` hides it) and forgets a grant on `relay_revoke`, when `until` passes, or
when the link is revoked. The sender's node sends a grant again on every new connection until the recipient answered
`ok` to its current `rev`.

A **swap of a blocked relay name** is a new `rev` of the same grant with the new URL list; nodes that already hold
the grant switch at their next connection, before any call needs it. Revoking one person is `relay_revoke` plus
removing that grant's secret on the relay (`antenna-relay grant remove`), which stops every ticket minted from it
at once.

### 26.6 The record of a call in the history

When a call is over, the caller's node writes one signed `control` message, so both histories (and both feeds) show
the call in place: "Missed voice call", "Video call, 12 min". Its format is fixed now; it joins `envelope-core.body`
in a later step of stage C1 (not written yet), only to a node that answered `call/0`.

```cddl
envelope-core.type = "control"
envelope-core.body = { "call_log": {
  "call": bstr .size 16,         ; the call's id
  "media": "audio" / "video",    ; as offered
  "outcome": "answered" / "missed" / "declined" / "busy" / "canceled" / "failed",
  ? "secs": uint,                ; from the answer to the end, ≤ 86,400; only with "answered"
} }
```

### 26.7 What each party sees

| Who | Sees | Does not see |
| --- | --- | --- |
| The network (and anyone inspecting it) | A TLS connection to the relay's name on 443 (the SNI and the certificate), or UDP to the relay or between the devices; packet sizes and timing | The SDP, the media, who the other side is |
| The relay's operator | The IP addresses of the devices that use it, the times and volume of their media, which two allocations exchange packets | The media (DTLS-SRTP), the SDP, names, the link |
| The contact | At levels 3–5: the device's addresses in its candidates, as in any direct link (SPEC §4). At levels 1–2: only the relay's addresses | The device's addresses at levels 1–2 |
| Antenna's mailbox and push (a sleeping phone) | That something for the device arrived (MAILBOX) | That it is a call, from whom |

Known limits: DTLS key agreement is classical (ECDHE), so recorded media is not protected against a future quantum
computer; the post-quantum layer is frame encryption (SFrame, RFC 9605) keyed inside the link, planned with group
calls (CALLS.md §8). A relay's operator sees the two addresses of a relayed call; the protection against that is a
relay you run yourself, or Tor-like transports, as for the link relay (SPEC §4).

**Verification:** `antenna_proto::call` (the wire shapes, unknown fields and steps refused, the SDP rules with negative
controls, relay-only filtering, URL and ticket checks, secrets absent from `Debug`), `antenna_core::calls` (the TURN
REST password against independent vectors, ticket lifetime and grant expiry), `tools/calls-check` against a real
coturn behind the relay's front (CALLS.md §7).

### 26.8 Recording a call with everyone's consent (`record/0`, D-176; experimental)

A call is recorded only when every participant agreed; each device records only its own camera and microphone, at the
quality it captures, and after the call each person decides whether to send their recording; one "don't send"
discards it on every device (`docs/proposals/RECORDING.md`, maintainer decision 2026-11-16). The steps are `call`
steps (§26.1), so they are sealed and authenticated by the link like the rest of the signalling: a step can only come
from the contact. Formats: `antenna_proto::call::record`.

**Feature** `record/0` (§21 `features`): a `record` step goes only to a node that announced it (an older node refuses
an unknown step as `malformed`), and a node asks only a contact it keeps at trust level 2 or above, the level of every
new contact (level 1 has no calls); a node asked by a contact below level 2 answers no without asking its owner. The
person's own yes for every recording is the consent; the files are bounded by the recording, not by the level's daily
volume (D-176, amended 2026-12-04: the floor was 3, which kept recording out of reach between family phones).

```cddl
call-step /= { "record": record-step }
record-step = { "ask": { "kinds": ["audio"] / ["audio", "video"] } }   ; someone taps Record
            / { "consent": { "audio": bool, ? "video": bool, ? "cannot": true } }  ; the asked side's answer
            / "start"                       ; everyone said yes (sent by the side that asked)
            / "stop"                        ; anyone stops, or withdraws the ask or its yes
            / { "screen": bool }            ; this device's screen is (no longer) being captured (iOS)
            / { "tracks": [* track] }       ; after the call, before "send": the files this side offers
            / { "decide": "send" / "discard" }  ; after the call: this side's choice
track = { "name": "audio.m4a" / "video.mov" / "timing.json",   ; ≤ 3, no name twice
          "size": uint, "blake3": bstr .size 32 }
```

**During the call** (`ask`, `consent`, `start`, `stop`, `screen`): in the call's order (`seq`, §26.2), only while the
call is answered. The rules each node enforces, whatever its app or the contact sends (SPEC §9):

- **Nothing records without everyone's yes.** A consent covers an ask only when it says yes to every asked kind and
  not `cannot`; anything else declines the ask. The side that asked sends `start` only on the contact's covering
  consent; the asked side starts only on a `start` after its own yes, and answers a `start` without it with `stop`.
  The app may capture only while its node reports `recording` (CONTROL §43).
- **Only the asked side answers.** A `consent` counts only on the receiving node's own open ask; a consent on the
  receiver's behalf (the contact answering its own question) is ignored.
- **Anyone stops it for everyone.** `stop` ends the recording (or the ask) on both sides; so does the end of the call,
  a lost link and a restart of the node.
- **No answer is a no.** The asked side answers no after 60 s (`ASK_SECS`); the asking side gives up 5 s later and
  sends `stop`. One ask at a time, at most 3 per call (from both sides), one recording per call.
- `screen` only sets "the other person is recording the screen" on the call (an honest client's courtesy, RECORDING
  §6).

**After the call** (`tracks`, `decide`): outside the call's order (the call may be over and forgotten; the receiver
takes them whatever their `seq`), each idempotent, delivered by the sender at the next connection until the contact
answers `ok`. Since they may overtake the sender's `stop`, which travels in the call's order, a node that still
records when one arrives takes it as the contact's `stop` first.

- **All or nothing.** Both `send`: the outcome is "send". Either `discard`, or no choice within 7 days
  (`DECIDE_SECS`, counted from the end of the recording on each side): "discard", and the node deletes the
  recording's folder at once. `send` may still become `discard` until the outcome is known; `discard` is final. A
  `send` arriving for a recording already discarded is answered with `discard` again.
- **`tracks` before `send`.** A `send` without the sender's `tracks` is `malformed`. Each announced file is at most
  `MAX_BYTES_PER_SEC` (8 MiB) per second of the recording as the receiver measured it, plus 64 MiB.
- **The exchange.** Once a side knows the outcome is "send" and its own `tracks` and `decide` were delivered, it offers
  each announced file as an ordinary file offer (§19, end to end; through the mailbox to an offline contact, MAILBOX).
  The receiver recognises an offer as the recording's only by the announced size and BLAKE3 of a recording whose
  outcome is "send": such a file is bounded by the recording instead of the level's daily volume, checked like any
  file, and saved into the recording's own folder (never the link's folder that agents read); a file the check holds
  waits for the owner as usual. An announced file of a discarded recording is refused. If the contact discards after
  this side offered (both sent, then the contact took it back before its own outcome was known), this side discards
  too and withdraws its offers.

**Timing for alignment.** Every call step carries the sender's clock (`ts`, §26.1); a node keeps, per call, the
smallest (arrival − `ts`) over the contact's steps. With the contact's own value the two give the clock offset
between the devices, NTP-style, without a new message (CONTROL §43 `clock_in_ms`).

**What each party sees.** The contact: that this side asked, answered, started, stopped, chose; the announced files'
names, sizes and hashes; then the files. The relay and the mailbox: ciphertext, as for any file. Nobody else.

**What it does not protect** (RECORDING §6): a modified client can record the screen or the network stream it
receives, and deletion is each device's own; after an exchange the copies are the recipients'.

**Verification:** `antenna_proto::call::record` (wire shapes, malformed steps refused, the consent rule),
`antenna_core::calls::recording` (unit tests between two books: a start without the asked side's own yes and a consent
from the asking side are each refused, both seen failing with their check removed; stop by either side; the timers;
all or nothing with its negative control; the bound on announced files; a restart), and two real daemons in
`crates/antenna-cli/tests/recording.rs` (record, exchange into each other's recording folder, one "don't send"
deleting both folders, a no recording nothing).

### 26.9 A call to a device that sleeps (`call-ring/0`, D-178; experimental)

A phone whose app is closed runs no node, so a `call` request (§26.1) has nowhere to go. A history message does: it
travels into the contact's mailbox, whose server asks the push gateway for the same content-free wake-up as a text
(MAILBOX §6.4), and the phone's notification extension decrypts it (D-164). So the caller's node rings a sleeping
callee with one signed `control` message, and keeps the call itself until the callee's node is reachable. Formats:
`antenna_proto::call::ring`.

**Feature** `call-ring/0` (§21). A node rings through the history a contact that announced it, or one that has a
mailbox and whose feature list may be from before its update (links at trust 1–2 sleep and exchange features only on
a live connection). A node that really is older refuses the unknown `control` body: it drops the mailbox copy, the
caller's queue marks the message failed after its tries, and the caller's chain shows one message missing there until
that node updates and the resend (§16) fills it.

```cddl
envelope-core.type = "control"
envelope-core.body = { "call_ring": {
  "call": bstr .size 16,         ; the call's id, as in its signalling (§26.1)
  "media": "audio" / "video",    ; as offered
  ? "end": true,                 ; the caller stopped calling before the offer reached the callee's node
} }
```

Unknown fields refused; only the side's link-root authors it (an agent's key is refused on receipt, as for §30).

**The caller.** At `call_start` the caller's node writes a `call_ring` and puts its copy into the callee's mailbox at
once, with `notify` (MAILBOX §6.4; server first, D-181). When the link's messages go only through the mailbox
(D-189), the offer and every later step go there too, beside the ring, and nothing below is held (§26.11). Otherwise
it tries the offer directly. When the offer does not
reach the callee's node within 4 s (no connection, a dial that fails or times out, no answer to the request), the call
does not fail: it stays `calling` for the usual `RING_SECS`, and the node holds the offer and every later step of the
call in order (at most 256). It then tries the callee's node every 2 s; when a
connection comes up, it hands the held steps over in order (the offer first: its `ts` is the call's start, so the
callee's 60 s count from there), and the call goes on as in §26.3. A refusal (`busy`, `level`) ends the call as
failed. If the call ends before the offer was handed over (the caller hung up, or `no_answer` after `RING_SECS`), the
held steps are dropped and a second `call_ring` with `end: true` goes the same way, so the phone stops ringing. A
`call_ring` is never resent after a rollback (its moment has passed, like a wake's).

**The callee's node** decides, by its own levels read when the message arrives (as for a live offer, §26.2, §30.1):

| | Rings |
| --- | --- |
| `blocked` | Nothing: stored and hidden; no notice at all |
| an `end` | No: the ringing notification of that call is taken away, and a missed call is shown without a sound |
| resent during verification, or after its own `end` | No: a missed call, silent |
| older than 60 s (`CALL_RING_FRESH_MS`, the caller's `ts` against this clock) | No: a missed call, silent |
| trust level 1, or `limited` | No: a missed call, silent |
| otherwise | Yes: `family` as an alarm-grade ring, `close` time-sensitive, `normal` as any notification, each with the ringtone |

The name shows for `close` and `family` whatever the trust level (as a wake's), otherwise from trust level 3 and as
the owner's preview setting allows (SPEC §13). Every `call_ring` has a row in `call_rings` (sent or received, whether
it rang), so the extension and the app decide from the same rows. Through the mailboxes (§26.11) the offer is
already there when the app opens, and rings in the app (CallKit). A caller that holds its offer for a connection (a
build before D-201, or one that writes to no mailbox) is dialled: when the app opens, and when a `call_ring` reaches
the running node, the node dials a caller whose calls rang in the last minute, were not ended, and whose offer has not
come through the mailbox within 4 s. One extension run that brings a ring and its `end` shows only the missed call.

**Sleeping links** (MAILBOX §9.5). At trust levels 1–2 with the mailboxes on, a link sleeps even while the app is open:
its endpoint takes no connection from the contact, so a live offer cannot arrive between two open apps either. Through
the mailboxes (§26.11) a call needs no connection and the links sleep through it. A call whose steps go over the link
changes that for its own duration on both sides: the caller's link keeps its endpoint up and takes the callee's
connection while its call is set up, ringing or running; the callee's node, when a `call_ring` rings, wakes its
endpoint and dials the caller on its own initiative, and keeps it up while the call lives. So a level 1–2 contact
learns that this device is on only because it called and the call rang here, as a ringing phone shows; it learns
nothing at any other time. A call never keeps a link from sleeping after it ends.

**What each party sees** (beyond §26.7): the mailbox and the push gateway see one more message for the device, as for
a text, and, for a ringing `call_ring`, the bit "a call" (below); Apple sees an alert push, or a VoIP push. From whom
stays inside the end-to-end encryption.

**VoIP push** (D-209, experimental). The copy of a ringing `call_ring` (not its `end`) is put with `call` (MAILBOX
§6.3). An iPhone that registered its PushKit token has it sealed only into the push targets of the mailboxes of
contacts whose call would ring there (the table above: not blocked, not limited, trust level 2 and above), so their
call is a VoIP push, which the app reports to CallKit at once as "Antenna" (iOS requires it for every VoIP push),
then reads the mailboxes as the extension does and gives the CallKit call the caller's name, or ends it at once when
no call rings (stale, ended, a repeated push). Every other contact's call is the alert wake above, and rings, or not,
as this section says. A sender or server before D-209: the alert wake.

**Verification:** `antenna_proto::call::ring` (shapes, unknown fields and kinds refused), `antenna_core::calls::ring`
(the rule with negative controls), `antenna_core::extension` (notice levels and names, a ring and its end in one
run), and two real daemons with a mailbox server in `crates/antenna-cli/tests/call_ring.rs` (a call to a closed app
rings the phone and is answered when the app opens, the held candidate after the offer; every level; a hang-up; a call
nobody picks up).

### 26.10 The call's 4 emoji (D-186; experimental)

Both people can check that the call is between their two devices and nobody else, as Telegram's 4 call emoji and
Signal's safety numbers let them. Each daemon derives 4 emoji from the call's two DTLS certificate fingerprints, which
it carries anyway (the offer's and the answer's `a=fingerprint`), so nothing new is sent:

```
fp      = the SDP's first "a=fingerprint:" value, "<hash function in lower case> <HEX IN UPPER CASE>"
lo, hi  = the offer's and the answer's fp, in byte order
e       = BLAKE3-DK("x 2026-12-01 call-emoji v2", call_id ‖ lp(lo) ‖ lp(hi))      ; call_id: the 16 bytes
emoji i = CALL_EMOJI[e[i]] for i = 0..3                     ; antenna_proto::call_emoji, 256 entries, fixed order
```

Both sides compute it from the same two values, so they show the same 4. Anyone who answers in the middle with a
certificate of their own changes the fingerprint one side sees, and with it the emoji. 4 emoji of 256 carry 32 bits
(Telegram's carry about 33): a check for people's eyes on top of what already binds the certificates (the SDP is
authenticated by the link, §26), not a replacement for it. The table holds 256 everyday pictures (animals, plants,
food, weather, transport, objects), one code point each with emoji presentation, from Unicode 12 or earlier, with no
flags, skin tones or look-alikes; its order is part of the protocol. The daemon puts the emoji on the call
(CONTROL §35) once it is answered.

**Verification:** `antenna_core::calls::emoji` (a fixed vector, both orders the same, another certificate or another
call gives others), `antenna_proto::call_emoji` (256 distinct single code points, no flag letters or skin tones) and
`antenna_core::calls::registry` (caller and callee derive the same 4).

### 26.11 Signalling through the mailboxes (`mbx-call/1`, D-201; experimental)

Server only (D-189) covers calls: no step of a call needs a connection between the two nodes. When this side's
mailbox is on and the contact has announced a mailbox this side writes to (MAILBOX §9.2), every `call-message` to it
(offer, answer, ICE candidates, ringing, renegotiation, hang-up, the recording's steps, relay grants and revocations)
is one frame in the contact's current mailbox, sealed with the link's ratchet like a history summary (MAILBOX §17):

```cddl
mbx-call = { "call": call-message }    ; §26.1, exactly what the `call` request carries
```

- **No push.** The `call_ring` (§26.9) is the one wake of a call; a step never asks the server to push. A running app
  reads its mailboxes with a long poll (MAILBOX §4.8, `wait = 25`), which the server answers as soon as a frame lands,
  so a step costs one `put` and one wake: 15–50 ms on loopback (`call_ring.rs`, D-201).
- **Order.** The steps keep their `seq` (§26.2): the receiver orders them, holds a gap for 5 s, and holds the steps
  of a call whose offer has not come for 15 s, whatever order the mailbox gives. A put that no server takes is a
  contact not reached: before the answer the step is held and put again every 2 s; after it, tried again every
  second for 20 s (a network change).
- **Reading.** The steps of one read are applied together and their events go to the app after the read, so an offer
  and its hang-up that waited together end as one missed call, never a ring that stops at once. Steps the phone's
  extension left in its spool (it does not apply them, D-164) are read when the node opens, before the app listens:
  their events wait for the owner's subscription, at most 3 s. A call step is not one of the contact's messages for
  the level's limit (SPEC §9) and gets no acknowledgement.
- **No refusal goes back.** The `rejected` reasons of §26.1 have no path through a mailbox: a call this node refuses
  (`level`, `rate_limited`, `malformed`) rings out on the caller's side; `busy` goes back as a `hangup` as always. A
  refusal would also tell a level 1–2 contact that this node just read its mailbox (MAILBOX §9.5).
- **The ring's `end`** goes when a call ends before the callee's node showed it has the offer, now that a step in
  the mailbox is not yet at that node: no step of the callee arrived.
- **Older callers.** A caller that holds its offer for a connection (§26.9) is dialled when the offer has not come
  through the mailbox within 4 s of its ring; that call's steps then go back over the link both ways. The callee's
  node does not wait for `mbx-call/1` in the caller's feature list, as for messages (D-181).

**Feature** `mbx-call/1`, listed with `mbx/1` while the mailbox is on; a sender does not wait for it (feature lists
of sleeping links may predate the contact's update). A node that does not know the frame refuses it for good: the
call's offer never reaches it, and its phone still rings through the `call_ring`.

**Verification:** `crates/antenna-cli/tests/call_ring.rs`
`a_call_goes_only_through_the_mailboxes_and_the_links_never_connect` (two real daemons at trust 2 with the
mailboxes on: a call rings, is answered, candidates go both ways, a renegotiation, the hang-up; both links stay asleep
and neither node dials for the whole call; negative control: the link path forced); `antenna_proto::mailbox` (the
frame parses as no other frame or envelope).

## 27. What a photo or video looks like before it arrives (D-165; experimental with D-159)

### 27.1. The description (`media/0`)

A side that offers a camera photo or video (§19; the original bytes, D-159) may tell its contact the picture's shown
size, a video's length and a small **poster** frame, so the contact's conversation shows the bubble at its size at
once, while the file downloads, is checked, or waits for the owner. Only to a node that answered the feature
**`media/0`** (§21 `features`); a node without it would refuse the unknown body, so it gets nothing and the file goes
alone, as before. A description written before the contact's features are known (the first connection after a start
or a pairing) waits in memory and goes when they are, or is dropped for a node without the feature.

```cddl
envelope-core.type = "control"
envelope-core.body = { "media": media }
media = {
  "file_id": bstr .size 16,       ; the manifest's file_id of the offer this describes (§19)
  "width": uint,                  ; 1…65536, as shown (the orientation applied)
  "height": uint,                 ; 1…65536
  ? "duration_ms": uint,          ; a video's length, at most 86,400,000 (a day); absent for a photo
  ? "poster": {
      "jpeg": bstr,               ; 3…32768 bytes, starting FF D8 FF
    },
}
```

- **Author.** Only the side's link-root, like a picture (§25): an agent of the side cannot put a poster in front of
  its owner's files. A description with `author` = an agent key is rejected (`bad_request` on `deliver`, not taken on
  `resend`). Unknown fields are refused.
- **A hint, never the file.** The file is the offer's, checked as any file (§19, D-159); the description changes
  nothing about it. A wrong description costs a wrong placeholder, never wrong content: the receiver replaces the
  placeholder with the original once that is saved and checked, and drops it as soon as its check names the file as
  something other than a camera photo or video.
- **The receiver never shows the poster's bytes.** Like a contact's photo (§25), the poster is checked in the
  receiver's file check (its sandbox; on a phone the in-process check of pictures, D-158) and only the rebuilt pixels,
  encoded again as a JPEG without metadata, reach the owner's window. Only from a contact at trust level 3 or above
  (D-159: nothing from levels 1–2 is decoded automatically); the size and the length, numbers only, are kept at every
  level. A poster that fails stays unshown.
- **Which message counts.** The receiver keeps, per offered `file_id`, the description with the highest `n`, at most
  10,000 per link (the oldest go first), and forgets them with the link.
- Media messages are service messages: they are not in the feed and do not count as the contact's owner writing. They
  take part in history verification like any message. The history line is `media: <w>×<h>[, <ms> ms][, poster]`.

Verification: `antenna_proto::media` (the wire shape, the bounds, unknown fields refused, no poster bytes in `Debug`),
`antenna_core::agentid::tests::only_the_link_root_describes_media`, `antenna_core::media_info` (newest per file, a
poster offered only from level 3 and where it can be checked, bounded, forgotten with the link),
`crates/antenna-cli/tests/media.rs` (real daemons: a video described at level 3 shows its size and length before it is
accepted, the poster comes back rebuilt without its EXIF, a PNG "poster" is refused, at level 2 no poster),
`apps/antenna_desktop/test/protocol/live_media_test.dart` (the window against real daemons, the description sent
right after pairing, before the features are known).

### 27.2. A video before it has arrived (`media-range/0`; D-166, experimental)

A camera writes the movie box (`moov`, the index a player needs first) at the end of the file, and the file travels
unchanged (D-159). The receiver plays it before all of it has arrived by fetching the chunks that hold the index first.

**The layout.** Right after the offer of a video (its check named it QuickTime or MP4), a side tells a contact whose
node answered **`media-range/0`** where the top-level boxes are, as its own walk of the file found them:

```cddl
envelope-core.type = "control"
envelope-core.body = { "media_boxes": media-boxes }
media-boxes = {
  "file_id": bstr .size 16,       ; the manifest's file_id of the offer (§19)
  "boxes": [1*16 media-box],      ; ftyp, mdat and moov, in file order
}
media-box = {
  "type": tstr .size 4,           ; printable ASCII
  "offset": uint,                 ; where the box starts in the file
  "size": uint,                   ; at least 8, header included; offset + size does not overflow
}
```

- **Author.** Only the side's link-root, as for `media` (§27.1). Unknown fields are refused. A node without the
  feature would refuse the unknown body, so it gets none; the receiver then finds the boxes alone.
- **A hint, never the file.** The receiver reads the real box headers from verified chunks; a wrong layout costs a few
  wasted ranges. It keeps the newest layout per file in memory only (at most 1,024), and forgets them with the link.
  The history line is `media boxes: <type>, …`.

**Ranges.** Plaintext offset `o` lies in STREAM chunk `i = ⌊o / 65,536⌋`, at blob offset `44 + i × 65,552`, of length
`min(65,536, size − i × 65,536) + 16`. The receiver asks the sender's link store (§19) for the blob ranges of the
header and those chunks with an iroh-blobs `get` of one blob and its chunk ranges; iroh-blobs verifies each range
against the blob's BLAKE3 as it arrives (bao). Every node since 0.1 serves such requests to its contact for a blob it
offered on the link: the store's rule is "one blob, whole or any of its ranges", and everything else stays refused
(D-F-10). The ranges land in the same store the whole download uses, which then fetches only the rest.

**Decryption by index.** Each verified chunk is decrypted on its own with the STREAM primitive of `aead-stream` 0.6
(`StreamBE32::decrypt_in_place(i, last, aad = header, chunk)`): nonce `0^7 ‖ u32be(i) ‖ last_flag`, exactly the
nonces of the sequential decryptor of §19, with `last` true only for the chunk the manifest's size makes last. A chunk
at another index, a middle chunk claimed as last, another header or key: the tag fails.

**Before a player sees anything.** The receiver fetches the head and the hinted `ftyp` and `moov` in one request,
then walks the top-level boxes header to header (each size covers its header and ends inside the file, `ftyp` first,
the boxes follow one another to the end, one `moov`, at most 64 boxes for early play), requires a QuickTime or MP4
brand in `ftyp`, and parses the movie box with `mp4parse` with every chunk offset inside the file. Only then does the
player get bytes, and only verified, decrypted ones. Only for a contact at trust level 3 and above (D-159); the whole
file is still checked when it has arrived (its BLAKE3 against the manifest, then the file check), and the file saved
is the file sent.

Verification: `antenna_proto::media` (`media_boxes`: wire shape, bounds, unknown fields refused),
`crates/antenna-files/tests/early.rs` (ranges to the contact only; the index first; any order; a wrong hint; a broken
movie box; tampered chunks; resumption), `antenna_files::crypt::tests` (chunks by index), `crates/antenna-cli/tests/media.rs`
(real daemons, a 64 MiB moov-at-end video played before it has arrived and saved bit-identical).

### 27.3. A voice message (`media-voice/0`; D-165 as built, experimental)

A voice message is a file offer like any other (§19): MPEG-4 audio (`M4A ` brand, AAC, mono, about 32 kbit/s), which
the receiver's file check names `audio/mp4` and accepts only when its box tree parses whole with audio tracks only
(D-159's structure check). So that the bubble shows its length and its waveform at once, the sender describes it with
the same `media` body (§27.1) and one more field, only to a node that answered **`media-voice/0`**; a node with only
`media/0` would refuse the unknown field, so it gets no description and the voice message goes as a file alone.

```cddl
media /= {
  "file_id": bstr .size 16,       ; the manifest's file_id of the offer (§19)
  "width": 0,                     ; a voice message has no picture
  "height": 0,
  "duration_ms": uint,            ; its length, at most 86,400,000
  "waveform": bstr .size (1..128),; loudness samples spread evenly over the length, 0 silence … 255 the loudest
}
```

- No `poster`. A `waveform` with a width, a height or a poster, or without a length, is refused (`bad_request`), as
  are more than 128 samples. The author rule, the newest-per-file rule and the bounds of §27.1 apply unchanged.
- **Numbers only.** The receiver keeps the samples and gives them to its window at every trust level: nothing of them
  is decoded, the window draws them as bars. The sound itself plays only from the saved, checked file, from a contact
  at trust level 3 or above (D-159) or a person kept Normal or closer from level 2, whose voice messages the node
  saves by itself like their photos (D-165 as built), with the device's own decoder.
- The history line is `media: voice, <ms> ms`.
- **Whatever the order** (D-218). A sender describes any file it offered, also once the contact has answered it or when
  it went only through the contact's mailbox; the receiver applies a description to its file in any state and shows
  the file again with it. Where no description comes (an older sender, a file shared without one, a forward, a group's
  file of §28.5, a note of §33), the receiver's own file check reads the length from the container it parses anyway
  (the longest track's media header, at most a day), never from the contact's word; nothing on the wire changes.

Verification: `antenna_proto::media` (the voice shape and its bounds; a photo's description has no `waveform` key, so a
`media/0` node still reads it), `antenna_core::media_info` (kept and given at every level, no poster),
`antenna_files::media` (`voice.m4a` parses; a video under the `M4A ` brand is `malformed_media`), `antenna_files::in_process`
(the phone's check passes a voice message by its structure).

### 27.4. A video message (a convention, no new field; D-213, experimental)

A video message (a round one, as Telegram's) is an ordinary file offer (§19) with nothing new on the wire:

- the file is an **MP4 video** (H.264 video, AAC audio), **square**, at most **60 s**;
- its offered name is **`circle-<anything>.mp4`** (the recorder writes `circle-YYYYMMDD-HHMMSS.mp4`);
- the sender describes it with the `media` body of §27.1 like any camera video: `width` = `height`, `duration_ms`, the
  first frame as `poster`.

A receiver shows such a file as a video message when its own check names it a video, the name says circle and, when
the description gives a size, width and height are equal; anything else is an ordinary video. The name is a hint like
the description: the bytes are checked as any file's (D-159), and what may be decoded is decided by the receiver's
gate (D-165), never by the name. A node that knows nothing of video messages shows a square video. No feature is
negotiated; one-to-one chats, groups (§28), Support, agents' chats and Note to Self (§33) carry file names the same way.

### 27.5. A voice message's transcript (`media-text/0`; D-223, experimental)

The sender's phone may recognise the words of a voice message while it is recorded, on the device only, and send them
with the voice message's description (§27.3): one more optional field, only to a node that answered
**`media-text/0`**. A node with `media-voice/0` alone would refuse the unknown field, so it gets the same description
without the words, and the voice message is unchanged everywhere.

```cddl
media /= {
  ...voice fields of §27.3...,
  ? "transcript": {
    "text": tstr .size (1..8192), ; the settled words, UTF-8; line breaks and tabs, no other control characters,
                                  ; no bidirectional overrides or isolates (U+202A–U+202E, U+2066–U+2069)
    "lang": tstr .size (2..35),   ; BCP 47: letters, digits and "-", starting with a letter
  },
}
```

- Only with a `waveform`. A transcript on a photo or video, an empty one, one of white space only, one past its bounds
  or with a character it may not hold is refused (`bad_request`); unknown fields inside it are refused like everywhere.
- **Message content.** It travels only inside the link's end-to-end encrypted history. The sending node passes it
  through the same secret scanner as a sent message; a finding drops the words before anything is written, and the
  description goes without them. The receiver stores it like a message and forgets it with the link.
- **Data, not instructions.** The receiver shows it as plain text (no links made, no markup) at every trust level at
  which it shows the file; an agent reading the file's record gets it as the contact's words, with taint set as for
  any file record (SPEC §10).
- The newest description wins whole: a later description without a transcript clears an earlier one.
- The history line is `media: voice, <ms> ms, transcript` (never the words).
- Not in this stage: groups (§28.5 files have no description), Note to Self (§33), forwards (a forward goes without the
  original sender's words).

Verification: `antenna_proto::media` (bounds, refusals, an older node's decoder refusing the field),
`antenna_core::media_info` (kept, cleared by a newer description, the scanner's drop, the feature's drop),
`antenna-cli/tests/voice_text.rs` (two real daemons; a node with the feature hidden).

## 28. Group conversations on MLS (experimental, `groups/0`; D-153…D-156, D-167, D-172, D-175, D-177, D-197, D-198, D-227, D-229)

A group is one conversation of several nodes, encrypted with MLS (RFC 9420) through `openmls` 0.9.2 and the libcrux
provider (D-153). The design and its threat table are `docs/proposals/GROUPS.md`; this section is what is on the wire.
Everything here is **experimental** (`docs/STACK.md`, "Principle: proven technology first"): behind the feature `groups/0`, and labelled "not post-quantum
at rest" while the ciphersuite is classical. Implementation: `crates/antenna-groups` (the MLS engine),
`antenna-proto::group` (types), `antenna-core::groups` (the conversation model and its storage).

### 28.1. Roles and identities

- **Ciphersuite** `MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519` (`0x0003`), a group parameter carried in the
  invitation; the default moves to a hybrid ML-KEM suite when WATCHLIST W-09 is met.
- **Member ID**: 32 random bytes per node per group, the identity of its MLS `BasicCredential`. The leaf's Ed25519 key
  is fresh per group. Neither is derived from or reused with any link key (SPEC §5).
- **Sequencer** (D-154): the member whose ID is in the group context extension `0xff41` (private-use range, RFC 9420
  §17.3; data = the 32-byte member ID), listed in `required_capabilities`. Members process a commit only when its
  sender is the sequencer's leaf; the creator is the first sequencer, and a commit that changes the extension hands the
  role over. A member who is not the sequencer may only propose its own removal (leaving) or an update of its own leaf;
  every other proposal is refused by every member.
- **One member ID, one leaf** (D-229): a leaf's member ID never changes, and no ID is on two leaves. RFC 9420 §5.3.1
  leaves this to the application and openmls 0.9.2 does not check it, so every member refuses with `group_not_allowed`,
  storing and merging nothing: an Update proposal whose new leaf names another ID than its sender's leaf; a commit whose
  committed Update or committer's UpdatePath leaf names another ID than the leaf it replaces, or that adds an ID
  already a member or the same ID twice (checked before the merge, the sequencer's own commits included). A joiner
  refuses a Welcome whose tree holds one ID on two leaves. A lookup by ID that still finds two leaves (a state written
  before the rule) finds none: no signature verifies for that ID and no command acts on it. The sequencer drops a
  renaming Update from its store instead of committing it. Honest nodes of every build keep their ID in an Update and
  never add an ID twice, so nothing they send is refused. Tests (`antenna-groups`):
  `an_update_naming_another_members_id_is_refused`, `an_update_naming_the_sequencers_id_is_refused`,
  `a_commit_of_an_update_naming_another_id_is_refused`, `a_commit_whose_update_path_renames_the_committer_is_refused`,
  `a_commit_adding_an_id_already_in_the_group_is_refused`, `a_commit_adding_one_id_twice_is_refused`,
  `a_welcome_whose_tree_holds_one_id_twice_is_refused`, `an_id_on_two_leaves_resolves_to_none`,
  `the_sequencer_never_commits_a_stored_renaming_update`.
- **Wire format**: `PURE_CIPHERTEXT` for every handshake and application message; padding to 64 bytes; two past epochs
  keep their message keys for late frames, and a message of a past epoch counts only while its author is still a
  member.

### 28.2. Inside a link

Signed link messages of type `control` (§12), only to a contact whose node answered `groups/0` (§21 `features`), and
only from the side's link-root (an agent's key never signs one: `bad_request`):

```cddl
envelope-core.type = "control"
envelope-core.body = { "group_invite": group-invite } / { "group_key_package": group-key-package }
                   / { "group_welcome": group-welcome } / { "group_decline": { "group": group-id } }
group-id = bstr .size 32
group-invite = {
  "group": group-id,
  "name": tstr,                   ; 1…128 bytes, no control characters (contact data)
  "suite": uint,                  ; MLS ciphersuite code point, 3
  "members": uint,                ; members now, for the invitation card
  ? "by_link": true,              ; the group of the link the contact opened; only to a node with groups-link/1
}
group-key-package = { "group": group-id, "key_package": bstr }   ; MLSMessage(KeyPackage), ≤ 16 KiB
group-welcome = { "group": group-id, "welcome": bstr }           ; MLSMessage(Welcome) with the ratchet tree, ≤ 256 KiB
```

Order: the sequencer sends `group_invite`; nothing happens on the contact's node until its owner accepts; then it
answers with a fresh `group_key_package`. The sequencer accepts a KeyPackage only over a link it sent that group's
invitation to, commits the add, and returns `group_welcome` over the **same link**. The joiner accepts a Welcome only
over the link it sent its KeyPackage to, and binds the sequencer's member ID to that link. So a member's group key is
vouched for by a link verified with the SAS, and the Welcome's secrets travel under the link's post-quantum ratchet
(GROUPS.md §2.3). In this stage only the sequencer adds members, and only its own contacts (D-155), so the joiner also
refuses a Welcome whose GroupInfo was not signed by the sequencer the group context names (another member's add, which
the other members would refuse as a fork, or one naming the joiner or a non-member as the sequencer); its invitation
keeps waiting.

A group ID is its creator's word, so anyone who learned one can invite to a group of their own under it. An
invitation to a group ID the node already knows (pending, joined, left, or its own) over **another** link never
replaces the first invitation (the KeyPackage would go to that contact) and is never dropped unseen: the node keeps it
as a claim the owner sees (one system line `invite_conflict` per contact, and the contact's name on a pending
invitation, CONTROL §40), and never opens it. The same link's repeated invitation refreshes a pending one as before.

**A group's link** (D-197, later 2026-12-02, amended 2026-12-07; `groups-link/1`, experimental). The sequencer's link
to join a group is an ordinary one-person `link` or `qr` invite (§29) that its node binds to the group; nothing of the
group is in the link. Right after the pairing (a shared invite makes the contact at once, D-206) it sends that group's
`group_invite` with `by_link: true`, and only to a node that lists `groups-link/1`: a node without it refuses the
unknown field, so it gets the invitation without it. The contact's node never joins by itself: the invitation waits
for the owner like any other. It is marked as the link's (the window asks "Join group X?" at once, with the name and
the `members` count the invitation states) when the link was made by this node as the joiner of a `link` or `qr`
invite at most 24 hours earlier, the contact is not `blocked` (§30), it is the first group a flagged invitation named
over this link (kept with the link, so a decline does not make a later one the first), and the invitation is offered
at all (a group this node is in, left or blocked is not reopened). Otherwise it is an ordinary invitation in the list.
`by_link` is the sequencer's word, and any shared invite would carry it as well, so it decides only how the question is
asked. Nodes from 2026-12-02 to 2026-12-06 accepted such an invitation at once; the sender is unchanged.

### 28.3. Group frames

A link request (§12) carries one MLS frame of a group between two members who share a link:

```cddl
link-request /= { "group_frame": {
  "group": group-id,
  "frame": bstr,                  ; MLSMessage(PrivateMessage), ≤ 1 MiB
  ? "relay_to": [* bstr .size 32],  ; ≤ 64 member IDs, only in a frame sent to the sequencer
} }
```

Responses as for `deliver` (§12): `ok`, `duplicate`, `rejected`. Delivery in this stage is a **star around the
sequencer** (D-156): the sequencer has a link with every member it added, so it sends each frame to every member; a
member sends its frames directly to the members it has a link with and to the sequencer with `relay_to` naming the
rest. The sequencer passes a relayed frame on only to current members, never back to the sender's link, and processes
it itself like any member, first: it passes a frame on only once it applied it, so what it relays is a frame MLS
authenticated as a member's. **A member's proposal** (its leave, or an update of its own leaf) goes to the sequencer
only, with `relay_to` naming every other member; the sequencer passes a proposal it applied on to **every** current
member but the sender, whatever `relay_to` names, because it commits the proposal by reference and a member without it
could not process that commit (D-167 as amended 2026-12-07). So no member can make the sequencer commit something
another member cannot process. The `relay_to` list keeps an older sequencer, which passes a frame on only to the
members named, reaching everyone; a member of an older build that also sends its leave directly to a member who is its
contact gives that member a second copy, which it refuses as already read, changing nothing. Tests (`antenna-core`):
`a_proposal_reaches_every_member_whatever_its_relay_list`, `a_leave_reaches_every_member_whatever_its_relay_list`. The sequencer makes every commit and so is at the group's newest epoch: a frame it would
have to keep (below) is no member's and is refused `bad_request`, neither kept nor passed on. A frame from a contact who is not a member of the group is refused. A node sends the group frames of one link in the
order it made them and waits for each response before the next, retrying while the contact is away. Since D-177 every
frame is written to the link's group outbox in the transaction that made it, and a node whose contact lists
`groups-mbx/1` carries it as a `group_item` (§28.7) instead, directly or through the contact's mailbox; to a node
without that feature it goes as `group_frame`, directly only. A commit goes to every member of the old epoch, the
removed ones included, so their nodes learn they are out.

A frame that comes **before what it depends on** is kept, not refused (D-167): a commit naming a proposal the receiver
has not seen (RFC 9420 makes it unprocessable), a frame of a later epoch than the receiver's, and any frame for a group
the receiver has accepted but whose `group_welcome` has not arrived yet (the Welcome is a link message and travels
apart from the frames). Such a frame is answered `ok`, kept in the receiver's database, and offered again in arrival
order each time the group changes (a commit, a proposal, the Welcome); a kept frame that then fails for any other
reason, or whose sender's link is not a member's, is dropped. Nothing kept is decrypted before it applies, so what is
kept is bounded: at most 16 frames from one link and 64 per group, of an epoch at most 8 past the receiver's (read from
the frame, unauthenticated), the same bytes twice kept once; past a bound the frame is refused `too_large`, and an
item of the contact's numbering then waits and is processed again later (§28.7); only that group's later items wait
with it. A frame kept 7 days without applying is dropped (a node that keeps a frame asks the sequencer at once for the
commits it misses, and the proposals they name, `want` in §28.7).

Both sides answer `group_frame` within the contact's incoming limit of its trust level (SPEC §9), like `deliver`.

### 28.4. The group envelope

The plaintext of an MLS application message:

```cddl
group-envelope = {
  "id": bstr .size 32,            ; BLAKE3-DK("x 2026-11-16 group-message-id v0", core)
  "core": bstr,                   ; CBOR(group-envelope-core): exactly the hashed and signed bytes
  "sig": bstr .size 64,           ; Ed25519 with the author's leaf key in this group
}
group-envelope-core = {
  "salt": bstr .size 32,
  "group": group-id,              ; the message cannot be replayed into another group
  "author": bstr .size 32,        ; the author's member ID
  "parents": [* bstr .size 32],   ; ≤ 256, ascending; the group's heads known to the author
  "lamport": uint, "ts": uint, "n": uint,   ; bounds as in §12; n is the author's counter in this group
  "type": "text" / "file" / "details" / "role" / "read",
  "body": { "text": tstr }        ; 1…65536 bytes
        / { "file": group-file }
        / { "details": group-details }    ; §28.8, only to a node with groups-details/1
        / { "role": group-role }          ; §28.9, only to a node with groups-info/1
        / { "read": [+ bstr .size 32] },  ; §28.10, only to a node with groups-info/1
}
```

```
sig = Ed25519-Sign(sk_leaf, "x/group/v1/msg-sig" ‖ group_id ‖ u64be(n) ‖ u32be(len(core)) ‖ core)
```

The engine signs only bytes that begin with `x/group/`, so the leaf key never signs anything an MLS label could mean
(all of RFC 9420's begin with `MLS 1.0 `). Receiver checks, any failure refuses the frame and stores nothing: the
envelope's `author` is the MLS sender of the frame and `group` is the frame's group (`unknown_author`); `id` is
recomputed (`bad_request`); the signature verifies under the author's current leaf key (`bad_signature`); the
structural bounds above (`bad_request`). A repeated `id` is `duplicate`.

**The group clock.** `lamport` is a value one member chooses and every member orders by, so a member never takes it on
the author's word alone; it stores and orders each message by the clock it computes itself (`receive_clock`,
appendix C.1):

- every parent is here (or there are none): **1 + the largest clock of the parents** (the Lamport rule; with no parents,
  1). An honest author's `lamport` is exactly this, so honest clocks are kept as written, at any node, also for two
  messages written at once on the same parents;
- a parent is missing (it came before this member joined, it is of a kind this node does not take, or it is still on
  its way): the author's `lamport`, but at least 1 + the largest clock of the parents that are here and at most
  `CLOCK_SLACK` = 2²⁰ past the largest clock of any message of the group here;
- never above 2⁶².

No message is refused for its clock other than by the bounds of §12: the computed clock depends on what the member has,
so refusing on it would let one member split the group into those who took a message and those who refused it and
every honest message written after it. A member's own next message takes `lamport` = 1 + the clock of its parent (the newest stored message
that is not a read mark), 1 without one, and **never past 2⁶²** (`send_clock`): a group whose clock reached the bound
still writes, the ties ordered by arrival. One member gains at most 2²⁰ per message it writes on forged parents, so it
cannot carry the clock out of reach, and the next message of anyone who has it is ordered after it. The changes to the
same thing (a member's role, §28.9; the group's details, §28.8) are ordered by this clock, then the sequencer's change
before another admin's, then the larger `id`: the same at every member that has the same messages. A `role` or
`details` change also lists among its parents the change it replaces (besides the newest message), so every member that
has the replaced change orders the new one after it even where members' clocks differ; an older node lists only the
newest, which older nodes and this rule both accept. A change that names the holding change among its parents replaces
it, and a change the holding one names never does, whatever the clocks: at the bound a chain of changes gets equal
clocks, and the tie must not undo the newer (D-227). A node of an older build stored the author's `lamport` as it came;
the update recomputes the stored clocks once, in arrival order, by this rule, and lowers a role's or the details' clock
to the newest message's.

### 28.5. Files, photos and videos

```cddl
group-file = {
  "manifest": manifest,           ; §19, not signed separately: the envelope's signature covers it
  "secret": bstr .size 32,        ; the file secret of §19
  "original": bool,               ; true: the original bytes, nothing transcoded
  ? "preview": bstr,              ; ≤ 32 KiB: a still or a reduced picture, checked by the receiver's sandbox first
  ? "dims": [uint, uint],         ; width, height in pixels
  ? "duration_ms": uint,
}
```

The sender encrypts the file **once** (`xfile/0`, §19) with a random secret and stores the one ciphertext blob; the
manifest and the secret go to every member inside one MLS application message (D-156). Nothing is re-encrypted or
re-uploaded per member: each member fetches the same blob (from the sender's node over iroh-blobs as in §19, and from
group mailboxes in G2) and checks it in quarantine like any received file. A member removed before the message holds no
key for its epoch and so never learns the secret. "Original / Smaller" is the sender's choice before encryption; the
receiver sees `original`.

How the blob travels (D-172; nothing new on the wire, the `get` request of §19):

- The sender offers the one ciphertext (same BLAKE3) in the blob store of each link bound to a member of the current
  epoch, before the MLS message goes out. A link of a removed member, or of a node that left, serves none of the
  group's files from the next membership change on; a node that is out of the group serves nothing.
- A member fetches over its link with the author. A member with no link to the author fetches from the sequencer
  (which has a link with every member, D-155): the sequencer, for the members it passes the author's frame to
  (`relay_to`, §28.3), fetches the blob once over the author's own link and offers the same bytes over theirs. Bao
  verifies the hash either way, so the path is never trusted.
- The receiver records the file as a file received over that link, at its author's level as the receiver sees them
  (D-224): over the author's own link (bound in the group, or the link of a member recognised as that contact,
  §28.12), the lower of that link's level and 3 (GROUPS.md §3.1); from the sequencer for an author who is not the
  receiver's contact, the stranger's level 1, which takes no files (SPEC §9), so no record is made under the
  sequencer's link. The rest is §19: quarantine, check, the owner's accept. `dims`, `duration_ms` and `preview` become the
  record's description as a §27 `media` body would (the preview is rebuilt by the receiver's check before it is shown).
- The receiver's accept or reject receipt in that link names the group message in `refs`; it ends the serving over that
  link, as it does for a §19 offer. Unanswered, serving ends after 14 days.

### 28.6. Not yet on the wire

Group mailboxes of their own keyed by the group and its epoch (GROUPS.md §2.4; §28.7 carries groups through the
members' link mailboxes instead), history verification between members (the §16 summary generalized to n authors),
agents in groups and the trust levels of GROUPS.md §3 (G3), the sequencer handover and takeover as owner commands (G5),
ciphertext storage for the files of offline members (`docs/proposals/ATTACHMENT-STORAGE.md`), and a PQ ciphersuite
(W-09). Until then group messages reach no agent: no agent request, MCP tool or agent CLI command touches groups.

### 28.7. The group outbox and items through the mailbox (`groups-mbx/1`, D-177)

Every frame a node sends to a member over a link (its own, a relay, a commit, a resent commit) is written to that link's
**group outbox** in the same database transaction as the MLS state that made it, under the next number of that link
(1, 2, 3…, never reused). It leaves the outbox only when the contact acknowledged it, or after 30 days (the mailbox's
own ceiling, D-160). To a node that lists `groups-mbx/1` a frame travels as an item:

```cddl
group-item = {
  "seq": uint,                    ; the sender's number on this link; 0: no frame
  "from": uint,                   ; the lowest number the sender still keeps for this link (≤ seq with a frame)
  ? "frame": group-frame,         ; §28.3; present exactly when seq > 0
  ? "ack": uint,                  ; every item of the receiver's numbering up to this one reached the sender
  ? "want": { "group": group-id, "epoch": uint },   ; the sender lacks the sequencer's commits from epoch on
}
link-request /= { "group_item": group-item }     ; direct: ok (stored), duplicate, rejected (rate_limited: try later)
mbx-group = { "group": group-item }               ; the plaintext of an e2e-frame in a mailbox blob (MAILBOX §4.5)
```

- **Paths.** The sender's worker for the link tries directly first (at most 3 s when a mailbox is writable, MAILBOX
  §9.2); otherwise it puts a copy of each frame without one into the contact's current mailbox, inside the link's
  ratchet like the summary of MAILBOX §17 (the same padding buckets, put with push), and keeps the frame. A link that
  sleeps (D-145) never dials for group frames. When the contact is reachable again the frames still kept go directly; a
  copy the mailbox already gave is a duplicate by `seq`. A mailbox blob carrying a `group` frame is refused on a direct
  `deliver`, and an item larger than a mailbox blob waits for the contact directly.
- **Receiving.** An item is stored before anything is answered or acknowledged (from the mailbox, in the transaction
  that moves the link's ratchet), then processed strictly in the sender's numbering: item n + 1 waits for item n,
  whichever path brought each; `from` above what the receiver has means the items below it expired at the sender and
  are not waited for. At most 512 stored items per link; one more is a temporary refusal (`rate_limited` directly; not
  acknowledged from the mailbox). Processing is §28.3 (frames that come before what they depend on are kept); a frame
  refused for good is marked processed. **One group waits alone** (D-167 as amended 2026-12-07): an item whose frame
  must wait (its group's held frames at their bound) holds up only the later items of **its own group** that claim a
  later epoch than the node's; the other groups' items on the link, and that group's items of an epoch the node has
  reached (a proposal or a commit resent on `want`, which the waiting ones may need), are processed and kept as numbers
  until the items before them are done. The `ack` counts only items processed in order, so it does not move past a
  waiting item. Within one group the order is the sender's, as before: the items that go ahead claim epochs the
  waiting ones cannot come before. Tests (`antenna-core`): `an_item_of_another_group_goes_past_one_that_waits`,
  `a_group_waiting_on_a_link_does_not_stop_the_other_groups_on_it`,
  `a_proposal_left_out_of_the_relay_list_does_not_stop_other_groups`.
- **Acknowledgement.** `ack` rides on every item a node sends to the contact. At levels 3+ a bare item with only `ack`
  also follows reading the contact's items from the mailbox, 1.5 s after the burst, when no connection is up; at levels
  1–2 never (the contact would learn when the mailbox was read, D-145). An `ack` above what the sender ever sent counts
  only up to it. A node also reads its own messages' per-member delivery marks from these acknowledgements and from the
  members' `parents` (§28.4); nothing more goes on the wire for them (D-191, CONTROL §40).
- **Resend on request.** The sequencer keeps its commits 30 days by the epoch each one opens, and with them the
  members' proposals it passed on, by the epoch they were made in (at most 64 per epoch). A member holding a frame of
  an epoch it has not reached, or a commit naming a proposal it lacks, sends `want` (at most every 10 minutes per
  group) to the sequencer, which queues the kept commits from that epoch on for that member's link, each after the
  proposals it names, only for a current member's link. The sequencer answers one link's `want` for a group at most
  once per 5 minutes (half the asking side's pause, so an honest member is always answered) and does not queue again
  a frame that still waits in that link's outbox, so a member asking with every item costs it nothing more. A commit
  or proposal the member already applied is refused as of a past epoch, so a repeated answer does no harm. Tests
  (`antenna-core`): `the_sequencer_resends_the_commits_a_member_lacks`, `a_want_resends_the_proposals_a_commit_names`,
  `a_want_is_answered_once_per_window_and_never_twice_for_a_waiting_frame`,
  `repeated_wants_do_not_queue_the_same_commits_again`.

### 28.8. The group's name and photo (`groups-details/1`, D-175)

```cddl
group-details = {
  ? "name": tstr,                 ; 1…128 bytes, no control characters
  ? "photo": picture-photo,       ; §25: "image/jpeg" / "image/png" / "image/webp", 1…65536 bytes
  ? "photo_removed": true,        ; not together with photo; at least one field
}
```

A group message of type `details` (§28.4), signed and encrypted like any other. Only the group's admin writes one: a
member applies it only when its `author` is the sequencer when the frame is applied (else `forbidden`, nothing stored),
and keeps the newest by the group clock (§28.4; a late older one changes nothing). Each member writes its own system
line from it.
The admin's node sends the frame only over links whose node lists `groups-details/1`; a member without it keeps the
old name rather than refusing an unknown body. A photo is made and shown as a profile photo (§25): the admin's node
checks the owner's file in the sandbox and sends only a JPEG rebuilt from its pixels; a member keeps the bytes as
received and shows only the JPEG its own check rebuilt, at the level of its link with the admin (at most 3, as group
files, D-172); at level 1 nothing is checked or shown.

### 28.9. Several admins and removal by an admin (`groups-info/1`, D-197)

```cddl
group-envelope-core.type /= "role"
group-envelope-core.body /= { "role": group-role }
group-role = {
  "member": bstr .size 32,        ; a member ID of the group
  "role": "admin" / "member" / "removed",
}
```

A group message of type `role` (§28.4), signed and encrypted like any other, sent only over links whose node lists
`groups-info/1` (an older node would refuse the unknown body). **Who is an admin**: the sequencer (the group's creator
until a handover exists, §28.1), and every member a `role` message with `"admin"` names that is not undone by a newer
one. A member applies a `role` message only when its `author` is an admin when the frame is applied (else `forbidden`,
nothing stored); for each member the newest by the group clock wins (§28.4; a late older one changes nothing). A `role` naming the
sequencer as `member` or `removed`, or naming someone who is not a member, is `bad_request` and nothing is stored.

**The sequencer settles admins' changes** (D-227). Each member authorizes a change against the admins it knows when
the change arrives, so two admins who change each other's roles at once (or one renames the group while another takes
its rights back) are taken in different orders on different members. The sequencer settles every such change for
everyone: when it applies an `admin` or `member` role, or a `details` with a name, written by another admin, it sends
as its own a `role` with the role that member now holds, or a `details` with the name it now shows; when it refuses one
only because the author is an admin it took back (the author wrote it before it knew; members that had it first
applied it), it stores and passes on nothing and sends the role or name that holds instead. Its change is newer than
both and names the change it replaces, so every member, older nodes included, ends with the sequencer's outcome. A
change from a member who never was an admin is refused with `forbidden` as before. A rename that repeats the current
name writes no system line.

- `admin` / `member`: the member's role from now on. Each node writes its own system line from it.
- `removed`: the admin asks for the member's removal. Only the sequencer commits (D-154), so the sequencer, when it
  applies the message from an admin, commits the removal as if its own owner had asked (§28.3); every other member
  stores the message and waits for that commit. Nothing about the membership changes before the commit.

What an admin may do from then on: rename the group or change its photo (§28.8 now accepts `details` from any admin;
the frame of an admin that is not the sequencer goes only to nodes with `groups-info/1`, since an older node accepts
`details` only from the sequencer), make or unmake admins, and remove members. Adding members stays with the sequencer
(it needs a link with the new member and commits the add, §28.2, D-155).

### 28.10. Read marks (`groups-info/1`, D-198)

```cddl
group-envelope-core.type /= "read"
group-envelope-core.body /= { "read": [+ bstr .size 32] }   ; 1…64 message IDs of the group, ascending
```

A member's node writes one when its owner's opened chat showed other members' texts or files (CONTROL §40 `group_read`),
naming each such message once, the newest 64 at most; it goes only over links whose node lists `groups-info/1`. It is
signed by the reader's group key and authenticated by MLS like any group message, so a member's read mark is its own
word: a node applies a `read` only from a current member (the MLS sender of the frame, the envelope's `author`), and
only to its **own** messages that it sent to that member (its per-member marks, D-191); any other reference is ignored.
A member removed before the receipt cannot send one in the epoch after its removal (§28.3), and a receipt of a past
epoch counts only while its author is still a member (§28.1). Neither is written nor taken while the owner's "Read
receipts" switch is off (D-200). A `read` is never shown as a message and never becomes a parent of the author's next
message (it is not a head of the group DAG for its author). Reading implies having: a read member counts as delivered
too.

### 28.11. Group calls (`groups-call/1`, D-210; experimental)

```cddl
group-envelope-core.type /= "call"
group-envelope-core.body /= { "call": group-call }
group-call = {
  "call": bstr .size 16,             ; the call's ID, random, chosen by the member who starts it; the SFU room is its hex
  "step": "start" / "join" / "leave",
  ? "sfu": tstr,                     ; "start" only: the SFU's URL, wss:// with a host, optional port and path, <= 256 bytes
  ? "sid": tstr,                     ; "start" and "join": this join's SFU identity, 16 lowercase hex characters, random
  ? "ctx": uint,                     ; "start" and "join": this join's KID context, 1 ... 2^31 - 1, random
  ? "video": true,                   ; "start" only
}
```

A group message of type `call` (§28.4), signed and encrypted like any other, sent only over links whose node lists
`groups-call/1` (an older node would refuse the unknown body). Each step carries exactly its fields above; anything
else is `bad_request` and nothing is stored. A step counts only from a current member: the group's rule on messages
from a member removed since their epoch applies (§28.3), and a node lists a member in a call only while it is a member.

- `start`: the author starts a call and is in it. The other members' devices ring. A node refuses to start a second
  call of a group while one runs; when two starts cross, both calls exist and the window joins the earlier.
- `join`: the author is in the call (again, after a reconnect, with a new `sid` and `ctx`; the last step of a member
  wins). At most four participants; a node refuses a fifth join of its own.
- `leave`: the author left. A call with nobody in it is over; so is a call with no step for 3 hours.

Every participant encrypts each media frame under its own KID (RFC 9605 §5.2, D-202) with its join's `ctx`, in the
group's current epoch; the frame format is the WebRTC SDK's frame cryptor's (D-210), its key index the epoch's low 4
bits. The SFU (D-210) sees the room, the `sid`s, the frames' clear headers, key indices, sizes and timing, never a key,
a name or a member ID. Nothing of a call is shown as a message; each node keeps the steps in its group store only to
know who is in which call.

### 28.12. Members who are contacts (`groups-contact/1`, D-224; experimental)

A member's node binds only the sequencer to a link (§28.2), so every other member is a stranger to it (GROUPS.md §3.1:
level 1, which takes no files), even one whose node is its contact. Two members who are contacts tell each other so
over their own link (GROUPS.md §2.3 step 3), with a `control` body only to a node that lists `groups-contact/1`:

```cddl
group-contact = {                 ; body {"group_contact": …}, authored only by the link-root
  "tag": bstr .size 32,           ; BLAKE3-DK("x 2026-12-05 group-contact-tag v1", group_id ‖ link_id)
  "member": bstr .size 32,        ; the sender's member ID in that group
  "sig": bstr,                    ; ≤ 256 bytes: the member's group signature over
                                  ;   "x/group/v1/contact" ‖ group_id ‖ link_id ‖ member
  "step": uint,                   ; 0 hello, 1 reply, 2 confirm
}
```

- **Hello.** Once a member (its Welcome applied), a node sends a hello for the group over every link of an accepted,
  unblocked contact whose node lists the feature, except links bound in the group; and for every group it is in when
  it learns a contact's features (a new link, an update). One hello per group and link. The group ID is not on the
  wire: only a node that knows the group finds it from the tag, and the tags of one group differ on every link, so a
  contact outside the group learns only that a word came.
- **Check.** The receiver finds the group by the tag among the groups it is a member of, and checks the signature
  with the leaf key of `member` in its current epoch (the same check as a group envelope's, §28.4). The link ID in the
  signed bytes keeps a word from being shown on any other link. A word for a member not in its epoch yet waits and is
  checked again after the next commit. A signature that does not hold, a word naming the receiver's own member, or a
  member already bound or recognised over another link is a **mismatch**: the member stays a stranger, and the
  receiver writes one system line (`contact_mismatch`, CONTROL §40) per contact and group.
- **Reply and confirm.** A checked hello gets a reply; a checked reply gets a confirm from the side that never replied.
  Each side checks the other's word once (`verified`) and learns from the reply or the confirm that the other checked
  its own (`mutual`).
- **What it changes.** From `verified` on, a node serves its group files over that link too (§28.5), and copies there
  the ones it still serves to the others. From `mutual` on, the member is that contact for the receiver: its files are
  fetched over that link and received at that link's level, in its folder and under its name, and the files it sent
  while a stranger are taken again within their 14 days. The window shows the contact's name on the member's
  messages and in the member list. Frames still travel the star (§28.3): recognition does not change delivery.
- **Older nodes.** A node without the feature gets no hello and sends none: its members stay strangers to each other
  until both nodes run a release with it, and recognition then happens at the next connection that exchanges features.

## 29. Pairing version 2 and message requests (D-171; experimental)

Pairing v2 lets a person add someone without comparing a code first; the code (or a QR scan) can be compared any time
later. It is version 1 (§6–§11) with steps A7–A9 and B5 replaced by one message. M1–M4, M6–M8, `TH`, the keys, the
libsignal session and the switch to pairwise endpoints are unchanged. The design and the trade-off against v1 are
`docs/proposals/CONTACTS.md` (§3: what changes for a man in the middle, and why every large messenger makes this
trade). Formats: `antenna_proto::pairing` (M5 v2), `antenna_proto::contact` (the frames); the computations:
`antenna_core::pairing::calc`.

### 29.1 Version negotiation

- B sends M1 with `v = 2`. A node with v2 takes it unless the invite is a `code` invite (§29.5); then, **after a
  correct `psk_mac`**, it answers `abort{"version"}` and does not count a failed attempt or use the invite. B then
  retries once on a new connection with `v = 1` and the code flow of §8.
- A node without v2 answers `abort{"version"}` before the secret check (a failed attempt, §4), and B falls back the
  same way. A v2 node takes `v = 1` from an older joiner for every invite except an address (§29.5), with the code
  flow of §8.
- A joiner whose node runs without a relay offers only v1: a v2 joiner waits relay only (§29.4), which needs a relay.
- `v` is in `psk_mac` (C1) and in `TH` (C3), each side hashing the value it saw (A: received, B: sent; §15 G5). A v2
  M1 whose `v` field is rewritten to 1 fails `psk_mac` before anything else (a failed attempt), and no v1 value can be
  replayed as a v2 one.

### 29.2 Messages and steps

```cddl
pair-msg /= { "proceed": proceed }          ; M5 of v2, B → A, in place of code-entered
proceed = { "mac": bstr .size 32 }          ; mac_B' = HMAC(K_B, "x/pair/v2/proceed" ‖ TH)
```

- **B**, after a correct M4 (B4): sends `proceed{mac_B'}` and waits for M6 for the automatic step timeout (30 s), not
  for a person. Steps B7–B10 as in v1.
- **A**, after M4 (A6): reads M5 v2 within the step timeout, checks `mac_B'` (`ct_eq`; otherwise
  `abort{"protocol"}` and the invite burns) and sends M6 without asking its owner. Steps A10–A13 as in v1. The owner's
  decision comes after activation, where waiting costs nothing (§29.4).
- Both sides store `TH`, the pairing version, how the link was made (`via`: `code`, `link`, `qr`, `username`) and a
  verification state (`verified` for v1 and a QR scanned in person, `unverified` otherwise) with the link (schema 20).

### 29.3 Verification after the fact

| Symbol | Definition |
| --- | --- |
| `SAS` | As §7: `HKDF(salt = "x/pair/v0/sas-salt", ikm = TH, info = "x/pair/v0/sas-digits", L = 4) mod 10⁶`, now over a v2 `TH` |
| `VQ` | `HKDF(salt = "x/pair/v2/verify-salt", ikm = TH, info = "x/pair/v2/verify-qr", L = 32)` |
| verify QR | `antenna://verify#<base64url(VQ)>` |

The two people compare `SAS` (in person, by voice, on video) and each marks its own side verified; or one scans the
other's verify QR, and an equal `VQ` (`ct_eq`) marks the scanning side verified. A man in the middle ran two pairings
whose `TH` differ (commit-then-reveal, §15 G2, binds him to his values before he learns the other side's nonce), so a
later comparison catches him with the same 1 − 10⁻⁶ as v1, and the QR leaves nothing to guess. A v1 link was verified
when it was made and shows no code. A `verified` frame (§29.4) is a courtesy: each side trusts only its own check.
The mark belongs to the link, and with it to one `TH`: a new pairing with the same person is a new link, unverified.

### 29.4 Message requests: link frames

After a v2 pairing the joiner (the adder) is `requested`. The inviter of a `link` or `qr` invite, which its owner
shared, adds the contact at once at the invite's level and sends `accepted` right after the pairing (§29.5, D-206);
only the address invite (`@name`) leaves a `request` at the inviter. Links are relay only until acceptance (levels
1–2, SPEC §4): the joiner holds its chosen level as `min(level, 2)` and takes it on acceptance; an inviter that holds
a request holds the link at level 1. The joiner cannot tell the invite's kind (the link does not carry it) nor whether
the inviter predates D-206 (and holds a `link` as a request), so it always waits for `accepted` or the inviter's first
message. The frames travel as a link request outside the history, sealed with the link's session like `call` (§26):

```cddl
link-request /= { "contact": { "blob": routing-blob } }   ; E2E, the plaintext is CBOR(contact-msg)
contact-msg = { "request": contact-request } / { "accepted": {} } / { "verified": {} }
contact-request = { "name": tstr .size (0..64), ? "username": tstr, ? "proof": bstr .size 64 }
; proof = Ed25519(ek_U) over "x/contact/v1/request" ‖ link_id ‖ TH, only with "username"
```

Feature **`contact/0`** (§21) announces them; a node without it never pairs with v2, so it never meets them. Unknown
fields, a name over 64 bytes or with control characters, a `username` outside `[a-z0-9_]{1,32}` and a `proof`
without a `username` are `malformed`.

- **The adder** sends `request` once, then at most **3** text messages (at most 4 KB each, not addressed to an agent);
  the rest wait in its store and go after `accepted`. Nothing else goes before acceptance: no files, calls,
  receipts, pictures, mailbox announcements or agent traffic (the daemon refuses them with `not_accepted`).
- **The receiver** stores the texts but shows them only to its owner's `requests` / `request_open`: not in the inbox,
  chats, notifications or agents' views, and sends no receipt of any kind; a fourth text, a non-text message, a text
  to an agent and a history `resend` are refused (`request_full` / `request`). Its owner's own messages wait for
  acceptance too. A request is never removed by time (D-206).
- **Accept** (an owner command) makes the link an ordinary contact at the chosen level (D-25: 2 by default; the
  invite's level when it was made with one), shows what waited and sends `accepted`; the adder then takes its own
  chosen level and sends what waited. **Decline** and **Block** remove the link and its messages locally and send
  nothing. Block also remembers a proven `@name`: a later request from it is removed silently.
- **`username` and `proof`**: the receiver looks the name up in the directory (`docs/DIRECTORY.md`), checks the
  record (§29.6) and the proof under the record's endpoint key, and shows `@name` only when both hold; otherwise the
  request is shown with the name alone.
- **`diag`** (D-183, experimental): an app's error report to the built-in Support contact, only on an accepted link
  (`malformed`/`not accepted` otherwise), never stored in either history. A node that is not a Support node drops it;
  the Support node hands the report to its owner without the link it came on.

```cddl
contact-msg /= { "diag": diag-report }
diag-report = {
  "id": tstr,                     ; 8…32 of [0-9a-z], random per report
  "kind": tstr,                   ; crash / app_error / call_failed / call_dropped / message_stuck / upload_failed /
                                  ; unlock_failed / push_failed / other
  "code": tstr,                   ; [A-Za-z0-9_.:-]{1,64}: an error code or type, never a message
  "at": uint,                     ; unix seconds (the app rounds to the minute)
  "build": tstr, "os": tstr, "device": tstr,   ; [A-Za-z0-9 ._,()+-]{1,64}
  "net": tstr,                    ; wifi / cellular / ethernet / none / unknown
  ? "steps": { * tstr => uint },  ; ≤ 24, keys [a-z0-9_]{1,32}, milliseconds
  ? "counters": { * tstr => uint },
  ? "frames": [ * tstr ],         ; ≤ 24 printable ASCII ≤ 160 bytes, without "/Users/", "/home/" or "@"
}
```

### 29.5 Invite kinds

| Kind | Lifetime | Uses | Versions | Outcome on the inviter | Verified |
| --- | --- | --- | --- | --- | --- |
| `link` (default) | 7 days at most | One | 2 (1 from older joiners) | Contact added at once; `accepted` goes to the joiner (D-206; before it, a message request) | No |
| `qr` | 10 minutes | One | 2 (1 from older joiners) | Contact added at once; `accepted` goes to the joiner | Yes, when the joiner scanned it |
| `code` | 10 minutes, at most 24 hours | One | 1 | As in v1 | Yes |
| address (`@name`) | Until the name is removed | Many, one session at a time | 2 only | Message request | No |

- Invites survive a restart, a lock and a phone's park (D-164): `ek_A`, `s`, the kind, the label, the level and the
  expiry are kept in the encrypted store and the endpoint comes back with the same key, so the link already sent keeps
  working.
- The address invite's long-lived key `ek_U` and secret `s_U` are published in the directory record (§29.6). It holds
  one pairing session at a time (others are refused at the QUIC layer and retry), takes at most 30 pairing attempts an
  hour and stops taking sessions while 20 requests wait for the owner. Every session uses fresh link keys.
- A joiner that cannot reach the inviter keeps a **pending contact** with backoff (30 s doubling to 15 minutes, at
  most 7 days); its owner may write to it at once, and the messages wait in its store.

### 29.6 The directory record

`dir-record` and its signature are `docs/DIRECTORY.md` §2. The client accepts a record only when it is signed
(`verify_strict`) by the endpoint key it names and carries exactly the name looked up; a key found through the
directory starts unverified. Lookups go over the mailbox's TLS stack (TLS 1.3 with `X25519MLKEM768` only, pins,
D-148); past the free lookups a light proof of work is sent once in `antenna-pow`; a 429 is "try later".

### 29.7 Security analysis (condensed from CONTACTS §3) and the formal model

- **Who can impersonate.** Only whoever gets the link before the intended person uses it, or controls the
  directory's answer for an `@name`. Without them there is no attack: `psk_mac` still authenticates the joiner and the
  invite's endpoint key (TLS raw public key) the inviter; a passive attacker learns nothing (PQ TLS 1.3, then Triple
  Ratchet).
- **Detection stays exact** (§29.3), and an attack must be live: a man in the middle holds two sessions for the life
  of the link and cannot be added to an existing link later (pinned keys, §10).
- **QR in person** gives back what v1 gave: the scanning side verified at pairing.
- **Formal model** (`formal/`, `pairing_v2*.pv`; results in `formal/run.log`): with TLS broken and the link's secret
  not leaked, agreement on `v`, `SUITE`, `KX`, `TH`, both identities and the E2E key holds both ways, and the keys and
  messages stay secret; with TLS intact and the link leaked, B's session with the real inviter stays secret; with
  both broken the model finds the man in the middle, and the post-hoc comparison of `TH` (voice code or QR) catches
  it; a negative control that compares something not bound to the session (`neg_v2_noth`) lets the attack through.
  v1 links paired by a v2 inviter keep v1's guarantees (`v2_cross`).

### 29.8 The first message to an `@name` through the server (D-190; experimental)

Adding by `@name` no longer needs the person's app in the front. Formats: `antenna_proto::request`; the computations:
`antenna_core::contacts::inbox`. The decision, the threat analysis and what is not modelled yet: D-190.

```cddl
; GET|PUT /dir/v1/card/<name> (DIRECTORY §8): signed by the record's endpoint key ek_U over "x/dir/v1/card" ‖ card
address-card = { "v": 1, "name": tstr, "identity": bstr .size 33, "reg": uint,
                 "spk_id": uint, "spk": bstr .size 33, "spk_sig": bstr .size 64,
                 "kpk_id": uint, "kpk": bstr .size 1569, "kpk_sig": bstr .size 64,   ; ML-KEM-1024, last resort
                 "inbox": mbx-server, "seed": bstr .size 32, "seq": uint, "created": uint }
signed-card = { "card": bstr, "sig": bstr .size 64 }

; the inbox: MAILBOX §4.2 with link_id = SHA-256("x/req/v1/inbox" ‖ ek_U), epoch 0, one server, ws = seed;
; a blob is the outer layer of MAILBOX §4.5 over CBOR(inbox-item), written only with iput (MAILBOX §4.6)
inbox-item = { "v": 1, "link": bstr .size 32, "msg": bstr }        ; msg: a PreKeySignalMessage
req-msg = { "hello": hello } / { "text": req-text }                ; its plaintext
hello = { "v": 1, "party": party, "mbx": mbx-cap, "name": tstr, ? "username": tstr, ? "proof": bstr .size 64,
          "commit": bstr .size 32, "features": [* tstr] }
req-text = { "id": bstr .size 16, "ts": uint, "text": tstr }       ; ≤ 4 KB, at most 50 (D-206; 3 before)

; the answer, in the adder's mailbox of the link (its routing blob's ct, MAILBOX §4.5): the link session's first
; message from the person
reply = { "v": 1, "party": party, "nonce": bstr .size 32, "features": [* tstr] }

envelope-core.body = { "reveal": { "n": bstr .size 32 } }           ; control, the adder's link-root, once
```

| Symbol | Definition |
| --- | --- |
| `commit` | `SHA-256("x/req/v1/commit" ‖ n_J)` |
| `bind` | `SHA-256("x/req/v1/bind" ‖ link_id ‖ lp(party_J))`: what the adder's `@name` proof covers (`proof_bytes(link_id, bind)`, §29.4), and the person's `TH` until the reveal |
| `TH` | `SHA-256("x/req/v1/th" ‖ lp(IK_U) ‖ link_id ‖ lp(party_J) ‖ lp(party_P) ‖ commit ‖ n_J ‖ n_U)`, `party_*` as in §7 |

1. **The person (P)** with a shown name and a mailbox makes `IK_U` and the two prekeys (libsignal's generators and
   signatures), creates the inbox on its first mailbox server (`create` with `"inbox": true`) with a push target like
   its other mailboxes, and publishes the card after each publish of the record. When a read of the inbox answers
   `gone` (the server dropped it after 60 days without a read, MAILBOX §4.7), P creates a new inbox under a fresh
   seed with the same keys (epoch 0 as always) and publishes the card again with a higher `seq` (MAILBOX §4.6, "An
   inbox's address is never released").
2. **The adder (J)** looks the name up, then its card. It checks the card's signature by the record's `ek_U` and the
   name, and uses the card only when the inbox's server is one it may write to at levels 1–2 (MAILBOX §4.10) and it has
   a mailbox of its own; otherwise it pairs live (§29.5). It picks `link_id` at random, makes its link keys, a
   libsignal identity of the link, its mailbox epoch 0 for the link, and `n_J`; starts the session from the card
   (`process_prekey_bundle` without a one-time prekey: libsignal checks both signatures under `identity`); and puts the
   `hello`, then each text written to the pending contact, with `iput` and `notify`. Its libsignal address is
   `hex(link_id).b`, the person's `.a`. An `iput` refused `unknown` or `gone` makes J look the name and its card up
   again (at most once per pause, 30 s doubling to 15 minutes); a card of the same `ek_U` and `identity` with another
   inbox gets every item of the request, sealed again under its outer layer.
3. **P** reads the inbox. A blob that does not open, an item whose `link` is new and whose message does not open with
   the prekeys, a `hello` that does not parse or whose sender identity is not `party.identity_key`, a party of the
   wrong sizes or reflecting P's own keys: dropped (acknowledged). Past 20 waiting requests without a proven `@name`:
   taken only when the `@name` proves over `bind` (while fewer than 20 proven ones wait), else held back on P,
   never dropped (CONTACTS §4.1 as amended 2026-12-05). Otherwise P makes
   the link with fresh link-root keys and endpoint and libsignal identity `IK_U`, role A, as a request at level 1
   (§29.4), applies J's `mbx` and `features`, stores `commit`, its `n_U` and both parties, and treats the request as
   §29.4's request frame (name; `@name` shown only when its proof verifies over `bind`). A later item of that `link`
   is a text: decrypted with the link's session, kept once by `id`, at most 50, shown only under "Message requests"
   until the link is made on both sides (step 5). An item P already took (the libsignal duplicate) is the adder
   putting its request again: if P's owner has accepted, P puts `reply` again (step 4), a new message of the same
   session (D-206).
4. **Accept** (§29.4) puts `reply`, encrypted with the link's session, into J's mailbox of the link before anything
   the link queues; then the link is an ordinary contact as in §29.4.
5. **J** reads its mailbox of the link: the `reply` opens with the session; its `party.identity_key` must be the
   card's `identity`; J makes the link (role B, active at its chosen level, unverified), computes `TH`, appends
   `reveal{n_J}` and sends what still waits, starting with every text the request carried, again, as ordinary
   messages of the link (D-206). P drops its carried copy of a text when the same text arrives as a message of the
   link. While no `reply` has come, J puts its `hello` item again under a fresh outer layer (the server refuses the
   same `put` bytes twice in a proof's window), 30 s doubling to 15 minutes, at most 6 times a session.
6. **P** applies `reveal` once: if `SHA-256("x/req/v1/commit" ‖ n)` equals `commit`, `TH` becomes final and the code
   (§29.3) can be shown; otherwise the code is never shown for this link.

Old nodes: a node without this never publishes a card; an adder without it pairs live; a person whose card is found
is a node with this. A server without inboxes answers `create` with `inbox` as `bad_request`; a directory without cards
answers `card/` with a plain 404: no card is published or used, and everything works live as before.

### 29.9 Short QR codes (D-192; experimental)

A `qr` invite (§29.5) can be shown as a short code, `https://antenna.contact/#<T>.<F>`, in place of the whole link of
§3. The code carries a one-time token and the fingerprint of a record the inviter published to the directory
(`docs/DIRECTORY.md` §8); the scanner fetches the record, checks it against the fingerprint, and then holds exactly
the invite the whole link would have given. No pairing message or computation of §6–§10 changes. Formats:
`antenna_proto::short_invite`; the computations: `antenna_core::contacts::short_qr`.

| Symbol | Definition |
| --- | --- |
| `t` | `rand(16)`, fresh for every invite: the token |
| `s` | `HKDF(salt = "x/qr/v1/secret-salt", ikm = t, info = "x/qr/v1/invite-secret", L = 32)`: the invite's secret (§3), used by pairing unchanged |
| `record` | canonical CBOR of `qr-record` below |
| `sig` | `Ed25519(ek_A)` over `"x/qr/v1/record" ‖ record` |
| `F` | `SHA-256("x/qr/v1/id" ‖ record)[0..16]`: the record's ID and the code's fingerprint |
| `T`, `F` in the code | base32 (RFC 4648, no padding) of `t` and `F`, 26 characters each, either case |

```cddl
qr-record = {                    ; canonical CBOR (DIRECTORY §2), ≤ 640 bytes
  "v": 1,
  "endpoint": bstr .size 32,     ; E_A, the invite's ephemeral endpoint key
  "relay": tstr,                 ; its relay URL (http(s), ≤ 512 bytes, no userinfo or fragment)
  "expires": uint,               ; unix seconds when the invite burns
}
signed-qr = { "record": bstr, "sig": bstr .size 64 }
```

**The code.** A node issues it in upper case, `HTTPS://ANTENNA.CONTACT/#<T>.<F>` (78 characters), and it is drawn as
three QR segments: alphanumeric `HTTPS://ANTENNA.CONTACT/`, byte `#`, alphanumeric `<T>.<F>`. That is 470 data bits:
version 6 at error correction level H, 41 modules a side (one byte segment would need version 8; the whole link
needs version 14 at H). The scheme and host are case-insensitive and `T`, `F` are base32, so the code is the same
link in any case. The fragment, as in §3, never reaches the site's server. Parsers accept the short body after every
prefix of §3 (`antenna_proto::invite::AnyInvite`); the secret scanner (SPEC §9) finds `<26 base32>.<26 base32>` as it
finds a whole invite.

**A (inviter).** Step A1 with a token: `t` and `s` as above, the endpoint as in §4. Once the endpoint is online and its
relay known, A signs the record (expiry = the invite's) and puts it to the directory, `PUT /dir/v1/qr/<F>`. When the
directory does not take it the invite stays a whole link and is shown as one. `t` is kept in memory only; an invite
restored after a restart (§29.5) keeps its `s` and the record published before.

**B (scanner)**, before step B1:
1. Parse the code: `t`, `F`.
2. `GET /dir/v1/qr/<F>` over the mailbox's TLS stack. No answer (or a server without the directory) → refuse
   (`qr_unreachable`); `unknown` → refuse (`qr_expired`).
3. Decode `signed-qr` strictly; `ct_eq(SHA-256("x/qr/v1/id" ‖ signed.record)[0..16], F)`, otherwise refuse
   (`qr_mismatch`). Decode `record` strictly (version, relay); `verify_strict` of `sig` by `record.endpoint` over
   `"x/qr/v1/record" ‖ record`, otherwise refuse (`qr_mismatch`). `record.expires + 600 < now` → refuse (`qr_expired`).
4. The invite is `(E_A = record.endpoint, s = HKDF(t), relay = record.relay)`: steps B1–B10 (and the v2 steps of
   §29.2) run on it unchanged; `scanned` marks the link verified exactly as for the whole link.

Nothing is contacted before step 3 holds, so a refusal costs the inviter nothing: no failed attempt, no used invite.
There is no fall back to pairing without the check: without the record there is no key to pair with.

**Security** (D-192 has the whole analysis). The fingerprint fixes `E_A`, the relay and the expiry: a directory that
answers another record needs a second preimage of a 128-bit truncation of SHA-256 (combination C18). The record holds
no secret; `t` and so `s` come only from the code, as `s` came only from the whole link, so whoever sees the code
can do what whoever saw the whole link could. The directory learns that one address published a record and another
fetched it (it keeps neither). The formal model is not re-run: the pairing it models is unchanged, and the resolved
`(E_A, s)` is what the model assumes the link delivers (`s` a PRF output of a fresh `t`).

## 30. Closeness and the wake signal (D-174; experimental)

Each side keeps a **closeness level** for every contact: `blocked`, `limited`, `normal` (the default, also for every
contact made before this section), `close`, `family` (`docs/proposals/CIRCLES.md` §2–§3). It decides what the
contact may do to the person's attention. It is a dial of its own, next to the trust level (SPEC §9), which keeps
deciding what the contact's agents may do: neither moves the other. The level is local and never sent; what crosses
the link is one bit derived from it, and the signal it allows. Both are `control` messages of the history, from the
side's link-root only (an agent's key is refused, as for §25 pictures), so they are signed, ordered, resent and carried
by mailboxes (MAILBOX §4) to a phone that sleeps. Formats: `antenna_proto::closeness`.

**Feature** `closeness/0` (§21): a node sends nothing of this section to a contact that did not announce it (an
older node refuses an unknown `control` body).

```cddl
envelope-core.type = "control"
envelope-core.body = { "closeness": { "wake": bool } }   ; the author lets the contact wake it (§30.2): true only
                                                        ; while it keeps the contact at `family`
envelope-core.body = { "wake": wake-body }
wake-body = { "kind": "wake" / "sos" }                   ; a person's signal: "<name> is calling you" / "needs help"
          / { "kind": "ok", "ref": bstr .size 32 }       ; the answer "I'm OK" to the wake with this message ID
```

Unknown fields and kinds are refused (`bad_request`); `ref` goes with `ok` and only with it. An `ok` never rings; the
app shows it next to the wake it names.

### 30.1 What the receiving node does by level

The **receiving** node enforces its own level, whatever the sender's node or app shows; lowering a level takes effect
at once (the next message, call or wake meets the new level).

| Level | Messages | Calls (§26) | Wake / SOS |
| --- | --- | --- | --- |
| `blocked` | Stored (the signed history stays one), answered `ok`, then nothing: no event, no notification, no unread count, no agent wake, no file fetched; the person's history and chats never show them | The offer is answered `ok` and dropped: nothing rings, nothing is logged, no `ringing` goes back; the caller's own timer ends it as unanswered | Never rings |
| `limited` | As `normal`, marked silent: notifications without sound (iOS: passive) | The offer becomes a missed call at once (as one that arrived after its ring time, §26.3): nothing rings, no `ringing` goes back | Never rings |
| `normal` | As before | As before | Never rings: shown as an ordinary item |
| `close` | As before (never time-sensitive: D-174, amended 2026-12-09) | As before; a call that rings on a closed app may break Focus (iOS: time-sensitive) | Never rings |
| `family` | As `close` | As `close` | Rings, within §30.3 |

**Presence** (SPEC §4): this side shows a contact its presence — a connection kept open (online), `ringing` on a call
(§26.2), a streaming reply (§20, the typing indicator), `read_*` receipts (§18), a connection when the node comes back
online — when it keeps the contact at trust level 3 or above **or** at `close` or `family`, and never at `blocked` or
`limited`, whatever the trust level. Without presence, an idle connection is closed after 30 s, as at levels 1–2
before. The trust level alone still decides addresses: at levels 1–2 everything, the kept connection included, goes
over the relay.

A blocked contact also gets none of the owner's picture changes (§25), not even a removal, and keeps showing the
picture it had; unblocking sends what is due at once.

A `limited` contact's files (§19) wait for the owner's tap: the offer is recorded and checked by its manifest as any
other, and nothing of the file is fetched until the owner asks for it (CONTROL §42, `file_fetch`); then the normal
download and check follow. The level counts when the offer arrives: raising it later releases no file that already
waits. The sender sees its offer delivered and the file unanswered, as for a person who has not opened it.

The sender is told nothing: a blocked contact's messages are acknowledged like any other (the sender sees what it sees
for a message that reached the node and was not read), and its calls go unanswered. Nothing from §30 changes the
history format or verification (§16): what a level hides is hidden locally.

Groups (§28) at `blocked`: the contact's `group_invite` is stored and never offered, and the owner's node sends it no
invitation; the group frames, key packages and welcomes it carries as a member or as the sequencer are applied as over
any link, so a blocked member does not stall a group the owner is in (as in WhatsApp, a blocked person's
messages in a shared group stay visible).

### 30.2 The `closeness` message

A side sends `{"closeness": {"wake": true}}` when its owner makes the contact `family`, and `{"wake": false}` when the
owner moves the contact from `family` to any other level. The contact's node keeps the newest one by the author's
counter `n` (as pictures, §25) and shows "you may wake them" only while it is `true`; it never changes the contact's
own levels. It is a courtesy for the sender's app (the button appears only then): a forged or stale `true` gives
nothing, because the receiver checks its own level before ringing (§30.3).

### 30.3 Wake and SOS

A `wake` or `sos` from the contact **rings** (a full-screen ring on the receiver's app, a `ring` event, CONTROL §42) only
when all of these hold on the receiving node; otherwise it is an ordinary item of the chat, notified as the level says
(§30.1):

1. the receiver keeps the sender at `family`;
2. the message came as a new `deliver` (directly or through the receiver's mailbox), not as history resent during
   verification (§16), and its `ts` is at most **5 minutes** old by the receiver's clock (a later one is shown as a
   missed wake);
3. `wake`: no wake from this contact was dismissed here in the last **10 minutes**, and fewer than **3** wakes from this
   contact rang here in the last hour;
4. `sos`: no SOS from this contact rang here in the last **2 minutes**.

The receiver's node records each wake with whether it rang and how its owner answered (`answer` starts a call, `ok`
sends `{"kind": "ok", "ref"}` back, `dismiss` starts the 10 minutes of item 3); the record survives a restart and is
read by the phone's notification extension too (D-164). A wake is a person's act: only the side's link-root authors
it, an owner command sends it (CONTROL §42), and an agent can neither send one (no command) nor author one (refused
on receipt). The sender's node applies items 3 (the hourly count) and 4 to its own sends so its app can say when the
next one may go; it cannot know about a dismissal, and the receiver's rule decides anyway.

Mailboxes: a `wake` message asks the server to wake the receiver's phone like a text (`notify`, MAILBOX §6.4); the push
itself stays content-free, and the phone's extension, having decrypted the wake, raises its own notification to a
ring (time-sensitive on iOS; CIRCLES §5). A `closeness` message does not wake.

### 30.4 What each party sees

| Who | Sees | Does not see |
| --- | --- | --- |
| The contact | The one bit "may wake" while it is `family` here; its own wakes and the `ok` answers | The level itself, a dismissal, that it is blocked or limited |
| Mailbox, push gateway, Apple | That something for the device arrived, as for a text (MAILBOX §6.4) | That it is a wake, from whom |

**Verification:** `antenna_proto::closeness` (shapes, unknown fields and kinds refused), `antenna_core::closeness`
(the ring rule and its limits, unit tests with negative controls), `crates/antenna-cli/tests/closeness.rs` (two real
daemons: blocked drops, limited is silent and its files wait for the owner's tap, a wake from a non-family contact
or past the limits rings nothing, a forged `closeness` claim changes nothing, agents cannot send a wake or fetch a
waiting file).

## 31. The side's own name and read receipts (D-185)

Two things every messenger shows and this one did not: who a contact is when nobody named them, and whether a message
was read. Both are signed messages of the history from the side's link-root (§12), so they are ordered, resent after a
rollback (§17) and carried by mailboxes to a phone that sleeps; both are display only and never decide anything.

### 31.1 The name

**Feature** `name/0` (§21): a node sends nothing of this subsection to a contact that did not announce it (an older
node refuses an unknown `control` body, so it keeps showing its own label for the contact).

```cddl
envelope-core.type = "control"
envelope-core.body = { "name": profile-name }
profile-name = {
  ? "name": tstr,       ; what the side's owner calls themselves: 1…64 bytes, no control characters, no bidirectional
                        ; overrides or isolates (U+202A…U+202E, U+2066…U+2069), no space at either end
  ? "username": tstr,   ; the @name the side shows, as typed, without "@": [A-Za-z0-9_], valid by the directory's
                        ; rules once lower-cased (CONTACTS §7.1)
}                       ; neither: the side has no name any more
```

- **Author.** Only the side's link-root: a name with `author` = an agent key is rejected (`bad_request` on `deliver`,
  not taken on `resend`), as for pictures (§25). Unknown fields are refused.
- **Which message counts.** The receiver keeps the one with the highest `n`.
- **When a side sends.** The history is the record, as for pictures: the side's latest name message in its own copy
  is compared with what its owner has now (the name the owner gave and the @name it shows), and a new one goes when
  they differ: when the owner changes either, when the contact's features are learned on a connection, and when a
  request is accepted. Right after pairing or acceptance a side asks for the contact's features at once (both are
  online then), so the names cross while the two people still stand together. So a
  contact made before this section gets the name on the next connection after both sides update, with no new
  pairing. Nothing goes to a blocked contact (§30.1); unblocking sends what is due. A side never sends a first message
  that says "no name".
- **It is the contact's own word.** The receiving window shows it only where its owner has not named the contact
  (the owner's own label first), and never uses it as a label, an address or a reason for anything; the `@name` in
  it is not checked against the directory (a request's checked `@name`, §29.4, stays the checked one). A name can
  claim anything a label can: the owner's label is what the owner trusts.

### 31.2 Read receipts

**Feature** `read/0` (§21). When the owner opens the chat and the contact's text or file messages are shown in it
(on any window or phone of the node), the side writes the §18 receipt

```text
{ "actor": "owner", "action": "read_messages", "decision": "allowed", "refs": [the message IDs read] }
```

up to 64 references each, oldest first. No agent is named `owner` (§21), and every node since §18 accepts this receipt;
the feature says only that the contact's node shows it as a status rather than as a line of the chat, so a node
without `read/0` gets none.

- **Who gets them.** Only a contact kept at `normal`, `close` or `family` (§30.1): never `limited` or `blocked`,
  whatever the trust level; and only while the owner's "Read receipts" switch is on (D-200). Off, nothing is told
  (also later, for what was read meanwhile), and the receipts that arrive mark nothing: they stay in the history. The trust level does not enter: closeness is the dial for what a person shows another
  person, the trust level is the agents' (D-174).
- **What counts as read.** Only a message the opened chat shows: the window says so with one explicit call
  (`mark_read` with `seen`, CONTROL §44). A peek, the chat list, a notification, the phone's notification extension,
  a widget or the CLI's `inbox` may mark a message read on this node, and the contact hears nothing until the opened
  chat shows it. What was read before the node had this section is never told; at most 256 newly seen messages are
  told at once (the newest); what was seen while the contact's features are unknown is told once they are.
- **The receiver** marks its own messages named by `refs` as read, once, and only from the side's link-root (an agent
  does not read for the person). A reference to anything else is ignored.
- **Not lines of the chat.** Both sides keep these receipts out of the history their windows read (the signed history
  keeps them, and they verify like any message). A read receipt of this side displaced by a resend after a rollback is
  not sent again.
- Agents learn nothing of it: the receipt is not in `inbox`, `history` or `log` (§18), and the `read` status is not
  given to agent subscriptions.

Verification: `antenna_proto::profile` (the shape, unknown fields refused, the name and @name rules),
`antenna_core::profile` (newest name by `n`; only what turns read is told; only our own messages turn read),
`crates/antenna-cli/tests/names.rs` (two real daemons: names exchanged after pairing and updated on change; an
existing link that learns the name on the next features exchange; an agent's name message refused; B reads A's
message and A's history shows it read; nothing at `limited`).

## 32. Reactions (D-195)

What every messenger has: a person puts one emoji under a message, changes it or takes it back, and both sides see it
under that message. A reaction is a signed message of the history from the side's link-root (§12), like a name
(§31.1): ordered, carried by mailboxes to a phone that sleeps, resent after a rollback. Display only: it never decides
anything.

**Feature** `react/0` (§21): a node sends nothing of this section to a contact that did not announce it (an older node
refuses an unknown `control` body); the sender's `react` answers `forbidden` instead (CONTROL §47). It is one of
the later features, listed after the first names of the node's list (§21, the order rule).

```cddl
envelope-core.type = "control"
envelope-core.body = { "react": react }
react = {
  "ref": bstr .size 32,   ; the message reacted to: a text or file message of this link's history, either side's
  "emoji": tstr / null,   ; one emoji (below); null takes the side's reaction back
}
```

- **One emoji.** `emoji` is at most 64 bytes and one emoji by the emoji ZWJ sequence grammar of Unicode TS #51 §1.4.9:
  up to 8 elements joined by U+200D, each a flag (two regional indicators, alone), a keycap (`0-9#*`, optional
  U+FE0F, U+20E3, alone) or a pictographic character (the blocks of `Extended_Pictographic`) with an optional U+FE0F
  or skin tone (U+1F3FB…U+1F3FF) and an optional tag sequence ending in U+E007F; every element after a joiner starts
  with a pictographic character, so the whole is one grapheme cluster. Text, letters, controls, direction and other
  format characters are never valid. The sender's window offers 👍 ❤️ 😂 😮 😢 👎 first, and any other emoji. Unknown
  fields are refused.
- **Author.** Only the side's link-root: a reaction with `author` = an agent key is rejected (`bad_request` on
  `deliver`, not taken on `resend`), as for names (§31.1). An agent does not react for the person, and the control
  protocol gives agents no way to ask (CONTROL §47).
- **The message.** On `deliver` the receiver refuses (`bad_request`, rolled back, the ratchet untouched) a reaction
  whose `ref` is in its history but is not a text or file message, or is not in its history while it has every parent
  of the reaction (it then has the reaction's whole past, so the reactor never saw such a message here). When a
  parent is missing (out of order through a mailbox), the reaction is kept and shows once its message arrives. On
  `resend` a reaction is kept whatever its `ref` (it may come later in the same resend). The sending node checks the
  same before it sends: only a text or file message its owner's window shows.
- **Which counts.** One reaction per side per message: the receiver keeps the side's newest by `n`; `null` empties it.
  Two people who chose the same emoji are two reactions; the window shows one pill with a count.
- **Nothing from a blocked contact** (§30.1): its reactions are stored with its messages and never applied. A
  `limited` contact's are applied (they never notify anyway).
- **Not lines of the chat; quiet.** Both sides keep reaction messages out of the history the windows read (as every
  `control` message); the receiving node reports the message's reactions in `history` and with a `reactions` event
  (CONTROL §47). A reaction never counts as unread, never notifies, and never reaches agents (`inbox`, `history`,
  `log`, agent events). The phone's notification extension leaves it for the app, which shows it on the bubble.
- **A displaced reaction** of this side (a resend after a rollback took its counter) is queued again, as any message
  (§17); the owner's latest choice is what the side's later messages carry.
- **Groups** (§28) do not carry reactions yet: a group message's ID is the group envelope's, the reaction would be a
  new group application body and needs its own feature in the group frames.

Verification: `antenna_proto::reaction` (the shape, `null`, unknown fields and short IDs refused, the one-emoji rule),
`antenna_core::reactions` (only a text or file of this link, the "whole past" rule, newest by `n`, one per side),
`antenna_core::agentid` (`only_the_link_root_reacts`), `crates/antenna-cli/tests/reactions.rs` (two real daemons: a
reaction crosses, is replaced, is answered with the same emoji and taken back; a reaction to an unknown message is
refused by the receiver; a node without `react/0` gets nothing; no line in either chat).

## 33. Note to Self between the owner's own devices (D-196; experimental)

A chat with oneself, as Signal's Note to Self and Telegram's Saved Messages. Each device keeps its notes in its own
encrypted database; nothing new is built for the transport: a note rides the links the owner already has with their
own devices (contacts held at level 5, D-99), as a signed history message inside the link's ratchet, through the
contact's mailbox like any message (D-181, D-189).

**Feature** `note/0` (§21): a node sends nothing of this section to a contact that did not announce it (an older node
refuses an unknown `control` body); the note stays on the devices that have it.

```cddl
envelope-core.type = "control"
envelope-core.body = { "note": note }
note = {
  "id": bstr .size 16,   ; random, the same on every device that has the note
  "ts": uint,            ; when it was written, the writing device's clock, Unix ms
  ? "text": tstr,        ; 1…65,536 bytes
  ? "file": bstr .size 16, ; the `file_id` of the manifest of this side's next file offer in the link (§19)
}                          ; exactly one of "text" and "file"
```

- **Who sends, to whom.** A side's owner writes a note; the side sends it to every contact it holds at level 5 whose
  node announced `note/0` and to which sending is open (not a request, not blocked, no rollback or divergence). Only the
  side's link-root authors it: a note with `author` = an agent key is rejected (`bad_request` on `deliver`, not taken
  on `resend`). Nothing is relayed: a device gets the notes of the devices it is linked with at level 5.
- **Who keeps it.** The receiver keeps a note only from a contact it holds at level 5 itself (read when the message
  arrives); from anyone else it stays a service message of the link that nothing shows. A note already kept (the same
  `id`) is not kept twice. A resent note (§17) is kept as a live one is.
- **A note's file.** The note names the file offer that comes right after it in the same link by the manifest's
  `file_id`; the offer is an ordinary `file` message (§19), encrypted for that link and carried through the contact's
  mailbox (D-187). Both sides keep that offer, and every receipt that names only such offers, out of the link's chat
  (stored, hidden and read, never an item of the history the windows read, never a notification). The receiver checks
  the file as any file of the link; at level 5 a file the check passes is saved into the note's own folder in the
  node's data folder (never the link's folder) and no agent is told; a file the rules hold waits for the owner in Files
  as any other.
- **History verification does not change.** Notes and their offers are ordinary messages of the link: they are counted,
  chained, summarised and resent like every other.
- **The phone's extension** (D-164) commits a note itself, so the offer that follows is known as a note's and shows no
  notification.

### 33.1 A note's edit, quote and deletion (D-216)

What the owner does to a note afterwards reaches every own device the same way the note did: as a `control` message of
the link from the side's link-root, through the contact's mailbox like any message.

**Feature** `note-change/0` (§21, a later feature): sent only to an own device (level 5, `note/0`) that announced it. A
node with only `note/0` refuses the unknown body, so it gets none: it shows the note as written, and keeps it until its
owner deletes it there. Nothing of the `note` body changes.

```cddl
envelope-core.type = "control"
envelope-core.body = { "note_change": note-change }
note-change = {
  "id": bstr .size 16,     ; the note changed
  "ts": uint,              ; when, the changing device's clock, Unix ms
  ? "text": tstr,          ; its new words, 1…65,536 bytes (a text note only)
  ? "reply": { "id": bstr .size 16, "snippet": tstr },   ; the note it answers; snippet ≤ 200 bytes, no controls but \n
  ? "deleted": true,       ; deleted on every own device; never with "text" or "reply"
}                          ; at least one of the three; `false` is never written; a note never answers itself
```

- **Who keeps it.** As a note (§33): only from a contact this node holds at level 5, only authored by the side's
  link-root (an agent's is refused on `deliver`, not taken on `resend`).
- **Any order.** A change is kept by the note's ID whether or not the note is here yet (another device may edit a note
  this one has not got): the newest edit by `ts` wins on every device (equal `ts`: the larger text, so all pick the
  same), the first quote stays, and a deleted note's ID is remembered, so a copy that arrives later over another link is
  not kept. An edit after a deletion changes nothing.
- **Who sends it.** Any own device may change any of the owner's notes, with no time limit (nobody else reads them).
  `note_add` with a quote sends the note, then its `note_change` with `reply`, in the same link. A deletion removes the
  note's file folder too.
- **Not lines of a chat; quiet.** Like the note, the change is a service message: hidden from the link's chat, never
  unread, never a notification. The phone's extension (D-164) does not apply it: it leaves it in the spool for the app
  (`Received::deferred`), which applies it on the next open.

Compatibility: an older node announces no `note-change/0` and never sees the body; an older device's own edits and
quotes (kept only in its window before D-216) move to its node once that is updated (CONTROL §46).

Verification: `antenna_proto` `note::tests` (the wire shape, byte strings, unknown fields refused, exactly one of text
and file; a change's shape and bounds), `antenna_core` `notes::tests` (search, level 5 only, the file's claim; a change
from another device whatever the order, the newest edit, the first quote, a deletion remembered), and with real daemons
`crates/antenna-cli/tests/notes.rs` (kept and listed after a restart; a file note is the daemon's own copy with no check
and no accept; a text and a photo note reach the other own device, the photo saved into the note's folder; neither
link's chat shows a note, its offer or a receipt about it; a contact at level 4 neither gets nor gives notes, even when
it holds this side at 5; a node without `note/0` gets none; negative control: the receiver's level check loosened to 4
fails the last test; an edit, a quote and a deletion reach the other own device, a file note's copy goes with it, and
a device without `note-change/0` keeps the note as written).

## 34. Reply, forward, edit and delete (D-215)

What every messenger has: answer a message with a quote, forward it, fix a typo, take it back. Each is a mark on a
new message or a signed message of the history (§12), carried, queued and resent like any other; nothing new is
cryptographic.

**Feature** `msg-actions/0` (§21, one of the later features): a node writes nothing of this section to a contact that
did not announce it. An older node refuses unknown fields and bodies, so it gets a reply or a forward as a plain
message, and no edit or deletion at all (the sender's `message_edit` and `message_delete` answer `forbidden`, CONTROL
§49).

```cddl
; on a text (reply) or a text or file (fwd), only to a node with msg-actions/0
envelope-core //= (
  ? "reply": { "id": bstr .size 32, "snippet": tstr },  ; the message answered; snippet ≤ 200 bytes, no controls but \n
  ? "fwd": true,                                        ; forwarded; never who wrote the original
)
envelope-core.type = "control"    envelope-core.body = { "edit": { "ref": bstr .size 32, "text": tstr } }
envelope-core.type = "tombstone"  envelope-core.body = { "delete": { "ref": bstr .size 32 } }
```

- **Reply.** `id` names a text or file message of the same link; `snippet` is the start of it as the author saw it
  (the file's name for a file), for a receiver that does not have it. The receiver shows its own copy when it has one
  (the newest text after an edit) and nothing of a deleted one. `false` is never written for `fwd`, and `reply` only
  on a text: anything else is refused (`bad_request`).
- **Edit.** `text` is 1…65 536 bytes. It counts only when its signer is the key that signed the original (an agent's
  key for its own messages, the side's link-root for the person's), the original is a `text`, and the edit's `ts` is
  at most 24 hours after the original's (both the author's clock). The newest by `n` is shown, marked edited.
- **Delete for everyone.** It counts only from the original's signer or its side's link-root (which may take back its
  agents' messages), on a `text` or `file`, within 24 hours. The receiver erases the message from every view: no text,
  no file, no quote, no reactions; the chat shows that it was deleted (SPEC §8). The signed bytes stay in the database
  for the chain checks (§16, §17).
- **Arrival.** On `deliver` the receiver refuses (`bad_request`, rolled back, the ratchet untouched) an edit or a
  deletion of a message it has that is not the signer's to change, or that is too late; and one of a message it does
  not have while it has every parent (the author never saw such a message). With a parent missing the action is kept
  and judged when its message arrives. On `resend` it is kept either way. The receiver judges again whenever it shows
  the message, so a kept action that turns out to be someone else's is never applied. Nothing from a blocked contact
  (§30.1) is applied.
- **Not lines of the chat; quiet.** Edits and deletions are not in the history the windows read, never count as
  unread and never notify; the receiving node reports the change with a `message_changed` event (CONTROL §49).
- **Delete for me** sends nothing: the node keeps the message out of its own views.
- **Forward** is a new message of the target chat with the content and `fwd: true`: a text as a text, a file as a new
  offer of the same bytes (§19), checked and encrypted anew for that chat. A received file need not be saved first: the
  node takes its own encrypted copy, only once its check passed it clean for that contact (or the owner kept it); a
  photo, video or voice message keeps the description the contact gave it (§27), the poster as this node's check rebuilt
  it (D-216). Nothing on the wire changes for it.
- **Groups** (§28): `group-envelope-core` gains the same `reply` and `fwd` fields, written only when every member link
  the author's node has lists `msg-actions/0` (one MLS ciphertext goes to all, and an older member would refuse the
  whole message); `edit` and `delete` are group message types with the bodies above, sent only over links that list
  the feature, and counted only from the member who wrote the original, under the same limits.

```cddl
group-envelope-core //= ( ? "reply": { "id": bstr .size 32, "snippet": tstr }, ? "fwd": true )
group-envelope-core.type = "edit"    group-envelope-core.body = { "edit": { "ref": bstr .size 32, "text": tstr } }
group-envelope-core.type = "delete"  group-envelope-core.body = { "delete": { "ref": bstr .size 32 } }
```

Compatibility: a node of an earlier release announces no `msg-actions/0`, so it never sees the new fields or bodies;
its contact's replies and forwards reach it as plain messages, and it cannot be edited or deleted for. Its own
messages can still be deleted for me by the newer side.

Verification: `antenna_proto::msgaction` (the shapes, absent unless set, snippets, the windows), `antenna_core::
msgactions` (only the author's key, the 24-hour windows, an action kept before its message never applied when it is
not the author's, quotes follow the original, a group member cannot delete another's message),
`crates/antenna-cli/tests/msg_actions.rs` (two and three real daemons: reply, edit, delete and forward in a chat and a
group, both sides; a forged deletion is refused; an older node gets a plain message; an agent edits only its own).

## 35. Quiet frames: "typing" through the mailbox (D-231; experimental)

D-189 turned "typing" off with everything that rode the direct link. It comes back as a **quiet frame**: an end-to-end
frame between the two nodes of a link that goes through the receiver's mailbox server without being stored (MAILBOX
§4.11): held in memory for a reader that polls now, at most 5 s, dropped otherwise; no counter, no history, no
receipt, no wake, no push.

**Feature** `typing/1` (§21, a later feature, bit 39): a node sends a typing frame only to a contact whose node lists
it, and only to a contact it shows its presence to (§30.1, D-174: level 3 and up or Close or Family, never Limited or
Blocked) that is an accepted contact (§29). Everyone else gets nothing.

```cddl
quiet-frame = {                  ; CBOR, strict; padded with pad() of §12 to exactly one bucket of 256 bytes
  "ts": uint,                    ; the sender's clock, Unix ms; strictly increasing per link at the receiver
  "body": quiet-body,
}
quiet-body = { "typing": { "on": bool } }      ; later kinds (a live text, live/1) add variants here
```

```
k     = HKDF-SHA256(salt = rand(32), ikm = kbox, info = "x/mbx/v1/quiet-key")     ; kbox of MAILBOX §4.2
aad   = "x/mbx/v1/quiet" ‖ link_id ‖ u32be(e)
frame = u8(1) ‖ salt ‖ ChaCha20-Poly1305-Seal(k, nonce = 0¹², aad, pad(CBOR(quiet-frame)))    ; always 305 bytes
```

The construction is MAILBOX §4.5's outer layer under its own labels, so a quiet frame and a mailbox blob never open as
each other. It does not go through the link's ratchet: a frame the server drops would leave a skipped message key in
the receiver's session. Only the two nodes know `kbox` (its seed travels inside the ratchet); a leaked epoch seed
reveals that epoch's typing bits, as it already reveals the outer layer of its blobs.

**Sender.** At most one frame per 5 s per contact; a change asked for inside that window goes when it ends (the newest
wish only); a text or file sent to the contact counts as "off" (its arrival turns typing off there). The frame goes
into the contact's current mailbox, on the first server of its announcement this node may write to (MAILBOX §4.10)
whose `info.roles` names `quiet`; none: it is not sent.

**Receiver.** It reads quiet frames with its long polls (MAILBOX §4.11), opens one with the mailbox's `kbox`, and
drops it when it does not open or parse, when its `ts` is not newer than the last one of the link or is more than 2
minutes from its own clock (a replay), when it keeps the contact Blocked, or when the contact is not accepted yet.
Typing shows until a frame says off, a text or file of the contact arrives, or 15 s pass without a new frame. A phone
whose app does not poll (locked, in the background) sees none: nothing is kept for it.

Compatibility: a node without `typing/1` is never sent a frame; a server without the `quiet` role is never asked for
one, and its clients see no typing. Verification: `antenna_proto::quiet::tests`, `antenna_core::typing::tests`,
`mailbox::caps::tests`, `crates/antenna-server/tests/quiet.rs`, `crates/antenna-cli/tests/typing.rs`.

## 36. Live streams in quiet frames (`live/1`, D-232; experimental)

§20's streaming reply, moved into the "everything through the server" world of D-189: a reply shown while it is
written, carried by quiet frames (§35, MAILBOX §4.11) that the server never stores, and closed by an ordinary final
message. Nothing of a stream is in the history, signed into the chain or kept by either node or the server.

**Feature** `live/1` (§21, a later feature, bit 41). A node streams only to an accepted contact it shows its presence
to (§30.1, D-174) whose node lists it; to a node with `typing/1` only it sends "typing…" (§35) while it writes;
everyone else gets the final message alone.

```cddl
quiet-body /= { "live": { "id": bstr .size 16,     ; the stream's ID, random; also names its final message
                          "seq": uint,              ; the frame's number, from 0, strictly increasing (u32)
                          "ct": bstr } }            ; the sealed live-piece
quiet-body /= { "live_resync": { "id": bstr .size 16, "have": uint } }   ; receiver → sender: resend from byte `have`
live-piece = { "open": {} }
           / { "delta": { "off": uint, "text": tstr } }      ; text at byte `off` of the stream; "" when nothing new
           / { "snapshot": { "off": uint, "text": tstr } }   ; text sent again after a resync
           / { "abort": { "reason": "blocked" / "cancelled" } }
```

```
key  = HKDF-SHA256(salt = id, ikm = kbox, info = "x/live/1/key")            ; kbox of the frame's mailbox epoch
ct   = ChaCha20-Poly1305(key, nonce = 0⁴ ‖ u64be(seq), aad = "x/live/1/piece" ‖ link_id ‖ u32be(e) ‖ id,
                         CBOR(live-piece))
salt of the final message = HKDF-SHA256(salt = id, ikm = id, info = "x/live/1/final-salt" ‖ link_id)
```

The quiet frame around it is §35's (one 256-byte bucket, 305 bytes on the wire); a piece's text is at most 128 bytes of
UTF-8, cut at a character boundary. The key is per stream and epoch, the frame number is the nonce (never reused under
one key), and the ID binds every frame to its stream. The ID travels only inside the frames, so the final message's
salt stays unpredictable to anyone but the two nodes (§12).

**Sender.** One frame every 250 ms while the stream runs, an empty `delta` when there is nothing new: the size and the
rhythm say nothing about the writing (4 frames a second; the server takes 8 a second per mailbox and refuses the
rest). Every piece of text passes the secret scanner with what came before (§20's windowed check: the released context
and the held tail, at least 48 bytes and any unfinished word, D-40); only what the scanner released is framed, and a
secret ends the stream with `abort {blocked}`. At most one stream per link (a newer one aborts the older with
`cancelled`), 10 minutes long, 2 minutes without a new piece. On `live_resync` it sends the text again from `have` as
`snapshot` pieces, then goes on. The final message is an ordinary `text` (§12) whose salt is the stream's; it passes
the policy and the secret scanner once, as any message; one that needs the owner's approval aborts the stream
`blocked`.

**Receiver.** It opens a frame with the key of the mailbox it came through, drops a frame whose number is not newer
than the last of its stream, whose `ts` is more than 2 minutes off, of a contact it keeps Blocked or that is not
accepted (§35's rules), and any frame of a stream that ended. It takes text whose `off` meets its own length (an
overlap is trimmed); a frame beyond it means frames were lost: it asks the sender, at most every 2 s, with
`live_resync {have}` through the sender's mailbox. It keeps the text in memory only and forgets it on the final message
(a text of the contact whose salt is the stream's), on `abort`, or 10 minutes after the stream began; after 30 s
without a frame its cursor stops. At most two streams of a contact at once. Each device of the receiver polls its own
mailbox and draws on its own; the final message is the one text they all keep.

Compatibility: a node without `live/1` is never sent a frame (it gets §35's typing, or nothing); a server without the
`quiet` role carries none. Verification: `antenna_core::live::tests`, `antenna_proto::quiet::tests`,
`crates/antenna-cli/tests/live.rs`.

## Appendix A. Test vectors for §7

Inputs (pairing v1): `s = 0x11×32`, `X = 0x22×32`, `E_A = 0x33×32`, `E_B = 0x44×32`, `N_A = 0x55×32`, `N_B = 0x66×32`, `v = 1`,
`KX` and `SUITE` from §7; `P_A`: all fields filled with the byte `0xa1` (`identity_key` 33 B, `root_ed25519` 32 B, `root_mldsa65` 1952 B,
`endpoint` 32 B), `P_B` with the byte `0xb2`; `addrs` for both: `relay = null`, `direct = []` (that is, `addrs(P_B.addrs) = 00 00000000`).

| Value | Hex |
| --- | --- |
| `psk_mac` | `40e04b7f0482cebb95be72ab94c69122560e26ab40d0e8591d7e187f333874a2` |
| `C_B` | `096fa366a8867f0286d2994cf692929d734a281ed0cc7f4973cd3c7484332e57` |
| `TH` | `9cb46025c108ff6a309fe45c0331057da45d8ae289631958968712fbab7624da` |
| `K_A` | `b31f4aa5fde46f5e5af271ca0bb472053120a97bb1526748b2e78ed623fda127` |
| `K_B` | `02a0bcf3dfa72f9a88a39921c270b7d04f21e1e0835ee5164712aa107ae054d3` |
| `link_id` | `bf1b744029928db4e74ae94fe2a0ce658d66407b3b149bd4c70fc7d43ddc6e7b` |
| `kc_B` | `a6006f723a32891eaa84db8d1e2a0552de59de8b58de2674cf9a6ab2dc725045` |
| `SAS` | `169264` |
| `SAS`, emoji (§7) | 🐱🐘🐓🦁🐘🦄 (U+1F431 U+1F418 U+1F413 U+1F981 U+1F418 U+1F984) |

The vectors were obtained in two independent ways and matched: by the Rust implementation (`antenna-core`, test `pairing::tests::regression_vectors`)
and by a script using only the Python standard library, written from the text of §7 (`docs/protocol_vectors.py`).

### A.2 Pairing v2 (§29)

The inputs of appendix A with `v = 2`:

| Value | Hex |
| --- | --- |
| `psk_mac` | `a93a7a3988fc08542e2a62c64646a7bd321d543d696cfa84bd995b97d38a964e` |
| `TH` | `17c82a53ab645a97bfd5979354339677a7127557a3e7a71fb26abe101590c257` |
| `K_A` | `7a917392b4d76f6bfcb21210a56650abe6fb3cf947a1e62a05b30a3bcbf0dc10` |
| `K_B` | `a2d4e72dbd90c522ad044bd461a004a51580b4a7159b0c7bdc72b2b428bef8ed` |
| `link_id` | `6d015d438f26a4fb53a82de997ce1416e0dba893ac9a9240a9c3713b5fe121fa` |
| `mac_B'` (`proceed`) | `b11a9d874df026eb10eed6bf73da25306f0577efd7780b3fab9ed4cae3540dc6` |
| `VQ` | `58605e04596d260bc02c7018469b3b1f9b4c36f175218ff3d69b3d608a3572c0` |
| `SAS` | `731777` |

Matched by `pairing::tests::regression_vectors_v2` and `docs/protocol_vectors.py`.

### A.3 Short QR codes (§29.9)

| Value | Hex |
| --- | --- |
| `t` | `000102030405060708090a0b0c0d0e0f` |
| `s = HKDF(t)` | `5f632bf8520c0ebf722621bf2356566512b08a149cbb11afc38b597e12380a02` |
| `record` for `{v: 1, endpoint: 0x11×32, relay: "https://relay.example.com./", expires: 1800000600}` | `a461760168656e64706f696e745820` `11`×32 `6572656c6179781b68747470733a2f2f72656c61792e6578616d706c652e636f6d2e2f67657870697265731a6b49d458` |
| `F` of that record | `4f614430649307742d0e35a4f5fd80a8` |

Matched by `antenna_proto::short_invite::tests::record_vector_and_strict_decoding`,
`antenna_core::contacts::short_qr::tests::vectors` and a computation with the Python standard library (`hmac`,
`hashlib`) from the text of §29.9.

## Appendix B. Test vectors for link format v1 (§12, §16)

Inputs: `core` = ASCII `"core-bytes-of-the-envelope"`; the author's link-root Ed25519 seed `0x77×32`; `link_id = 0x33×32`;
`recipient_root = 0x44×32`; `n = 2`; the chain: ID `0x11×32`, then `0x22×32`; the fingerprint: `link_id = 0x33×32`, heads
`0x55×32` and `0x44×32` (sorted).

| Value | Hex |
| --- | --- |
| `id = BLAKE3-DK("x 2026-10-02 message-id v0", core)` | `7b68fc614f894f083963a6af39c0c8459e5c02b13f0abc0269322314e4637d28` |
| the author's link-root (public) | `c853ad0f0cd2b619aea92ceec4fd56a24d6499d584ce79257e45cfd8139b60a7` |
| SHA-256 of the signed bytes (§12) | `9e57db6810f59356a55fb9280de1ca49cfea518a81b00a21a161da488f953bf9` |
| `sig` | `7770c44ef6acffd3dc5dd97e7f981f2060586e3897a9b19f87ac4418d397cab805bc844c8daf05d6bd23e1a8918789f2d77d4b194874a42274be6fd79ff2590c` |
| `chain(1)` | `714b85e3169bcc51d0f7979feda9bbf246c362b16312d056815d5f4f6a6fc455` |
| `chain(2)` | `b30e9e7717a0c85b1b150d691bfce0a8e8a33dceb34978b8358c4017adf36779` |
| fingerprint | `809` → 🐼🐶🐓 |

Obtained in two ways and matched: Rust (`antenna-core`, test `history::tests::history_vectors_appendix_b`) and
`docs/protocol_vectors.py` (Python, the `blake3` and `cryptography` packages).

## Appendix C. Test vectors for group envelopes (§28.4)

Inputs: `group-envelope-core` with `salt = 0x01×32`, `group = 0x33×32`, `author = 0x44×32`, no parents, `lamport = 1`,
`ts = 1763251200000`, `n = 2`, `type = "text"`, `body = {"text": "hello family"}`, encoded in this field order (188
bytes); an Ed25519 key from the seed `0x77×32` stands in for the leaf key.

| Value | Hex |
| --- | --- |
| `core` | `a96473616c74582001010101010101010101010101010101010101010101010101010101010101016567726f75705820333333333333333333333333333333333333333333333333333333333333333366617574686f725820444444444444444444444444444444444444444444444444444444444444444467706172656e747380676c616d706f7274016274731b0000019a89f62000616e026474797065647465787464626f6479a164746578746c68656c6c6f2066616d696c79` |
| SHA-256 of `core` | `0266a069bd23b4ea147deb71d60745eaa33b5b96df12709224bdd1aceb6cc51a` |
| `id = BLAKE3-DK("x 2026-11-16 group-message-id v0", core)` | `b3071afcbfe1a468fa5e05b086c549468ea07dcc4ddd22c689a1d00d40c73224` |
| SHA-256 of the signed bytes | `faf37be78ab473387a0979a755e5699b62ccdab07ada9ad91ebd70071ae2de34` |
| `sig` | `735715684c2e36440e646deb81706f5cff38b1f9309332c320b035b89d20a3c584d49dbcc07864bfae51fab9002d4c78f787bdf070130948612f83ee9223d606` |

Obtained in Rust (`antenna-core`, test `groups::tests::group_vectors_appendix_c`); the two SHA-256 values and the
signature were matched in Python (`hashlib`, `cryptography`); the BLAKE3 `id` is from Rust only.

### C.1. The group clock (§28.4)

`receive_clock(claimed, parents)`: `parents` is either "all here, the largest of their clocks" or "one missing, the
largest clock of those here (`known`) and the largest clock of the group here (`top`)"; `CLOCK_SLACK` = 2²⁰.

| `claimed` | Parents | Clock |
| --- | --- | --- |
| 1 | none | 1 |
| 8 | all here, largest 7 | 8 |
| 2⁶² | all here, largest 7 | 8 |
| 3 | all here, largest 7 | 8 |
| 2⁶² | all here, largest 2⁶² | 2⁶² |
| 5000 | missing, `known` 0, `top` 0 | 5000 |
| 2⁶² | missing, `known` 0, `top` 100 | 1048676 |
| 2⁶² | missing, `known` 200, `top` 100 | 1048776 |
| 2 | missing, `known` 200, `top` 300 | 201 |
| 2⁶² | missing, `known` 2⁶², `top` 2⁶² | 2⁶² |

`send_clock`: no parent → 1; parent 7 → 8; parent 2⁶² → 2⁶². Checked in Rust (`antenna-proto`, tests
`group::tests::group_clock_vectors_appendix_c1` and `group::tests::an_honest_clock_is_kept`).
