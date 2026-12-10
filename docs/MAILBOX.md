<!-- SPDX-License-Identifier: Apache-2.0 -->
# Offline mailbox, content-free push and our own relay: specification

Status: **draft v1 for decision and review**, 2026-10-02. Code: the server of stage M1, as a local test
build (`crates/antenna-server`, D-143, §15), 2026-11-01; the client of stage M2 in the daemon (`antenna-core`
`mailbox`, D-144, §16), 2026-11-01, with the sleeping endpoints of §9.5 (D-145) and the history summary through the
mailbox (§17, D-146), all experimental; the `push` role of stage M3 and the device's side of it in the daemon and the
iPhone app (D-163, §18), 2026-11-16, experimental. License: Apache-2.0 (SPEC §16): this
document is enough to write the server, the client in the daemon and a formal model (ProVerif) independently of the reference implementation.

Basis: the requirement of a server at least for users to reach each other, with notifications and delivery even
when a user is offline, on a par with what Signal offers, and the decision that followed (DECISIONS "Server for mass adoption");
SPEC §4 (offline delivery v2: the mailbox stores only E2E blobs, the address changes every ratchet epoch; our own relay is v1.0),
§5, §7, §8, §13, §15, §19. Link format, envelope, padding, history verification, rekey: `docs/PROTOCOL.md` §12, §16–§19;
streams: PROTOCOL §20 (written in parallel; only referenced here). Notation: PROTOCOL §0 (`HKDF`, `HMAC`, `H` = SHA-256,
`lp`, `u8`, `u32be`, `u64be`, `rand`, `ct_eq`). New domain separation labels are in the `x/…` family (D-57).

This document does not change pairing or the link format unless explicitly marked; everything that changes PROTOCOL is collected in §9 and will go there
as a separate section once it is decided.

---

## 1. In short

**Architecture (7 points).**
1. **A mailbox is per link and direction, not per device and not per person.** Messages B→A on a link wait in a mailbox that
   the **recipient** A creates on **its own** server. Mailboxes of different links share no identifier; there are no per-device mailboxes
   and no "accounts" at all (SPEC §1, §5).
2. **An address = random capabilities, not a name.** The recipient creates a mailbox under a fresh random epoch
   `seed` and gives the contact **only the write right** (the write `seed`) **inside Triple Ratchet**, as a service
   message of the link. The server knows only hashes of capabilities. A new epoch = a new random `seed` in the ratchet: the server cannot
   link one link's mailboxes by identifiers, and a leaked capability "heals" together with the ratchet (PCS).
3. **The mailbox holds only `ct` under the mailbox's outer AEAD**: no `link_id` and no cleartext libsignal header (the ratchet
   key and counters in it are not encrypted and would link epochs). Sizes: the padding buckets of SPEC §7 + 49 bytes.
4. **"Sealed sender" without certificates:** a write to a mailbox does not name the sender (there are no accounts); only the
   write capability authorizes it; the sender's IP is hidden from someone else's server by **forwarding through one's own server** (mandatory for
   contacts at levels 1–2, like the relay rule D-26) or by Tor (v0.3).
5. **Anti-spam without accounts:** spam from strangers is structurally impossible (there are no public addresses; only someone
   to whom the recipient issued a capability inside E2E can write); creating mailboxes costs an adaptive proof-of-work + quotas (like the PoW of
   Tor onion services: almost free when idle). Anonymous credentials come later and only for a paid tier:
   there is no audited Rust implementation (§5.3).
6. **Push without content:** the mailbox wakes the device through a **push gateway** using a **handle sealed by the gateway**, unique to
   each mailbox. The mailbox server does not see the device token and cannot link mailboxes by push; the gateway sees the token but not the mailboxes or
   the links; the gateway is stateless (there is no token database). Apple/Google see only "the Antenna app was woken at t".
   Computers do not need push: an online daemon long-polls its mailboxes.
7. **The server is an accelerator, not a source of reliability.** The sender's outbox (D-21) keeps the blob until it is confirmed by history
   verification (§16) or by `parents`; loss, delay or tampering with data on the server loses no messages. Our own
   `antenna-server` is a single binary with the roles `mailbox`, `push`, `relay` (iroh-relay), `forward`; self-hosting and
   a managed "Antenna Cloud".

**What the mailbox server sees and does not see** (in detail: §8.2):

| Sees | Does not see |
| --- | --- |
| The IP and time of every access (for writes, if not forwarded), the size (bucket + 49 B), how many mailboxes are read from one IP/connection, the "wake" flag, that a mailbox has push (the device is mobile) | The content; libsignal headers; `link_id`; who writes and who reads (names, keys); the trust level; the push token; that two mailboxes belong to one link (except by correlation of IP and time) |

**Why not "like Signal" literally.** Signal is an account-based system: the server knows the recipient (the account), sealed sender
hides only the sender's name, and access is authorized by a delivery token from the profile key ("The service requires clients to
prove knowledge of the delivery token for a user in order to transmit 'sealed sender' messages to that user",
signal.org/blog/sealed-sender). We have no accounts, so we take a model closer to SimpleX (a queue per connection,
separate write and read IDs, a sender key) and strengthen it: rotation by epochs with PCS, an outer layer without cleartext
headers, a push gateway without a token database, a server that is not needed for reliability.

---

## 2. What we take from others and how we differ

| | Signal | SimpleX (SMP) | Session | **Antenna (this document)** |
| --- | --- | --- | --- | --- |
| The recipient's address on the server | An account (number/name) | A queue per connection: `RID` for the recipient and `SID` for the sender, "unique for the router" | Session ID (a key); stored by the recipient's swarm of nodes | A mailbox per link × direction × epoch × server; on the server, only the capability hashes `rid`/`wid` |
| Who can write | Whoever knows the delivery token (from the profile key) | The sender with the key `SK` after `SKEY` | Anyone who knows the Session ID | Only whoever received the write `seed` inside E2E |
| The sender from the server | Hidden (sealed sender), IP visible | Hidden; the IP is hidden by a proxy router (SMP v8 `PFWD`) | Hidden; onion requests through 3 nodes | Hidden; the IP is hidden by one's own forwarding server (§4.10) or Tor |
| Address change | No (account) | Can move to new queues ("negotiate using other SMP queue(s)") | No | Every epoch is a fresh random `seed` inside the ratchet |
| Who knows the push token | The Signal server (by account) | Notification router: the token, the number of queues and notifications per queue (`push-notifications.md`) | — (not checked) | Only the gateway, in transit; the mailbox sees a sealed handle, unique per mailbox |
| Undelivered messages when server data is lost | The only copy is on the server | The only copy is on the server | The request goes to 3 nodes of the recipient's swarm at once | Not lost: the sender's outbox + history verification (PROTOCOL §16) |
| Anti-spam | Token + account limits | Queues + a server password on `NEW` (at the operator's option) | PoW (older documentation) | The write capability + adaptive PoW and quotas on creation |

We take: separate read and write IDs and a notification flag in the write (SimpleX); forwarding through the sender's server
(SimpleX v8, Session's onion requests, in spirit); empty push and fetching by the app (Signal, SimpleX); adaptive PoW
(Tor 0.4.8). Our own: epochs with PCS, an outer mailbox layer without `link_id` and libsignal headers, sealed gateway handles,
a server that is not on the reliability path. All of it is assembled from known building blocks; we do not call it an invention.

---

## 3. Roles and components

```
 Sender S (daemon/app)                                              Recipient R (daemon/app)
   outbox ──① directly (iroh, pairwise endpoint) ───────────────────────────────▶ (as today, PROTOCOL §12)
     │                                                                       ▲
     └─② put(wcap, blob) ──[③ through one's own forward, if needed]──▶ ┌──────────────────┐  ⑤ get/ack(rcap)
                                                                 │ mailbox  (server │◀──────────────────── R
                                                                 │  chosen by R)    │
                                                                 └────────┬─────────┘
                                                                ④ wake(handle_box)  (only if the mailbox has push)
                                                                          ▼
                                                                 ┌──────────────────┐   APNs / FCM / UnifiedPush
                                                                 │ push gateway     │──────────────────────────▶ device R
                                                                 └──────────────────┘   (an empty "you have mail")
 relay (iroh-relay): NAT traversal for ①, the same binary, a different path/host name.
```

| Role | What it does | Who runs it | Keys and state |
| --- | --- | --- | --- |
| `mailbox` | Stores mailbox blobs, serves them for a read capability, wakes the gateway | Anyone: Antenna Cloud, a company, the user themselves | SQLite: capability hashes, blobs until fetched/TTL, the mailbox's push target; the PoW key |
| `push` | Accepts `wake(handle)`, wakes the device through APNs/FCM/UnifiedPush | For APNs and FCM of the official app, **only the app's publisher** (its APNs key and Firebase project are needed); for UnifiedPush, anyone | The handle sealing keys `K_G`, the verification code key `K_V`, APNs/FCM credentials. **No token database** |
| `relay` | iroh-relay 1.3 (NAT traversal, fallback, QUIC address) | Anyone | Stateless (SPEC §4) |
| `forward` | An HTTP CONNECT tunnel to someone else's mailbox server: that server sees the forwarder's IP, not the client's | The user's or the company's own server | Stateless |

A single binary `antenna-server`, roles are enabled in the config; one port 443 (TLS 1.3, `X25519MLKEM768` through rustls +
aws-lc-rs, as in D-5; D-148: both the server and the daemon's client offer only this group, so a server or a front without
it is not used), different paths (`/mbx/v1/`, `/push/v1/`, `/relay`) and, optionally, different host names. The mailbox
protocol is HTTPS + CBOR, not iroh QUIC: HTTPS passes through corporate networks without UDP, is available to the iOS notification extension
(URLSession, strict memory and time limits), can be proxied, and in v0.3 goes through Tor without an experimental transport.

---

## 4. Offline mailbox

### 4.1. Who creates mailboxes and how many

- A mailbox is created by the **recipient** of a direction (R for messages S→R) on the server that **R** chose for this link
  (the node's default config, a per-link override: `antenna invite|join --mailbox <url|cloud|none>`, later
  `antenna mailbox servers set <contact> …`, an owner command).
- For each active link, R has one mailbox on each server in the list (1–3) for the **current epoch** + the mailboxes of the previous epoch
  during the grace period. 50 links → 50–150 mailboxes, each with its own random capabilities.
- There are no "per-device" or "per-person" mailboxes: such a mailbox would link all contacts (SPEC §5 "nothing shared between links").
- A computer with the mailbox enabled creates mailboxes too: this gives asynchronous delivery between laptops that are rarely online
  at the same time. Without a server (`--mailbox none`) everything works as now (outbox, SPEC §4 v1; SPEC §18 "without a server of one's own").
- Multi-device (v1.x) and MLS groups (v2) are outside this document: a mailbox per (link, device) or per group member is
  decided in their specifications; the capability format allows it (server index, epoch).

### 4.2. Capabilities and address derivation

Recipient R, for epoch `e` (`e = 0, 1, 2…`, separate for each direction of the link) and the server with index `i` (the position in the
announcement's list, 0…2):

| Value | Definition | Who has it |
| --- | --- | --- |
| `bs` | `rand(32)`: the epoch's mailbox seed | only R |
| `ws` | `HKDF(salt = "x/mbx/v1", ikm = bs, info = "x/mbx/v1/write-seed" ‖ link_id ‖ u32be(e), 32)` | R and S (S receives it in the announcement) |
| `rcap_i` | `HKDF(salt = "x/mbx/v1", ikm = bs, info = "x/mbx/v1/read-cap" ‖ link_id ‖ u32be(e) ‖ u8(i), 32)` | only R |
| `wcap_i` | `HKDF(salt = "x/mbx/v1", ikm = ws, info = "x/mbx/v1/write-cap" ‖ link_id ‖ u32be(e) ‖ u8(i), 32)` | R and S |
| `kbox` | `HKDF(salt = "x/mbx/v1", ikm = ws, info = "x/mbx/v1/payload-key" ‖ link_id ‖ u32be(e), 32)` | R and S |
| `rid_i` | `H("x/mbx/v1/read-id" ‖ rcap_i)` | server i (read index) |
| `wid_i` | `H("x/mbx/v1/write-id" ‖ wcap_i)` | server i (write index) |

The properties this is designed for:
- **The sides derive the same values synchronously and deterministically** (only HKDF-SHA256 and SHA-256 with domain separation):
  S receives `ws`, R keeps `bs` and restores everything from it (for future backups and multi-device).
- **The write right ≠ the read right.** `rcap` is derived only from `bs`, which S does not have: S cannot read or delete the mailbox.
- **The server stores only the hashes** `rid`, `wid`: a leak of its DB allows neither reading nor writing. The server sees raw `rcap`/`wcap`
  only in requests under TLS (this is unavoidable and harmless: the server stores the blobs anyway).
- **The indexes of different servers are independent** (`u8(i)` in `info`): two servers in one list cannot recognize each other by ID.
- **`link_id` and `e` in `info`** bind the capabilities to the link and the epoch: an announcement from one link cannot be substituted into another
  (it travels inside this link's E2E anyway; this is the second line of defense).

### 4.3. Epochs and rotation

**Why not a schedule from a static key.** The variant "both derive `addr_t = HKDF(k_link, t)` from time or from
the counter `n`" needs no exchange, but (1) gives no PCS: whoever once stole `k_link` knows all future addresses;
(2) the server would have to accept writes to a mailbox that has not been created yet, an open store for anyone who enumerates addresses;
(3) libsignal does not expose ratchet epochs (D-8), and an epoch of our own based on the counter `n` falls apart with TTL and direct
delivery. So **an epoch is the announcement of a fresh random `seed` inside Triple Ratchet**: the address of epoch `e+1` is known
only to whoever decrypted the ratchet message; a leaked epoch `e` does not reveal `e+1` after the ratchet recovers
(post-compromise security is inherited). In substance this is exactly "the address changes every ratchet epoch" of SPEC §4: a new
announcement goes out when R writes to S, that is, at a DH-ratchet step.

**When R starts a new epoch** (client policy; the numbers are defaults):
- the current epoch's mailbox is older than 7 days **and** R is sending S a message anyway: the announcement goes along with it (does not wake:
  `notify = false`);
- ≥ 1000 blobs have arrived in the mailbox;
- immediately: `antenna rotate`, rekey (PROTOCOL §17), a change in the server list, a suspected leak, an `unknown` error from
  one's own server (the mailbox is gone);
- no more than once an hour per link (protection against an announcement storm).

**Order.** R: create the mailboxes of epoch `e+1` (§4.6 `create`) → send the announcement (§4.4) → read **both** sets of mailboxes.
S: on receiving an announcement with an `epoch` greater than the current one, new writes go only to the new mailboxes; a lesser or equal one is ignored.
R deletes the mailboxes of epoch `e` (`delete`) when (a) there has already been a blob from S in the `e+1` mailboxes **and** the `e` mailboxes are empty, or
(b) `grace_until` has arrived (+30 days by default = the blob TTL). A write to a deleted mailbox → `unknown` → the blob stays in
S's outbox (as in SPEC §4 v1) until a direct connection; there, verification (§16) also resends the last announcement (it is a history message).
When every server of the epoch answers `unknown`, S's link is not server only (§9.5, D-189) until R announces a newer epoch: the queue,
R's new announcement in the other direction included, goes directly.

**Breaking off without revoking the link** ("block"): R announces an epoch with `seed = null` or simply deletes the mailboxes; S can no longer
write, and only the direct path remains. **Revocation** (`antenna revoke`): R deletes all of its mailboxes for the link before wiping the keys.

### 4.4. Mailbox announcement (a link message)

An announcement is an ordinary signed history envelope (PROTOCOL §12) of a new type `control`: it is delivered by the same paths
(directly, outbox, S's mailbox), is part of the DAG and verification (a lost announcement is resent with `resend`), and is not shown in the UI,
to agents, in `inbox` or `history`. There are no receipts for it.

```cddl
; extension of envelope-core (PROTOCOL §12):
;   the "type" field gets the value "control";
;   the "body" field gets the variant control-body; "type": "control" ⇔ body = control-body
control-body = { "mailbox": mbx-cap }

mbx-cap = {
  "v": 1,                                   ; announcement version
  "epoch": uint,                            ; 0, 1, 2… strictly increasing at R in this link (≤ 2^32 − 1)
  "seed": bstr .size 32 / null,             ; the epoch's ws (§4.2); null: R has no mailbox, write only directly
  "servers": [* mbx-server],                ; 0…3; order = preference, position = i in §4.2; empty ⇔ seed = null
  "grace_until": uint,                      ; Unix ms: until this moment R reads the mailboxes of epoch epoch − 1
}
mbx-server = {
  "url": tstr,                              ; "https://host[:port]/": the API base (≤ 256 bytes, https only)
  ? "pin": [1*2 bstr .size 32],             ; SHA-256 of the SubjectPublicKeyInfo, only for self-signed servers
}
```

The owner names a self-signed server with its pins in one string, `https://host:port/#pin-sha256=BASE64[,BASE64]` (RFC
7469's `pin-sha256`, standard base64 of the 32 bytes; the server prints it), and the daemon keeps every server in that
form (D-148). With pins the certificate passes only when its SubjectPublicKeyInfo hashes to one of them and the handshake
is signed by that key; without pins it passes WebPKI for its name; a server that fails is not used (`mailbox_tls`).

Checks at S (if any fails: `rejected{"bad_request"}` on the direct path; from the mailbox: drop it and write to the log):
`v = 1`; `epoch` within bounds; `seed = null ⇔ servers = []`; 0…3 servers; the URL is `https`, ASCII, ≤ 256 bytes, without
userinfo/fragment; `pin` ≤ 2. Announcements from one contact: no more than 10 per day (beyond that they are dropped; this limit does not
consume the level's message limit).

**Feature negotiation** (nodes without this document would reject the `control` type as `bad_request`, and 5 rejections make
a message `failed`). A new link request:

```cddl
link-request  /= { "features": { "mbx": [* uint] } }    ; the mailbox versions the sender knows: [1]
link-response /= { "features": { "mbx": [* uint] } }    ; the answer: its own
```

An old node answers `rejected` (an unknown request, as for `stream_open` in §20) → "no mailbox", retried no more than once
a day. Announcements are sent only to a contact that confirmed `mbx: [1]`. Right after the link is activated (pairing does not change,
§9.1) both nodes exchange `features` and their first `epoch = 0` announcements over the still-open link connection.
A node with its mailbox on does this before its pairing answers (D-162): it exchanges `features` on the pairing's
connection, makes its first epoch and waits, at most 20 s, until the queue that carries the announcement is empty, so a
phone that sleeps the moment pairing ends already has a mailbox its contact can write to. Every later connection
exchanges `features` again, and a change of the node's own features (the mailbox turned on or off) is sent on the live
connection, or on a new one at levels 3+; a contact that was offline then is asked again every minute until an
exchange succeeds, and the new epoch's announcement waits in the queue like any message.

### 4.5. Blob format in the mailbox

A `routing-blob` **must not** be put into the mailbox as is: the `link` field (= `link_id`) is the same in all epochs, and the
libsignal message (`SignalMessage`) carries the sender's DH-ratchet key and counters in the clear; the same ratchet key in the
mailboxes of `e` and `e+1` would link the epochs (S sends on the old chain until it gets R's answer). So:

```
ct      = routing-blob.ct                                  ; pad(e2e-frame), the length is a bucket of SPEC §7 (PROTOCOL §12)
salt    = rand(32)
k       = HKDF(salt = salt, ikm = kbox, info = "x/mbx/v1/blob-key", 32)
aad     = "x/mbx/v1/blob" ‖ link_id ‖ u32be(e)
blob    = u8(1) ‖ salt ‖ ChaCha20-Poly1305-Seal(k, nonce = 0¹², aad, ct)       ; 1 + 32 + len(ct) + 16 bytes
```

- A per-blob key from a random salt and a zero nonce: the same technique as for `xfile/0` files (D-F-2) and streams (§20):
  reuse of a (key, nonce) pair is ruled out without a counter at the sender. No custom cryptography (RFC 8439 + RFC 5869).
- The visible size is the padding bucket + 49 bytes: 305, 1073, 4145, 16433, then 16384·k + 49. The libsignal type, the message
  length and the ratchet header are inside.
- Recipient: length ≥ 49, first byte 1, open the AEAD with its mailbox's key; if it does not open, it was planted (the server does not know `kbox`)
  → `ack` and log `mbx_garbage`; the ratchet is not touched. If it opens, assemble `routing-blob{v: 1, link:
  the mailbox's link_id, ct}` and process it **exactly as `deliver`** (PROTOCOL §12: PreKey is rejected, ID, signature, limits,
  a transaction with the ratchet and the counter of §17).
- What does **not** go through the mailbox: `resend`, `sync`, `chain`, `conflict`, `want`, `rekey_*`, `stream_open`: they are
  interactive and go only directly. A history summary does go through the mailbox, as its own end-to-end frame (§17,
  D-146), and so do the items of a group outbox (`{"group": group-item}`, PROTOCOL §28.7, D-177) and, since D-187, the
  `xfile/0` ciphertext of a file up to 25 MiB in pieces of 72 KiB (`{"file": file-piece}`, §9.4); a larger file goes
  only directly until the attachment store of stage M4 (§11). Since D-211 a node's own feature list goes too
  (`{"features": [names]}`, PROTOCOL §21), whenever the contact has not got the current one.

### 4.6. Mailbox server API (`/mbx/v1/`)

HTTPS (TLS 1.3, `X25519MLKEM768` preferred), HTTP/2 or HTTP/1.1, bodies are CBOR (`application/cbor`), strict parsing
(unknown fields and trailing bytes are `bad_request`, as in D-12/TROUBLESHOOTING "Formats, serde, CBOR"). Capabilities are passed **in the body**, not
in the URL and not in headers, which end up in proxy logs. All error responses are `{ "error": tstr }` with an HTTP code.

```cddl
; GET /mbx/v1/info
server-info = {
  "v": [+ uint],                       ; mailbox protocol versions: [1]
  "roles": [+ ("mailbox" / "quiet" / "push" / "relay" / "forward")],   ; "quiet": §4.11 (D-231)
  "limits": {
    "blob_max": uint,                  ; blob bytes, default 98304 (64 KiB text → bucket 81920 + 49)
    "box_blobs": uint,                 ; blobs per mailbox, default 2000 (1000 before D-187)
    "box_bytes": uint,                 ; bytes per mailbox, default 134217728 (128 MiB; 32 MiB before D-187)
    "ttl_days": uint,                  ; blob lifetime, default 30
    "idle_days": uint,                 ; a mailbox without reads is deleted, default 60
    "wait_max": uint,                  ; long-poll seconds, ≤ 30
    "get_max": uint,                   ; blobs in a get response, ≤ 256
    "get_boxes": uint,                 ; mailboxes in one get, ≤ 64
  },
  "pow": { "bits": uint, "challenge": bstr .size 32, "valid_s": uint },   ; §5.2
  ? "relay": tstr,                     ; URL of this node's iroh-relay
  ? "policy": tstr,                    ; URL of the operator's privacy policy
}

; POST /mbx/v1/create — R creates a mailbox (PoW is mandatory; §5.2)
create-req  = { "req": bstr, "pow": pow }            ; req = CBOR(create-body); the transmitted bytes are hashed (as in D-19)
create-body = {
  "v": 1,
  "rid": bstr .size 32,                ; H("x/mbx/v1/read-id" ‖ rcap)
  "wid": bstr .size 32,                ; H("x/mbx/v1/write-id" ‖ wcap)
  ? "push": push-target,               ; only for a mobile recipient, §6
}
pow = { "challenge": bstr .size 32, "nonce": uint }
; response: { "created": { "ttl_days": uint, "idle_days": uint } }; rid or wid already exists → 409 "exists" (R takes a new bs)

; POST /mbx/v1/put — S writes
put-req = { "v": 1, "wcap": bstr .size 32, "blob": bstr, "notify": bool }
; response: { "stored": { "exp_day": uint } }          ; the Unix day after which the blob is deleted

; POST /mbx/v1/get — R reads (one or several of its mailboxes; long poll)
get-req = { "v": 1, "boxes": [1*64 { "rcap": bstr .size 32, ? "after": uint }], ? "max": uint, ? "wait": uint }
get-resp = { "boxes": [* { "i": uint,                      ; position in the request
                           "items": [* { "seq": uint, "blob": bstr }],   ; ascending seq, without ack
                           "more": bool } / { "i": uint, "gone": true } ] }
; wait > 0 and all mailboxes empty: the server holds the response until the first blob or for wait seconds

; POST /mbx/v1/ack — R deletes what it has read (only after committing locally, §4.8)
ack-req = { "v": 1, "rcap": bstr .size 32, "through": uint }       ; delete all blobs with seq ≤ through

; POST /mbx/v1/delete — R deletes the whole mailbox (with its blobs and push target)
delete-req = { "v": 1, "rcap": bstr .size 32 }

; POST /mbx/v1/push — R sets/removes the mailbox's push target (a device token change, opting out of push)
push-req = { "v": 1, "rcap": bstr .size 32, "target": push-target / null }
push-target = { "gateway": tstr, "handle": bstr .size (49..1024) }    ; gateway https URL; handle: §6.3
```

Errors: 400 `bad_request`; 404 `unknown`: no such mailbox **or** a wrong capability (not distinguished); 403
`pow_required` / `pow_invalid`; 408 `timeout` (the body did not arrive within its deadline, §4.7; the connection is
closed); 409 `exists`; 410 `gone` (a write to the held address of a request inbox that went, below); 413 `too_large`; 429 `rate_limited` (+ `Retry-After`); 507 `quota` (the mailbox
is full); 503 `busy` (the server is overloaded, storage is full). On any write error S keeps the blob in the outbox, so nothing is lost.

`seq` is the mailbox counter (increasing, not random); only R sees it. The server stores only `exp_day` (a day) for a blob, not
the exact arrival time; the server's time is not given to the recipient (the envelope has its own `ts`).

**Request inboxes (D-190, experimental).** A mailbox created with `"inbox": true` in `create-body` is the request
inbox of an `@name` (PROTOCOL §29.8): its write capability is public (the name's card carries the seed), so it takes
no `put` (`pow_required`), only

```cddl
; POST /mbx/v1/iput
inbox-put = { "req": bstr, "pow": { "challenge": bstr .size 32, "nonce": uint } }   ; req = CBOR(put-req)
; digest = H("x/mbx/v1/inbox-pow" ‖ challenge ‖ H(req) ‖ u64be(nonce)), at least max(18, info.pow.bits) zero bits
```

with the challenge of `info`, at most 10 writes a minute per client prefix (in memory, /24 IPv4, /56 IPv6), and at
most 50 blobs and 2 MiB in the inbox. The proof is checked before that limit: a request without valid work
(malformed, too few bits, a stale challenge, a spent proof) is refused with `pow_invalid` and not counted, so nobody
behind the same carrier NAT can use up the prefix's writes for free; a proof is spent only once the limit admits it,
and whether the inbox exists is looked up after both; a capability of an ordinary mailbox is `unknown` to `iput`. Reading, acknowledging, deleting and
the push target are those of any mailbox. A server without inboxes refuses the `inbox` field (`bad_request`), which
tells the client to publish no card.

**An inbox's address is never released** (D-190 as amended 2026-12-05). The write capability of an inbox is public
(its card carries the seed), so when an inbox goes (60 days without a read, §4.7, or its owner's `delete`) the server
keeps its `wid` with the day it went (table `inbox_gone`) for 400 days. `create` of a held `wid`, as an inbox or a
plain mailbox, is refused with 409 `exists`, the answer every client already takes as "make a new seed", so nobody
can take over the address adders still hold in old cards; a write to it, `iput` or `put`, gets 410 `gone`, so an
adder knows to fetch the card again. A plain mailbox's address is not held: its write capability was never public.
The owner's node, when a read of its inbox answers `gone`, creates a new inbox under a fresh random seed (the same
address keys, always epoch 0, so the new `wid` is unrelated to the old one) and publishes the card again, one try at
a time with the pending contacts' backoff (30 s doubling to 15 minutes; the pause also holds between two losses). An
adder whose `iput` is refused `unknown` or `gone` stops writing there (each write would spend a proof and the
network's share of inbox writes) and looks the name and its card up again, at most once per such pause;
when the record still has the key the request was made for and the card the identity the session started with but
another inbox, it seals every item of the request again under the new inbox's outer layer and puts them there (the
person's node takes a repeat as the duplicate it is). A server before this answers `unknown` for the lost inbox and
lets anyone create its address; the owner's node and the adder recover the same way against it.

### 4.7. TTL, quotas, limits (server defaults; announced in `info`)

| What | Default | Why |
| --- | --- | --- |
| Blob lifetime | 30 days (`exp_day`); deleted even if unread. A ceiling the server never exceeds: the day of the write counts as the first, so `exp_day` is that day + 29 (D-160) | Offline for a long time: verification resends on reconnect; the mailbox is not an archive |
| A mailbox without reads | 60 days → deleted; a request inbox's address stays held 400 days after (§4.6) | Abandoned mailboxes (a deleted app) do not pile up; a public inbox address never passes to someone else |
| Mailbox | 2000 blobs **and** 128 MiB (before D-187: 1000 and 32 MiB); full → `quota` | Limits the damage from one contact; room for a few files of up to 25 MiB while the phone sleeps; **the same for all mailboxes**: the server never learns the trust level |
| Blob | ≤ 98,304 bytes | The largest text (64 KiB) with margin; a file goes as pieces of 72 KiB, one blob each (D-187) |
| `create` | PoW (§5.2); ≤ 10/min and ≤ 200/day per IP prefix (/24 IPv4, /56 IPv6) | Mass creation costs work |
| `put` | ≤ 600/min per mailbox, ≤ 3000/min per IP prefix (before D-187: 120 and 1200) | Flooding by one contact; general flooding; a 25 MiB file is 356 puts |
| `get` | ≤ 600/min per prefix; ≤ 64 concurrent long polls per prefix | Polling does not eat the server |
| Connections | ≤ 1024 open at once, ≤ 64 of them per prefix (closed before TLS over it); the PROXY header and TLS handshake 10 s; the headers 10 s, and a kept-alive connection with no next request is closed after 10 s; the body 10 s plus its cap at 4 KiB/s (the largest `put` 34 s), else 408 `timeout` and the connection is closed; an answer the client stops taking for 30 s closes the connection. A long poll's wait is not limited by these | No client holds the connection slots from everyone else; a few phones behind one carrier NAT stay far below the per-prefix share |
| `wake` from a mailbox | ≤ 1 per 2 s per mailbox, extras are merged | A push storm from one contact |
| Server storage | the operator's threshold → `busy` | The server does not fall over; clients fall back to the outbox |

The recipient applies the level's limits **itself** (SPEC §9: 10/30/60/120 messages per minute): it takes no more than the limit from the mailbox
and does not acknowledge the rest (it stays in the mailbox until the next fetch). The server knows nothing about levels.

### 4.8. Fetching, acknowledgement, deletion, ordering

1. R calls `get` (on push, at startup/unlock, on a network change, every N minutes with jitter; an online daemon
   keeps a long poll with `wait = 25`). Every mailbox R reads on a server is in an open long poll at once: up to 8
   concurrent `get`s of 64 mailboxes each; R reads whichever answers first and opens them again (D-206: a message to
   any mailbox wakes R within the server's latency; past 512 mailboxes the rest take turns).
2. Each blob: outer AEAD (§4.5) → `deliver` processing in **one transaction** with the ratchet and the counter of §17 (D-21).
3. **`ack` only after commit.** A crash between the commit and the `ack` → the blob arrives again → libsignal "old counter" / the same
   `id` → `duplicate` → `ack`. No duplicate messages, no losses.
4. Ordering is by `seq`; libsignal accepts out-of-order messages within its limits; the DAG and `lamport` order
   the history (SPEC §8: parallel branches are normal).
5. A permanent rejection (`bad_signature`, `history_conflict`, garbage): `ack` + local log; the sender learns about the
   divergence during verification (§16). A temporary one (`rekey_required`, `read_only`, `recovering`, the level's limit, keys
   locked): stop reading this mailbox and do not acknowledge.
6. After a rekey (§17), blobs encrypted with the state lost in the rollback will not decrypt → `ack` and discard:
   they will be returned by a `resend` after verification (PROTOCOL §17 item 6 already re-encrypts the queue).

### 4.9. Fault tolerance

- **Several servers** (up to 3 in an announcement). S writes to the first one that answers within 5 s; error/timeout → the next one. R reads
  all of them. "Mirror" mode (write to two) is R's choice for important links: duplicates are safe (item 3 of §4.8), at the cost of double the space and
  push.
- **The server is unreachable** → outbox (SPEC §4 v1). **The server lost data** → R does not get the blobs, S does not get
  confirmation → on a direct connection verification (§16) shows what is missing, and `resend` sends it; S, having had no confirmation by
  `exp_day`, moves the blob into the current mailbox once (a duplicate is safe).
- **Changing server / moving**: a new epoch with a list of new servers; the old mailboxes are read until the grace period ends.
- **A malicious server** (drops, delays, replays, plants): E2E protects content and authenticity;
  drops/delays are caught by verification; planted blobs do not open the outer AEAD; a replay is `duplicate`.

### 4.10. Forwarding through one's own server and the rule for levels 1–2

Whoever writes to a mailbox reveals their IP to the mailbox server. If the server is run by the **contact** (self-hosting), it learns the IP, the same
as "the contact's relay" (D-26, PROTOCOL §13 item 4). The rule mirrors that:

| My level for contact C | C's mailbox server | How I write |
| --- | --- | --- |
| 3–5 (direct mode, C sees the IP anyway) | any | directly |
| 1–2 (relay only) | in my `mailbox.trusted` list (my own servers + Antenna Cloud, unless the owner removed it) | directly |
| 1–2 | someone else's | only through my own `forward` (HTTP CONNECT over TLS to my own server, with TLS to C's server inside); if I have none → I do not use the mailbox, only the outbox |

`forward`: `CONNECT host:443` is allowed only to hosts whose `GET /mbx/v1/info` (cached for an hour) answers with the
`mailbox` role, only port 443, a limit per client IP, no record of "who goes where" (only counters). The forwarder sees the client's IP,
the destination server's name, the time and the volume; it does not see capabilities or blobs (TLS to the destination is end-to-end). If the forwarder and
the mailbox server are the same operator, forwarding does not protect against them (honestly, §8). The alternative, Oblivious HTTP (RFC 9458,
HPKE), is rejected for now: one more crypto library for the same property that an ordinary TLS tunnel gives.

**Connection isolation.** By default the client uses one HTTP/2 connection per server (the IP links it all anyway).
`mailbox.isolation = link` mode: a separate connection per link, **without TLS session resumption** (session tickets
would link the connections) and without HTTP/2 connection coalescing between groups; it makes sense together with Tor (v0.3), where each
group has its own circuit.

### 4.11. Quiet frames: relayed from memory, never stored (D-231, experimental)

A **quiet frame** (PROTOCOL §35; the first kind is "typing") goes through the mailbox server to a reader that is
polling, and to nobody else: nothing about it is written to the store, the disk or the log, and it never wakes a
device. A server that does this names the role `quiet` in `info.roles`.

```cddl
; POST /mbx/v1/qput — S hands a quiet frame to R's mailbox
qput-req = { "v": 1, "wcap": bstr .size 32, "blob": bstr .size (1..305) }
; response: { "ok": true } for any mailbox that exists, whether a reader took the frame or not

; get-req gains: ? "quiet": bool          ; true: also the quiet frames held for these mailboxes
; get-resp's mailbox entry gains: ? "quiet": [* bstr]    ; only when asked for; never acknowledged, never counted
```

- **Held only for a reader.** The server keeps a frame in memory, by the mailbox's read ID, when a `get {quiet: true}`
  on that mailbox is open now or ended within the last 5 s (the moment between two long polls), at most 5 s and 8
  frames per mailbox (an older one makes room for a newer one); otherwise it drops it at once. A held frame wakes the
  open poll, which answers with it; a poll that did not ask for quiet frames never gets one.
- **The answer says nothing.** `qput` answers `{ok: true}` whether a reader took the frame or not, so a contact (who
  holds the write capability) cannot learn from it whether the mailbox's owner is online. `unknown` for a mailbox that
  does not exist and for a request inbox (§4.6, its write capability is public); `too_large` above 305 bytes;
  `rate_limited` above 8 frames a second per mailbox; quiet frames count against the per-prefix `put` limit (§4.7).
- **Compatibility.** A client sends `qput` and `quiet: true` only to a server whose `info.roles` names `quiet`
  (asked again every 10 minutes): an older server refuses both (`not_found`, `bad_request`), so its clients simply
  get no quiet frames. A newer server answers an older client byte for byte as before: the `quiet` field appears only
  when asked for, and an extra role is ignored.
- **What the server sees.** That a frame of one fixed size (305 bytes, PROTOCOL §35) came for a mailbox and when, as
  for a put; nothing of what it says.

- **Live streams** (`live/1`, PROTOCOL §36, D-232) ride the same path: one frame every 250 ms per stream, the other way
  a `live_resync` from the reader. The server's 8 frames a second per mailbox is the ceiling; what is over it is
  refused and the sender drops it (a lost frame is asked for again).

Verification: `crates/antenna-server/tests/quiet.rs` (never in the store's files, running or stopped; the same answer
held or dropped; 5 s between polls and no longer; a poll that did not ask gets none; size, inbox and rate) and
`antenna-server` `quiet::tests`.

---

## 5. Sender anonymity and spam protection without accounts

### 5.1. Options and their cost

| Option | How it works | What it gives | Cost | Decision |
| --- | --- | --- | --- | --- |
| **A. A write capability from the recipient** (SimpleX: `SID` + a sender key; Signal: delivery token) | `ws` only inside the link's E2E; the server checks `wid = H(…wcap)` | Only the contact can write; the server does not know the sender; **spam from strangers is structurally impossible**: there are no public addresses | A leak of `ws` = the right to write until a new epoch/mailbox deletion (damage ≤ the mailbox quota) | **The foundation** |
| **B. Anonymous credentials** (Privacy Pass RFC 9576–9578; Signal's KVAC zkgroup) | An issuer hands out untraceable single-use tokens, the server redeems them | A quota "per subscription/device" without linking mailboxes | A scarce entry point for issuance is needed (payment or device attestation); there is no audited Rust implementation (§5.3); a new integration and audit | **Later**: the paid Cloud tier and creating mailboxes beyond the free quota |
| **C. Proof-of-work** | A hash puzzle on `create` and on push registration | A price tag on mass creation without identity | Weak against GPUs and botnets; phone battery | **Yes, on creation**, adaptively: ~0.1 s on a phone when idle, more expensive under load (the Tor 0.4.8 approach: "suggested-effort 0 … dormant until it notices signs of overload") |
| **D. Quotas and limits** | Per mailbox, per IP prefix, per server; TTL | Limits the damage | IP limits hit CGNAT | **Yes** |
| E. Accounts, phone, email | — | — | Contradicts SPEC §1, §5 | No |
| F. Device attestation (App Attest, Play Integrity) | Apple/Google confirm "a genuine app on a genuine device" | Cuts off bots | Apple/Google learn about the request; not available for Linux and Android without Google | Only as an entry point for B and only by maintainer decision |

**Choice: A + C + D now, B when an audited implementation appears or we commission an audit.** Why this is enough:
an Antenna user has no address anyone can write to until they themselves issue a capability inside E2E. What remains is
to protect **server resources** (mass creation of mailboxes), which is PoW and quotas; and to limit **a malicious contact**: the mailbox quota,
the level's limit at the recipient, ≤ 3 notifications from a contact per 10 minutes (D-30), rotating or deleting the mailbox (= blocking).

### 5.2. Proof-of-work on creation

```
challenge = HMAC(K_P, "x/mbx/v1/pow-challenge" ‖ u64be(⌊unix_s / 600⌋))      ; given out in info, stateless, 10 minutes
digest    = H("x/mbx/v1/pow" ‖ challenge ‖ H(req) ‖ u64be(nonce))             ; req is the transmitted bytes of create-body
accepted  ⇔ challenge is the current or the previous one  ∧  the number of leading zero bits of digest ≥ bits
            ∧ the pair (challenge, H(req)) has not been seen before (cached for the challenge's lifetime)
```

`bits` is 18 by default (≈ 2.6·10⁵ SHA-256: fractions of a second on a phone with the ARMv8 SHA extensions); under load the operator
raises it up to 24. The PoW is bound to the request body (it cannot be solved once for many mailboxes) and to a time window (it cannot be accumulated
in advance). A bug in the PoW is a DoS of the server, not a leak: it is a price tag, not data protection. The fallback against GPUs is Equi-X
(crate `equix` 0.8.0, Tor Project/Arti, LGPL-3.0-only, "Asymmetric function for client puzzle protocols"; in Tor it has
protected onion services since 0.4.8): HashX generates code internally, JIT is forbidden on iOS, so an interpreter is needed; adopt it only
if SHA-256 stops being enough of a deterrent.

### 5.3. Libraries (no custom cryptography)

| Purpose | Construction | Crate | License | Status (checked 2026-10-02) |
| --- | --- | --- | --- | --- |
| Deriving capabilities, IDs, PoW, codes | HKDF-SHA256, HMAC-SHA256, SHA-256 | `hkdf` 0.13, `hmac` 0.13, `sha2` 0.11 | MIT / Apache-2.0 | Already in the core (PROTOCOL §2) |
| The blob's outer layer, gateway handles | ChaCha20-Poly1305 (RFC 8439) | `chacha20poly1305` 0.11 | Apache-2.0 / MIT | README: "received one security audit by NCC Group, with no significant findings"; already in the core |
| TLS to the servers | TLS 1.3, `X25519MLKEM768` | `rustls` 0.23 + `aws-lc-rs` | Apache-2.0 / MIT / ISC | Already in the core (D-5) |
| Server certificates | ACME | `tokio-rustls-acme` 0.9.1, already built by iroh-relay (chosen, D-149) | Apache-2.0 OR MIT | Not data cryptography |
| Relay | iroh-relay 1.3.0, the `server` feature | `iroh-relay` | MIT / Apache-2.0 | Already a dev dependency (D-36) |
| UnifiedPush / Web Push | RFC 8291 (aes128gcm), mandatory in UnifiedPush ("It MUST be an encrypted content that follows RFC8291") | `ece` 2.4.2 (Mozilla) | MPL-2.0 | Not checked for an audit: the payload is a constant byte without a secret; this is a formality of the protocol |
| APNs | HTTP/2 + JWT ES256 (the publisher's authentication with Apple) | our own thin wrapper: `reqwest` 0.13.5 over HTTP/2 (`h2` 0.4.19, already in the tree) + signing with `aws-lc-rs` `EcdsaKeyPair` (the `a2` 0.10.0 crate has not been updated since 2024-05 and brings rustls 0.22; checked again 2026-11-16, D-163) | — | Does not protect user data |
| FCM HTTP v1 | Service account OAuth2 | `gcp_auth` 0.12.7 | MIT | Does not protect user data |
| Anonymous credentials (option B) | Privacy Pass RFC 9578 (VOPRF / Blind RSA) | `privacypass` 0.2 | MIT | README: "**This library has not been independently audited.** It should not be used in production without a professional security review" |
| | RSA Blind Signatures RFC 9474 | `blind-rsa-signatures` 0.15.2 (F. Denis, a co-author of the RFC) | MIT | No information about an audit was found |
| | VOPRF (RFC 9497) | `voprf` (Meta) | MIT / Apache-2.0 | Reviewed by NCC Group as part of the `opaque-ke` audit (2021), but it is a building block, not a token system |
| | KVAC (Chase–Perrin–Zaverucha, "The Signal Private Group System") | `zkgroup` / `zkcredential` from libsignal (our rev `e8cc2dd`); it includes `DonationPermit`: "a single-use, unlinkable bearer token used to rate-limit access to unauthenticated donation endpoints" | AGPL-3.0-only | In production at Signal, but no public independent audit was found; "use outside of Signal is unsupported" (like all of libsignal, D-4) |

**Conclusion on anonymous credentials: there is no audited Rust implementation.** The closest to ready is `zkgroup` (already in
our dependency tree, in production at Signal for the same "rate limiting without linking" tasks), but without a public audit and with
Signal's caveat. A candidate for `docs/WATCHLIST.md`: "an audit of Privacy Pass in Rust, or
a public audit of zkgroup".

---

## 6. Push without content

### 6.1. Who knows what

| Party | Knows | Does not know |
| --- | --- | --- |
| Mailbox server | That the mailbox has a push target (so the reader is a mobile device), the gateway URL, an opaque handle, **unique per mailbox**; when it woke it | The device token; that two mailboxes belong to one device (by handle) |
| Push gateway | The token (in transit, on every `wake`), how many times and when this device was woken, the IPs of the mailbox servers that wake it | Mailboxes, links, contacts, content; how many mailboxes the device has (except the number of handles requested) |
| Apple / Google | Device ↔ Apple ID / Google account; that Antenna is installed (bundle id / project); the time and number of wakes (after collapsing) | Senders, mailboxes, content: the payload is empty and constant |
| Contact | Nothing about the recipient's push | — |

### 6.2. Which schemes were rejected and why

| Scheme | Why not |
| --- | --- |
| The device token is stored by the mailbox server (as at Signal) | One global ID for all of the device's mailboxes: the server links all of the user's links and knows their identity at Apple/Google |
| The token is encrypted for the gateway and given to **contacts** as part of the delivery address; the sender wakes the device | The gateway sees the IP of **every** sender next to the recipient's token, which is an edge of the social graph; a former contact can wake the device until the handle expires (battery); waking is possible without writing to the mailbox. When the mailbox wakes the device, it does so only when data has arrived, within the quota |
| A SimpleX-style notification router (knows the token and the queue subscriptions) | It knows the number of queues and notifications for each (their own threat analysis); our gateway does not know about mailboxes at all and does not store tokens |
| Silent (background) push on iOS | Apple: "doesn't guarantee their delivery … don't try to send more than two or three per hour"; they are not delivered after the app is force-quit |

### 6.3. The chosen scheme: sealed gateway handles

```
webpush-keys = { "p256dh": bstr .size 65, "auth": bstr .size 16 }  ; the app's Web Push keys (RFC 8291), only "up"
target = CBOR({ "p": "apns" / "fcm" / "up",
                "t": tstr,                          ; APNs/FCM token or UnifiedPush endpoint URL (≤ 512 bytes)
                ? "k": webpush-keys,
                "app": tstr,                        ; bundle id / package
                "exp": uint })                      ; Unix day: the handle is invalid after it
salt   = rand(32)
k      = HKDF(salt = salt, ikm = K_G[kid], info = "x/push/v1/handle-key", 32)
handle = u8(kid) ‖ salt ‖ ChaCha20-Poly1305-Seal(k, 0¹², aad = "x/push/v1/handle" ‖ u8(kid), target)
```

- The gateway seals **for itself** (like stateless TLS tickets): there is no token database; capturing the gateway without the key gives nothing,
  and with the key, only the tokens of the handles stored on the mailbox servers.
- Each handle has a fresh salt: handles of different mailboxes of one device look independent to the mailbox server.
- `K_G` changes every 30 days (`kid`); the old one is kept until the `exp` of the handles it issued (≤ 90 days). The device refreshes
  handles together with the mailbox epochs and when its token changes (`/mbx/v1/push`).

**Gateway API (`/push/v1/`, CBOR):**

```cddl
; POST /push/v1/verify — the gateway sends a verification push with a code to the token (protection against registering someone else's token)
verify-req = { "req": bstr, "pow": pow }        ; req = CBOR({ "v": 1, "p": tstr, "t": tstr, ? "k": webpush-keys, "app": tstr })
; code: code = HMAC(K_V, "x/push/v1/verify" ‖ lp(p) ‖ lp(t) ‖ u32be(Unix day))[0..16], valid for this day and the next;
; it travels in the push itself: APNs, the key "c" next to "aps" (base64url); FCM, data "c"; UnifiedPush, the 16 code bytes as
; the message plaintext (RFC 8291 encryption on top, as for any UnifiedPush message)

; POST /push/v1/handles — issues a batch of handles for the code
handles-req  = { "v": 1, "p": tstr, "t": tstr, ? "k": webpush-keys, "app": tstr, "code": bstr .size 16, "count": uint }  ; count ≤ 64
handles-resp = { "handles": [* bstr], "exp": uint }

; POST /push/v1/wake — called by the mailbox server
wake-req  = { "v": 1, "handle": bstr }
; response: "ok" / { "error": "gone" } (the token was revoked: APNs 410 and so on; the mailbox server removes the push target) / "rate_limited"
```

Registration on the device: `verify` → a push with the code (on iOS, a visible "Antenna notifications are on" unless the
filtering entitlement is available, §6.5) → `handles` → a handle in `create`/`push` of each mailbox. The gateway counts wakes by
`H(t)` **in memory** (limits) and writes no logs with tokens or handles.

Refinements made when the role was built (D-163, all optional for older parties):
- `p` also takes `"apns-sandbox"`: a development build's token is refused by Apple's production service and the other
  way round (`BadDeviceToken`), so the platform names the environment; `"apns"` is production (TestFlight, App Store).
- The `verify` body may carry `"r": bstr .size 16`, random, so an app that registers twice within the proof's
  10-minute window makes a new request instead of replaying a spent proof.
- `GET /push/v1/info = { "v": [1], "platforms": [* tstr], "apps": [* tstr], "pow": { "bits", "challenge", "valid_s" } }`.
- `wake` answers `{ "ok": true }`; `410 { "error": "gone" }` also for an expired handle; `404 unknown` for a handle the
  gateway did not seal (forged, another gateway's, a dropped key); `429 rate_limited` past the device's daily limit.
- The mailbox server's `info` lists `"gateways": [* tstr]`, the gateways it wakes devices through: its own (when it
  runs the `push` role) and those its operator listed. A push target naming another is kept and never woken: the server
  does not post to URLs its clients name.
- A handle expires 60 days after it is issued; `K_G` issues for 30 days and is kept 90.

A call's wake (D-209, experimental; all optional for older parties):
- `handles-req` may carry `"voip": tstr`, the iPhone's PushKit token (hex; APNs platforms only); the code of the APNs
  token is the proof for both, because a VoIP push must ring CallKit and cannot carry a code. Those handles seal
  `"v": tstr` into the target beside `t`. So `v` is the device's word: whoever learns another phone's VoIP token can
  seal it beside their own proven `t`, and the gateway bounds what that gives them (§6.4, red team RT-SRV-2). The gateway's `info` says `"voip": true`; an older gateway refuses the field.
- `put-req` may carry `"call": true` (with `notify`): the blob rings a call. The mailbox server passes it to the
  gateway (`wake-req` `? "call": true`); a gateway before D-209 refuses the field and is asked again without it. An
  older mailbox server refuses `call` before it stores anything, and the sender puts again without it.
- A `call` wake of a handle with `v` is a VoIP push to `v` (§6.4); anything else is the usual wake.
- The phone puts handles with its VoIP token only on the mailboxes of contacts whose call would ring there (not
  blocked, not limited, trust level 2 and above), since iOS requires every VoIP push to be reported as a call.

### 6.4. Waking: frequency, collapsing, silent messages

- **Server first (D-181).** Every queued message gets its mailbox copy as soon as it is queued, whatever the
  connection; the direct delivery is only a faster path, and the receiver keeps one copy by the message ID. The
  sender's first tick is the server's acceptance. A contact takes copies when it lists `mbx/1` or has announced a
  mailbox to this side.

- **The `notify` flag is set by the sender** in `put`: `true` for what a person will see (`text`, `file`, `request`; a
  wake, an SOS and "I'm OK", PROTOCOL §30.3; a call to a sleeping device and its end, PROTOCOL §26.9);
  `false` for receipts, mailbox announcements, service messages. The server sees 1 bit "wake" (like the `T/F` flag of SimpleX `SEND`); without
  it, every service message would draw a notification on iOS (without the filtering entitlement), and on Android FCM deprioritizes
  high-priority messages that do not lead to a visible notification ("FCM uses 7 days of
  message behavior when determining whether to deprioritize or proxy messages", Firebase).
- Collapsing: the mailbox server sends no more than 1 `wake` per 2 s per mailbox; the gateway sends no more than 1 push per 2 s per device and ≤ 2000 per
  day; extras are collapsed (`apns-collapse-id: m`, FCM `collapse_key: m`, Web Push `Topic: m`). A call's wake
  (D-209) is counted apart, per mailbox and per pair of VoIP token and alert token, at most 50 VoIP pushes a day per
  pair and at most 200 a day per VoIP token across its pairs, so a message never holds a call back, and a VoIP token
  sealed beside a stranger's alert token rings the phone at most 50 times a day per alert token of theirs, 200 in all.
  Over either, a call is the usual wake of the alert token (a stranger can spend the 200 and make the phone's own calls
  plain wakes until the next day, the behaviour before D-209).
- The payload is constant and empty in meaning:
  - APNs: `apns-push-type: alert`, `apns-priority: 10`, `apns-expiration: +1 day`, `apns-collapse-id: m`, body
    `{"aps":{"alert":{"loc-key":"NEW_MESSAGE"},"mutable-content":1}}` (≤ 4096 bytes, the APNs limit);
  - APNs, a call (D-209): `apns-push-type: voip`, `apns-topic: <bundle id>.voip`, `apns-priority: 10`,
    `apns-expiration: +60 s` (a ring is stale after a minute), no collapse id, body `{"aps":{}}`, to the VoIP token;
  - FCM HTTP v1: `data: {"m": "1"}`, `android.priority: HIGH`, `collapse_key: "m"`, `ttl: 86400s`;
  - UnifiedPush: POST to the endpoint, `TTL: 86400`, `Urgency: high`, `Topic: m`, the body is RFC 8291 over one byte `0x01`
    (UnifiedPush requires 1…4096 bytes and RFC 8291 encryption).
- On waking, the recipient makes one `get` with all of its mailboxes on this server (`wait = 0`): the push does not say which
  mailbox; otherwise Apple/Google would see a permanent mailbox label, that is, the rhythm of conversation with a particular contact.

### 6.5. Platforms

- **iOS.** APNs only. A visible push with `mutable-content: 1` starts the Notification Service Extension: "That method has a
  limited amount of time … If you don't update the notification content before time expires, the system displays the
  original content"; that is why the original text is always neutral ("New message"). Stage M3a: the extension does a `get`
  and puts the blobs (already under the outer AEAD) into the shared App Group directory, and **after fsync** sends `ack` (the on-disk spool is
  the commit of receipt; the ratchet is not touched; a lost spool, for example when the app is deleted, is recovered by verification, §16);
  the app processes the spool when opened; the notification is generic. Stage M3b: decryption in the extension by the Rust core (through a C ABI)
  needs a DB key available to the extension after the device's first unlock (a mobile client decision), and previews
  only for levels 3+ (SPEC §13). Apply for `com.apple.developer.usernotifications.filtering` ("allows a
  notification service extension to receive remote notifications without displaying the notification to the user"):
  with it, the verification push and wakes without new messages can be suppressed. **Built (D-164, §19):** both
  stages. The node's data folder is in the app group's container; the extension works only under the data folder's
  lock, which the app gives up in the background by parking its node; the database key comes from a device slot under
  a keychain key available after the first unlock (Signal's model); the extension commits only texts to the person and
  leaves everything else in the spool for the app; the notification shows the contact's name and the text, or the kind
  of file, for levels 3+ and as far as the owner's Settings choice allows.
- **Android with Google.** FCM, a high-priority data message → `onMessageReceived` ("several seconds") → an expedited
  WorkManager job: `get`, processing by the core, notification.
- **Android without Google.** Built (D-168, D-169): UnifiedPush through the distributor the person chose, or a
  WorkManager read every 15 minutes without one. UnifiedPush: the user chooses the distributor (ntfy and others); "The distributor MUST be able to
  handle many registrations with a single application", so a separate endpoint can be kept per group of mailboxes. Anyone can run the
  `push` gateway for UnifiedPush (no Apple/Google keys are needed), including on their own mailbox server.
- **Without push** (by the owner's choice or if push is unavailable): iOS, background fetch at the system's discretion; Android, a
  periodic job (≥ 15 min); an honest delay, but neither Apple/Google nor the gateway knows anything.
- **Computers.** Push is not needed: an online `antennad` keeps a long poll (`wait = 25`) of its mailboxes on each server;
  after sleep, a network change and `unlock`, an immediate `get`. A locked node (`antenna lock`, or after a reboot until `unlock`,
  Q-4) does not read: the read capabilities are in the encrypted DB.

---

## 7. Our own relay

- **Role.** iroh-relay 1.3 (the `server` feature): relaying QUIC packets between pairwise endpoints when the direct path did not
  get through, and help with hole punching (QUIC address: `enable_quic_addr_discovery`). It keeps no state (SPEC §4).
  The public n0 relays are for development (since June 2026 managed n0 relays require an API token); for the public
  launch (SPEC §19), our own.
- **Placement.** The same `antenna-server`, its own path and host name (`relay.<region>.…`), so that it can be split out as it grows; the regions are
  the same as for the mailboxes (EU, US, Asia: a maintainer decision). The node's default relay map switches from n0 to ours.
- **Access.** iroh-relay's built-in options: `everyone`, `allowlist`/`denylist` by EndpointId, an HTTP callback, `shared_token`
  (client: `RelayConfig::with_auth_token`). For the public Cloud: `everyone` + a per-client rate limit
  (`limits.client.rx.bytes_per_second`). A per-user token **must not** be issued: all of a device's pairwise endpoints
  would present the same token, a shared identifier of the links (SPEC §5). A token for the whole app or for a company is fine.
  Paid priority only with anonymous tokens (§5.1 B) through our own `AccessControl`.
- **What it sees.** IP ↔ EndpointId (all of a device's pairwise endpoints from one IP can be linked; SPEC §4 acknowledges this), which
  pairs of EndpointIds exchange packets, volume and time; it does not see content (QUIC/TLS) or names. An operator running both the relay and the mailbox
  can match IPs across both logs; honestly stated (§8).
- **Sleeping endpoints (Q-1, option B) become possible.** Today each link keeps its own relay connection with a ping
  every 15 s (Q-1). At scale this is the main cost: 100 thousand users × 50 links × 30 % online = 1.5 million
  connections. With a mailbox, the endpoint of a link with no traffic need not hold the relay: incoming messages go to the mailbox, and the
  endpoint comes up when there is something to send or verify. For levels 1–2 this is also privacy (§9.5). The decision is a
  maintainer decision, after measurement (§11, Q-M8).

---

## 8. Server threat model

### 8.1. Threat → protection

| Threat | Protection | What remains |
| --- | --- | --- |
| The server operator reads messages | Triple Ratchet (PQXDH + SPQR) + the mailbox's outer AEAD; the server has no keys | — |
| The server links one link's mailboxes across epochs | A fresh random epoch `seed` inside the ratchet; no `link_id` in the blob; the libsignal header under the outer AEAD; identical quotas | Correlation by IP, time, connection: R reads the old and the new mailbox from one IP → forwarding, connection isolation, Tor v0.3 |
| The server links one user's links | No shared IDs, keys, tokens; the push handle is unique per mailbox | The same: IP and time. Cannot be eliminated against the operator without Tor |
| The server learns the sender | No accounts; a write is authorized by the mailbox capability, not by identity | The sender's IP → forwarding (mandatory for 1–2 to other people's servers), Tor |
| The server learns the trust level | Quotas are identical; level limits are applied at the recipient | Indirectly: "incoming only through the mailbox" and the fetch rhythm for links at 1–2 |
| Spam from strangers | There are no public addresses; the write capability exists only inside E2E | — |
| Flooding by a contact (including a compromised one) | The mailbox quota; the level limit at the recipient; ≤ 3 notifications per 10 min (D-30); push collapsing; rotating/deleting the mailbox | The contact uses up the quota of its mailbox and wakes the device no more than once every 2 s |
| Mass creation of mailboxes (storage DoS) | Adaptive PoW, limits per IP prefix, GC of abandoned mailboxes, storage threshold → `busy` | A botnet with GPUs → Equi-X, anonymous tokens (later) |
| The server loses, delays, drops | Outbox until confirmed by verification; `resend`; several servers | A delay until the direct connection |
| The server plants or replays blobs | A planted blob does not open the outer AEAD; a replay is `duplicate` (libsignal + `id`) | — |
| A leak of `ws` (a copy of the sender's DB without its ratchet) | Write ≠ read: without `rcap` one can neither read nor delete; a blob without a libsignal session is rejected (`deliver`); a new epoch inside the ratchet (PCS) and revocation cut off access | Until a new epoch: writing garbage within the mailbox quota (a DoS of one link) |
| Full compromise of the sender's device | Outside the server: this is a compromise of the link (SPEC §15), healed by the ratchet's PCS, rotation, `revoke` | Until healed, the attacker writes in S's name, just as without a mailbox |
| The contact's self-hosted server learns my IP | The rule of §4.10 (levels 1–2: only through one's own `forward` or a trusted server) | Levels 3+: the IP is visible in direct mode anyway |
| Compelled disclosure by the operator (a court) | We store: capability hashes, ciphertext until fetched/TTL, sealed handles, `exp_day`; deletion after `ack`; no IP logs (maintainer decision, Q-M5) | IP and time if logs are kept after all; data at that moment |
| The push gateway builds a graph | The gateway sees handles from mailbox servers, not mailboxes; no token database | The time and number of the device's wakes; colluding with a mailbox server, correlation by time |
| Apple/Google | An empty constant payload, collapsing | The fact that Antenna is on the device, the time and number of wakes; UnifiedPush or "no push" |
| Registering someone else's token (to wake the victim) | A verification push with a code; PoW on `verify` | — |
| Server impersonation (TLS MITM) | WebPKI, TLS 1.3 + `X25519MLKEM768`, `pin` for self-signed servers; a server that fails the check gets no request and is not used (D-148, tested in §15.1, §16.1) | A compromised CA learns capabilities → can write garbage and see metadata, not content (servers with a pin are not exposed to it) |
| "Harvest now, decrypt later" of metadata | A PQ group in TLS to the servers; content: SPQR | — |
| Prompt injection through push / wake | Push contains no text; wake is a fixed template (SPEC §11) | — |
| Mailbox protocol downgrade | Versions in `info`, `v` in every request and announcement; no legacy modes | — |

### 8.2. The honest list: what each party sees

| Who | Sees | How we mitigate |
| --- | --- | --- |
| Mailbox server | IP and time of writes and reads; size (bucket + 49); how many mailboxes in one request/connection/from one IP; the `notify` flag; whether there is a push target; mailbox lifetimes; the recipient's online rhythm (polls) | SPEC §7 padding; the outer AEAD; rotation; forwarding; connection isolation; `exp_day` instead of time; deletion after `ack`; TTL; no logs; Tor (v0.3) |
| Forwarder (`forward`) | The client's IP, the destination server's name, time, volume | One's own server; different operators; Tor |
| Push gateway | Device tokens and wake rhythm; the IPs of mailbox servers | No token database; collapsing; "no push" |
| Apple / Google | The fact that the app is on the device; the time and number of wakes | An empty payload; UnifiedPush; "no push" |
| Relay | IP ↔ EndpointId; endpoint pairs, volume, time | Sleeping endpoints; different relays; Tor |
| Network provider | Which servers the device talks to (the name in SNI; no ECH), time, volume | Tor (v0.3) |

Server first (D-181, §9.2) puts every message into the contact's mailbox, also while both sides are connected. The
server therefore sees the time and size of every message a mailbox gets and when it is read, the whole rhythm of a
link instead of only the part sent while the contact was away, and the gateway and Apple see one wake per message a
person sees. Still no content, sender, contact or trust level.

**What we do not do, and why we say so honestly:** against an operator who sees writes, reads and push, the timing
correlation "S wrote → R was woken → R read" cannot be eliminated without mixers and delays. Artificial delays
hurt the main measure, the user's convenience (§11, goals); so by default there are none, and the protection is different operators,
forwarding and Tor (SPEC §15: "a global observer is outside the v1 model").

---

## 9. Impact on the existing protocol

### 9.1. Pairing does not change

Mailbox addresses, write capabilities and push are **not** part of the transcript (`TH`) or of messages M1–M8:
1. `TH` fixes identities and keys, not routes (like `addrs`, PROTOCOL §7); mailboxes rotate, so an in-link
   mechanism is needed anyway.
2. Inside Triple Ratchet secrecy is stronger than in M1/M2: those are under TLS, while the E2E key holds even with broken TLS
   (ML-KEM in PQXDH, PROTOCOL §15 G4); authenticity comes from the identities pinned in `TH` (C8).
3. The formal model of pairing (`formal/`) is not re-run; the ProVerif work goes into separate mailbox models (§11).

Risk window: the link is active, but the announcements have not arrived yet (the app went to the background within ~1 s). The cost: the first messages wait in
the outbox until the next connection. If measurements on phones show losses, the fallback is an announcement inside M7/M8
(`L_INIT ‖ TH ‖ CBOR(mbx-cap)`), which is pairing v2 with a model run.

### 9.2. Delivery: path choice and statuses

```
path(m → C):   (server only since D-189: step 1 only for a contact without a mailbox, or a future secret chat)
  1. there is a live link connection, or presence(C) = online  → deliver directly (D-21)
  2. C has a write capability (mbx/1 or an announcement)        → put into C's mailbox per the rule of §4.10 at once; stored → status in_mailbox
  3. otherwise / the server refused                             → outbox as now (backoff, SPEC §4 v1)
  on any new connection with C: verification (§16); an in_mailbox blob that C does not have is delivered directly (a duplicate is safe)
```

Message statuses for the window and the CLI: `queued` → `in_mailbox` ("on the server", one check mark) → `delivered` → (`read`, levels
3+). `delivered` is set on a direct `ok`, from the verification summary (the contact's `count` ≥ `n`) or from the `parents` of the contact's next
message; there are no separate delivery receipts through the mailbox: they would reveal to a contact at levels 1–2 when the recipient
was online (SPEC §4).

### 9.3. History, verification, rollback

- The mailbox is one more `deliver` path; the checks and the transaction are the same (§12, D-21). The full verification (§16: locating a
  divergence, resend) happens only directly; it also covers everything the server lost or TTL deleted. The summary alone also goes
  through the mailbox (§17).
- The new envelope type `control` (the mailbox announcement) counts toward the counter `n`, the chains and the DAG; there is no one to show it to.
- Rollback (§17): a link in `rolled_back` does not read the mailbox; after a rekey, old blobs that cannot be decrypted are `ack`ed and discarded,
  and the resend returns them.
- Asynchronous verification through the mailbox (a summary inside the ratchet for "phone–phone" pairs that never meet directly):
  built ahead of stage M4, §17 (D-146).

### 9.4. Files, streams, receipts

- A file offer (`file`, §19) is an ordinary envelope and also goes through the mailbox. Since D-187 its `xfile/0` ciphertext,
  up to 25 MiB, follows it into the same mailbox as pieces of 72 KiB, each an end-to-end frame inside the link's ratchet
  (`{"file": file-piece}`: the manifest's `file_id`, `blob`, `blob_size`, the piece's number `i`, its bytes), put in order
  without a push (the offer brought the file's one wake). The receiver stores each piece in the ratchet's transaction
  (the phone's extension too), joins them once all are here and takes the result only if it is exactly the manifest's
  `blob` and `blob_size`; the check and the quarantine are those of PROTOCOL §19. When the contact's node lists
  `mbx-file/1` that is the only way: the sender does not serve the file over the link and the receiver does not pull it.
  A larger file, a file between nodes one of which has its mailbox off, and a file to a node without the feature comes
  from the sender's endpoint (served for 14 days); an attachment store on the server (`xfile/0` ciphertext with a
  separate capability, TTL) is stage M4.
- Streams (§20) do not go through the mailbox: a stream = presence (3+ only, both online); the final message goes into the mailbox.
- Receipts (§18, Q-22) are ordinary envelopes, `notify = false`.

### 9.5. Presence (Q-8, D-33) and level permissions

- **The D-33 limitation is closed.** Today a contact at level 1–2 learns that the node is online by trying to deliver (the connection
  is accepted). With a mailbox: if **my** level for the contact is ≤ 2 and I have a mailbox, this link's endpoint **sleeps** (does not hold the
  relay, no incoming connections) and wakes only on my initiative (sending, verification, downloading a file after approval). Everything
  incoming from such a contact goes through the mailbox; the time of my fetches is not visible to them at level 1 and
  to a message request. At level 2 an accepted contact that is not blocked sees it as the "delivered" tick: a summary
  without push follows each fetch of its messages (§17, D-199). The exception is serving my file to this
  contact (§19: until the receipt or 14 days): while that is going on, the endpoint accepts their connections (only the blob ALPN), and
  presence is visible during that time; this is a consequence of my own action "send a file". A call is not an
  exception any more (D-201): its signalling goes through the mailboxes too (PROTOCOL §26.11), so the endpoints sleep
  through it. The link sleeps once the contact has this side's current announcement (its message or summary
  shows it); while the link sends only through the server (D-189) no other queued message keeps it awake. Only a
  call with a caller that holds its offer for a connection (a build before D-201, or one that writes to no mailbox)
  keeps both endpoints up while it is set up, ringing or running, as D-178 built it; the callee's node dials such a
  caller when its offer has not come through the mailbox within 4 s of the ring.
- Levels 3–5: presence as now; messages go only through the mailbox (server only, D-189), never over the connection.
- **Server only (D-189).** No message is delivered over a link: every queued message goes only into the contact's
  mailbox, at every level, whenever this node's mailbox is on and the contact has announced a mailbox this side may
  write to (§4.10) and that still exists. A contact without such a mailbox (none, only on a server §4.10 forbids at
  this level, or every server answers `unknown` for it, until its next announcement), and every contact right after
  pairing until its announcement arrives, still gets messages directly (the only way); a future opt-in secret chat would deliver directly. A call's signalling goes the same way
  (D-201, PROTOCOL §26.11): every step is a frame in the contact's mailbox without a push, read by the long poll
  (§4.8) within tens of milliseconds; only the ring wakes a phone. The link carries only a file's bytes the contact
  fetches when they do not fit the mailbox (§9.4, D-187), the owner's `antenna verify`, and the presence connection.
- The server does not know levels (identical quotas); the recipient applies level limits when fetching (§4.7).
- Agents: incoming messages from the mailbox are ordinary incoming messages (labeling, taint, wake per SPEC §11 unchanged). Mailbox settings are
  **owner commands** (`antenna mailbox servers set`, `disable`, `rotate`, the `--mailbox` flags of `invite/join`): they
  decide where metadata leaks to, so they are absent from MCP and from the CLI with an agent token (SPEC §9). The agent can only
  read the status.

### 9.6. Control protocol and versions

- x-control (the next version after the current one): the `in_mailbox` status; `mailbox: {servers, epoch, state}` in contacts
  (without capabilities); `mailbox` events (server unreachable, quota, `gone`); the owner commands above; `antenna doctor`
  checks the servers (`info`, TLS, PoW, latency).

| What | Version | How it is negotiated |
| --- | --- | --- |
| Mailbox protocol | `mbx/1`, paths `/mbx/v1/`, the `v` field in requests | `GET info` → `v: [1]`; an incompatible change gets a new path; the server keeps N and N−1 for half a year |
| Announcement | `mbx-cap.v = 1` | Inside E2E; an unknown version is dropped |
| Link feature | the request `features {mbx: [1]}` | An old node answers `rejected` → no mailbox |
| Envelope type `control` | an extension of link format v1 (like `file`/`request` in §19) | Sent only after `features` |
| Push gateway | `push/1`, paths `/push/v1/` | `GET /push/v1/info` |
| Labels | `x/mbx/v1/…`, `x/push/v1/…` | The `x/` family (D-57) |

---

## 10. Self-hosting and "Antenna Cloud"

### 10.1. One binary

- `antenna-server` (crate `crates/antenna-server`; license: Q-M10): the roles `mailbox`, `push`, `relay`, `forward`
  are enabled in `server.toml`; data is SQLite in one directory; TLS via ACME (Let's Encrypt) or one's own certificates;
  Prometheus metrics **without** identifiers (counters, latency histograms).
- A container image (a statically built binary) and a systemd unit; `antenna-server doctor` (ports, certificate, PoW, disk).
- The minimum for 1 thousand users is 1 vCPU / 1–2 GB / 20 GB of disk.
- **Self-hosting limitation:** push for the official iOS/Android apps goes through the publisher's gateway (the APNs key and the
  Firebase project belong to the publisher); a self-hosted mailbox server calls our gateway with a handle and gives it nothing
  but the handle. A gateway of one's own is possible for UnifiedPush or for one's own build of the app.

### 10.2. Free and paid

| | Free | Paid (later) |
| --- | --- | --- |
| Self-hosting | The whole server, all roles, no restrictions | Support and SLA |
| Antenna Cloud, people | Mailboxes with the quotas of §4.7, push on all platforms, a shared relay with a rate limit | A larger quota and lifetime, offline attachments, relay priority, **only with anonymous tokens** (§5.1 B); otherwise a subscription would link the mailboxes |
| Companies | — | A dedicated managed server in the chosen region (own domain, SLA 99.9 %, `shared_token` on the relay, an operator console), or self-hosting + support. The company itself is the operator of its employees' metadata, like a mail server |

Price reference points: n0: Pro $19/month, a dedicated relay from $199/month per region.

### 10.3. Infrastructure cost (order of magnitude)

Assumptions (to be checked by measurement at stage M1): daily active, 60 % of users; incoming messages per active user, 60 per day
(of which ~30 % are service messages); through the mailbox, 50 % (a mix with phones); average blob 1.3 KiB; mobile, 70 %; push after
collapsing, 20 per day; online at the same time, 30 %; relay connections per online user, 5 with sleeping endpoints and
50 without; relay memory per connection, 30–60 KiB (**an assumption**); a relay ping every 15 s ≈ 150 bytes; P2P traffic,
20 MB per active user per day (files), of which 10 % through the relay (SPEC §4).

| | 1 thousand users | 100 thousand users |
| --- | --- | --- |
| Mailbox writes | ~18 thousand/day (0.2/s) | ~1.8 million/day (~21/s, peak ~200/s) |
| Mailbox traffic | ~23 MB/day in each direction | ~2.3 GB/day in each direction (~70 GB/month) |
| Storage (worst case: 10 % offline for the whole TTL) | ~120 MB | ~12 GB |
| Push | ~8 thousand/day | ~0.84 million/day (~10/s); APNs and FCM are free |
| Relay connections | ~1.5 thousand | **150 thousand with sleeping endpoints** (RAM 4.5–9 GB, pings ~4 TB/month); **1.5 million without** (RAM 45–90 GB, pings ~39 TB/month) |
| Traffic through the relay | ~36 GB/month | ~3.6 TB/month |
| Hardware | 1 small VPS (1–2 vCPU, 2 GB): all roles | Per region: 2 × (8 vCPU, 32 GB) relay+mailbox (fault tolerance) + 2 small gateways; 1–3 regions |
| Money (budget hosting in the EU; prices not verified: the pricing pages are rendered by a script) | ≈ €5–10/month + Apple Developer $99/year | ≈ €250–600/month for 1–3 regions (≈ $0.003–0.006 per user); on AWS/GCP 3–5 times more expensive + egress ~$0.05–0.09/GB |

Conclusion: money for hardware is not the bottleneck; the bottlenecks are **the number of relay connections due to pairwise endpoints** (solved by
sleeping endpoints, §7) and people: on-call duty, support requests, abuse, legal requests.

---

## 11. Implementation and verification plan

**Goals for the user (the measure is convenience, not "like everyone else"; measured at every stage):**
- computer → a phone in a pocket (the app is closed): a notification on screen, p50 ≤ 3 s, p95 ≤ 10 s (depends on
  APNs/FCM; measure on real devices);
- the recipient is an online computer and the direct path did not get through: a message from the mailbox, p50 ≤ 300 ms from `put`;
- the server DB is wiped in the middle of a conversation: after the nodes meet, all messages are in place, without duplicates;
- a level 1 contact cannot tell "the recipient is online" from "offline" (identical responses and timings on its side).

| Stage | What | Checks |
| --- | --- | --- |
| **M0 · specification** (now) | This document; maintainer decisions (§12); an independent review of the specification | ProVerif before code: `formal/mailbox_caps.pv`: secrecy of `rcap` (from S and the server), `wcap`/`kbox` (from the server and the network), the correspondence "a write under `wcap_e` ⇒ R issued epoch `e` to this S"; `formal/mailbox_unlink.pv`: observational equivalence (`choice`): "two mailboxes of one link" ≡ "mailboxes of different links" for the server (without IP and time) and "handles of one device" ≡ "of different devices"; **negative controls**: a blob with `link_id` (`NEG_LINKID`), without the outer AEAD with a cleartext ratchet key (`NEG_NOOUTER`), a deterministic handle (`NEG_DETHANDLE`): the model must tell them apart |
| **M1 · server** | `antenna-server`: the roles `mailbox` + `relay` (+ `forward`), SQLite, the API of §4.6, the PoW of §5.2, the quotas and GC of §4.7, metrics, image, systemd | Unit tests + fuzzing (`cargo-fuzz`) of CBOR parsing and PoW; API integration tests; a load run on a VPS to confirm the table in §10.3; a DB dump: no `link_id`, no cleartext capabilities, no tokens |
| **M2 · client in the daemon** | A `mailbox` module in `antenna-core`: `features`, `control` announcements, epochs, the path of §9.2, long polling, `ack` after commit, the rule of §4.10, sleeping endpoints for levels ≤ 2, revocation; x-control, the CLI `antenna mailbox …` | Two `antennad` + a local `antenna-server` (like the local relay, D-36): offline delivery in both directions; wiping the server → recovery through verification; rotation (the old mailbox is deleted, the new one works); level 1 through the mailbox and a presence probe; level limits when fetching; a delivery model in `stateright` 0.31 (MIT): "no duplicates in the history", "`ack` only after commit", "no message is ever forgotten" under crashes, server loss and TTL; liveness under fair fetching or a meeting |
| **M3 · push and mobile** | The `push` role (APNs, FCM, UnifiedPush), the handles of §6.3; the mobile client: a spool in the NSE (M3a), decryption in the NSE (M3b), FCM/UnifiedPush, a no-push mode. **Account steps:** Apple Developer Program, a Firebase project, the application for the filtering entitlement. **Built (D-163, §18):** the `push` role with APNs only (no FCM: no Google services in the product), the device's registration in the daemon, `notify` by message kind, the iPhone app's token, code and read on wake; a visible "New message" and a read when the app opens. **Built (D-164, §19):** the NSE spool (M3a) and decryption in the NSE (M3b), with the sender's name and text in the notification. Next: a push to a real iPhone, PushKit for calls | Real devices: the latencies of §11; no token logs (a configuration check); negative tests: someone else's token without a code, an expired handle, `gone` (all three built, §18.1) |
| **M4 · Cloud and extensions** | Regions, monitoring, abuse handling, a status page, a privacy policy; switching the relay away from n0; then: anonymous tokens (the paid tier), offline attachments, asynchronous verification through the mailbox (the summary is built ahead, §17, D-146), Tor (v0.3), multi-device mailboxes (v1.x) | ProVerif for attachments and tokens; an audit before v1.0 (SPEC §17) together with the rest of the protocol |

**Not** formally verified (and this is stated in the reports): timing and IP correlation, which is statistics rather than a symbolic model;
the behavior of Apple/Google, which is outside the model.

---

## 12. Open questions for the maintainer

| # | Question | Options (the recommended one first) |
| --- | --- | --- |
| Q-M1 | Mailbox by default | a) on, the server is Antenna Cloud (like the n0 relay now), "no server" via a toggle; b) on only on phones; c) off, the owner turns it on. **Decided (D-162): b), with the default server and a switch on every device** |
| Q-M2 | Cloud jurisdiction and hosting | a) EU (Germany/Finland, budget hosting; GDPR: an IP is personal data, a policy and a DPA are needed); b) Switzerland; c) US (CLOUD Act); avoid countries with mandatory interception/retention for messengers. Check with a lawyer (including the status of the EU regulation on scanning private messages, not confirmed) |
| Q-M3 | Blob retention period | a) 30 days (as APNs keeps a notification ≤ 30 days); b) 14 days (as Session); c) 7 days |
| Q-M4 | Who signs the apps and runs the push gateway | a) a company (Apple Developer and Firebase require a real name or a legal entity); b) an individual developer account; without this there will be no push on iOS |
| Q-M5 | Cloud logs | a) no IPs and no capabilities, counters in memory, errors without identifiers; b) IPs for 24 h for abuse investigation; c) according to the jurisdiction's requirements |
| Q-M6 | Anonymous tokens for the paid tier | a) wait for an audited Privacy Pass implementation; no paid tier for people until then; b) `zkgroup` from libsignal + commission an audit of the integration; c) a paid subscription without anonymity (links the mailboxes; not recommended) |
| Q-M7 | Device attestation (App Attest / Play Integrity) as the entry point for generous quotas | a) no; b) only as the entry point for tokens (Apple/Google learn about the request) |
| Q-M8 | Sleeping endpoints (Q-1, option B) | a) yes: for links ≤ 2 right away (this is also privacy), for 3+ after measurement; b) only ≤ 2; c) no |
| Q-M9 | Incoming messages from levels 1–2 only through the mailbox (closes the D-33 limitation at the cost of a delay of seconds) | a) yes, when there is a mailbox; b) by choice per link |
| Q-M10 | Server license | a) AGPL-3.0-only, like the daemon, Signal-Server and SimpleX (modified hosting must publish the code); b) Apache-2.0 (broader for hosters); c) AGPL + commercial (needs a CLA; the server does not depend on libsignal, so this is possible, unlike the core) |
| Q-M11 | Push on iOS without the filtering entitlement | a) apply right away; until approval, the sender's `notify` flag; b) only the flag |
| Q-M12 | Regions at launch | a) one (EU) + a second on demand; b) three at once |
| Q-M13 | Order of work | a) M1–M2 right after the desktop beta (asynchronous delivery between laptops), M3 together with the mobile client (as already decided); b) everything together with mobile |

---

## 13. Places where primitives are combined (formal model input)

| # | Where | What is combined | Why |
| --- | --- | --- | --- |
| MB1 | Capabilities (§4.2) | HKDF-SHA256 of `bs`/`ws` with labels, `link_id`, the epoch and the server index | The same deterministic derivation on both sides; write ≠ read; independence of servers and epochs |
| MB2 | IDs on the server | SHA-256 with a label over the capability | The server stores only hashes; a DB leak gives no access |
| MB3 | Announcement (§4.4) | Capabilities inside Triple Ratchet, the envelope signed by the Ed25519 link-root (C12) | Secrecy and authenticity from the ratchet bound to `TH` (C8); PCS for addresses |
| MB4 | The blob's outer layer (§4.5) | HKDF(salt, `kbox`) → ChaCha20-Poly1305, nonce 0, AAD with `link_id` and the epoch | Hide the libsignal header and `link_id` from the server; drop planted blobs without touching the ratchet |
| MB5 | Gateway handle (§6.3) | HKDF(salt, `K_G`) → ChaCha20-Poly1305 over the push target | A stateless gateway; handles of different mailboxes are unlinkable |
| MB6 | Token verification code | HMAC-SHA256(`K_V`) over the platform, the token and the day | A handle cannot be obtained for someone else's token |
| MB7 | PoW (§5.2) | SHA-256 over the time-based HMAC challenge and the hash of the transmitted request | A price tag on creation; binding to the request and the window |

---

## 14. Sources (opened 2026-10-02)

- Signal, "Technology preview: Sealed sender for Signal": https://signal.org/blog/sealed-sender/
- SimpleX, `simplexmq/protocol/simplex-messaging.md` and `push-notifications.md` (via the GitHub API, the `stable` branch):
  https://github.com/simplex-chat/simplexmq/tree/stable/protocol
- Apple: UNNotificationServiceExtension; the entitlement `com.apple.developer.usernotifications.filtering`; "Pushing
  background updates to your App"; "Sending notification requests to APNs": https://developer.apple.com/documentation/usernotifications
  (the texts were taken from the JSON versions of the pages `developer.apple.com/tutorials/data/documentation/…`)
- Firebase, "Android message priority": https://firebase.google.com/docs/cloud-messaging/android/message-priority
- UnifiedPush: https://unifiedpush.org/developers/spec/definitions/ , https://unifiedpush.org/developers/spec/android/
- Privacy Pass in Rust: https://github.com/raphaelrobert/privacypass ; RSA blind signatures:
  https://github.com/jedisct1/rust-blind-rsa-signatures ; the `opaque-ke` audit (NCC Group, 2021): from search results
  (the report https://www.nccgroup.com/media/0uspzge5/_ncc_group_whatsappllc_opaque_report_2021-12-10_v13.pdf was not opened)
- A review of Signal's cryptography, part 3 (on zkcredential): https://soatok.blog/signal-crypto-review-2025-part-3/
- libsignal `rust/zkgroup` (`api/donations/donation_permit.rs`, `api/backups/auth_credential.rs`): a local copy
  of the pinned rev `e8cc2dd` (D-4)
- Tor, Proof of Work for onion services: https://onionservices.torproject.org/technology/security/pow/ ; the crates
  `equix`, `hashx`, `stateright`, `ece`, `a2`, `rustls-acme`, `gcp_auth`, `web-push`: the crates.io API
- Oxen, Session message routing: https://docs.oxen.io/oxen-docs/products-built-on-oxen/session/message-routing
  (an old page: it mentions PoW on every message)
- iroh-relay 1.3.0 (`src/main.rs`: `AccessConfig`, limits) and iroh 1.3.0 (`RelayConfig::with_auth_token`): the local
  cargo registry
- Hetzner Cloud prices: the page was opened, but the prices are rendered by a script and did not make it into the text: the estimates in §10.3 are orders of magnitude

---

## 15. The M1 server as a local test build: what it covers and how it is tested

`crates/antenna-server` (D-143) implements the `mailbox` role (§4.6, §4.7, §5.2) and the `relay` role (§7) and is
**experimental**. It listens only on loopback, like the local relay of the integration tests (D-36); the binary serves
the mailbox API over TLS 1.3 with `X25519MLKEM768` only (D-148), with the operator's certificate or a self-signed one
whose pin it prints and keeps, or a certificate it gets and renews itself from an ACME authority (D-149). The rows of
§8.1 that depend on a public address or an operator's logs are not exercised yet. Tests: `cargo test -p antenna-server`
(`src/*` unit tests, `tests/api.rs`, `tests/store_dump.rs`, `tests/binary.rs`, `tests/acme.rs`).

### 15.1. Threat → protection in the code → test

| Threat (§8.1) | What the M1 code does | Test (negative control seen failing) |
| --- | --- | --- |
| The operator reads messages | Blobs are opaque bytes; the server has no key and parses nothing inside them | — (no key exists to test) |
| A copy of the store (a court, a stolen disk) yields capabilities | Only `rid`/`wid` are stored; capabilities are hashed before any lookup | `store_dump`: `rid`/`wid` and a waiting blob are found in the files, `rcap`/`wcap` are not |
| A copy of the store yields acknowledged messages | `secure_delete` and a truncating WAL checkpoint after `ack`, `delete` and expiry | `store_dump`, checked while the server runs and after it stops (controls: `secure_delete` off; the checkpoint off) |
| The sender reads, acknowledges or deletes the recipient's mailbox | Reads, `ack`, `delete` and `push` take the read capability; `rid` and `wid` are domain-separated hashes | `api`: the write capability reads nothing and gets `unknown` for `ack`, `delete`, `push`; the read capability cannot write (control: `ack` accepted without a valid read capability) |
| Probing which mailboxes exist | A missing mailbox and a wrong capability give byte-identical answers | `api::a_wrong_capability_and_a_missing_mailbox_get_the_same_answer` |
| Mass creation of mailboxes | A proof of work bound to the request bytes and a 10-minute window, spent once; at least 18 bits, never lower | `api::creating_a_mailbox_needs_a_fresh_proof_of_work_for_that_very_request`, `pow` unit tests, `binary` (`--pow-bits 17` refused) (controls: the replay check off; the difficulty check off; the lower bound off) |
| Flooding by a contact or one network | Per-mailbox blob and byte quotas, a blob size limit, the storage threshold, per-prefix and per-mailbox rate limits with `Retry-After`, a cap on concurrent long polls per address prefix | `api::quotas_…`, `api::rate_limits_…`, `api::concurrent_long_polls_…`, `connections::concurrent_long_polls_are_capped_per_prefix` (controls: the blob-count quota off; the poll cap keyed by the exact address) |
| A stranger behind the same carrier NAT uses up a request inbox's per-prefix writes with requests that did no work, so nobody on that network can send a request (D-190) | `iput` checks the proof before the per-prefix limit: malformed, weak, stale and spent proofs are refused without counting; a valid proof is spent once, after the limit admits it; every mailbox limiter counts clients by `limits::prefix` (/24 IPv4, /56 IPv6), and the sweep forgets ended windows of all of them | `inbox::requests_without_valid_work_do_not_spend_the_prefixs_inbox_limit`, `mailbox::tests::the_sweep_forgets_every_ended_window_the_inbox_writes_included`, `pow::tests::a_verified_proof_is_spent_only_when_spent_and_only_once` (failed on the server before the fix: the 12th invalid request got `rate_limited`; the inbox limiter kept its keys after the sweep) |
| A request inbox goes after 60 days without a read and nobody can send its owner a request any more; or someone who read the card creates a mailbox at the inbox's public address, and adders' requests go where the owner never reads (D-190) | The server holds the `wid` of every inbox that went (idle expiry or `delete`) for 400 days: `create` of it is `exists`, writes to it are `gone`; the owner's node makes a new inbox on `gone` and publishes the card again; an adder refused `unknown` or `gone` fetches the card again and moves its request to the new inbox | `inbox::a_gone_inbox_address_cannot_be_created_again` (control: the hold check in `create` off, the second create was taken), the live `antenna-cli --test first_message` `a_request_inbox_the_server_dropped_is_made_again_and_requests_reach_it` (control: without the new inbox the request never arrived) |
| Oversized or malformed input | Bodies are capped before they are read; strict CBOR: unknown fields, trailing bytes, wrong sizes and versions are `bad_request` | `api::malformed_requests_…`, `api::quotas_…` (control: `deny_unknown_fields` off on `put`) |
| Abandoned data piles up | Blobs past their `exp_day` are not served and are deleted; mailboxes not read for `idle_days` are deleted | `api::blobs_expire_…` |
| An undelivered blob outlives the 30 days the maintainer allows (D-160) | `ttl_days` capped at 30; the day of the write is the first of the 30; the sweep also wakes right after midnight | `api::an_unfetched_blob_is_gone_thirty_days_after_it_was_written`, `limits::tests::a_blob_never_outlives_…`, `limits::tests::the_sweep_wakes_right_after_midnight` (controls: `exp_day` = day + 30; the cap off; the sweep hourly only) |
| The server's log tells who talks to whom: client addresses, capabilities, the client's path, a dependency's span with the peer's address (D-160) | Only the server's own crate logs, at the level the operator picks; a refusal is logged by operation and error code; a panic by its location only; no access log | `logs::the_server_writes_no_client_address_capability_or_blob` (the binary at `trace`, its whole stderr searched; controls: the peer's address logged; the path logged) |
| Behind a TCP pass-through every client is `127.0.0.1`, and one stranger empties the per-address limits for all (D-161) | `--proxy-protocol`: a PROXY v2 header from the front on the same host gives the client's address for the in-memory limits; a connection without a valid one is closed | `api::behind_the_front_each_client_keeps_its_own_limits`, `proxy::tests` (control: the header's address ignored); fuzz target `proxy_header` |
| A slow or stalled client holds the connection slots, from one address or many of one network | Every phase is bounded in time (§4.7): headers and the idle time between requests 10 s, the body 10 s plus its cap at 4 KiB/s (else 408 `timeout` and the connection is closed), an answer the client stops taking 30 s; at most 64 of the 1024 connections per address prefix (the PROXY header's address), checked before TLS. A long poll's wait is not cut | `connections::one_client_with_stalled_requests_does_not_lock_everyone_out` (1024 stalled `put`s from one client; failed on the server before the fix), `connections::a_body_that_stops_coming_gets_408_and_the_connection_closes`, `connections::an_idle_kept_alive_connection_is_closed`, `connections::a_long_poll_from_the_same_prefix_works_once_stalled_requests_are_cut`, `http::tests` (the write-stall timer, the prefix share) (controls: the body deadline off; the prefix cap off; the header time ×60; the write-stall timer never started) |
| The test server becomes a public service by accident | The library and the binary refuse every non-loopback address | `api::the_server_refuses_to_listen_beyond_loopback`, `binary` (control: the loopback check off) |
| Someone on the path reads capabilities and blobs, or records them for a quantum computer (§8.1 "harvest now, decrypt later") | The binary serves only TLS 1.3 and only `X25519MLKEM768`; plain HTTP gets no answer; a TLS handshake has 10 s | `binary::the_binary_serves_both_roles_on_loopback_over_tls_with_a_stable_pin` (TLS 1.3, the group, the pin), `binary::the_binary_refuses_plain_http_tls_1_2_and_a_classical_group` (controls: `X25519` added to the server's groups; TLS 1.2 allowed) |
| A self-signed server's pin changes on restart, so its owner's contacts can no longer write | The key stays in the data directory (0600) and the pin with it | `binary::…_with_a_stable_pin`, `tls::tests::a_kept_self_signed_key_keeps_its_pin` |
| An ACME certificate brings a classical or TLS 1.2 fallback with it | The certificate comes from the ACME client's resolver behind the same TLS 1.3, `X25519MLKEM768`-only configuration | `acme::a_cached_acme_certificate_is_served_over_tls_1_3_with_the_post_quantum_group_only`, `acme::tests::the_mailbox_side_stays_post_quantum_only_…` (controls: classical groups on the ACME side; TLS 1.2 with them) |
| A client reaches the mailbox through the TLS-ALPN-01 path, which accepts classical groups for the authority's validator | Only a hello offering exactly `acme-tls/1` takes that path; it presents only a challenge certificate for the name and is closed after the handshake, nothing is read | `acme::a_cached_…` (a classical `acme-tls/1` hello gets no certificate; a hello with `http/1.1` beside it still needs the post-quantum group), `acme::tests::only_a_hello_offering_exactly_acme_tls_1_…` (control: any hello naming `acme-tls/1` routed there) |
| Before its first certificate an ACME server answers with another key, and clients learn to accept it | No self-signed stand-in: until a certificate is in place every handshake fails | `acme::before_the_first_certificate_nothing_is_served_and_nothing_falls_back` |
| Every restart orders a new certificate and runs into the authority's limits; the account key is lost | ACME requires the data directory: the account and the certificate are cached in `acme/` (0700) and the cached certificate is served at start without the network | `acme::acme_without_a_data_directory_…`, `binary::the_binary_refuses_acme_it_cannot_run`, `acme::a_cached_…` (control: ACME accepted without a data directory) |

### 15.2. Not covered yet (M1 items of §11 still open)

- ACME is built (D-149) but its order is exercised only by an ignored test against a Pebble the tester runs locally
  (`acme::an_order_against_a_local_pebble_…`), never against Let's Encrypt: the authority validates over TLS-ALPN-01 on
  the name's port 443, which reaches this loopback-only build only through a TCP pass-through the operator sets up.
  Listening beyond loopback stays the deployment decision of D-143 item 2. Renewal happens in the running process
  (two thirds into the certificate's life); an operator's own certificate (`--tls-cert`) is still reloaded by a restart.
- The `forward` role (§4.10). (The `push` role and the wake call of M3 are built: §18, D-163.)
- The load run on a VPS that would confirm §10.3, the container image, `antenna-server doctor`, metrics without
  identifiers. The systemd unit and the deployment behind the call relay's front on port 443 are
  `packaging/mailbox/` (D-161); `antenna-server --check` checks an installed server from outside.
- The client in the daemon (M2) and the two-daemon tests against this server; the ProVerif models of M0.

### 15.3. Fuzzing: what runs and what it found

Two `cargo-fuzz` targets in `crates/antenna-server/fuzz/` (not a workspace member, its own lockfile; how to run them:
TROUBLESHOOTING "Fuzzing antenna-server").

| Target | Input | Properties checked |
| --- | --- | --- |
| `wire_decode` | arbitrary bytes, offered to every request body of §4.6 (`create` envelope and body, `put`, `get`, `ack`, `delete`, `push`, the push target) and to the checks that follow decoding | no panic, hang or unbounded allocation; a `create` body that passes its check has two different 32-byte IDs; an accepted `put` returns the very `wcap` it carried |
| `pow_check` | structured: key, difficulty, up to 16 calls of `PowState::check` with arbitrary time (up to `u64::MAX`), genuine or arbitrary challenge, request and nonce | no panic; the difficulty stays within `MIN_BITS..=MAX_BITS`; an accepted proof has the leading zero bits the state asks for; the same (challenge, request) is never accepted twice |

Result (about 10 minutes per target, `nice -n 10`, 10 seed bodies for `wire_decode`): 6.8 million
executions of `wire_decode` (coverage 2172 edges, 1221 corpus entries) and 8.3 million of `pow_check` (coverage 242
edges), no crash, hang or out-of-memory. Two limits, stated plainly: an *accepted* proof needs about 2^18 hashes, so the
fuzzer reaches `Stale`, `Weak` and the `spent`-set bookkeeping but practically never `Ok`; the replay rule on `Ok` is
covered by the unit test with a solved proof, not by the fuzzer. And the targets exercise decoding and checks, not the
handlers over a store (the integration tests do that).

Negative controls (each seen failing, then reverted): with the zero-bit comparison of `PowState::check` disabled,
`pow_check` stops on `leading_zero_bits(&d) >= bits`; with the `rid == wid` refusal of `CreateBody::check` disabled,
`wire_decode` stops on `assert_ne!(c.rid, c.wid)`.

---

## 16. The M2 client in the daemon: what it covers and how it is tested

`crates/antenna-core/src/mailbox` (D-144) is the client of §4 and §9.2, **experimental** and off by default
(`antenna mailbox on --server …`, CONTROL §36). Refinements of this document made there: the feature is the name
`mbx/1` in the `features` list (§4.4 writes `{mbx: [1]}`); a node lists it only while its owner has the mailbox on; a
newer epoch of the contact puts every queued copy into the new mailbox once more (§4.9 does it once, at `exp_day`); a
server a contact announces may not be an IP literal of the owner's machine or network; plain `http://` only to
loopback in debug builds, for the M1 server; mailbox connections are TLS 1.3 with `X25519MLKEM768` only, checked by
the server's pins or else WebPKI, and a server that fails is not used (D-148). The sleeping endpoints of §9.5 (D-145): a link sleeps only once the
contact provably has this side's current epoch (its announcement left the queue) and nothing blocks sending;
"sending" is a message of this side's owner or agents and gives one direct attempt, after which the copy in the
contact's mailbox carries it; a reaction of the daemon itself (an announcement, a re-encryption) never dials; while a
file of ours is served, the contact's connections other than the blob ALPN are closed. Tests: `cargo test -p antenna-cli --test mailbox` (two real `antennad`
and the M1 server on loopback), `--test mailbox_tls` (the same over TLS, D-148), the unit tests of
`mailbox::{caps, client, db, tls}` and `agentid`.

### 16.1. Threat → protection in the code → test

| Threat (§8.1, §4) | What the M2 code does | Test (negative control seen failing) |
| --- | --- | --- |
| The server reads or links messages | Only `ct` under the outer AEAD of §4.5 goes to the server, with a per-blob key from a random salt; the associated data binds the link and the epoch | `caps::a_blob_opens_only_with_its_mailbox_key_link_and_epoch` (control: the epoch out of the associated data) |
| The server plants, drops, delays or replays blobs | A blob that does not open is acknowledged and dropped without touching the ratchet; a replay is a `duplicate`; the sender's queue keeps every message until it is delivered directly or named as a parent, so a lost blob arrives anyway | `mailbox::a_wiped_server_loses_nothing_and_the_lost_mailbox_is_replaced` |
| Duplicates or losses between commit and `ack` | `ack` only after `receive_deliver` committed; an unacknowledged blob comes again and is a `duplicate` | `mailbox::messages_wait_in_the_mailbox_both_ways_and_arrive_once` (both histories equal, every message once) |
| A stale or replayed announcement redirects writes | Only a newer epoch applies, at most 10 a day; only the side's link-root authors one | `db::only_a_newer_epoch_applies_and_at_most_ten_a_day` (control: an equal epoch applies), `agentid::only_the_link_root_announces_mailboxes` (control: the link-root rule off) |
| A contact learns the IP of a level 1–2 node through its own server (§4.10) | At levels 1–2 writes go only to this node's own or trusted servers; otherwise the link is not server only and the queue delivers directly, as to a contact without a mailbox (D-189) | `mailbox::at_trust_two_only_own_or_trusted_servers_are_written_to` (control: the filter off) |
| A contact makes the daemon post to the owner's network | Contact servers: `https` only, no local IP literal; no redirects, no proxy from the environment | `client::only_https_and_for_a_contact_no_address_on_this_network` (control: the local-address check off) |
| Server impersonation: another key at a self-signed server's address (§8.1) | The pins of §4.4 are checked: the certificate's SubjectPublicKeyInfo must hash to one of them and the handshake must be signed by that key; the impostor gets no request, nothing is read or written there, messages wait in the queue (server only, D-189: none goes directly); the owner sees `mailbox_tls` | `mailbox_tls::a_pinned_server_carries_messages_both_ways_and_an_impostor_gets_nothing` (its store stays empty; the message waits and arrives through the real server once it is back), `mailbox_tls::servers_that_fail_the_tls_check_are_not_used` (a wrong pin) (control: the pin comparison off) |
| Server impersonation with a certificate for another name or an untrusted one (§8.1) | A server without pins passes only the platform's WebPKI check for its name | `mailbox_tls::servers_that_fail_the_tls_check_are_not_used` (another name; self-signed without a pin), `mailbox_tls::a_server_with_a_certificate_from_a_trusted_authority_carries_messages_both_ways` (control: the WebPKI check off) |
| A downgrade to TLS 1.2 or a classical key exchange, or a recording kept for a quantum computer (§8.1) | Mailbox connections offer only TLS 1.3 and only `X25519MLKEM768`; a server without them is not used | `mailbox_tls::servers_that_fail_the_tls_check_are_not_used` (only TLS 1.2; only classical groups), `tls::tests::mailbox_connections_offer_only_the_post_quantum_group` (controls: `X25519` added; TLS 1.2 allowed together with `X25519`; TLS 1.2 alone stays refused, since it has no `X25519MLKEM768`) |
| An agent moves where mailboxes are | `mailbox_set`, `mailbox_status`, `mailbox_rotate` are owner commands; turning on takes the password | `agents::agent_has_no_owner_api_in_cli_protocol_mcp_or_its_process_tree`, `cli::agent_token_cli_has_no_owner_commands` |
| A leaked epoch keeps working | A new epoch on rotation, server change, a lost mailbox, age or count; the old one is deleted once empty after the contact used the new one | `mailbox::a_rotation_deletes_the_old_mailbox_once_the_new_one_is_used` |
| A level 1–2 contact learns that the node is online by trying to deliver, or from when it reads its mailbox (§9.5) | The link's endpoint is closed while the contact can write to the mailbox (no relay connection, nothing accepted); it opens only for this side's own message, verification, a rekey, a download, or while a file of ours is served (blob ALPN only); connections the contact opens otherwise are ignored before any reply; reading the mailbox never dials | `mailbox::a_level_one_contact_cannot_tell_online_from_offline` (the contact's view and the time of its failed attempt are the same online and off, and reading does not change it; controls: sleeping off, and the probe alone without waiting for sleep), `db::a_link_sleeps_only_once_the_contact_has_the_current_epoch` (control: the queued-announcement check off) |
| A contact floods through the mailbox | The level's incoming limit is applied when reading; what is over it stays unacknowledged on the server | not tested by a live run yet |

### 16.2. Not covered yet (M2 items of §11 still open)

- The `forward` role (§4.10).
- Two sides that both keep each other at levels 1–2 with mailboxes both sleep and never meet directly: closed by the
  summary through the mailbox (§17, D-146), except locating a divergence and resending what left the queue.
- The refusal of the contact's connections while the endpoint is up for this side's own dial is in the code but has
  no negative control of its own (the live probe meets a closed endpoint).
- The `in_mailbox` status in the history and events (a new control version, with the window), the per-link
  `--mailbox` of `invite`/`join`, mirror writes, `antenna doctor` checks of the servers.
- Isolation per link (§4.10 "Connection isolation"): one HTTP client per pin set exists (D-148), not yet one per link
  without session resumption. TLS and pins are covered (§16.1); a test against a server on the internet is not.
- The `stateright` delivery model of §11 and the ProVerif models of M0.

## 17. The history summary through the mailbox (D-146): what it covers and how it is tested

Two sides that keep each other at levels 1–2 with mailboxes both sleep (§9.5) and never meet directly, so the summary
exchange of PROTOCOL §16 never runs between them, and a queued message left the queue only when the contact's next message
named it as a parent: the earlier ones of a burst stayed `queued`. A side now puts its summary into the contact's mailbox:

```cddl
; the plaintext of an e2e-frame (PROTOCOL §12) in a mailbox blob (§4.5), instead of CBOR(envelope)
mbx-frame = { "sync": sync-summary }     ; PROTOCOL §16, unchanged; unknown fields are refused
```

- **Feature.** `mbx-sync/1`, listed together with `mbx/1` while the owner has the mailbox on; a summary goes only to a node
  that lists it. Not a history message: no counter `n`, no place in the DAG, no receipt, never answered by a summary. It
  goes through the ratchet like a message (the state counter of PROTOCOL §17 moves) and the padding buckets of SPEC §7, and
  is put without push (§6.4). A direct `deliver` carrying one is refused (`bad_request`) and its transaction rolled back.
- **When a side writes one.** At level 1 only on its own actions (§9.5): a message of its owner or agents whose direct
  attempt failed (the summary goes after the copies, and only when the side has messages of the contact the last summary
  it gave did not count), and `antenna verify` while the contact cannot be reached directly. Never in reaction to reading
  its mailbox: the contact would learn when it was read. At levels 3+, where the contact sees presence anyway, and at
  level 2 for an accepted contact that is not blocked (D-199: the sender's second tick, "delivered", as in every
  messenger), also 0.3 s after one fetch's worth of the contact's messages was read from the mailbox, when no connection
  to it is up or the link sends only through the server (D-189). Only a history message this side did not have owes
  it (or one it had, when the last summary it gave did not count every message of the contact it has); a file's
  pieces, group items, summaries and call steps never do, so a file in pieces draws one summary, not one per piece
  (D-199, later 2026-12-02). Never to a message request, at either level.
- **What the receiver does.** It compares the summary with its own copy as PROTOCOL §16 does, and then: every queued
  message of its own with `n` up to the contact's count of them leaves the queue as `delivered` (the chain value at that
  count matched, so the contact has exactly those messages); queued messages the summary shows missing get a fresh copy
  in the contact's current mailbox (at levels 1–2 with the next own action, at 3+ at once); equal copies are "history
  verified". "The contact has more of my messages than I do" blocks sending as on the direct path. "The contact has fewer
  of its own messages than I do" is not taken as its rollback here: mailboxes on different servers can hand over a summary
  after messages its author wrote later; only its own `rolled_back` state counts.
- **Not through the mailbox.** Locating a divergence (the `chain` exchange is interactive), resending messages that have
  left the queue (only after a rollback, which needs a rekey and so the contact directly) and the contact's own messages
  after its rollback: they wait for the sides to meet. A summary through the mailbox never asks the owner to allow a
  restore (PROTOCOL §16, D-164 amended 2026-12-07): it may be older than one already taken; what the contact proved
  holding is still recorded from it.

### 17.1. Threat → protection in the code → test

| Threat | What the code does | Test (negative control seen failing) |
| --- | --- | --- |
| A summary that is not the contact's, or a replayed one, empties the queue | It is inside the link's ratchet: only the contact's session opens it, and a repeated message key is a duplicate | the ratchet's own tests (`e2e`), `mailbox::messages_wait_in_the_mailbox_both_ways_and_arrive_once` (no message twice) |
| The contact claims to have messages it does not have | Only a count whose chain value matches this side's own copy proves delivery; a claim beyond what this side wrote is a rollback and proves nothing | `mailbox::sync::only_a_summary_whose_chain_matches_proves_delivery` (control: the chain check off) |
| A summary removes more than it counts | Only this side's queued messages with `1 ≤ n ≤ count`; the contact's messages and others' are not touched | `mailbox::db::a_summary_delivers_only_what_it_counts_and_marks_the_rest_for_a_fresh_copy` |
| A level 1 contact (or a message request) learns when this side read its mailbox (§9.5) | No summary and no fresh copy in reaction to reading; only own actions write. At level 2 an accepted contact learns it by design (D-199), as a "delivered" tick | `mailbox::two_sides_that_both_sleep_verify_and_deliver_through_the_mailboxes` (alice's mailbox gets nothing while bob reads; control: the level check off); `mailbox::at_level_two_reading_the_mailbox_shows_delivered_at_once` |
| Reading answers what the reading made the contact put (a file's pieces, copies put again for a gap), so the two sides keep writing to each other while nobody writes: battery and server load | Only a history message new to this side owes the summary; a repeated one only when the last summary did not count every message of the contact this side has | `mailbox_quiet::a_file_through_the_mailbox_is_answered_with_one_summary_not_one_per_piece` (control: every read blob counted, 4 summaries for one file); the quiet tests of the same file (no summary in 20 s); `mailbox::sync::tests::only_a_history_message_owes_the_summary_that_answers_reading` |
| The earlier messages of a burst stay `queued` forever | The count releases every message up to it, not only the last one named as a parent | the same live test (all of alice's, then all of bob's become `delivered` with the relay gone; controls: the release off, the own-action summary off), `mailbox::at_level_three_reading_the_mailbox_answers_with_a_summary` (control: the after-read summary off) |
| A late summary through another server makes the contact look rolled back and stops delivery | Through the mailbox only the contact's own `rolled_back` state marks it rolled back | `mailbox::a_summary_that_comes_late_through_another_server_is_not_a_rollback`: alice has two servers; bob's summary counting one message of his lands on the second while the first is away, his next two on the first while the second is away; alice reads the two, then the summary, and neither marks bob rolled back nor stops her next message reaching his mailbox (controls: the `via_mailbox` branch of `apply_peer_summary` off fails both the state check and, on its own, the delivery check) |
| The server tells a summary from a message | The same padding buckets of SPEC §7 and the same outer layer; it is put without push, which the server sees (`notify: false`), and it follows an own message within the same second | Measured (2026-11-01, debug build, the late-summary test above, sizes read from the server's store): a summary of a link with four messages and one head and a short text (`b2`) are both stored as 1073 bytes, the 1 KB bucket plus the 49-byte outer layer; the test asserts it. By size alone the server cannot tell them apart; the push flag and the timing remain the limits. A summary grows by about 34 bytes per history head (a 32-byte ID in CBOR); one with many heads was not measured |
| A summary arrives on a direct `deliver` (a confused or old peer) | Refused with `bad_request`, the transaction rolled back, the ratchet untouched | `antenna_proto::mailbox::a_summary_frame_and_an_envelope_never_parse_as_each_other` (the frame and an envelope never parse as each other); the refusal itself has no live test |

## 18. The M3 push role: what it covers and how it is tested

`crates/antenna-server/src/push` (D-163) is the gateway of §6.3 as a role of `antenna-server`, **experimental**: APNs
only (production and sandbox), the handles and their keys, the verification code, per-device merging and the daily
limit, the constant payload of §6.4. A mailbox of the same server wakes it in process (`src/wake.rs`); a mailbox
server elsewhere over `/push/v1/wake`, only through gateways its operator listed. The device's side is
`antenna-core` `mailbox/push.rs` (CONTROL §38: `push_register`, `push_code`, `push_off`, `mailbox_fetch`) and the
iPhone app (`ios/Runner/AntennaPush.swift`, `lib/state/push.dart`). Tests: `cargo test -p antenna-server --test push
--test logs`, the unit tests of `push::{keys, wire, apns}`, `cargo test -p antenna-cli --test push` (two real daemons and
the server with a fake APNs over HTTP/2), `test/widget/push_test.dart`.

### 18.1. Threat → protection in the code → test

| Threat (§8.1, §6) | What the M3 code does | Test (negative control seen failing) |
| --- | --- | --- |
| Registering someone else's token to wake the victim | `handles` needs the code of a push to that token (valid its day and the next); `verify` costs a proof of work bound to the request and a per-prefix limit | `push::someone_elses_token_without_its_code_gets_no_handle` (control: the code check off) |
| A handle used after its time | A handle carries its expiry day sealed inside; past it, `gone`, and the mailbox drops it | `push::an_expired_or_forged_handle_wakes_nothing` (control: the expiry check off) |
| A forged or another gateway's handle | ChaCha20-Poly1305 under a key from the gateway's own `K_G`: it does not open, `unknown`, nothing is pushed | the same test; `keys::tests::a_handle_opens_only_with_its_gateways_key_and_unchanged` (every byte flipped) (control: a handle that does not open answered `ok`) |
| The mailbox server links a device's mailboxes by their targets | A fresh salt per handle: two handles of one device share only the kid | `keys::tests::two_handles_of_one_device_share_no_bytes_but_the_kid`; the core puts a different handle on each mailbox (`mailbox/push.rs`) |
| A dead token keeps being pushed | Apple's 410 (and `BadDeviceToken`, `DeviceTokenNotForTopic`) is `gone`; the mailbox removes that target if it is still the same handle | `push::a_token_apple_calls_gone_takes_the_target_off_the_mailbox` (control: the target kept) |
| A contact or a server floods the phone with wakes | At most one wake per 2 s per mailbox and per device, the rest merged into one that follows; at most 2000 a day per device | `push::wakes_are_merged_per_mailbox_and_per_device` (control: the per-device merging off), `push::tests::a_device_is_woken_at_most_day_max_times_a_day` (control: the cap off) |
| Service messages wake the phone (and Apple sees the rhythm of a conversation's metadata) | The sender sets `notify` only for `text`, `file`, `request` | `antenna-cli` `push::a_sleeping_node_is_woken_for_a_message_with_no_content_and_reads_its_mailbox_at_once` (an announcement wakes nobody; control: `notify` for every kind) |
| The mailbox server is made to post to the operator's network | Only its own gateway (in process) and listed ones (`--push-gateway`) are called | `push::a_mailbox_server_elsewhere_wakes_only_through_a_gateway_its_operator_listed` (control: any gateway called) |
| The log tells whose device is woken | No token, handle, code or address is logged; the operation, an error code, Apple's status and fixed reason word at most | `logs::the_push_role_writes_no_token_handle_code_or_address` (control: the token logged) |
| Apple, the gateway or a stranger on the path read content | The payload is the constant of §6.4; the token travels only inside TLS to Apple and inside handles sealed for the gateway | `push::a_device_registers_with_its_code_and_a_message_wakes_it_with_the_constant_payload` (the exact bytes) |
| The publisher's key leaks from the server | Read from a file only the server's user may read (refused otherwise), never on a command line or in a log | `apns::tests::a_key_file_others_can_read_is_refused` |
| A restart orphans every phone | The gateway's keys are in the data directory (0600) | `keys::tests::kept_keys_survive_a_restart_owner_only` |
| A blocked or limited contact makes the phone report a CallKit call (D-209: every VoIP push must be reported) | The phone seals its VoIP token only into the targets of contacts whose call would ring there; any other `call` is the plain wake | `antenna-cli` `push::a_call_to_a_sleeping_phone_rings_with_a_voip_push_only_from_a_contact_who_may_ring` (control: `rings_here` true for all) |
| A call waits behind message wakes, or rings as a message | `call` wakes are merged and counted per VoIP token and alert token, apart from the alert wakes | `push::a_call_rings_the_voip_token_with_a_voip_push_and_messages_still_wake_the_alert_token` (control: `call` dropped by the mailbox server) |
| Someone who learned a phone's VoIP token seals it beside their own alert token and rings the phone all day (RT-SRV-2) | VoIP pushes counted per pair of VoIP token and alert token, at most 50 a day, and per VoIP token, at most 200 a day; over either the call is the plain wake of the alert token | `push::tests::a_voip_token_sealed_beside_a_strangers_alert_token_rings_at_most_voip_day_max` (controls: refusal instead of the plain wake; counted by the VoIP token alone; the cap at 2000), `push::tests::two_strangers_alert_tokens_ring_one_voip_token_at_most_voip_total_day_max` (control: the total off) |

### 18.2. Not covered yet

- The Notification Service Extension: built since (D-164, §19).
- PushKit and CallKit for calls: built (D-209) on the server and in the core; the phone's side is untested on a device.
  The filtering entitlement (Q-M11), FCM (not planned: no Google services).
  UnifiedPush: built (D-169, §18.3), without VAPID (RFC 8292) and not yet through a real distributor.
- A push to a real device: it needs the publisher's APNs key and the App ID's push capability; the fake APNs checks
  the request Apple documents, not Apple's own behavior. The latency goals of §11 are not measured yet.
- The per-mailbox merging is defense in depth behind the gateway's per-device merging; its own negative control would
  need a gateway that does not merge.

### 18.3. UnifiedPush (D-169)

The `up` platform of §6.3 in the same role, behind `--unifiedpush` (off by default), for Android phones without Google
(D-168). Web Push encryption (RFC 8291) is `web-push-native`; the gateway posts only to public HTTPS endpoints.

| Threat | What the code does | Test (negative control seen failing) |
| --- | --- | --- |
| The gateway is made to post into the operator's or anyone's private network (SSRF) | `https` on 443 only; a name is resolved by the gateway's resolver, which refuses any non-public address in the answer, and the connection goes only to the vetted addresses; no proxy, no redirects, short timeouts, the status only | `unifiedpush.rs` and the role's unit tests (controls: the address classification off; the resolver not vetting) |
| A test shortcut reaches production | `--test-unifiedpush-loopback` is refused by release builds and ignored by the library there | `unifiedpush.rs` (control: the switch honoured when not set) |
| The distributor's server reads the wake or the code | RFC 8291 to the app's keys; the plaintext is one constant byte or the 16-byte code | `unifiedpush.rs`, `antenna-cli --test push` (the fake push server decrypts with the receiver's key and gets exactly `0x01` and the code) |
| A dead endpoint keeps being posted to | 404 or 410 is `gone`: the mailbox drops the target | `unifiedpush.rs` (control: 410 not treated as gone) |
| A device floods distributors through the gateway | the per-device merging and daily cap of §18.1, at most 2 posts per device and 64 in all in flight | `unifiedpush.rs` (control: no per-device limit) |
| The log tells whose phone is woken | no endpoint, key or code is logged | `logs.rs` (control: the endpoint logged) |

## 19. The Notification Service Extension, M3a and M3b: what it covers and how it is tested

`crates/antenna-core/src/extension.rs` (D-164) is what the iPhone's Notification Service Extension
(`apps/antenna_desktop/ios/AntennaNotify`) runs for every wake, through `antenna_nse_run` of `crates/antenna-mobile`;
**experimental**. Under the data folder's lock (`data_lock`), the root key from the device slot under the keychain's
device key, one `get` of every mailbox (`wait = 0`), every new blob spooled durably (`mailbox/spool.rs`) before its
`ack`, then the texts to the person decrypted and committed (`linksync::Via::Extension`), everything else left in the
spool for the app's session, which processes it when it opens (`Session::mbx_drain_spool`). The app parks its node in
the background (`node/park.rs`) so that the extension can take the lock and iOS can suspend the app. Tests:
`cargo test -p antenna-cli --test extension`, `cargo test -p antenna-mobile`, the unit tests of `keystore::slots`,
`mailbox::spool` and `extension`, `test/widget/park_test.dart`.

**The history apart (D-164, amended 2026-12-06).** On an iPhone the node's store is two SQLCipher files
(`store::split`): the receive store (links, ratchets, mailboxes, contacts, groups) and the history (messages and what
hangs on them), under a key derived from the root key. The device slot (after first unlock) seals only the receive
store's keys; the root key is sealed under the keychain's unlock key, which iOS gives only while the phone is unlocked
(`unlockslot.cbor`). While the phone is locked the extension opens the receive store alone
(`linksync::Via::ExtensionLocked`): it spools, acknowledges and reads each new blob for its notification in a
transaction it always rolls back, and the blob waits in the spool; the first run with the phone unlocked, or the app,
commits it. A call answered on the lock screen (D-217) runs on the receive store alone (`node/locked.rs`).

### 19.1. Threat → protection in the code → test

| Threat | What the code does | Test (negative control seen failing) |
| --- | --- | --- |
| Two processes advance one ratchet (the app and the extension, or two extensions) | The extension works only with the data folder's lock, taken without waiting; the app holds it in the front and gives it up only after its node is parked and its database closed | `extension::while_the_app_holds_the_folder_the_extension_touches_nothing` (control: no lock) |
| A message is lost when iOS kills the extension | A blob is acknowledged only after its spool entry is written, `fsync`ed, renamed and its folder `fsync`ed; it leaves the spool only once committed, refused for good or not this node's | `extension::an_extension_killed_midway_loses_nothing_and_delivers_once` (control: the `ack` before the spool's write) |
| A message is delivered or notified twice (a blob read again after a kill, or by the app's own reader) | One entry per (server, mailbox, `seq`); the ratchet and the history take a duplicate as a duplicate; a deferred blob's notice only in the run that spooled it | the same test, `spool::tests::the_same_blob_is_one_entry` (control: a random part in the entry's name); `extension::a_photo_waits_in_the_spool_for_the_app` (once only) |
| A contact below level 3 is shown (SPEC §13) | The core decides the notice: no name, no text, no grouping below level 3, whatever the owner chose | `extension::a_level_two_contact_gets_no_preview`, `extension::tests::below_level_three_a_notification_says_nothing` (control: the level check off) |
| The extension does work only the app's session can finish (files, summaries, divergences, agents) | Only a text to the person is committed; anything else is rolled back and waits in the spool, processed when the app opens and before it reads any mailbox | `extension::a_photo_waits_in_the_spool_for_the_app` |
| The database key without the owner | The device slot opens only with the keychain's key, which iOS gives out after the first unlock since the phone started, and only for the keystore it was made for; Lock removes it | `keystore::slots::tests::the_device_slot_opens_only_with_its_key_and_keystore_and_goes_when_removed` (control: removal a no-op); `antenna-mobile` `a_parked_node_gives_the_folder_up_and_comes_back_under_the_same_session` |
| A seized phone, unlocked once since it started, gives the history (a forensic extraction of what the keychain and the files hold after first unlock) | The device slot seals only the receive store's keys; the history is a file of its own under a key only the root key gives, and the root key is sealed under the unlock key, which iOS gives only while the phone is unlocked; while locked the extension keeps nothing, so the spool holds only what arrived since the last unlocked run | `extension::the_extension_cannot_open_the_history_while_the_phone_is_locked` (control: the device slot sealing the history's key in place of the fingerprint), `keystore::slots::tests::a_split_stores_device_slot_never_gives_the_root_key`, `store::split::tests::without_the_history_nothing_of_it_is_ever_committed` (control: no commit hook) |
| A message is lost while the history is closed | Nothing that belongs to the history is committed without it: the receive-only store has the history's tables as empty temporary tables in memory, and its commit hook rolls back any transaction that wrote one of them; the blob stays in the spool until a run with the history commits it | `store::split::tests::without_the_history_nothing_of_it_is_ever_committed`, `extension::the_extension_cannot_open_the_history_while_the_phone_is_locked` |
| The split loses or tears the history (iOS ends the app mid-way, or a ratchet step is kept without its message) | One transaction over both files moves the history (SQLite's multi-file commit, both files on rollback journals); the old file is replaced only after the copy is checked; a kill at any step leaves a store that opens with everything | `store::split::tests::a_kill_at_any_step_of_the_split_leaves_a_store_that_opens_with_all_its_history` (control: an interrupted split not finished at the next open), `store::split::tests::a_transaction_over_both_files_is_all_or_nothing` (a child process killed 25 times mid-commit) |
| iOS ends the suspended app (`0xdead10cc`) because it holds a lock in the shared container | The park closes the database connection itself (`Db::close`) and the app releases the data lock under a background task | the same `antenna-mobile` test checks no file of the database is open while parked (control: no `Db::close`) |
| The spool leaks a capability | Entries name a mailbox by a hash of its read capability; blobs stay under the outer layer | `spool::tests::entries_come_in_order_and_hold_no_capability` |
| A contact's photo reaches the lock screen where the name may not (the owner's "nothing", or a level that never names), or a photo nobody checked is decoded | A notice carries the contact's picture only when it names them; a photo only once the app's check passed (the JPEG made from the rebuilt pixels, never the bytes sent) and only from trust level 2, otherwise a drawn id or nothing | `extension::tests::a_notice_that_names_the_contact_carries_their_picture_once` (control: the name check off), `pictures::tests::a_notification_gets_the_checked_photo_or_the_drawn_id_and_never_the_sent_bytes` (controls: the state check off, the trust check off) |

### 19.2. The sender's picture (communication notifications)

A message notification shows the contact as iMessage, Signal and WhatsApp show theirs on iOS 15 and later: their
picture large with Antenna's icon small in its corner, and their name as the title. Each notice that names its contact
(trust level 2 and above with the owner's "name and message" or "name only", and the calls and wakes of close and
family) carries their own picture (`Notice::picture`): `picture`, the id of a photo in the report's `pictures` (the
JPEG the node made from the rebuilt pixels after the check, at most 64 KB, in base64 and once per contact however many
messages came), or `drawn`, a drawn picture's id the app draws from its own assets
(`assets/avatars/<set>/<animal>-512.webp`). A photo still waiting for its check (the app checks contacts' photos when
it shows them) gives no picture: the extension cannot run the sandbox. A notice without the name carries no picture
either (D-184). Older extensions ignore both keys.

The extension (`AntennaSender` in `NotificationService.swift`) makes an `INSendMessageIntent` from the contact (an
`INPerson` with the name, the picture as `INImage` and the notice's thread as its handle and the conversation's ID, the
same as `threadIdentifier`: a hash of the link, never the link), hands back `content.updating(from:)` and donates the
incoming `INInteraction`. iOS accepts the update only when the app is signed with
`com.apple.developer.usernotifications.communication`, which `ANTENNA_COMMUNICATION=1 ios/archive.sh` adds once the App
ID has the "Communication Notifications" capability and the App Store profile was made after it. Without it the update
throws, nothing is donated, and the notification is the plain one as before. The app's Info.plist lists
`INSendMessageIntent` in `NSUserActivityTypes` and the extension's in `NSExtensionAttributes` / `IntentsSupported`; the
app does not claim to handle the intent itself (that would be Siri's in-app intents). Group messages never reach the
extension as notices, so every such notification is one-to-one.

### 19.3. Not covered yet

- A push to a real iPhone (the APNs key, the App ID and app group in the developer account) and the latency goals of
  §11; the extension on a device under iOS's real limits. The memory was measured with the probe on a Mac (D-164).
- The level 3+ summary that follows reading at the app (`mbx_after_read`) is not written by the extension: the contact's
  queue empties at the next summary, reply or meeting.
- A wake that finds nothing new (the app or an earlier run read it) still shows "New message": hiding it needs the
  filtering entitlement (Q-M11).

