<!-- SPDX-License-Identifier: Apache-2.0 -->
# The username directory: the `directory` role of `antenna-server`

**Status:** built and tested as a role of the local test server (2026-11-30, D-171, **experimental**, off unless
started with `--directory`). Implements `docs/proposals/CONTACTS.md` §7; the formats are `antenna_proto::directory`
(Apache-2.0), the server is `crates/antenna-server/src/directory.rs`. The client in the daemon (lookup, publish,
delete) is a separate piece of CONTACTS §11 item 2.

A person may publish an `@name`. The name points to their *address invite* (CONTACTS §4.1): a long-lived endpoint key
`ek_U`, its secret `s_U` and the relay it listens on. Anyone who types the exact name gets that record, pairs with the
address and lands in the person's message requests (CONTACTS §6). The record is signed by `ek_U` itself, so the
directory can refuse or answer stale but cannot forge a record, and a key from it starts **not verified** (CONTACTS §3).

## 1. Names

`normalize_name` (`antenna_proto::directory`) is the one definition, used by the server and by clients:

- one leading `@` is removed, ASCII letters are lower-cased; then 5…32 characters of `[a-z0-9_]`, starting with a
  letter, no `__`, not ending in `_`;
- only ASCII is lower-cased: Unicode case mapping would turn look-alikes into real names (the Kelvin sign `K`, U+212A,
  lower-cases to the ASCII `k`), so any non-ASCII character is refused;
- reserved: the list `RESERVED` in the module (`admin`, `support`, `security`, `official`, `noreply`, `verify`, …), and
  **every name containing `antenna`** (`antenna_support`, `theantennateam`), so the product's name cannot be worn by an
  impersonator.

The path of a request carries the name in any case and with or without `@`; the server normalizes it. A record carries
it in canonical form only.

## 2. The API (`/dir/v1/`)

HTTPS on the mailbox's listener (TLS 1.3, `X25519MLKEM768` only, the same certificate and pin, D-148), bodies in
CBOR. Every record and request is **canonical CBOR** (a map with text keys in the order below, definite lengths, the
shortest integers) and is accepted only when it encodes back to the same bytes, so one record has exactly one
encoding; unknown fields, missing fields, wrong sizes and trailing bytes are `bad_request`.

```cddl
; GET /dir/v1/info
dir-info = {
  "v": [+ uint],                                         ; [1]
  "pow": { "bits": uint, "lookup_bits": uint, "challenge": bstr .size 32, "valid_s": uint },
  "limits": { "lookups_free_minute": uint, "lookups_free_hour": uint, "lookups_max_hour": uint,
              "creates_day": uint, "hold_days": uint },
}

dir-record = {                                           ; ≤ 768 bytes
  "v": 1, "name": tstr, "endpoint": bstr .size 32, "secret": bstr .size 32,
  "relay": tstr,                                         ; http(s) URL, ≤ 512 bytes, no userinfo or fragment
  "seq": uint,                                           ; ≤ 2^63 − 1; higher with every change of this key
  "created": uint,                                       ; unix seconds when this version was signed
}
signed-record = { "record": bstr, "sig": bstr .size 64 } ; Ed25519(endpoint) over "x/dir/v1/record" ‖ record

; PUT /dir/v1/name/<name>   (body ≤ 1024 bytes)
dir-put = { "req": bstr, ? "pow": { "challenge": bstr .size 32, "nonce": uint } }   ; req = CBOR(signed-record)
; answer: { "ok": true }

; DELETE /dir/v1/name/<name>   (body ≤ 128 bytes)
dir-delete = { "seq": uint, "sig": bstr .size 64 }       ; Ed25519(stored endpoint) over "x/dir/v1/delete" ‖ name ‖ u64be(seq)
; answer: { "ok": true }

; GET /dir/v1/name/<name>: both answers are exactly 1024 bytes, status lines "200 Lookup" / "404 Lookup"
lookup-hit  = { "signed": signed-record, "pad": bstr }   ; 200
lookup-miss = { "error": "unknown", "pad": bstr }        ; 404
; past the client's free lookups the request carries the header
;   antenna-pow: base64url-nopad(CBOR(lookup-pow))
lookup-pow = { "challenge": bstr .size 32, "nonce": uint, "salt": bstr .size 16 }

; The public profile of a name (D-207; experimental): who its owner says they are, signed by the record's key
dir-profile = {                                          ; ≤ 25,600 bytes
  "v": 1, "name": tstr,                                  ; the record's name, canonical
  ? "display": tstr,                                     ; 1…64 bytes, D-185's rules (no control or bidi characters)
  "kind": "person" / "agent",                            ; "agent": a service node (D-180)
  ? "drawn": tstr,                                       ; a drawn picture's id (`set1/fox`), never with "picture"
  ? "picture": bstr,                                     ; a baseline JPEG, 1…24,576 bytes, about 256 px
  "seq": uint,                                           ; ≤ 2^63 − 1; higher with every change, deletions included
  "created": uint,                                       ; unix seconds when this version was signed
}
signed-profile = { "profile": bstr, "sig": bstr .size 64 }  ; Ed25519(ek_U) over "x/dir/v1/profile" ‖ profile

; PUT /dir/v1/profile/<name>   (body ≤ 25,728 bytes): signed-profile
; DELETE /dir/v1/profile/<name>   (body ≤ 128 bytes): dir-delete, signed over
;   "x/dir/v1/profile-delete" ‖ name ‖ u64be(seq)
; answer: { "ok": true }

; GET /dir/v1/profile/<name>: both answers are exactly 26,624 bytes, status lines "200 Lookup" / "404 Lookup"
profile-hit  = { "signed": signed-profile, "pad": bstr }
profile-miss = { "error": "unknown", "pad": bstr }       ; no profile, or its owner took it down
```

The proof of work is MAILBOX §5.2 with its own label and key: `digest = H("x/dir/v1/pow" ‖ challenge ‖ H(req) ‖
u64be(nonce))` over the transmitted bytes of `req`, at least 18 bits, the challenge from `dir-info` (a mailbox's proof
never counts here, nor the other way round).

A lookup past the client's free ones (§3) carries a lighter proof under the same key and challenge: `digest =
H("x/dir/v1/lookup-pow" ‖ challenge ‖ H(salt ‖ name) ‖ u64be(nonce))` with at least `lookup_bits` (16) leading zero
bits, `name` the canonical name and `salt` 16 random bytes of the client's choice (two lookups of one name are two
proofs). About 2^16 SHA-256, a quarter of a new name's 18 bits: well under a second on a phone. A proof is spent once.

Errors are `{ "error": code }`: 400 `bad_request` (also an invalid or reserved name, a record whose name is not the
path's, `created` out of range), 403 `pow_required` / `pow_invalid` / `bad_signature`, 404 `unknown` (a `DELETE` of a
name without a record; also `pow_required` and `pow_invalid` for a lookup past the free ones), 409 `taken` / `stale`, 413 `too_large`, 429 `rate_limited` with `Retry-After`, 503 `busy`.

**Test vector** (`antenna_proto::directory::tests::record_vector`): the record `{v: 1, name: "alice_01", endpoint:
0x11×32, secret: 0x22×32, relay: "https://relay.example.com./", seq: 7, created: 1800000000}` encodes to

```
a7617601646e616d6568616c6963655f303168656e64706f696e74582011111111111111111111111111111111111111111111111111111111
1111111166736563726574582022222222222222222222222222222222222222222222222222222222222222226572656c6179781b68747470
733a2f2f72656c61792e6578616d706c652e636f6d2e2f637365710767637265617465641a6b49d200
```

and is signed as `"x/dir/v1/record"` followed by exactly those bytes; `delete_signing_bytes("alice_01", 8)` is
`782f6469722f76312f64656c657465616c6963655f30310000000000000008`.

**The profile** (D-207) is the name owner's own word, display only: the client checks its signature under the
endpoint key of the record it already checked and never treats it as an identity. A profile's picture is never shown
as served: the looking node checks it like a contact's photo (a computer's check worker) or, on a phone, decodes only
a JPEG of at most 24 KiB declaring at most 256 × 256 pixels and makes it again from the pixels
(`antenna_files::picture::remake_small_jpeg`, D-207's amendment of D-158). An older server answers `profile/` with a
plain 404 (`not_found`): the person then shows as their `@name`.

## 3. What the server enforces

| Request | Rule | Answer otherwise |
| --- | --- | --- |
| Any `PUT` | The signature verifies under `record.endpoint` (`ed25519-dalek` `verify_strict`); `normalize_name(path) = record.name`; `created` within the last day and at most 10 minutes ahead of the server's clock | `bad_signature`, `bad_request` |
| Update (the name has a record of this key) | `seq` higher than the stored one; no proof of work | `stale` |
| Create (no record under the name) | The name has no record of another key and is not held for another key; `seq` higher than any the server still knows for this key (its record and its holds); a fresh proof of work; at most 3 names a day per client; the store below its size limit | `taken`, `stale`, `pow_required`/`pow_invalid`, `rate_limited`, `busy` |
| Create while the key has a record under another name | One record per key: the old record goes and its name is **held** for the key | — |
| `DELETE` | The signature of the stored record's key over the name and `seq`; `seq` higher than the record's; the name is then held for the key | `bad_signature`, `stale`, `unknown` |
| Held name | Only the key it is held for may take it again (with a higher `seq` and a proof of work); held through the 14th day after the removal, then free | `taken` |
| Profile `PUT` (D-207) | The name has a record; the signature verifies under that record's endpoint key; the profile's name is the path's; the fields keep their rules; `created` within the last day, at most 10 minutes ahead, and not before the name's current record's `created`; `seq` higher than the stored profile's (a taken-down one's too); at most 30 profile writes per client per hour; a new profile only while fewer than `max_profiles` (1,000,000) names have one. No proof of work, as for an update | `unknown`, `bad_signature`, `bad_request`, `stale`, `rate_limited`, `busy` |
| Profile `DELETE` | The signature of the name's record key over `"x/dir/v1/profile-delete" ‖ name ‖ u64be(seq)`; `seq` higher than the stored profile's; counted with the writes. The `seq` stays, the bytes go | `unknown`, `bad_signature`, `stale`, `rate_limited` |
| A name removed, re-keyed or moved to another name of its key | Its profile is deleted with it | — |
| `GET` | Exact match after `normalize_name`. Per client: 20 lookups a minute and 120 an hour free; beyond them each lookup carries a valid, unspent lookup proof for this name; at most 600 lookups an hour of any kind. A hit and a miss are padded to 1024 bytes; every answer, the refusals included, is sent no sooner than 20 ms after the request arrived. A profile's `GET` is counted the same way (one more lookup) and padded to 26,624 bytes | `pow_required`, `pow_invalid`, `rate_limited` (the ceiling), `bad_request` |

A client is its IPv4 address, or the /56 of its IPv6 address, the mailbox's IPv6 prefix (`limits::directory_client`;
the PROXY v2 header's address behind the front, D-161): a carrier NAT's /24 holds many unrelated people, so each IPv4
address counts on its own, and a network routed an IPv6 /48 is 256 clients, not 65,536 /64s. The counters live in
memory only and end with their window. The ceiling counts only lookups that are answered
(free, or with a valid proof): one refused for want of a proof costs its sender nothing and is not counted, so it
cannot use up the lookups of everyone behind the same prefix.

**Why `created` must be fresh.** A record's `seq` protects against a replay only while the server remembers the key.
After a name is deleted and its hold has ended, the server forgets the key; an old record of it, replayed, would bring
the name back. A record is accepted only within a day of being signed, so such a replay fails; within the 14 days the
hold keeps the key's last `seq`. Clients keep `seq` increasing per key forever (the daemon stores it).

## 4. What the server keeps

| What | Where | How long |
| --- | --- | --- |
| A published record: the name, the endpoint key, its `seq`, the `signed-record` bytes as signed | `mailbox.sqlite`, table `dir_name` | Until the key replaces or deletes it |
| A name's profile (D-207): the name, its `seq`, the `signed-profile` bytes as signed (none after its owner took it down) | `dir_profile` | Until its key replaces or takes it down (the `seq` stays), or the name's record goes |
| A held name: the name, the key, the last `seq`, the last day of the hold | `dir_hold` | 14 days (the whole day of the end), then removed with the page overwritten |
| A short QR code's record (§8): its ID, the signed record (an invite's endpoint key, relay, expiry) | memory only | Until its expiry (at most 30 minutes); a restart forgets all |
| Lookup and creation counters by client | memory | Their window (a minute, an hour, a day) |
| The proof-of-work key | memory | The process |

Not kept anywhere: who published or fetched which short QR code record, who looked up which name or profile, when a record was published (only the signer's own `created` inside the
record), client addresses, access logs. The log has the operation (`dir-info`, `dir-name`, `dir-qr`, `dir-card`,
`dir-profile`) and an error code at most;
`crates/antenna-server/tests/logs.rs` runs the binary at `trace` through a whole directory round and searches its
stderr for the names, keys, signatures and the client's address.

## 5. Threat → protection in the code → test

CONTACTS §7.4 refined with what is built. Tests: `cargo test -p antenna-server --test directory --test profile --test logs`, the unit
tests of `antenna_proto::directory`, `antenna_server::pow` and `antenna_server::store`. Negative controls (the
protection disabled once, the test seen failing) in brackets.

| Threat | Protection | Test |
| --- | --- | --- |
| Enumeration of names | Exact match only; 20/minute and 120/hour free per client, then a proof of work per lookup, at most 600/hour; 5+ characters; nothing to list | `the_default_limits_give_twenty_free_lookups_a_minute` (21st free lookup: free limiter off), `free_lookups_then_a_proof_of_work_then_the_ceiling` (the proof not asked for past the free ones; the ceiling off), `a_lookup_proof_must_be_valid_unspent_and_for_this_name` (the proof's check skipped) |
| Many people behind one carrier-grade NAT share an IPv4 address and run out of lookups | Past the free lookups a lookup is answered for a light proof of work instead of refused; only the hard ceiling refuses | `free_lookups_then_a_proof_of_work_then_the_ceiling` |
| One network acts as many clients: a routed IPv6 /48 is 65,536 /64s | Every per-client limit (lookups, names per day, profile writes, QR records) counts an IPv6 client by its /56, the mailbox's prefix; an IPv4 client stays its own address | `addresses_in_one_slash_56_share_one_lookup_budget` (failed on the server before the fix: a third /64 of the /56 got free lookups; control: keyed by /64 again), `behind_the_front_each_client_keeps_its_own_lookups` (two IPv4 addresses of one /24 are two clients), `limits::tests::a_directory_client_is_an_ipv4_address_or_an_ipv6_slash_56` |
| A stranger behind the same prefix uses up its lookups with requests that did no work | The ceiling counts only answered lookups; refusals for a missing, malformed, wrong-name or spent proof are not counted, and a proof is spent only once the ceiling admits it | `lookups_without_valid_work_do_not_spend_the_ceiling` (control: the ceiling counted before the proof) |
| A network observer tells a hit from a miss by size or time | Both bodies 1024 bytes; status lines of one length (`200 Lookup`, `404 Lookup`); every lookup answer, the proof-of-work refusals included, sent after the same 20 ms floor; a proof is asked for before the store is read, so the refusal does not depend on the name | `a_hit_and_a_miss_are_the_same_size_and_take_the_floor` (raw HTTP/1.1 bytes; the reason phrase back to the default), `past_the_free_lookups_a_hit_and_a_miss_still_look_the_same` (the floor off on refusals), `antenna_proto::directory::tests::a_hit_and_a_miss_have_the_same_size` |
| A forged record (someone else's key in it) | `verify_strict` under `record.endpoint` | `a_name_belongs_to_its_key_…` (signature check off) |
| A name re-pointed by a different key | A name with another key's record or hold is `taken` | `a_name_belongs_to_its_key_…` (the record check off; the hold check off) |
| A replayed old record or delete | `seq` strictly higher than the key's last known (record and holds); `created` within a day | `a_name_is_created_found_updated_and_deleted` (seq check off), `one_record_per_key_…`, `reserved_invalid_and_malformed_…` (freshness off) |
| Someone else deletes a name | `DELETE` signed by the stored record's key | `a_name_belongs_to_its_key_…` (delete signature check off) |
| Squatting, mass creation | A proof of work per new name (bound to the record's bytes and a 10-minute window, its own label); 3 names a day per client (counted after the proof); the reserved list and names containing `antenna`; one record per key | `reserved_invalid_and_malformed_…` (proof check off; a mailbox-label proof refused), `names_created_are_limited_per_client_per_day` (cap off), `pow::tests::a_proof_for_one_label_…` |
| A freed name grabbed at once to impersonate | Held 14 days for its key, then free | `a_name_belongs_to_its_key_…` (hold check off) |
| Look-alike names | ASCII only, lower-cased ASCII only (no Unicode folding) | `antenna_proto::directory::tests::bad_names_are_refused` |
| Malformed or oversized input | Bodies capped before reading; canonical CBOR only, trailing bytes refused at both layers | `reserved_invalid_and_malformed_…` (trailing check off), `antenna_proto::directory::tests::decoding_is_strict` |
| The log tells who looked up whom | No name, key, signature or address in any log line; routes logged as two fixed words | `logs::the_server_writes_no_client_address_capability_or_blob` (a lookup's path logged at `trace`) |
| A forged profile: someone else's name, picture or "agent" shown for a name (D-207) | `verify_strict` under the stored record's key, by the server and again by the looking node under the record it checked; the labels of a profile, a record, a card and their deletions differ | `profile::a_profile_belongs_to_the_names_key` (another key's signature, another name's profile under the path, the record's label, the name's delete signature: the signature check off), `antenna_proto::dir_profile::tests::signing_bytes_are_domain_separated` |
| A replayed old profile: one the owner replaced, took down, or published before the name was removed and taken again | `seq` above the stored one, kept after a take-down; `created` within a day and not before the name's current record | `profile::a_profile_is_published_served_updated_and_taken_down` (seq check off), `profile::a_profile_goes_with_its_name_and_an_old_one_does_not_come_back` (the record-age check off) |
| A profile outliving its name, or shown for the name's next owner | Deleted with the record (removed, re-keyed, moved) | the same test, `store::tests::a_profile_goes_with_its_name` |
| A stranger's picture attacks the decoder of the looking node | Never passed on as served: a computer's check worker, as a contact's photo; on a phone (no worker) only a JPEG ≤ 24 KiB declaring ≤ 256 × 256 pixels, refused from its header before decoding, the pure-Rust decoder under a 4 MiB allocation cap, a panic a refusal, then made again from the pixels; the window gets only that JPEG | `antenna_files::picture::tests::small_jpegs_are_remade_within_their_limits` (more pixels declared, a decompression bomb, too many bytes, a PNG: the size check off), `antenna-cli --test contacts a_name_shows_its_owners_name_and_picture_unless_turned_off` (no metadata text in what Bob's window gets) |
| A display name that reorders the text around it, or a picture in a profile too large for the server | D-185's rules (no control or bidi characters, ≤ 64 bytes); ≤ 24 KiB picture, ≤ 25,728-byte body read before parsing | `profile::malformed_and_oversized_profiles_are_refused`, `antenna_proto::dir_profile::tests::the_fields_keep_their_rules` |
| A profile lookup tells an observer whether the person shows a picture | Hit and miss 26,624 bytes each, `200 Lookup` / `404 Lookup`, the same floor; counted as a lookup (no free enumeration of profiles) | `profile::a_profile_lookup_is_a_lookup_and_a_hit_looks_like_a_miss` (the padding off) |
| Profiles fill the server | No proof of work (the name paid one), but 30 writes per client per hour and at most `max_profiles` names with one, then `busy` | `profile::profile_writes_are_limited_per_client_and_profiles_are_bounded` (the cap off) |
| The owner does not want strangers to see their face | The switch "Show my photo and name to people who find me by @username" (on by default, D-207); off takes the profile down at once with a signed `DELETE` | `antenna-cli --test contacts a_name_shows_its_owners_name_and_picture_unless_turned_off` |
| A malicious directory | It can refuse, answer stale or swap the record: a swap gives the MITM of CONTACTS §3.1, caught by comparing the code (§5); it learns which names are looked up from which address | — (the client's checks; CONTACTS §3) |
| A stolen phone changes the name | The owner session is needed (CONTROL §41) | — (the daemon's) |

## 6. Running it

`antenna-server --directory` adds the role on the mailbox's listener and store; the ready line names its URL in
`directory`, and the mailbox's `info` lists `directory` among the roles. On the edge server it runs in the mailbox's
process: `MAILBOX_ARGS="--directory"` in `/etc/antenna-mailbox/mailbox.conf` (`packaging/mailbox/README.md`,
"Directory").

## 7. Where it differs from CONTACTS §7, and what is not built

- **Added:** `GET /dir/v1/info` (the proof-of-work challenge has to come from somewhere; the mailbox's challenge is
  under another key and label); the `PUT` body wraps the signed record as `{req, pow}` like the mailbox's `create`, so
  the proof covers the transmitted bytes; lookup answers carry `pad`; a lookup past the free ones carries a
  proof in the `antenna-pow` header; `created` must be within a day of the server's
  clock (§3, replays after a hold ends); names containing `antenna` are reserved.
- **Built since:** the client in the daemon (`crates/antenna-core/src/contacts/directory.rs`: lookup, publish,
  delete, the proof of work; the `username_*` control requests of CONTROL §41). It uses
  `https://sync.antennachat.com/dir/v1/` (the default mailbox server, D-162) unless `antennad --directory <url>`
  names another. A server that answers without the role is told apart from an unreachable one
  (`directory_not_served`).
- **Fixed (2026-12-01):** the built-in URL was `https://edge.antennachat.org/dir/v1/`, the call relay's own name,
  where the front answers HTTPS itself: no `@name` could work, and the phone said to check the internet connection.
- **Built since (2026-12-02, D-207):** the public profile of a name (§2, §3): the owner's own name, kind and picture,
  signed by the name's key, published by the daemon with the record and on every change, shown by "Find by username"
  before adding; a switch takes it down.
- **Not built:** a `held_until` answer from the server (the daemon knows when it removed a name); listing a
  directory in the mailbox's `--check`.
- **Changed (2026-11-30):** CONTACTS §7.3 first had 10 lookups a minute and 30 an hour, refused
  beyond. A client is one IPv4 address, and mobile carriers put many people behind one, so that would refuse real
  people: now 20 a minute and 120 an hour are free, then a lookup costs a light proof of work, up to 600 an hour.
  The proof travels in a header (`antenna-pow`) because a `GET` has no body.

## 8. Address cards (D-190, experimental)

A name can carry an *address card* (`antenna_proto::request`, PROTOCOL §29.8): the libsignal prekeys of the name's
address and its request inbox, so that someone who adds the name writes first through the server while the person's
phone sleeps.

```cddl
; PUT /dir/v1/card/<name>   (body ≤ 3072 bytes): signed-card, signed by the name's record key ek_U
signed-card = { "card": bstr, "sig": bstr .size 64 }   ; Ed25519(ek_U) over "x/dir/v1/card" ‖ card
; answer: { "ok": true }

; GET /dir/v1/card/<name>: both answers are exactly 3072 bytes, status lines "200 Lookup" / "404 Lookup"
card-hit  = { "signed": signed-card, "pad": bstr }
card-miss = { "error": "unknown", "pad": bstr }
```

| Request | Rule | Answer otherwise |
| --- | --- | --- |
| `PUT` | The name has a record; the signature verifies under that record's endpoint key; the card's name is the path's; `created` within the last day; `seq` higher than the stored card's. No proof of work: only the name's key signs one, and it paid for the name | `unknown`, `bad_signature`, `bad_request`, `stale` |
| `GET` | Counted as a lookup of §3 (the same free lookups, proof of work in `antenna-pow` and ceiling), after the same floor; a hit and a miss of the same size | as a lookup |
| A name removed, re-keyed or moved to another name of its key | Its card is deleted with it | — |

The server keeps the card's bytes as signed (`mailbox.sqlite`, table `dir_card`) until its key replaces it or the
name goes. A directory without this answers `card/` with a plain 404, and clients then add the name live. Tests:
`cargo test -p antenna-server --test inbox`.

## 9. Short QR code records (`/dir/v1/qr/`, D-192; experimental)

The directory also holds, for a few minutes, the records behind short QR codes (PROTOCOL §29.9): a `qr` invite's
endpoint key, relay and expiry, signed by that key, under its ID `F = SHA-256("x/qr/v1/id" ‖ record)[0..16]`. The QR
code carries `F` and a token; the scanner checks the record it gets against `F`, so the directory is not trusted
for the key here either. Formats: `antenna_proto::short_invite`; the server: `crates/antenna-server/src/qr_records.rs`.

```cddl
; PUT /dir/v1/qr/<F>   (F: 26 base32 characters, either case; body ≤ 768 bytes)
signed-qr = { "record": bstr, "sig": bstr .size 64 }     ; PROTOCOL §29.9
; answer: { "ok": true }

; GET /dir/v1/qr/<F>
; 200: the signed-qr bytes exactly as published (application/cbor)
; 404: { "error": "unknown" }   (no record, or it expired)
```

| Request | Rule | Answer otherwise |
| --- | --- | --- |
| `PUT` | Canonical CBOR; `F` in the path is the SHA-256 ID of the record's exact bytes; the record decodes (version 1, a relay URL); the signature verifies under `record.endpoint` (`verify_strict`); `now < expires ≤ now + 30 minutes`; at most 120 records per client per hour; at most 200,000 records held (expired ones are swept first). The same record again is accepted and changes nothing | `bad_request`, `bad_signature`, `rate_limited`, `busy` |
| `GET` | At most 60 lookups per client per minute and 600 per hour; a record past its expiry is not served | `rate_limited`, `bad_request` (a malformed ID), `unknown` |

No proof of work: a record lives minutes, costs the directory about 600 bytes of memory, and its ID cannot be
chosen; the per-client cap and the size cap bound the memory. No padding of the answers: the IDs are 128-bit
values nobody can guess, so a hit or a miss tells an observer nothing about a person.

**What the server learns.** That one address published a record and, minutes later, another fetched it: two
addresses met through a QR code. The relay of the invite sees the same two addresses connect. Records live in
memory only and are swept when they expire; no ID, key, relay or address is logged (`dir-qr` and an error code at
most).

| Threat | Protection | Test |
| --- | --- | --- |
| The directory answers another key for a code | The scanner's check of `F` over the record's bytes and of the signature (PROTOCOL §29.9) | `antenna_core::contacts::short_qr::tests` (a swapped record, a changed fingerprint, a bad signature, a record signed by another key), `antenna-cli` `contacts::a_short_qr_code_pairs_verified_and_refuses_what_does_not_match` (two lying directories) |
| A record put under someone else's ID | The ID must be the hash of the record | `directory::a_qr_record_is_served_as_published_until_it_expires` |
| A record naming a key its author does not hold | `verify_strict` under `record.endpoint` | the same test (`bad_signature`) |
| Records that never expire, filling memory | Expiry within 30 minutes; 120 per client (§3) per hour; 200,000 at most, then `busy`; swept by the role's sweep | the same test, `directory::qr_records_are_rate_limited_per_client`, `qr_records::tests::the_store_is_bounded_and_forgets_expired_records` |
| An expired record served | Not served past its expiry; the scanner also refuses it (10 minutes of skew) | the same tests; `short_qr::tests::an_expired_record_is_refused_and_skew_is_allowed` |
| The log tells who met whom | No ID, key, relay or address logged | `logs::the_server_writes_no_client_address_capability_or_blob` (the QR round of `directory_round`) |

A server without this route answers `404` with `not_found`; the daemon then shows the whole link (inviter) or refuses
with `qr_unreachable` (scanner). Deploying: the route comes with the `directory` role of a new `antenna-server`
build; nothing to configure.


## 10. The agent catalog (`/dir/v1/catalog`, D-205; experimental)

The agents a directory offers to the people who use it, by category: what the app's Agents tab shows (CONTROL §48).
It is one JSON file the operator keeps next to the server, `antenna-server --directory --catalog <file.json>`; the
schema and its checks are `antenna_proto::catalog` (Apache-2.0), the server's part
`crates/antenna-server/src/catalog.rs`.

```json
{"v": 1,
 "categories": [{"id": "assistant", "title": {"en": "Assistants", "de": "Assistenten"}}],
 "agents": [{"at": "demo_helper", "category": "assistant", "kind": "agent",
             "name": {"en": "Demo helper"}, "line": {"en": "One plain line"},
             "icon": "set1/owl", "listed": true}],
 "assistant_factory": "demo_factory",
 "assistant_prefix": "pa_"}
```

- `at`: the agent's `@name`, canonical (lower case, no `@`; the rules of §1, so no reserved name); unique.
  `category`: the `id` of one of `categories` (`[a-z0-9_-]{1,32}`, unique, in the order shown). `kind`: `agent`, or
  `assistant` (a personal assistant, pinned first among the person's own agents). `name` (required) and `line` (one
  plain line): maps of a language tag to a text of at most 120 characters with no control characters; a reader takes
  its language, then `en`, then any. `icon`: a drawn picture of the app's own set (`set1/owl`; the names
  `picture set` takes), initials when the app does not know it. `listed: false`: kept in the file but never
  served: the server drops it when it reads the file, since anyone may read the catalog (D-205 amended 2026-12-07).
  An assistant that serves one person is no catalog entry: the app finds it among the person's own agents by
  `assistant_prefix` or by its node's own word `service/1` (D-230, D-233), never through the public list.
  `assistant_factory` (optional): the `@name` that makes personal assistants; without it the app shows no "Create
  an assistant". `assistant_prefix` (optional, only with `assistant_factory`; `[a-z][a-z0-9_]{1,15}`): how the
  `@names` of the factory's assistants begin (D-208); the app counts a contact whose proven `@name` starts with it as
  a personal assistant in the person's own agents, under the contact's own name and picture, with no catalog entry of
  its own. It changes nothing about passwords. At most 32 categories, 200 agents, 64 KiB. Unknown fields are ignored.
- `GET /dir/v1/catalog` → `200`, `application/json`, `Cache-Control: max-age=300`: the catalog as checked (encoded
  again from what was read, so only the fields above). Served from memory; no rate limit beyond the listener's own,
  since it costs a copy of at most 64 KiB and says nothing about anyone. `{"v":1,"categories":[],"agents":[]}` without
  a file. Logged as `dir-catalog` at most.
- The file is read at start and again when its modification time or size changes (checked on each request). A file
  that does not pass the checks, is too large or disappears is logged as a warning and the last good copy stays
  served (the empty catalog when there was none).
- **What it decides.** The catalog names agents; their keys still come from the name's record (§2), checked as any
  lookup, and start unverified. The one thing it changes is the owner's password: a daemon adds an agent of the
  catalog *it fetched itself from its own directory*, at level 1–2 within an owner session, without asking for the
  password (CONTROL §48), and a name its factory has just sent in a message (D-205 amended); `assistant_prefix` only
  sorts the person's contacts. A directory that lists a name it should not can at most make that add one tap shorter, at
  the lowest people levels; it cannot point the name at another key.

Tests: `cargo test -p antenna-proto catalog`, `cargo test -p antenna-server catalog` and `--test directory
the_catalog_is_served_as_json_from_the_file_or_empty`, `cargo test -p antenna-cli --test contacts
catalog_agents_are_added_without_a_password`.
