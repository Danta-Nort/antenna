# TROUBLESHOOTING

Gotchas, workarounds, incompatibilities. Format: date · symptom · cause · fix.

## 2026-10-02 · Stage 0: stack gotchas (spikes `spikes/*`, details in `docs/STACK.md`)

### Build and environment
- **libsignal and spqr need `protoc`.** Both build.rs files call `prost_build::compile_protos`. Without `protobuf-compiler`
  the build fails. The build server has protoc 3.21.12.
- **libsignal as a git dependency.** `[patch.crates-io]` from the libsignal workspace (their `boring` fork) does not apply
  to us: patches only take effect in the root workspace. `libsignal-protocol` does not need boring and builds without it.
  Their `rust-toolchain` 1.98.1 is also ignored for a git dependency — we built with 1.99.0, all fine.
- **A spike inside the project tree.** Without its own `[workspace]` in the spike's `Cargo.toml`, cargo looks for the
  parent workspace and complains. Every spike has an empty `[workspace]`, and the root has `exclude = ["spikes"]`. The
  root `rust-toolchain.toml` applies to the spikes too — that is intended.
- **Size.** The shared `spikes/target` weighs 5.7 GB (debug) after all spikes. The `spike-combined` binary in debug is
  338 MB. The directory is in `.gitignore`.

### iroh 1.3
- **ProtocolHandler serves one bi-stream and hangs on the second.** If `accept` calls `accept_bi` once and then waits
  for `closed()`, nobody accepts the client's second `open_bi`: a 64 KiB echo hung until the timeout (we concluded that
  "the relay doesn't work"). Fix: a loop `while let Ok(..) = connection.accept_bi().await`.
- **`presets::N0` publishes addresses.** It contains PkarrPublisher, PkarrResolver and DnsAddressLookup with n0's servers.
  SPEC §4 needs `presets::Minimal` with an explicit `relay_mode`.
- **iroh's TLS is not post-quantum by default.** The default features give `tls-ring`, which has only X25519. PQ: the
  feature `tls-aws-lc-rs`, your own `CryptoProvider` with `kx_groups = [X25519MLKEM768, X25519]`, passed to
  `Builder::crypto_provider`.
- **PQ-only breaks the n0 relay.** With `kx_groups = [X25519MLKEM768]`, `endpoint.online()` never completes: TLS to
  the relay goes through the same provider, and the n0 relay does not support PQ. Fix: prefer-PQ mode (see above).
- **Relay+IP reveals all local addresses.** Even when dialing only by relay URL, iroh used hole punching and chose a path
  to the build server's Tailscale interface address. Levels 1–2 (the contact must not see the IP) need an endpoint with
  `clear_ip_transports()`.
- **Log noise in relay-only mode.** With `clear_ip_transports`, iroh logs DEBUG
  `failed to initiate NAT traversal: Not enough addresses` every 100 ms. Harmless, but keep this level out of the daemon's
  logs.
- **An accept-list over direct UDP is not "no response".** The client ID arrives only in TLS (raw public key in the
  certificate). `after_handshake` → `Reject` sends CONNECTION_CLOSE (403) after ServerHello has already gone out. A
  silent drop is possible only via the relay (`IncomingFilterOutcome::Ignore` on `IncomingAddr::Relay { endpoint_id }`).
- **`Incoming::decrypt().alpns()` is unreliable.** It is "best-effort" and does not parse a ClientHello spread over several
  Initial packets. In the spike it failed to parse even a paired client's classic ClientHello, and with a PQ share
  (1184 B) it never succeeded. A filter on a secret in ALPN is not viable.
- **ERROR "Endpoint dropped without calling `Endpoint::close`".** Always call `endpoint.close().await` or
  `router.shutdown().await` before drop.
- **The HandshakeData type.** To learn the negotiated group (`negotiated_key_exchange_group`) you need to downcast
  `conn.handshake_data()` to `noq::crypto::rustls::HandshakeData`, i.e. a direct dependency `noq = "=1.3.0"`
  (iroh does not re-export this type).
- **noq's version is not iroh's version (iroh 1.4).** iroh 1.4.1 depends on noq 1.4.0; there is no noq 1.4.1, so
  bumping both pins to the same number fails with "failed to select a version for `noq = \"=1.4.1\"`". Take noq's
  version from iroh's own dependency (`cargo tree -i noq`). Keep exactly one noq in the tree (`cargo tree -d`): a second
  version would make the `HandshakeData` downcast return `None`, and the TLS group would go unreported without an error.
- **The rustls advisory chain does not end at rustls.** Moving to iroh 1.4.1 brings rustls 0.23.46 (RUSTSEC-2026-0346…
  0349), but `cargo update -p iroh` leaves rustls-webpki 0.103.15 and webpki-roots/webpki-root-certs 1.0.9, which are
  still under RUSTSEC-2026-0381…0383. Update them explicitly: `cargo update -p rustls-webpki@0.103.15 -p webpki-roots -p
  webpki-root-certs`. Without `cargo audit` on the host, check the lock against a shallow clone of
  `rustsec/advisory-db` (the `[versions]` ranges of each advisory).
- **The rest of the advisory list for preview.11 (wasmtime, zip, ctutils, tokio).** wasmtime comes only through
  `yara-x`, whose `^45.0.3` requirement keeps it below every fixed line: `cargo update -p wasmtime` changes nothing,
  move `yara-x` to 1.22.1 (wasmtime/pulley 48.0.7, RUSTSEC-2026-0222…0379; the 0379 fix is 48.0.7, not 48.0.6). The
  eight wasmtime advisories are about WASI, the component model and Cranelift on aarch64, none of which the worker uses
  (core modules in Pulley, rules are ours), but the lock still has to be clean. zip 9 is a major release: `file_names()`
  now yields `ZipResult<Cow<str>>` (names are decoded on demand), so `.map(str::to_string)` stops compiling
  (`cdr.rs`, skip names that do not decode). The zip advisories (0367…0369) are about `extract()`, which we never call.
  ctutils 0.4.6 and tokio ≥ 1.53.3 come with `cargo update -p ctutils -p tokio`; from 1.53.3 tokio deprecates
  `AsyncFd::new` (0386), which would fail `clippy -D warnings` if we used it (we do not).

### iroh-blobs 0.103
- **Double store shutdown.** `Router::shutdown()` calls `BlobsProtocol::shutdown()`, which shuts the store down itself.
  A second `store.shutdown()` → `Oneshot recv error: Sender closed`. Call it once.
- **Corrupted data at the provider.** The provider's FsStore verifies data on read and resets the stream
  (`stream reset … error 3`). The receiver is left with a verified prefix; the blob is incomplete. The spike did not test
  the "malicious provider sends garbage" scenario.
- **The store keeps what we pass to it in plaintext.** So we send an already encrypted (STREAM) file through iroh-blobs;
  otherwise the quarantine would be unencrypted.

### libsignal / SPQR
- **There is no public API for "a session from my own secret".** The `Handshake` trait is `pub(crate)`;
  `initialize_*_session_record` accept only PQXDH parameters. Solution: bundles inside a verified channel (DECISIONS D-8).
- **Hidden aliases.** `AliceSignalProtocolParameters` / `BobSignalProtocolParameters` are `#[doc(hidden)]`, kept
  "for the transition period". Use `libsignal_protocol::pqxdh::{InitiatorParameters, RecipientParameters}` or
  `process_prekey_bundle`.
- **`Kyber1024` ≠ ML-KEM-1024.** `kem::KeyType::Kyber1024` is `libcrux_ml_kem::kyber1024`, pre-standard Kyber.
  FIPS 203 is `KeyType::MLKEM1024`, available only with the `mlkem1024` feature of `libsignal-protocol`.
- **How to see that SPQR works.** `SessionRecord::current_pq_state()` + `spqr::current_version()` →
  `NegotiationComplete(V1)`. The epoch number comes from the `SignalMessage::pq_ratchet()` header:
  `[version=1][epoch varint][index varint][type][chunk]` (spqr v1.6.0, `src/v1/chunked/states/serialize.rs`).
- **The first message is large.** `PreKeySignalMessage` is 1759 B (KEM ciphertext 1568 B). After that, 105 B for a short
  text. Session state is 2–6 KB; the SPQR part grows to ~4.8 KB.

### libcrux (hybrid KEM, ML-DSA)
- **libcrux-kem 0.0.9 + spqr do not compile in one tree.** `libcrux-ml-kem 0.0.10` with the features `incremental`
  (spqr) and `rand` (libcrux-kem, via `default-no-std`) fails: `unresolved import rand::RngCore / rand::TryRngCore`
  (`src/mlkem.rs:161, 372`). Already fixed in main (`cryspen/libcrux@c938b46`, `use ::rand::TryCryptoRng`), but not
  released. Patching only `libcrux-ml-kem` to main breaks `libcrux-kem 0.0.9`
  (`no associated function keygen/encaps/decaps for MlKem768`). Patching both builds, but with duplicates of every
  libcrux-* crate (registry + git). Reproduction: `spikes/combined/variants.sh`.
- **`PublicKey::decode(Algorithm::XWingKemDraft06, …)` panics on short input.** It does `bytes[0..1184]` without a length
  check. Check `len == 1216` before decode. `Ct::decode` on short input correctly returns `InvalidCiphertext`.
- **ML-KEM implicit rejection.** A tampered ciphertext (in the ML-KEM or the X25519 part) yields `Ok` with a different
  secret, not an error. Key confirmation (a MAC over the transcript) during pairing is mandatory.
- **`X25519MlKem768Draft00` is not a combiner.** It returns two separate secrets; gluing them together ourselves would be
  homemade cryptography. Use only X-Wing.
- **ML-DSA: the caller supplies the randomness.** `ml_dsa_65::generate_key_pair([u8; 32])`,
  `sign(.., randomness: [u8; 32])` — take it from the OS RNG. An ML-DSA-65 signature is 3309 B, the verification key
  1952 B.

### rmcp 3.5
- **`#[tool_handler]` without an argument** uses `Self::tool_router()`, and the `tool_router` field stays unused
  (warning). Write `#[tool_handler(router = self.tool_router)]`.
- **The default serverInfo is `{"name":"rmcp","version":"3.5.0"}`.** It reveals the implementation. Provide your own
  `get_info()`.
- **stdout is the protocol.** Any `println!` in a stdio server breaks JSON-RPC; logs go to stderr only.

### rusqlite + SQLCipher
- **SQLCipher writes errors to stderr.** Wrong key → `ERROR CORE sqlcipher_page_cipher: hmac check failed for pgno=1`.
  Per SPEC §13 logs are under our control: configure `PRAGMA cipher_log_level` / `cipher_log` or redirect them.
- **Raw key.** `PRAGMA key = "x'<64 hex>'"` — no PBKDF inside SQLCipher. With a string password SQLCipher runs its own
  PBKDF2 on every open.
- **The first build of vendored OpenSSL takes about 50 s** (perl + make). Needs `perl`.

### biscuit-auth 6
- **No holder-of-key.** Solved with a third-party block with PoP (DECISIONS D-11). A PoP block transplanted onto another
  token is rejected already at `append_third_party` (`error deserializing or verifying the token`).
- **Old dependencies.** `ed25519-dalek 2`, `curve25519-dalek 4`, `rand 0.8` — second copies next to the versions used by
  iroh and libsignal. Last release 2025-07-16. A future-incompat warning from `proc-macro-error2 v2.0.1`.
- **Path traversal is not the token's job.** `"../etc/passwd".starts_with("shared/")` is false, so the denial here is
  accidental. The daemon normalizes paths before calling the authorizer.

### Building the stack together (`spikes/combined`)
- 580 packages. Duplicate crypto crates: ed25519-dalek 2.2+3.0, curve25519-dalek 4.1+5.0,
  sha2 0.9+0.10+0.11, rand 0.8+0.9+0.10, rand_core 0.6+0.9+0.10, getrandom 0.2+0.3+0.4, digest 0.9+0.10+0.11,
  hmac 0.12+0.13, aes 0.8+0.9, signature 2+3. That means a larger audit surface and `cargo-deny multiple-versions` warnings.

---

## 2026-10-02 · v0.1, slice 1 "link": implementation gotchas (decision details in DECISIONS D-13…D-24)

### Pairing and QUIC
- **At the end of pairing both sides waited 5 s for each other.** Symptom: `pairing_ms` ≈ 5100 on a fast machine.
  Cause: both A (sent M8) and B (received M8) called `finish()` = "close sending and wait until the other side closes"
  with a 5 s timeout. Fix: whoever **received** the last message closes the connection immediately
  (`Chan::close_now`); whoever **sent** it waits for the close (so the last message is guaranteed to have arrived).
  Check: `cargo test -p x-cli --test link -- --nocapture` → `PAIRING: … pairing_ms A≈20 B≈110`.
- **`read_exact` is not cancel-safe.** You cannot wait for a frame from the peer and for owner input at the same time
  with `tokio::select!`: if the input wins, the partly read frame is lost and the stream desynchronizes. Fix: a separate
  pairing frame reader task puts complete messages into an `mpsc`, and `select!` waits on `mpsc::recv` (which is
  cancel-safe).
- **Pairing via relay took ~4 s.** Four endpoints (a pairwise and an ephemeral one on each side) waited for `online()` at
  the relay one after another (~1 s each). Fix: each side brings up both of its endpoints in parallel (`tokio::join!`).
- **A burned invite answers instantly over localhost but with a timeout over the relay.** Locally a closed UDP port
  produces ICMP and connect fails immediately; over the relay there is no answer, and `x join` waits for
  `--connect-timeout` (20 s by default). Tests use `--connect-timeout 5s`. Both outcomes are `invite_unavailable`.
- **While a pairing session is running, other connections to the invite would hang until timeout.** Fix: `accept()` runs
  in parallel with the session, and everything extra gets `Incoming::refuse()` — a refusal without a TLS handshake and
  without any crypto work.

### libsignal
- **`InMemSignalProtocolStore` is TOFU.** `is_trusted_identity` returns `true` for an unknown address. During pairing the
  contact's identity from the transcript is written with `save_identity` **before** any operations, so a substitution is
  rejected (`untrusted identity`, unit test `bundle_with_foreign_identity_is_rejected`). The database-backed store does
  not accept an unpinned key at all and does not allow a pinned one to be replaced (`DbIdentity::save_identity`).
- **libsignal addresses go into PreKey messages.** `message_encrypt` puts the (local, remote) pair into
  `PreKeySignalMessage` (address binding). The names on the two sides must mirror each other: `hex(link_id).a` on A and
  `.b` on B (PROTOCOL §10).
- **API v0.103.1:** `SignedPreKeyRecord::new` / `KyberPreKeyRecord::new` are methods of the `GenericSignedPreKey` trait
  (import the trait); `PublicKey::deserialize` and `calculate_signature` return `CurveError`, not
  `SignalProtocolError` — `?` into a function returning `SignalProtocolError` does not work, so we convert manually.
  `IdentityKeyPair` is `Copy` (clippy `clone_on_copy`).
- **An unacknowledged session ages out.** Until Alice gets a reply from Bob, all her messages are PreKey messages, the
  session counts as "unacknowledged", and after `MAX_UNACKNOWLEDGED_SESSION_AGE` it stops encrypting. That is why
  pairing has M8: A answers B with an encrypted `L_ACK ‖ TH`, and B's session is acknowledged before activation. After
  pairing, prekeys are not stored, and PreKey messages over the link are rejected (`NoPreKeys`).
- **How to see facts rather than code:** `x --json contacts` → `e2e.session_version` (from `SessionRecord`),
  `e2e.pq_ratchet` (`spqr::current_version` over `current_pq_state()`), `e2e.last_rx_version` and `last_rx_pq_len`
  (header of the last received message); `transport.last_kx_group` is `negotiated_key_exchange_group` from rustls. For
  SPQR to reach `NegotiationComplete(V1)`, messages must flow in both directions.

### Formats, serde, CBOR
- **`ciborium::from_reader` silently ignores trailing data.** `from_cbor` now reads through `&mut &[u8]` and rejects
  extra bytes (test `trailing_bytes_are_rejected`).
- **`#[serde(tag = "cmd", deny_unknown_fields)]` does not apply to unit variants.** `{"cmd":"lock","x":1}` was accepted.
  Fix: variants without fields are declared as `Lock {}`.
- **Message ID without CBOR canonicalization.** Exactly the transmitted `core` bytes are hashed (envelope =
  `{id, core, auth}`), so an independent implementation does not need to reproduce the CBOR key order (D-20).

### Daemon, files, tests
- **SQLite creates `-wal`/`-shm` with mode 0644.** The 0700 data directory protected them, but that is not enough on a
  multi-user machine. Fix: `xd` sets `umask 077` before opening anything; the test `crates/xd/tests/daemon.rs` checks
  that no file in the directory has group or other permissions.
- **`CARGO_BIN_EXE_<name>` exists only for binaries of your own package.** Integration tests in `x-cli` take `xd` from
  the same directory as `x`. That works with `cargo test` from the workspace root (the `xd` package has its own
  integration tests, so cargo builds the `xd` binary). For `cargo test -p x-cli` in a clean target, run
  `cargo build -p xd` first.
- **Unix socket path ≤ 108 bytes.** A deeply nested scratch directory is too long for `…/xd.sock`; tests create their
  directories with `tempfile` under `/tmp` (the equivalent of `mktemp`).
- **Dependency cryptography is slow in debug (-O0)** (Argon2id 64 MiB, ML-KEM, ML-DSA; in the spike, PQXDH in debug took
  33–39 ms). To keep tests fast, `[profile.dev.package."*"] opt-level = 2` was set in advance in the root
  `Cargo.toml` (our own code stays debug, with debug assertions). With it, `x init` (Argon2id 64 MiB, t = 3) ≈ 0.2 s.
  The variant without the profile was not measured in this slice.
- **Logs.** By default `XD_LOG=warn,x_core=info,xd=info`: libsignal INFO lines (addresses, base key) do not reach the log.
  Message text and keys are not logged anywhere; the `Debug` output of requests with a password/code and of the invite
  link is redacted.

## 2026-10-02 · Formal model of pairing (ProVerif, `formal/`): installation and modeling gotchas

### Installation without system packages
- **No OCaml, and we don't install system packages on the build host.** The opam 2.6.0 binary from GitHub releases →
  `~/.local/bin/opam`; `OPAMROOTISOK=1 opam init --bare --disable-sandboxing` (bubblewrap is not installed, and opam's
  sandbox does not work without it); `opam switch create pv ocaml-base-compiler.4.14.2` — about 4 minutes on
  16 cores. Everything lives in `~/.opam`.
- **`opam install proverif` pulls in `lablgtk` → GTK2 → system packages.** Build from source instead: `proverif2.05.tar.gz`
  (sha256 `4871f53c…eabc4`, matches opam), `./build -nointeract` — needs only `ocamlopt`, no ocamlfind and no GTK;
  the interactive simulator is not built and not needed. Binary: `~/.local/opt/proverif2.05/proverif`, symlink in
  `~/.local/bin/proverif`. To check: `proverif --help | head -1` → `Proverif 2.05`.

### Memory and time
- **The first version of the model ate 8 GB in 2 minutes and did not finish** (the build server had 5 GB left — the
  process was killed manually). Cause: a "weak SAS" with guessing over 7 fields, a TH of 9 arguments,
  `preciseActions = true` (names drag along all previous inputs). Fix: the TH fields are grouped
  (`th(pre, N_A, N_B, pp)`), guessing only over `N_A`/`N_B` (the argument why that suffices is in `formal/README.md`),
  `preciseActions = trueWithoutArgsInNames`. **Every ProVerif run only under `ulimit -v` and `timeout`** (this is what
  `formal/run.sh` does: 6 GB, 3600 s).
- **Every Diffie–Hellman equation multiplies the time.** PQXDH with DH1+DH2+KEM: query Q2 did not finish in 10 min and
  2 GB; with DH1+KEM the whole main scenario takes 1.5 min. The model keeps DH1 and ML-KEM: the omitted DH2–DH4 are only
  extra obstacles for the attacker, so what is proven also holds for full PQXDH (`formal/README.md`, "Assumptions"
  item 8). The ephemeral X25519 in TLS is modeled as a KEM (`dhpk`/`dhct`/`dhdec`) without an equation: with the
  equation, the `tls` scenario produced no result at all in 4 minutes (2.4 GB, stopped).
- **A revealed nonce inflates saturation.** The "no commitment" negative controls on the full model did not saturate in
  7 minutes (25 thousand clauses and growing): an attacker who knows `N_B` in advance keeps generating new guessing and
  key terms. With the processes pruned after the checked events (the controls don't need libsignal), the attack is found in
  0.3 s.
- **Don't kill runs with `pkill -f <pattern>` from the same shell command.** The pattern ("run.sh", "xargs -P") matches
  the command line of the shell itself — the shell kills itself (exit 144), and the rest of the command does not run.
  Kill by PID: `ps -C proverif -o pid=,args=`, then `kill <pid>`.

### ProVerif syntax and semantics
- **`*)` inside a comment closes it.** The comment "(functions forge_*)" produced a "Syntax error" on the next line.
  Do not write `*)` in comments, and `(*` only in pairs.
- **A destructor (`reduc`) cannot be used in a query** ("function sasOf is defined by "reduc"…"). A value that has to
  be compared in a query is passed as an event argument (`A_ShowSAS(t, code)`).
- **Output to a private channel is synchronous.** `out(voiceAB, code); P` blocks `P` until someone receives the message;
  this does not affect proofs, but ProVerif could not reconstruct the attack trace ("cannot be proved" instead of
  "false"). The human channel is modeled asynchronously: `(out(voiceAB, code) | P)` — the node does not wait for the
  human to finish speaking.
- **`run.sh` counts `EXPECT` markers over the whole scenario file, including prose in comments.** The word "EXPECT" in a
  scenario description (`replay_tnull.pv`, v1) gave "3 queries, 6 markers" while the results were correct. In prose,
  write "expected".
- **A voice channel shared by all of the owner's invites (v1) doubled the time of the main scenario** (≈1.5 → ≈3 min)
  and of `neg_nopin` (≈1 → ≈4 min): ProVerif enumerates which invite receives the "match". Memory did not grow.
- **Without `preciseActions`, commit-then-reveal cannot be proved** ("cannot be proved"): ProVerif's abstraction allows
  one B session to receive two different M2 messages — learn `N_B` from the first and fit `N_A'` in the second. With
  `preciseActions` (an input of one session receives exactly one message) the result is `true`; on a minimal prototype
  in 0.02 s.

## 2026-10-02 · v0.1, slice 2 "agents and rights": implementation gotchas (decisions in DECISIONS D-27…D-37)

### Agents, processes, MCP
- **Claude Code runs every Bash tool command in a new `bash`** (`setsid`, no tty, the parent is the claude process;
  checked: the shell PID differs on every call). Binding a token to "the agent's process" by client PID is impossible —
  every `x` is a new process. Fix: `x mcp` binds the token to its **parent** (the MCP host), and the daemon accepts
  descendants of the host (D-28). To check: `echo $$; cat /proc/$$/stat | cut -d' ' -f1-8` twice in a row from the agent.
- **A test as the MCP host.** If a test starts `x mcp` itself, the test process becomes the host — and the daemon then
  treats all further owner commands from the test as agent commands (`forced`). Fix: `x mcp` under
  `sh -c '"$X_BIN" … mcp; e=$?; exit $e'` (`tests/common/mod.rs`, `Mcp::start`): the host is a separate `sh`, which dies
  together with `x mcp`.
- **`sh -c 'cmd'` execs the last simple command** (dash and bash): the parent of `cmd` is then the caller, not `sh`.
  The tail `; e=$?; exit $e` disables this optimization.
- **rmcp 3.5 + schemars via the re-export:** `#[derive(JsonSchema)] #[schemars(crate = "rmcp::schemars")]` — no separate
  `schemars` dependency is needed. A tool error is returned with `CallToolResult::structured_error` (the client sees
  `isError: true` and JSON); the protocol error `-32602 tool not found` is for a nonexistent tool.

### Tests, build
- **`cargo test -p x-cli` picks up a stale `xd`** (a repeat of the slice 1 gotcha; it cost one false failure): after
  x-core changes run `cargo build -p xd` first, or go straight to `cargo test --workspace`.
- **Levels 1–2 cannot be created without a relay** (relay only, SPEC §4). Fix: a local iroh relay in a test thread
  (`iroh-relay` 1.3, feature `server`; `ServerConfig` is `#[non_exhaustive]`, hence `Default` + field assignment),
  nodes with `--relay http://127.0.0.1:PORT`. iroh accepts an HTTP relay, `online()` completes, level 2 pairing ≈ 0.6 s.
- **clap took the text `-----BEGIN OPENSSH PRIVATE KEY-----` for a flag** → `x send` failed with a parse error, and the
  scanner test got an empty stdout. Fix: `#[arg(allow_hyphen_values = true)]` on the message text.
- **`watch::Ref` inside `tokio::select!` makes the future non-`Send`** (`tokio::spawn` does not compile). Fix: wait in
  `async { rx.wait_for(..).await.map(|v| v.clone()) }` — the `Ref` does not live across the `await`.
- **clippy `result_large_err`**: `ApprovalInfo` inside the CLI error and `ErrorBody` inflated `Err` to 392 bytes → `Box`.

### Policy
- **The secret scanner did not see `OPENAI_API_KEY=sk-…`**: the whole word started with the variable name. Fix: values
  inside a word are split on `=`, `:`, `#` and checked separately.
- **Seed phrases and ordinary English.** BIP-39 contains many ordinary words (`about`, `only`, `then`, `account`…):
  11 consecutive words from the list + "then" already make 12, a false alarm in a test. The threshold is 12 consecutive
  words; the prose test is in `policy::tests`.
- **The limit burned an approval**: if the limit was counted after approve, an approved message could hit the limit
  and lose its approval. Fix: the limit is checked before approve (`RateLimiter::check`) and counted after it.
- **A closed connection stayed in the cache** — presence showed `online`. `live_conn` filters by `close_reason`, and the
  end of `serve` removes the connection from the cache only if it is the same connection (`stable_id`).

### Slice 2 security review (2026-10-02)
- **Process checks "failed open".** `is_descendant_or_self` returned "not a descendant" both at depth > 64 and when
  `/proc/<pid>` had disappeared — i.e. "owner". The reviewer obtained the owner role from an agent's process tree with a
  chain of 70 `bash` processes. Rule for any permission check: "could not check" = deny. The chain is read in full up to
  PID 1 right at accept.
- **The password was checked against a file on disk.** An agent with the same uid replaced `keystore.cbor` with its own
  and passed the "password check". The secret the password is checked against must live in the daemon's memory from the
  moment of unlock.
- **Binding the SAS code and the invite at confirmation.** A "yes" without a code confirmed whichever invite happened to
  be pending; after a failed attempt `x pairing` showed the old code. Now "yes" carries the code, and the stage resets
  on failure.
- **Scanner on a stream.** The first test failure was a `usize::MAX` overflow when slicing chunks (`i + size`); the
  second — the stream stops at the **first** finding, and its kind may differ from the kind found in the whole text
  (`KEY=` comes before the `sk-` prefix). What matters is not "the same kind" but "found, and the substance not let out".

## 2026-10-02 · v0.1, slice 3 "history and integrity": gotchas (decisions in DECISIONS D-42…D-51)

### Locks and the daemon
- **Deadlock in `x contacts`: a temporary `MutexGuard` inside a struct literal.** `ContactInfo { unread: self.db.lock()…
  .unread_count()?, history: rt.status(), … }` — the temporary `self.db.lock()` lives until the end of the **whole
  statement** `out.push(ContactInfo{…})`, and `status()` takes the same (non-reentrant) `std::sync::Mutex` again.
  Symptom: `x contacts` and the tests hang without errors, and the daemon doesn't respond even to SIGTERM (exit also
  waits for the lock). Fix: values that need the lock are computed in separate `let`s before the literal. Rule of the
  `linksync` module: lock order "DB → history/rekey/block", and never call a function that takes the DB while a
  `MutexGuard` from an expression is alive.
- **A hung test can't be killed with `pkill -f`.** The pattern `pkill -f 'target/debug/xd --data-dir /tmp/.tmp'` matches
  the command line of the shell that runs it — the shell kills itself (code 144), and the daemons remain. Fix: a pattern
  with a character class (`pgrep -f '[t]arget/debug/xd'`) or a PID; a daemon hung on a deadlock only dies with `kill -9`.
- **`cargo test -p x-cli` picks up a stale `xd`** — for the third time (slices 1, 2, 3): rekey "didn't work", but the test
  was running the `xd` from before the change. Before `cargo test -p x-cli`, run `cargo build --workspace`.

### SQLite and history
- **`||` over a BLOB in SQLite yields TEXT**: `UPDATE … SET core = core || x'00'` turned the column into text, and
  `rusqlite` answered `Invalid column type Text`. For bytes use `CAST(core || x'00' AS BLOB)` (and `substr` on a BLOB
  also goes through `CAST`).
- **Copy verification was quadratic.** The first version read the history in batches
  `WHERE (author, n, seq) > (…) ORDER BY author, n, seq LIMIT 4096`: the partial unique index (`WHERE n > 0`) is not used
  by this query, so each batch sorted the whole history. 100,000 messages took 5.4 s, 1 million — minutes. Fix: an
  index `messages(link_id, author, n, seq)` and a single pass without sorting — 1.4 s per 100,000, linear.
- **Recomputing the heads over a damaged copy is wrong**: a broken `core` doesn't yield its `parents`, so its parent
  "becomes" a head. Heads are rewritten only after a clean copy check; on damage, the location is shown.
- **Recognizing a `(link_id, author, n)` uniqueness violation**: `rusqlite` returns `ConstraintViolation` for `id` as
  well; we tell them apart by the text (`UNIQUE constraint failed: messages.link_id, messages.author, messages.n`).

### Rollback and rekey
- **After a rekey, a side blocked itself again with "rollback by numbers".** Right after a rekey the contact naturally
  has more of this side's messages (the lost ones) — the very first verification counted this as a new rollback. Fix:
  after a rekey with this contact, lagging behind on one's own messages is "recovery" (`recovering`): no block, and new
  messages wait until resending returns what was lost (otherwise their `n` would collide with the lost ones).
- **After a rekey, history verification did not start** if the queue was empty: the delivery worker wakes up, has
  "nothing to deliver" and does not connect. Fix: a `sync_requested` flag — verification as a separate reason to connect.
- **Verification failed — the queue does not go out.** Otherwise blobs encrypted with a rolled-back (but not yet
  detected) state would go out before the contact reports the rollback.
- **"Both owners confirm" does not mean "both pressed a button" but "each entered the other's code"** (D-54). First
  version: the side with the rollback accepted the reply to its own offer without a code — and the rollback flag
  `contact_numbers` is set on the contact's word, so whoever held the contact's stolen keys forced a rekey and answered
  it himself. A check for the future: for every protocol step ask "who, besides the real peer, could have sent this
  message, and what does a human confirm here".
- **A second run of `x rekey` burned its own first offer** (the contact sees "two different ones" → conflict), and so
  did a restart of the receiving side (a new reply instead of the previous one). A repeat within the window sends the same
  offer; the accepted offer and the reply are stored in the DB (`links.rekey_pending`). Rule: anything compared as
  "same / different" to raise an alarm must survive an honest repeat and a restart — otherwise the alarm is false, and
  people stop believing it.
- **A code without a commitment protects only as long as you remember all codes.** Burning codes only on conflict is not
  enough: a bundle fitted to an overheard code kept the slot even after the real offer simply expired. Remember the codes
  of all offers. The trial decryption of the reply runs in a transaction that `drop(tx)` rolls back (rusqlite defaults to
  `Rollback`): the libsignal session is not saved until the second code.

### Tests
- **Owner session and tests.** Tests run `x` without a terminal: the session is opened for the parent — the test process
  (`Node::login` after `init`/`unlock`). Raw connections from the test process itself get a `held` session
  (`Node::held_session`). The check "no session — not the owner" goes through `setsid sh -c '…'` (no terminal and a
  different parent); `setsid x …` does not work: `setsid` does an `exec`, and the parent remains the test process.
- **Confirming with "yes" in the pairing test** stopped working (F-6): the CLI in watch mode asks for the code, "yes" is
  a wrong code, `input_rejected`, the CLI asks again, and the test waits forever. The test enters the dictated code.
- **BLAKE3 and Ed25519 vectors in Python**: the standard library has neither, and the build server has `python3-venv`
  without `ensurepip` — so `python3 -m pip install --target <scratch>/pylib blake3` and `PYTHONPATH=<scratch>/pylib`
  (the system Python is not touched); Ed25519 comes from the already installed `cryptography`.

## 2026-10-02 · Visual version, stage 1 (Flutter, `apps/x_desktop`): gotchas (decisions in DECISIONS D-UI-1…D-UI-9)

### Flutter on a build host without system packages
- **Installation.** `git clone --depth 1 -b stable https://github.com/flutter/flutter.git ~/flutter`, then
  `flutter --disable-analytics`, `flutter config --no-cli-animations`; the first run downloads the Dart SDK and the
  artifacts itself (~1 min). No apt needed. `flutter doctor` complains about GTK 3 dev and ninja — they are needed only
  for `flutter build linux`/`flutter run -d linux`, not for `flutter test` (including golden tests) and
  `flutter analyze`. We did not build the window on the build server.
- **"Woah! You appear to be trying to run flutter as root"** — a warning; it does not affect anything.
- **python3 -m venv without pip** (the host has no `python3-venv`/ensurepip). We needed fonttools to subset a font:
  download the wheel `fonttools-*-py3-none-any.whl` from PyPI, unpack it into a scratch directory and run with
  `PYTHONPATH` — no system packages.

### Golden screenshots
- **Text and icons are black rectangles.** flutter_test draws with the Ahem font by default. Cure:
  `test/flutter_test_config.dart`: read `FontManifest.json` from `rootBundle` and load every family with `FontLoader`
  (including MaterialIcons). The UI fonts are bundled in the app — the same ones are used in the tests.
- **"Tofu" squares instead of a character.** The glyph is missing from the font: `▍` (the stream cursor) is not in
  IBM Plex — the cursor is drawn by a widget; the build server has no emoji font at all — for the 10 SAS animals we
  bundle our own subset font (D-UI-6).
- **`pumpAndSettle` never finishes** with infinite animations (`CircularProgressIndicator`, a blinking cursor) — golden
  scenarios use only `pump(Duration)`.
- **PNG size.** The sign-in screen with a gradient and mountains is ~0.45 MB at DPR 1 and ~0.85 MB at DPR 1.5; regression
  tests use DPR 1, showcase frames DPR 1.5 (`showcase_test.dart`).

### Tests against a live daemon
- **Unix socket path ≤ 108 bytes.** The scratch directory path is long (~95 bytes) — `…/alice/xd.sock` does not fit.
  Test nodes live in `/tmp/xdesk-XXXX` (`Directory('/tmp').createTemp`, deleted in `tearDownAll`).
- **Uncommitted changes in `crates/`.** While slice 2 was in progress in the same working tree, `xd` could not be built
  from the working copy (unfinished code). Fix: `git archive HEAD … | tar -x` into a scratch directory with a separate
  `target` (first build 4 min, after a new commit 1.3 min); the tests take the binary from `XD_BIN`.
- **A broadcast stream loses events emitted before the subscription.** The pairing dialog emits events through a
  single-subscription `StreamController` — it buffers until the screen subscribes.
- **"Unhandled error" from a `Completer`** if nobody is awaiting the error of the dialog's result yet (the test waits for
  B, but A has already failed): an empty `onError` is attached right at creation; a later `await result` still gets the
  error.

### Layout
- **A name in the list was cut in half.** `Flexible` and `Spacer` in one row split the free space equally. Correct:
  `Expanded(Row([Flexible(name), badge]))`, then the time.

### Socket forwarding over ssh (Mac → xd on a remote server)
- **`channel 1: open failed: connect failed: open failed`**, and the sshd log shows `Received request to connect to path …, but the
  request was denied`. Cause: `AllowTcpForwarding no` in sshd also forbids forwarding unix sockets
  (`-L socket:socket`), even with `AllowStreamLocalForwarding yes`. You need `AllowTcpForwarding yes`/`local` and
  `DisableForwarding no` (the build server has exactly that: `sshd -T`). The role after forwarding is `owner`:
  SO_PEERCRED sees the sshd process of the same user.
- **`pkill -f '<pattern>'` killed its own shell** — the pattern matched the command line of the bash it was written in.
  Stop test processes by their saved PIDs.

### User journey (the window starts xd, agents, packaging) — 2026-10-02
- **Testing `x mcp` from the test process turns the test itself into an agent.** `x mcp` binds the token to its parent
  (D-28): if the parent is `flutter_tester`, the daemon treats the test's owner connections as agent connections too.
  Start it via `bash -c '"$X" mcp; exit $?'` (not `exec`: the anchor would then be bash, and the test is its ancestor,
  not a descendant).
- **An assistant with label 5 "doesn't reply" to a level 3 contact.** Not a bug: no write down (SPEC §9) — the agent's
  `x send` exits with code 77, and an approve request `no_write_down:local_5>contact_3` is created. The test of the bot
  snippet uses label 3.
- **Golden tests on macOS.** The screenshots are rendered on Linux; on macOS fonts rasterize differently — so
  `release-macos.yml` runs only the widget and host tests, and the golden tests run in `release-linux.yml`.
- **We don't touch the real user systemd on the build server.** `install.sh` was checked with `--no-systemd` /
  `--no-start --unit-dir` in a temporary HOME (the unit with `systemd-analyze verify`); the daemon was started manually
  from `/tmp`.
- **Signing the .dmg without a Developer ID.** Hardened runtime enables library validation: with an ad-hoc signature
  `Flutter.framework` has no Team ID, and an app with `--options runtime` would not load it (dyld "mapped file has no
  Team ID"; according to Apple's documentation — to be checked on a Mac). So the runtime is only on `xd` and `x` in
  `Contents/Helpers`, and `x.app` itself has a plain ad-hoc signature (packaging/macos/build-dmg.sh).
- **Checking compilation for darwin from Linux.** `rustup target add aarch64-apple-darwin` +
  `cargo check --target aarch64-apple-darwin -p x-proto -p x-cli` works without the SDK (no C dependencies): x-proto is
  clean, x-cli only hits `set_dumpable_behavior` (PORTABILITY M-2). `xd`/`x-core` can't be checked this way (aws-lc and
  OpenSSL need Apple's SDK) — **now they can**: `tools/check-darwin.sh`, see the "macOS portability of the core" section
  below.

## 2026-10-02 · macOS portability of the core (`crates/x-sys`, `procinfo`; decisions in DECISIONS D-P-1…D-P-7)

### Checking without a Mac
- **`cargo check --target aarch64-apple-darwin -p x-core` fails before it reaches our code** — in build scripts: `ring`
  and `blake3` (`cc: error: unrecognized command-line option '-arch'` — the system gcc), `aws-lc-sys` (no SDK),
  `openssl-sys` (`openssl-src` builds OpenSSL for darwin), and after them `libsqlite3-sys`
  (`couldn't find file …/out/bindgen.rs`). Fix: `tools/check-darwin.sh` — overriding build scripts via
  `[target.<target>.<links>]` (`tools/darwin-check.toml`), `--features blake3/pure`, prebuilt SQLCipher bindings in
  OUT_DIR (the script places them itself based on the error text and retries). `aws-lc-rs` requires
  `DEP_AWS_LC_*_INCLUDE` ("missing DEP_AWS_LC_ include") — that is why the override has `include`. To check:
  `tools/check-darwin.sh` → `OK: clippy aarch64-apple-darwin x86_64-apple-darwin` (and with `--release`: the
  `PT_DENY_ATTACH` branch exists only there). The keys `aws_lc_0_45_0`, `ring_core_0_17_14_` are the `links` field;
  update them when these crates are updated.
- **Only the darwin check found this bug:** the closure `|p: Option<&Path>| … .to_str()` in the macOS branch of
  `procinfo` — "lifetime may not live long enough" (no lifetime relation between the closure's input and output is
  inferred). The Linux build does not compile this code at all. Fix: a nested `fn`. Takeaway: check the cfg branch of the
  other OS with `check-darwin.sh` before committing.
- **x-files under darwin** (its own workspace until stage B): with the same override and
  `--no-default-features --features sandbox-bin,blake3/pure`, clippy `-D warnings` is clean (after two `cfg` fixes in
  `worker.rs`: `unused_mut`, an unused `with_seccomp` outside Linux). With the `yara` feature, `wasmtime` builds a C
  helper (`helpers.c`) with the system gcc (which does not know `-arch`), and clang without the SDK can't find the
  headers (`bits/libc-header-start.h`). **Solved after the merge with stage B:** `tools/check-darwin.sh` sets
  `CC_<target>=clang` and `CFLAGS_<target>=-ffreestanding -isystem <stub>` with a stub `stdlib.h`
  (`#include <stddef.h>`: the helper only needs `NULL`) — x-files is checked with all features.
- **`check-darwin.sh` silently exited with code 1** without a message: `grep` without a match returns 1, and under
  `set -euo pipefail` the substitution `$(grep … | head | sed)` aborts the script before it shows cargo's error. Fix:
  `|| true` on the `grep`. Takeaway: in scripts with `pipefail`, a search that "may find nothing" always gets `|| true`.
- **YAML: `#` in a GitHub Actions step name** after a space starts a comment: "… they #[ignore])" was cut to "… they".
  Put names containing `#` in quotes. To check:
  `python3 -c "import yaml; yaml.safe_load(open('.github/workflows/release-macos.yml'))"`.

### Processes on macOS (assumptions checked by CI — `FACT` in the `core` job log)
- **`PROC_PIDTBSDINFO` for a process of another uid gives `EPERM`** (XNU `proc_info.c`, `CHECK_SAME_USER`), and the chain
  of `x` in Terminal.app goes through the root processes `login` and `launchd`. So the chain uses
  `PROC_PIDT_SHORTBSDINFO` + `PROC_PIDUNIQIDENTIFIERINFO` (no uid check); full information (`e_tdev`) only for one's own
  uid. Test `other_uid_processes_are_readable`.
- **There is no start time with `/proc` precision** — `p_uniqueid` is used instead (64-bit, not reused until reboot);
  `UNIQIDENTIFIERINFO` also contains the parent's `p_puniqueid` — a "same parent" check that Linux doesn't have. `libc`
  has neither the constant 17 nor the struct (56 bytes) — both are declared in `x-sys` with a size check.
- **tokio's `peer_cred().pid()` on macOS is `LOCAL_PEEREPID`** (the last process that worked with the socket), without a
  PID version. The client chain is taken from the audit token (`LOCAL_PEERTOKEN`: `val[5]` is the PID, `val[7]` is
  `pidversion`) with a check against `p_idversion`. Token not read — no chain — deny (if there are bound agents).
- **A traced process** (`PROC_FLAG_TRACED`) is reparented by XNU to the debugger — its chain is not the real one:
  `ancestry` → `None`. But `is_alive` does not check tracing: otherwise an agent that attaches a debugger to its host
  would "end" the binding.
- **`/bin/sh` on macOS is a shim** (`/private/var/select/sh`) that starts bash via exec: same PID, `comm` = `bash` —
  **confirmed** by the first run (`bound_to: "67095 bash"`, 2026-10-02). Tests check the anchor by PID, not by name
  (D-62). `tools/mcp_smoke.py` also accepts a `sh` child as the host, just in case.
- **`PT_DENY_ATTACH` only in release**: the kernel terminates a process that is already under a debugger when it makes
  this call (`ENOTSUP`); debug builds don't have it, otherwise a developer couldn't debug `xd`. The barrier against
  memory reads is the hardened runtime at signing, not this call.

### Data and environment
- **The window from the Dock and `xd` from a terminal can disagree about the data directory**: apps started by launchd
  don't see variables from `.zshrc` (`XDG_DATA_HOME`, `X_DATA_DIR`). By default both use `~/.local/share/x` (D-P-5); if a
  variable is needed — `launchctl setenv X_DATA_DIR …` (apps see it too) or an explicit `--socket` for `x`.
- **`sun_path` on macOS is 104 bytes** (Linux: 108): the socket path must be ≤ 103 bytes, otherwise an error before
  `bind` with a hint (M-14). The tests' temporary directories `/var/folders/…/T/…` fit (≈ 75 bytes);
  `tools/mcp_smoke.py` uses `/tmp`.
- **The soft `RLIMIT_NOFILE` on macOS is 256** (= `MAX_CONNECTIONS`): `xd` raises it to `min(hard, 10240)`.
- **SQLite on macOS without `fullfsync` is not safe against power loss** (`fsync` does not flush the disk cache):
  `PRAGMA fullfsync` and `checkpoint_fullfsync` under `target_vendor = "apple"`. Commit latency is to be measured on a Mac.

## 2026-10-02 · v0.1, slice 4 "files and quarantine", stage A (`crates/x-files`; decisions in DECISIONS D-F-1…D-F-12)

### Build
- **STREAM ran at 7 MB/s in debug.** Symptom: 64 MiB took 9 s to encrypt with `opt-level = 2` for all dependencies.
  Cause: `EncryptorBE32<ChaCha20Poly1305>` is generic, so the cipher code is instantiated in **our** crate and built
  with `-O0`. Fix: `[profile.dev.package.x-files] opt-level = 2` (116 ms per 64 MiB). Check:
  `cargo run --example bench_crypt`. In stage B the same has to go into the root `Cargo.toml`.
- **Working tree shared with slice 3.** A crate in the root workspace would share `target` (build lock) and break slice
  3's `cargo test` while it was unfinished. A separate `[workspace]` + `CARGO_TARGET_DIR=target/x-files`; the core is a
  git revision of this same repository (`x-core = { git = "file://<repository path>", rev = … }`), so that slice 3's
  changes in the working tree didn't break our build.

### iroh-blobs 0.103
- **`EventMask.push/get_many/observe` are not read.** According to the code of `provider/events.rs::request()`, all
  request kinds are decided by `mask.get`: the default mask does **not** forbid push into our store (the stock push
  client currently aborts by itself — the server calls `writer.sync()` after the client has called `recv.stop` — but
  that is an accident, not a policy). Fix: `get = Intercept` and an explicit `Err(Permission)` for push/get_many/observe
  in the interceptor (`blobs.rs`), test `only_offered_whole_blobs_are_served_push_observe_and_hashseq_are_refused`. Not
  reproduced with a separate client that omits `recv.stop` (we would have had to write the push protocol by hand).
- **The push client returns `Ok` before the server's response**, and its statistics are always zero. Push can only be
  judged by the receiver's store (the test polls `has()` for 2 s).
- **Every `FsStore` starts its own multi-threaded tokio runtime** (a thread per core: 16 threads on the build server).
  So a per-link store (SPEC §10) is opened for the duration of transfers and closed when idle (stage B), not kept open
  for all links.
- **`Router::shutdown` closes the store** (`BlobsProtocol::shutdown`) — a second `store.shutdown()` returns an error
  (known since the spike).
- **A blob can't be deleted directly** (`delete` is `pub(crate)`; there is only tag-based garbage collection). Rejecting
  a file = erasing the secret (the quarantine record) + removing the tags; the ciphertext is useless without the key.

### Sandbox
- **`RLIMIT_FSIZE = 0` kills the worker (SIGXFSZ) if stdout is a file.** Running `x-files-sandbox selftest …` manually
  with output to a file (including when a tool captures the output) fails with "File size limit exceeded". The daemon
  passes a pipe, where the limit doesn't apply. Manual check: `x-files-sandbox selftest read_file | cat`.
- **The error code shows the layer.** With seccomp, `open` → `EPERM` (allowlist); with Landlock only
  (`selftest-landlock-only`) → `EACCES`. Sockets, `execve`, threads → the process is killed with SIGSYS (31) — the
  probe prints nothing, the answer is the signal.
- **`abort()` without `tgkill` gives SIGSEGV instead of SIGABRT** (the out-of-memory message was printed, and the process
  died with 139). `tgkill` is allowed only for one's own PID (a condition on the argument).
- **YARA-X and seccomp.** Without the `pulley` feature, wasmtime generates machine code (it needs `mmap/mprotect` with
  `PROT_EXEC`, which the filter forbids). With `pulley` it is an interpreter, and no JIT is needed.
  `Scanner::set_timeout` starts a timer thread (`clone3` → SIGSYS) — don't call it; time is limited by `RLIMIT_CPU` and
  the daemon's timeout.
- **Landlock on kernel 6.8 is `partial`, ABI 4**: ABI 6 is requested (scoping of signals and abstract sockets from 6.12,
  `IoctlDev` from 6.10). FS and TCP are fully closed; signals to other processes are blocked by seccomp
  (`kill`/`tgkill` are not in the allowlist).

### File parsing
- **quick-xml 0.42:** names are `&str` (not `&[u8]`), `BytesText` is already a string (`Deref<Target = str>`), entity
  references are separate `GeneralRef` events (`resolve_char_ref` + the built-in `&amp;` and the like); DTD entities are
  not expanded.
- **hayro:** glyph space is 1000 units per em (`glyph_transform` = size × 0.001); spaces between words are reconstructed
  from the glyph width `OutlineGlyph::advance_width()`, otherwise the text comes out as "H e l l o".
  `Page::initial_transform` returns its own `Transform` — convert it to `kurbo::Affine` with `TransformExt::to_kurbo()`.
- **PngSuite `xlfn0g04.png` passed as "clean":** a broken signature → type "unknown", and the unknown type had neither an
  extension check nor a finding. Now the extension is checked against the expected type (`.png` but not a PNG inside is
  a risk), and an unknown type is always "suspicious".

### After the stage A security review (2026-10-02)
- **iroh-blobs 0.103: a blob can't be deleted either directly or by a one-off garbage collection** — `Blobs::delete` and
  `store::gc::gc_run_once` are not public. Only periodic collection works:
  `FsStore::load_with_opts(dir/blobs.db, Options { gc: Some(GcConfig { interval, add_protected: None }), .. })`.
  Deletion = remove the tags and wait for the interval (a test with a 1 s interval: `oversized_blob_is_cut_and_collected`).
- **`O_TMPFILE` + a name without privileges:** `linkat(fd, "", dir, name, AT_EMPTY_PATH)` requires
  `CAP_DAC_READ_SEARCH`; `linkat(AT_FDCWD, "/proc/self/fd/<fd>", dir, name, AT_SYMLINK_FOLLOW)` works. `linkat` does not
  replace an existing file (`EEXIST`). File systems without `O_TMPFILE` answer `EOPNOTSUPP`/`EISDIR`/`EINVAL` — the
  fallback path uses a hidden name.
- **quick-xml 0.42, attributes:** `a.key.local_name().as_ref()` is `&str`; the value `a.value` dereferences to `str`.
- **hayro 0.7:** the paint color is `Color::to_rgba().components()` (the field is private). Invisible text arrives in
  `draw_glyph` with `GlyphDrawMode::Invisible` — without dedicated handling it ends up in the extracted text.
- **Antivirus under isolation:** the seccomp filter is inherited across `execve`, so an external program gets a separate
  profile (`av-exec`: kill only network access and sandbox escape; `execve`/`clone` allowed), and Landlock defines what
  it may read (`path_beneath_rules`; nonexistent paths are skipped — otherwise creating the rule fails).
- **`mmap(MAP_SHARED|MAP_ANONYMOUS)` is not counted in `RLIMIT_DATA`:** seccomp gets a condition on the mapping type
  (`flags & 0x0f == MAP_PRIVATE`). The reviewer found the breach without it (768 MiB with a 512 MiB limit); there is no
  probe in the tests — it would need `unsafe` (`mmap`), and the crate has `forbid(unsafe_code)`.

### Reviewer's re-check (2026-10-02)
- **hayro-syntax 0.7: walking all objects (`Pdf::objects()`) is quadratic on an object stream** — every object from an
  `/ObjStm` re-parses the stream's offset table (`xref.rs`). 5,000 objects (34 KB) take 0.6 s, 60,000 (445 KB) take
  101 s. Rendering touches only the objects it needs. Any PDF walk of our own only with limits on time and object count.
- **A seccomp "kill" on `socket` breaks ordinary programs:** `getpwuid` in glibc goes through NSS to systemd-userdb over
  AF_UNIX (`id`, `bash`). For external programs, sockets give `EPERM` rather than a kill; the network is closed anyway
  (`connect` and the like — kill, TCP — Landlock).
- **Landlock on kernel 6.8 does not restrict signals** (scoping arrives with 6.12): a sandboxed process can send signals
  to any process of the same uid. Close this with seccomp: `kill`/`tgkill`/`rt_sigqueueinfo` with the condition
  `arg0 == own pid`, `tkill` and `pidfd_send_signal` — kill. After `exec` the pid is the same, so the condition keeps
  working.
- **x32 and seccomp denylists:** `seccompiler` filters check the `AUDIT_ARCH_X86_64` architecture, and x32 calls come
  with the same architecture and the number `| 0x40000000` — a denylist doesn't see them. An allowlist (the worker) is
  safe (`EPERM` for everything else); a denylist needs a separate filter on the x32 bit. On the build server x32 is
  disabled in the kernel.
- **`/tmp` on the build server is a disk** (`/dev/sda1`), not tmpfs; temporary plaintext copies go to `/dev/shm`.
- **Invisible PDF text is more than `3 Tr`:** white paint, a font size < 4 pt, `Tz` 1 %, a 1×1 clip, a group with zero
  opacity — hayro draws all of these through `draw_glyph` as ordinary text; we have to check these signs ourselves
  (`TextDevice` in `cdr.rs`). Text covered by an opaque shape can't be told apart without a raster.

### Window on x-control/2 (owner session, history verification, rekey) — 2026-10-02
- **`login_required` in tests against the daemon.** Since v2, every owner client without a session gets
  `login_required` for almost everything. In the Dart tests: `openOwnerSession(client, password)` (`login {hold}` → token
  in `hello.session`). The token is valid only for the process that opened the session (PID + start time) — within one
  test process it can be passed to another client; after a daemon restart (or `lock`) the session is closed — open it
  again.
- **A receipt instead of a reply.** A read by an agent writes a signed receipt into the shared history — the contact
  receives it as a `message` event with `kind: "receipt"` before the reply. Wait for the reply with `!message.isReceipt`.
- **Sending right after a node restart gives `queued`.** The link's connection is not up yet: a `send` with a 2 s wait
  may not make it. In tests where delivery matters before the next step, use `wait` 15 s.

## 2026-10-02 · v0.1, slice 4 "files and quarantine", stage B — integration (decisions in DECISIONS D-F-15…D-F-22)

### Daemon
- **Tests created `~/X/links` on the build server.** At first the link folders were created at `unlock`, and any daemon
  without `--links-dir` (`crates/xd/tests/daemon.rs`, the window's live tests) touched the home directory. Now the folder
  is created only before the first file is **accepted**; the tests pass `--links-dir` / `X_LINKS_DIR` pointing to a
  temporary directory anyway (`tests/common` in x-cli — `Node::links()`). Check: after `cargo test --workspace` there is
  no `~/X` directory.
- **`destination base is not a plain directory`.** Accepting opens the base of the link folders with `O_NOFOLLOW`, and the
  directory did not exist yet. Fix: `Files::ensure_links_dir` creates `--links-dir` (`0700`) before accepting; an
  existing directory is resolved to its real path at startup (`canonicalize`), so that a symlink to the directory itself
  (another disk) works, while symlinks inside it don't.
- **Inherited descriptors → "the file changed while it was being prepared".** If `xd` was started by a parent that left an
  fd open without CLOEXEC (the Flutter window, `flutter_tester` — fd 9; a script), the check worker inherits it and
  refuses to work without isolation (`extra_fds > 0`). The check did not read the file to the end, the hashes didn't
  match the sender's, and a misleading `bad_state` went out. Fixed: the hash is read to the end in any case, and an
  isolation failure gives the verdict `failed` with the text "the check did not run: the worker is not isolated (it
  inherited N open file descriptor(s) …)". **Also fixed in the daemon (merge of the macOS branch, D-P-8):**
  `x_sys::fds::cloexec_inherited_fds()` (Linux: `close_range(3, ~0, CLOSE_RANGE_CLOEXEC)` with a fallback via
  `/proc/self/fd`; macOS: `fcntl(F_SETFD)` over `/dev/fd`) is called in `xd` right after the worker mode is parsed; the
  test `inherited_descriptor_does_not_reach_the_worker` — `xd` with an open fd 9 checks a file (`clean`). The honest
  `failed` remains in case marking fails; the window's workaround (`withoutInheritedFds`) is the second line of defense.
- **`cargo test -p x-cli` picks up a stale `xd`.** The x-cli tests run `xd` from `target/debug` next to `x`, and `-p x-cli`
  does not rebuild it: after daemon changes the test failed with "xd alice did not start" (the stale `xd` didn't know
  `--links-dir`). Fix: `cargo build -p xd -p x-cli` before a selective run, or `cargo test --workspace`
  (TROUBLESHOOTING 1.9).
- **`x share` on a FIFO would hang the daemon.** `open` of a FIFO for reading waits for a writer. The file to send is
  opened with `O_NONBLOCK | O_NOFOLLOW`, followed by the "regular file" check.
- **The worker is `current_exe`.** If the `xd` binary is replaced on disk while the daemon is running (an update),
  `/proc/self/exe` points to a deleted file, and starting the worker from it may fail — the check gives `failed` (fail
  closed). After an update, restart `xd`.
- **The `av-exec` mode would have bypassed the hidden argument.** `Checker` ran `<worker> av-exec …`, but `xd`'s worker
  modes start with `--x-files-worker`. Fix: `CheckerConfig::worker_prefix` (empty for `x-files-sandbox`).

### Tests
- **A level 1 refusal is not visible in `files pending`.** A refusal by manifest stores nothing (D-F-18) — wait for it
  via the receipt `reject_file`/`denied` in the sender's history (or the event `file{state:"refused"}`), not via the
  quarantine list.
- **`x agent add` without `--local-level` is a parse error** (D-49): the file tests use `--local-level 0`.
- **Moving the scanner broke a core test.** The streaming scanner test in `x_core::policy` took `floor_boundary` from a
  module that moved to `x-files`; now it is `pub fn x_files::secrets::floor_boundary`.
- **Stopping the receiver in the middle of a download.** Locally 64 MiB download in a fraction of a second; the test waits
  until the size of `<data>/quarantine` exceeds 1/8 of the file (polling every 5 ms) and sends SIGTERM; 1 GiB is
  `--ignored`.

### Window and daemon x-control/3 (files, slice 4) — 2026-10-02
- **`x share` from under the window/test process: "the file changed while it was being prepared" (`bad_state`).** The real
  cause is not the file: `xd` started by a Flutter process (`flutter_tester`, the Linux window in child-process mode)
  inherits descriptors without CLOEXEC (for `flutter_tester`, fd 9 on the `build/unit_test_assets` directory) and passes
  them on to the x-files check worker; a worker with extra descriptors does not consider itself isolated
  (`extra_fds > 0`), the check doesn't run and reads nothing — length and hash don't match. Under `dart run` or from a
  terminal everything works. Workaround in the window and the tests: start `xd` via `bash -c 'close fd 3…255; exec "$@"'`
  (`withoutInheritedFds` in `lib/host/daemon_host.dart`; dash can't handle fd > 9 — bash is needed). The right place is
  the daemon itself: at startup, close or mark CLOEXEC the inherited fds > 2 (or close them when starting the worker), and
  an honest message "check not performed: the worker is not isolated" instead of `bad_state`. Handed over to the daemon
  side.
- **Tests must not touch `~/X/links`.** daemon v3 creates the link folders at `unlock` (by default `~/X/links`): the tests
  use `X_LINKS_DIR` in a temporary directory (the harness and `ChildProcessHost(environment:)`).

### After the stage B security review (2026-10-02; DECISIONS D-F-24)
- **Files turned out to be a side channel for sending.** `request_file` carried up to 1024 bytes of path to the contact,
  bypassing no-write-down and the secret scanner, and so did the file name; a link's `shared/` was served on the
  contact's request together with everything an agent had written there. Lesson: any text that goes to a contact (a
  path, a name, a file in the link folder) is sending and is checked like `send`.
- **The `share_file approval_required` receipt went into the shared history** via the common `receipt_worthy` — together
  with its meaning "the agent read another link / there is a secret in the file". Send approvals are not written to the
  DAG (PROTOCOL §18) — `share_file` and `request_file` were removed from `receipt_worthy`.
- **Sent blobs were never deleted**, and every request from `shared/` re-encrypted the file (6 requests of 4 MiB → 24
  MiB forever). Now: kept until the contact replies or 14 days, a repeat of the same file is refused, and unanswered data
  is capped at the daily volume of the contact's level.
- **Two links — one folder.** "José" in NFC and NFD (and "Bob"/"bob" on macOS) normalize to one name. Folder names are
  computed over all links at once: colliding ones (`fold_key`) after the oldest get a suffix from the link ID.
- **An agent's `files reject` returned the name without taint** and deleted a threat that waits 7 days for the owner's
  decision.

## 2026-10-02 · Renaming to Antenna and the first release (decisions in DECISIONS D-55…D-60)

The entries above are history: they use the names of their time (`x`, `xd`, `x-core`, `~/.local/share/x`, `X_*`). Mapping:
`x` → `antenna`, `xd` → `antennad`, `x-<crate>` → `antenna-<crate>`, `~/.local/share/x` → `~/.local/share/antenna`,
`~/X/links` → `~/Antenna/links`, `X_*` → `ANTENNA_*` (the old ones are fallbacks), `XD_BIN` (window tests) → `ANTENNAD_BIN`,
`apps/x_desktop` → `apps/antenna_desktop`, `release-macos.yml`/`release-linux.yml` → `release.yml`.

### Bulk rename
- **The replacement must not touch protocol labels.** The labels `x/pair/v0/…`, `x/link/0`, `x 2026-10-02 …`, `x-control/N`,
  `x://pair#`, `xat_`/`xos_` go into keys, MACs, vectors and the keystore (`x/device/v0/…`: change it and the device key
  won't open). The replacement ran as a script with narrow rules (crate and module names, `xd`, `` `x `` and
  `x <command>`), followed by a check of the diff for `"x/`, `x-pair`, `EXPORTER`, `x-control`, `xat_`, `x://`: zero matches.
- **What the narrow rules missed** (fixed by hand): `crates/x-proto` in paths and `[profile.dev.package.x-files]` (a `/`
  or `.` before the name), `--x-files-worker`, `CARGO_BIN_EXE_xd` (`\bxd\b` doesn't see `_xd`: `_` is a word character),
  `"x"` literals (the clap name, the MCP server, the hook `mcp__x__*`). Signs of a miss: a failed hook test
  (`mcp__x__send_message` is no longer our server) and a `grep` for `x-`/`"x"` after the replacement.
- **`git mv` of the crate directories** preserves history; `Cargo.lock` is updated by `cargo metadata` without
  `--locked` — we verified that only workspace packages changed (external dependency versions are the same).
- **`std::env::set_var` is not allowed** (edition 2024 makes it `unsafe`, and the workspace has
  `unsafe_code = "forbid"`), so "slipping" `X_SOCKET` under clap's `env = "ANTENNA_SOCKET"` won't work: clap reads the
  new name, and the old one is read after parsing (`EnvVar::legacy_only`, with a warning).

### Window
- **APFS is case-insensitive.** The window on macOS is `Contents/MacOS/Antenna`; a search for the `antenna` CLI "next to
  the window" would find the window itself. The core in the macOS bundle is looked up only in `Contents/Helpers`, and the
  comparison with the window's path is case-insensitive.
- **Flutter and a version with a suffix.** Flutter for macOS turns `--build-name 0.1.0-preview.1` into `0.1.0.1` (it
  strips everything except digits and dots). `build-dmg.sh` uses `--build-name 0.1.0`; the full version and the commit
  are in `lib/version.dart` (`--dart-define=ANTENNA_COMMIT`).
- **The top bar overflowed** (by 127 px in the mockup frames): "Antenna" is wider than "x", plus the terminal button,
  plus the version with the commit on the pill. The caption and the mockup label are `Flexible` (they shrink first); the
  pill shows the version without the commit (the commit is in the daemon window).
- **Import order.** `package:antenna_desktop` sorts before `package:flutter` — `flutter analyze` reports
  `directives_ordering`; cured with `dart fix --apply --code=directives_ordering`.
- **The command dialog widget test** saw "…" instead of the status: the status is read asynchronously (login shell), and
  `setState` arrives after the frame — one more `pump()` is needed.

### Release and installation
- **Checking `install.sh` must not touch the user's real systemd.** With `--no-systemd` the installer does not stop the
  old build's service (it only deletes the unit file and says what to do), and `check-install.sh` checks both the unit
  and the cleanup of the old build in a temporary `$HOME` and prefix (`--dry-run` for the unit text).
- **Only "our own" old binaries are removed:** `~/.local/bin/x` could be anything; `install.sh` removes `x`/`xd` only if
  `--version` prints `x 0.0.…`/`xd 0.0.…`, and for the window only a symlink to `…/x.app/Contents/Helpers/x`.
- **Tag and version.** `release.yml` stops if the tag ≠ `v` + the version in Cargo.toml, and `build-tarball.sh`/
  `build-dmg.sh` stop if `antenna --version` is not `antenna <version> (<commit>)`: a binary from another commit cannot
  get into the release.

### First run of `release.yml` on GitHub (2026-10-02, run 37052359720; decisions D-61, D-62)
- **The runner passes extra descriptors to the tests.** The `cargo test` process on `ubuntu-24.04` inherited 2 open fds
  without CLOEXEC; `antenna-files` started the worker bypassing `antennad` — the worker is "not isolated"
  (`extra_fds=2`), and 13 tests of `corpus.rs` gave `sandbox_unavailable`. Reproduce locally with
  `bash -c 'exec 7<file 8<file; cargo test …'` (reading from a regular file is safe). Fixed where the worker is started:
  CLOEXEC in the child between `fork` and `exec` (D-61). Lesson: put protection against inherited state where the child
  is started, not only in the `main` of one of the binaries.
- **macOS: the `comm` of the `/bin/sh` shim is `bash`** (D-62): the check "the anchor is `sh`" by name failed although the
  behavior was correct.
- **macOS: there is no `O_TMPFILE`** — while a file is being accepted, the link folder shows a hidden `.antenna-incoming-…` (by
  design: fallback path D-F-13 #12); the unit test `accept::commit_does_not_replace_and_has_no_exec` expected an empty
  folder and failed in an informational step. Now it is strictly "nothing" on Linux and exactly one hidden temporary name
  elsewhere. The prefix was renamed (`.x-incoming-` → `.antenna-incoming-`), and leftovers of both are removed
  (`stale_incoming_of_both_builds_is_removed`).
- **XNU facts from the `macos-14` runner (macOS 14.8.9, arm64, uid 501 `runner`; `FACT` in the `core` job log):**
  - `kern.bootsessionuuid = E5D46D9E-…` — readable, stable within a boot (D-P-9 works);
  - a child in a pty: short flags `0x404090`, bsd flags `0x4040f0`, `tdev` = `Some(268435456)` — the controlling terminal
    is visible via `SHORTBSDINFO` (the owner session `tty` on macOS relies on it);
  - `launchd`: `unique_id=1`, `id_version=7`, path `/sbin/launchd`; `PROC_PIDTBSDINFO` for PID 1 from uid 501 gives `EPERM`
    (`Operation not permitted`), as the audit predicted: the chain via `SHORTBSDINFO` + `UNIQIDENTIFIERINFO` is
    mandatory (D-P-2); `getsid(1)=1`, `getsid(parent)=1`;
  - the test process: `sid: 1`, `tty: 0` — the runner has no terminal, and the session belongs to `launchd` (launchd
    starts the runner as a service): the rule "a session leader is not an anchor" does not get in the way here — the
    leader is PID 1, which is never an anchor;
  - GUI host: Calculator started with `open -a` — `ppid: 1, sid: 1, tty: 0`, `gui_host true, valid_anchor true`
    (D-P-3 confirmed on a real application);
  - environment: `ulimit -n` = 10240 (not 256: the runner has already raised it), `id`: uid 501, group `admin`; the
    step's shell is `/bin/bash` with the parent `Runner.Worker`.
- **`PT_DENY_ATTACH` works in release:** a control `lldb` attaches to an ordinary `sleep` (`stopped`, `detached`), and
  to the release `antennad` it gives `error: attach failed: lost connection` (M-7, D-P-4).
- **Live `antenna mcp` on macOS:** `initialize` in 16 ms, all 13 tools, no owner commands, the token is bound to the
  host process (D-28 on macOS via `proc_pidinfo`).
- **clippy `-D warnings` on macOS** (all crates, all targets) is clean: `tools/check-darwin.sh` on Linux missed nothing.
- A runner warning: `actions/checkout@v4` and `actions/cache@v4` on Node.js 20 are being forcibly moved to Node.js 24 —
  this works; update the action versions once releases on Node 24 are out.

## 2026-10-02 · Logo, light window theme v2 (`docs/design/logo/build.py`, `apps/antenna_desktop/lib/theme/`)

- **Rasterizing SVG without apt.** `pip install --target <scratch-dir>/pylib cairosvg pillow numpy scipy` and running with
  `PYTHONPATH=<scratch-dir>/pylib` (no venv is created on the host — there is no ensurepip, see above). cairosvg uses the
  system `libcairo.so.2`, which the build server already has. resvg/cargo were not needed.
- **A vector traced "by eye" from the source raster does not match:** the source's waves are not concentric circles
  (they straighten toward the ends), so one circle per wave gives an offset of up to ~10 px. Fix: fit each stroke to the
  smoothed coverage (`scipy.optimize.least_squares`: a segment with round caps or an arc with its own center), then
  enforce the symmetry of the pairs. Result: the contour is within 2 px at 1254 px (`build.py --check` prints IoU and
  deviation, `--check out.png` writes an overlay).
- **A "color with transparency → opaque background" gradient in Flutter tints half the screen.** `RadialGradient([brand@7 %,
  bg0])` interpolates channels without premultiplication: the middle comes out almost pure blue with alpha ~50 % — the
  spot was 3–4 times brighter than intended. Blend in advance: `Color.alphaBlend(brand.withValues(alpha: .08), bg0)` → a
  gradient between two opaque colors.
- **Theme switching with `const` widgets.** Colors are getters of the current palette (`XColors.*`), and Flutter does not
  rebuild `const` widget instances (it is the same object). After a palette change `XApp` marks all elements with
  `markNeedsBuild()` (like a hot reload) — the state (selected link, input fields, scroll position) is preserved; a
  `KeyedSubtree` keyed by brightness would reset it. Material's theme transition is off
  (`themeAnimationDuration: Duration.zero`); otherwise for 200 ms the widgets use the new palette and the buttons a mix of
  old and new. Removing `const` from expressions with `XColors.*` (≈ 50 places) was done by a script driven by the
  `invalid_constant` errors from `flutter analyze`.
- **The Linux window can't be built on the build server** (no GTK 3 dev): the window icon code
  (`g_file_read_link`/`gtk_window_set_icon_from_file`) was checked by compiling the GLib part against a GTK stub; the
  full check is the first build of the window on Linux.

## 2026-10-02 · Agent sandbox for wake (bwrap + Landlock; `antenna_core::sandbox`, tests `crates/antenna-cli/tests/wake_sandbox.rs`)

Scheme: daemon → `[bwrap …] antennad --antenna-wake-exec` (supervisor: bridge to the proxy, lifeline = stdin) →
`antennad --antenna-wake-exec exec` (stage 2: rlimits, capabilities, Landlock, seccomp) → `exec` of the agent. Every
protection below is verified by a test and a negative control (without the protection the test fails).

### bwrap
- **The inner pidns survives a killed bwrap.** Symptom: `kill -9` to the outer bwrap — the agent inside keeps running.
  Cause: `--new-session` moves the sandbox into its own process group and session, so a signal to bwrap's group doesn't
  reach it. Fix: `--die-with-parent` (the sandbox's PID 1 gets SIGKILL when the outer bwrap dies, and the kernel tears
  down the whole pidns). Check: `bwrap --unshare-pid --as-pid-1 --new-session --ro-bind / / -- sleep 31.5`, then
  `kill -9` to the outer one — without the flag `sleep` stays alive, with the flag it doesn't (experiment of 2026-10-02,
  bwrap 0.9.0). The concern "PDEATHSIG will fire when the daemon *thread* that started bwrap exits" was not confirmed:
  the outer bwrap 0.9.0 does not set PDEATHSIG on itself (started from a Python thread, the thread finished — bwrap is
  alive); the flag affects only the processes inside.
- **Threat: the agent kills or stops the supervisor** (`kill -9 $PPID`, `kill -STOP`) and escapes the lifeline. Fix:
  `--as-pid-1` — the supervisor itself is PID 1 of its pidns: signals from inside the pidns are not delivered to it
  (SIGKILL and SIGSTOP never are), and when it exits the kernel kills everyone (a double fork and `setsid` don't help).
  Symptom in a test: `kill -9 $PPID` in bwrap returns 0, but nothing happens — exactly as it should be
  (`agent_cannot_kill_its_supervisor`).
- **root reads `/etc/shadow` and `/etc/ssl/private` even without capabilities** (it owns the files). So only a selected
  list is taken from `/etc` (`ETC_ALLOW` in `sandbox/linux.rs`): `ssl/certs`, not `ssl`; `resolv.conf` is not needed —
  names are resolved by the daemon's proxy. Check: the unit test `bwrap_args_layer_mounts_from_shallow_to_deep` (no
  `/etc`, `/etc/ssl`, `private`), the integration test `files_only_what_the_spec_allows` (`R no shadow`).
- **The mount order decides what is "read-only".** `--bind` on top of `--ro-bind` makes the nested path writable again,
  and vice versa. The spec's paths are sorted by depth (shallow first), and at equal depth "read-only" goes later:
  `ro /proj` → `rw /proj/link/shared` → `ro …/CLAUDE.md` works as intended.
- **bwrap is looked up only in system paths** (`/usr/bin`, `/usr/local/bin`, `/bin`), and the file and its directory
  must be owned by root and not writable by group/others: through `PATH`, an agent of the same uid could plant its own
  "bwrap" without isolation. Then a functional probe (`--unshare-all … -- bwrap --version`): on Ubuntu 24.04 AppArmor
  (`kernel.apparmor_restrict_unprivileged_userns=1`) does not give an ordinary user unprivileged userns — bwrap is
  present but doesn't work (on the build server as `nobody`: `bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted`);
  the probe sees this and chooses Landlock (`Support.detail` explains why). Landlock mode as `nobody` was checked
  manually: capabilities 0, `/etc/shadow` and `/root` — denied, `kill -9 $PPID`/`-1` — `EPERM`, UDP — denied, an orphan
  after `setsid` cleaned up, `ulimit -n` from the spec. `--disable-userns` (bwrap ≥ 0.8) is probed separately: on
  0.6/0.7 we run without it.
- **Landlock inside bwrap forbids `ls /`** (the root is not in the rules) — this is defense in depth, not a breakage;
  bwrap's own `/tmp` and `/dev/shm` are added to the write rules.

### Landlock without bwrap
- **"Read-only" inside a writable directory is impossible.** Landlock rules only add rights down the hierarchy: if `cwd`
  is rw, a file under it can't be made ro. `launch` refuses (`sandbox_unavailable`, "bubblewrap required") instead of
  starting with a hole. `ro_binds` (credentials in `HOME`) are done as a symlink from the destination to the source:
  reads go through the source's rule, writes get `EACCES`, and the owner's original is not changed.
- **Finding out the ABI without restricting yourself.** `landlock` 0.4.7 has no public "current ABI";
  `RestrictSelf::default().no_new_privs(false).apply()` without flags only asks the kernel (no `landlock_restrict_self`
  and no `no_new_privs`) — test `landlock_abi_does_not_restrict`.
- **`landlock=partial abi=4` in the note is normal** on kernel 6.8: we request ABI 6 rights (device ioctl, scoping of
  signals and abstract sockets), and the kernel gives 4. The mandatory conditions for Landlock mode are ABI ≥ 4 and the
  rules being in effect.
- **root in Landlock mode stays root.** Without dropping capabilities the agent could load kernel modules
  (`init_module` is not FS) and open raw sockets bypassing the TCP rules. Stage 2 clears the bounding set
  (`PR_CAPBSET_DROP`, if `CAP_SETPCAP` is present), ambient, effective/permitted/inheritable; with `no_new_privs`, `exec`
  gives no more than there was (`CapBnd/CapEff = 0` in the agent's `/proc/self/status` — checked manually).
- **Orphans go to init.** Without its own pidns, a double fork + `setsid` took `sleep` out from under the supervisor;
  negative control: without reaping descendants `orphans_die_with_the_agent` hangs for 60 s (the orphan holds stdout),
  and `lifeline_…` leaves 2 processes. Fix: `PR_SET_CHILD_SUBREAPER` + a walk of `/proc` and SIGKILL via a pidfd with a
  start time check (no race with PID reuse), repeated until there are no descendants left.
- **`kill_on_drop` would kill the supervisor before it cleans up the tree** (in Landlock mode the orphans would stay
  alive). `Drop` for `Running` first walks the descendants of the direct child (`/proc`), then SIGKILLs the child and its
  group.
- **Threat: the agent's `kill(0, …)`, `kill -9 $PPID` or `kill -9 -1` hit the supervisor and all processes of the uid**
  (on the build server that uid is root, i.e. the whole server; check — `agent_cannot_kill_its_supervisor`, `ppid rc=1`,
  `all rc=1`). The agent is in its own process group; seccomp: `kill(-1)`, signals to the PID and group of the
  supervisor and of the daemon, `tkill`, `pidfd_open` on them and on a thread (`PIDFD_THREAD`) — `EPERM`. NOT closed
  before Landlock ABI 6: signals to other processes of the same uid and `kill(<supervisor thread tid>)` (tids are
  unpredictable); with ABI 6 `Scope::Signal` closes this.
- **Unix sockets of the same user are reachable** (Landlock before ABI 6 does not control `connect` to a socket): dbus,
  ssh-agent, other sockets in `/run/user`. The test `spec_socket_is_reachable` prints a `NOTE` instead of checking. If
  isolation is needed — bwrap.
- **The bridge listens on the host's loopback**, not in its own network: another local process can use it (only towards
  allowed hosts). The port is `0` (any free one), otherwise two agents would collide.

### seccomp and network
- **UDP (and DNS bypassing the proxy) is closed by seccomp, not by Landlock:** Landlock ABI 4 controls only TCP.
  `socket()` is allowed for `AF_UNIX`, TCP (`SOCK_STREAM`, protocol 0/6 — no SCTP and MPTCP, which the TCP rules don't
  see), `NETLINK_ROUTE` (getifaddrs); everything else — `EPERM`. `io_uring_setup` — `EPERM` (`IORING_OP_SOCKET` creates
  a socket bypassing the filter); x32 syscall numbers — kill (as for the file worker). `libc::SOCK_PACKET` is marked
  deprecated, so it is written as the number 10.
- **curl and the proxy in tests:** for `http://` through the proxy you need `-p` (otherwise curl sends `GET http://…` and
  the proxy answers 403); a direct request needs `--noproxy '*'`, otherwise `http_proxy` from the environment routes it
  into the proxy. curl ignores the upper-case `HTTP_PROXY` (httpoxy) — the supervisor sets both forms and `ALL_PROXY`.
- **The agent's stdin is `/dev/null`, not the lifeline:** a program that reads stdin when it is not a TTY (`claude -p`
  does this with a pipe) would wait for its end forever, and the agent would be holding one end of the lifeline.

### Tests
- `cargo test -p antenna-cli --test wake_sandbox` **does not rebuild `antennad`** (it is not a dependency of
  antenna-cli): after core changes — `cargo build -p antennad` or the test from the workspace root, otherwise the
  supervisor is stale.
- Negative controls leave live `sleep 6xx.<label>`/`7xx.<label>` processes: find them with
  `pgrep -af '^sleep (60|70)[0-9]\.'` and kill them (don't leave them running on the build server).
- `claude --version` in the sandbox (no network, doesn't spend subscription usage) starts in both modes:
  `2.1.233 (Claude Code)`.
- **Not verified (needs a live `claude -p`):** refreshing the OAuth token — `.credentials.json` is mounted read-only
  (bwrap: `EROFS`; Landlock: a symlink, `EACCES`), so Claude Code will not be able to save a refreshed token.

## 2026-10-03 · macOS sandbox — Seatbelt (`antenna_sys::seatbelt`, `antenna_files::{seatbelt, sandbox_macos}`, `antenna_core::sandbox::{macos, seatbelt}`; decisions D-P-12…D-P-14)

Scheme: the file check worker calls `sandbox_init` itself (as with Landlock); the agent at wake — a supervisor outside
the sandbox → stage 2 (`setsid`, rlimits, `sandbox_init`) → `exec`. None of this has been run on a Mac yet: everything
below marked "to check" is an assumption that the first run of the `core` job will confirm or refute (`FACT …`).

### SBPL profiles
- **Paths in rules are the real ones.** The kernel checks the vnode path after resolving symlinks: a rule on
  `/var/folders/…/T/x` won't fire, you need `/private/var/folders/…/T/x`; likewise `/tmp` → `/private/tmp`, `/etc` →
  `/private/etc`. Test temporary directories on macOS are exactly in `/var/folders`. Fix: every path in two forms
  (`seatbelt::path_forms`: as given and `canonicalize`; for a nonexistent path — the real parent + the name). Symptom of
  the error: `EPERM` on an "allowed" path.
- **`(allow op)` without filters allows the operation everywhere.** An empty path list (no `rw`, no sockets) would turn
  "write only here" into "write anywhere". `seatbelt::allow` does not write a rule without filters at all (test
  `empty_filters_never_allow_everything`).
- **"Read-only" inside a writable directory** — `(require-all (subpath W) (require-not (subpath R)))` (Codex does the
  same): independent of rule order. Unlike Landlock (whose rules only add rights), Seatbelt can do this, so the
  "bubblewrap required" mode is not needed on macOS.
- **SBPL strings** are TinyScheme literals: `\` and `"` are escaped; a newline and other control characters — refusal
  (fail closed); a non-UTF-8 path — refusal.
- **Homebrew keeps service data next to the programs:** `/opt/homebrew/var` (PostgreSQL, Redis databases…),
  `/opt/homebrew/etc` (their configs, sometimes with passwords); on Intel — `/usr/local/{var,etc}`. They are excluded
  from system reads (`require-not`), and from `etc/` only the root certificates are allowed. ClamAV from Homebrew gets
  its config and databases explicitly (`AvHook::clamscan`).
- **Viewing the profile without a Mac:** `cargo test -p antenna-core --lib sandbox::seatbelt -- --nocapture` prints the
  whole agent profile.

### Processes and resources
- **`RLIMIT_DATA`/`RLIMIT_AS` on macOS do not limit `mmap` memory** — the `big_alloc` test (2 GiB with a 512 MiB limit)
  does not fail there. The worker's memory limit is a watchdog in the daemon (`MemoryWatchdog`:
  `proc_pid_rusage(RUSAGE_INFO_V2).ri_phys_footprint` every 50 ms, SIGKILL with a `p_uniqueid` check). `bytearray(n)` in
  Python does not increase the footprint (zero calloc pages) — the `antenna-sys` test fills the memory (`b'x' * n`).
- **No pidns and no subreaper:** a double fork and `setsid` hand a process over to launchd, and it can't be found by its
  parent. The sandbox's launch processes are found with `sandbox_check` (SPI, `dlsym`): in a sandbox, allows the launch
  label (a Mach name), denies a second random name, created after the supervisor, same uid. We don't keep a killer
  inside the sandbox (`kill(-1)`): an agent in the same sandbox would kill it first.
- **`SANDBOX_CHECK_NO_REPORT` is an exported constant symbol** (WebKit `sandboxSPI.h`), not a `#define`: it is read via
  `dlsym`, and only if it looks like a single bit flag; otherwise 0 (check denials then end up in the log — noise, not an
  error).
- **A process group leader can't call `setsid`** (`EPERM`). Stage 2 on macOS is started without `process_group(0)` and
  calls `setsid` itself (new session = new group): the agent's `kill(0)` does not hit the supervisor, the agent has no
  daemon terminal, and its orphans won't coincide with the owner's `tty` session (D-46).
- **`kill(-1, …)` on macOS (POSIX, libc `kill`) includes the calling process itself**; in a sandbox with
  `(allow signal (target same-sandbox))` it kills exactly the processes of its own sandbox — the agent kills itself, and
  the supervisor and the user's other processes are not touched. The `agent_cannot_kill_its_supervisor` test on macOS
  expects exit code 0 or 137 and a live unrelated process.
- **Seatbelt does not forbid threads** (there is no syscall filter like seccomp): the `thread` probe is not in `PROBES` on
  macOS. Forbidden operations give `EPERM`, not `SIGSYS`: test expectations are per OS.

### Tests on macOS (what is missing there)
- **No `/proc`:** descriptors via `/dev/fd`, processes via `ps -axo pid=,command=` (`wake_sandbox.rs::procs_with`).
- **No `setsid` utility** — `perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV'` (`wake_sandbox.rs::setsid`).
- **No `/bin/true`, `/usr/bin/cat`, `/usr/bin/bash`, `/etc/hostname`, `/dev/shm`** — use `/usr/bin/true`, `/bin/cat`,
  `/bin/bash`, `/etc/hosts`, the user's temporary directory (the antivirus check directory).
- **To check (first run):** that `/bin/sh`, `curl`, `perl`, `grep`, `antenna`, `antenna mcp` under the agent profile
  don't run into anything closed (`SYSTEM_READ`, `ETC_READ`, sysctl, Mach); that `(literal …)` for `network-outbound`
  lets them through to the daemon's unix socket; that `localhost` in `(remote ip "localhost:PORT")` covers `127.0.0.1`.
  If a program fails with `EPERM` while reading a system path — add the path to `SYSTEM_READ`/`ETC_READ` (only paths
  without user data) and record it here.
- **Claude Code on a Mac keeps its login in the keychain** (not in `~/.claude/.credentials.json`), and the keychain is
  closed to the agent (`com.apple.SecurityServer` is not in the profile): for wake on a Mac use
  `--secret-env CLAUDE_CODE_OAUTH_TOKEN --no-home-files`. A real `claude -p` under Seatbelt is to be run manually on a
  Mac.

## 2026-10-03 · v0.2: streaming messages and agent wake (`stream.rs`, `wake.rs`; decisions in DECISIONS D-63…D-72)

### Daemon
- **A lock taken in an `if let` condition lives until the end of the block** (a repeat of gotcha 3.12). `wake_loop` had
  `if let Ok(r) = self.db.lock()…wake_rules() { let db = self.db.lock(); … }` — a second `lock` of the same `std::Mutex`
  on the same thread waits forever. Caught by reading the code before running it. Rule: a value taken under a lock goes
  into a separate `let`.
- **A `MutexGuard` across `.await` makes the future non-`Send`, so `tokio::spawn` does not compile.** In `serve_stream`
  the duplicate check and `drop(g)` before `await` in one branch — the compiler still considers the guard alive. Fix:
  compute a flag inside a block (the guard dies at the end of the block), and `await` after it.
- **`tokio::pin!` does not let you drop the future.** `drop(reader)` after a `select!` on a time limit dropped only a
  `Pin<&mut _>`: the reader of the agent's output stayed alive and could hold the reply writer slot (clippy: "drop of a
  value that does not implement Drop"). Fix: `Box::pin` and `drop` of the box; the writer lives in a shared
  `Arc<Mutex<Option<_>>>`, and a reply started after the time limit ends with the final message "interrupted".
- **The agent's grandchild holds stderr — the log waits for it for minutes.** Without a sandbox (a temporary stub),
  `sleep 60` from the agent's script outlived the killed `bash` and held the stderr pipe; reading the log tail waited for
  it. Fix: the stderr tail is read for no longer than 3 s after the agent exits; the real sandbox kills the whole tree
  (lifeline, pidns).
- **The secret scanner holds back a tail of ≥ 48 bytes** (PEM markers with spaces, D-40): a short text in a stream shows
  up only at the end. Tests use chunks longer than 48 bytes; for an LLM the lag is a fraction of a second. Not a bug;
  keep it in mind when measuring the first chunk.

### CLI and tests
- **`antenna --json send --stream` did not print `stream_started`** — the test "level 2: no live display" could not
  check the reason. Now the event is printed as a JSON line before the final response (the last line is still the
  response).
- **A fake agent instead of `claude`.** Wake tests don't call the real `claude` (it spends subscription usage): a bash
  script prints `stream-json` events (`stream_event`/`text_delta`) with pauses and reads incoming messages with
  `antenna --json inbox` using its token. The scenario is the first argument (`reply`, `crash`, `slow`, `secret`,
  `plain`, `escape`), the daemon's prompt is the last. The script lives in a separate directory (`agent-bin/`): the
  sandbox mounts the directory of the agent's program read-only, and the test's forbidden paths must not end up inside it.
- **The fallback sandbox mode on a machine with bwrap** — the hidden daemon flag `--wake-landlock-only` (tests
  `*_landlock_only`); `Node` in `tests/common` has `extra_args`.

## 2026-10-02 · Window localization: English and Russian (`apps/antenna_desktop/lib/l10n/`, DESIGN "Languages")

- **The synthetic package `flutter_gen` has been removed (Flutter 3.32+; we use 3.47.6).** `synthetic-package: true` in
  `l10n.yaml` is an error, `false` a warning. gen-l10n puts the code into `arb-dir` (`lib/l10n/app_localizations*.dart`),
  imported as an ordinary relative/`package:` import. We commit the generated code: otherwise `flutter analyze` on a
  clean tree (CI without a generation step) can't find `AppLocalizations`. The guard `l10n_guard_test.dart` catches a
  forgotten regeneration (the ARB key exists, but the class doesn't have it).
- **English template with an ICU plural, Russian as a plain string.** gen-l10n accepts this (each language is parsed
  separately): `"{count, plural, =1{1 contact} other{{count} contacts}}"` in en and a plain string with `{count}` in ru
  (`navContactsCount` in `app_ru.arb`) — so the Russian text stayed verbatim. Text around a plural
  (`"antenna contacts → {count, plural, …}; …"`) is supported too.
- **intl `DateFormat` with a locale outside the widget tree.** Locale date data is loaded by
  `GlobalMaterialLocalizations` only when `MaterialApp` is built; in unit tests and in state code without it,
  `DateFormat('MMM d, yyyy', 'en')` runs into unloaded data. `format.dart` calls `initializeDateFormatting()` once
  (`date_symbol_data_local`: the data comes from the package, synchronously — the Future is a formality). The order
  relative to Flutter does not matter: both loads add locales rather than replace them.
- **Strings and `const`.** Text via `context.l` makes an expression non-constant: `const Text('…')` →
  `Text(context.l.…)`, `const _Steps([...])` → without `const`. Unlike a palette change (static getters, which need
  `markNeedsBuild` over the tree), a language change needs nothing special: `Localizations` is an InheritedWidget, the
  dependent widgets rebuild themselves, and state is preserved (the test "Settings → Russian / English" — the "Settings"
  section stays open).
- **`context` after `await`.** In handlers with awaits (`_submit` of the input line, `_act` of the CLI dialog) the strings
  are taken before the first `await` (`final l = context.l;`), otherwise `use_build_context_synchronously`.
- **Long English words in narrow places.** "Acquaintance" in the level picker (a 360 px card) was truncated with an
  ellipsis: the name in the cell is now `FittedBox(scaleDown)`, and an invisible line of normal height holds the space
  (the level digits stay on one line). The banner "Design · not implemented in the daemon yet" was shortened to
  "Design · not in the daemon yet".
- **`prefer_initializing_formals` on a named parameter going into a private field.** Dart 3.13 allows private named
  parameters: `Appearance({this._lang = LangChoice.system})` is called as `lang:` from outside.
- **Golden tests in two languages.** The test system is `en-US`, so all frames are English; the Russian variant of a
  frame uses `t.platformDispatcher.localesTestValue = [Locale('ru', 'RU')]` (which also checks the "as in the system"
  path) plus Russian demo data (`fixtures.dart`, the global `demoLang` — reset it in `addTearDown`, otherwise the language
  "leaks" into the following scenarios of the same file). Verbatim check: the Russian frames `*_ru` matched the frames
  from before the localization byte for byte.
- **Cyrillic in literals — a guard, not grep.** A line-based `grep` confuses end-of-line comments and literals inside
  interpolation; `l10n_guard_test.dart` has a small Dart lexer (`//`, nested `/* */`, raw and triple-quoted strings,
  `${…}` with nested strings), with its own test on a sample.
- **The `activity` leak test was insensitive** (the negative control — without the fix — stayed green): the sender glues
  chunks together within 30 ms, and the secret `activity` in the same frame was overwritten by the next one (`""` when
  the text starts). The fake agent now pauses 0.3 s around it, so it goes out in a separate frame; without the fix the
  test fails. Lesson: for streaming paths a negative control is mandatory — gluing hides exactly what the test needs to
  see.
- **The sandbox start gate.** The wake agent starts only after the line `go` on the lifeline (`start_gate`): the daemon
  first binds the agent to the sandbox root and enables the launch token. The `wake_sandbox.rs` tests run without the
  gate (`start_gate: false`); a forgotten `go` with the gate on — the agent does not start, and the launch ends at the
  time limit.

## 2026-10-03 · Window on x-control/4: live bubble and wake (`apps/antenna_desktop`)

- **The final message of one's own stream after approve arrives without `final`.** A secret in one's own agent's reply →
  `interrupted{cut}`; after `antenna approve` the daemon sends the final message itself (D-70), but the deferred final
  message (`stream_pending`) does not remember the `stream_id`, and one's own window never gets the `final` event
  (d0ce41d) — the "awaiting your approval" bubble would hang until the window is closed. The window recognizes the final
  message by its text: one's own outgoing message on this link that starts with the bubble's text closes the bubble
  (`StreamsMixin.onOutgoingMessage`). The right way is `final` with a `stream_id` from the daemon (a core task;
  CONTROL §15 promises it). **Fixed in the core on 2026-10-03 (D-76):** the deferred final message remembers the
  `stream_id`, and after approve the subscribers get `final` with `stream_id` and `message_id`; the window's workaround
  is a fallback.
- **The secret is visible to one's own window.** In `interrupted{cut}` the sender's `text` is the whole text, including
  what the scanner held back: it is one's own agent and one's own owner; the contact gets the secret neither in the
  bubble nor in the history (the live test checks both sides).
- **`ChangeNotifier` after `dispose`.** Daemon responses (`streams`, `wake_list`) arrive even after the model has been
  closed (the test closes the window while `resyncStreams` is in flight): the mixins notify via `safeNotify()`, which in
  `AppModel` stays silent after `dispose`.
- **`CheckboxListTile` in a dialog.** The dialog panel is a filled `DecoratedBox`; `ListTile` paints its background on the
  nearest `Material` → the assertion "ListTile background color or ink splashes may be invisible". Wrap it in
  `Material(type: transparency)`.

## 2026-10-03 · LAN, invite links via the website, contact agents (`lan.rs`, `agentid.rs`, `invite.rs`; DECISIONS D-74…D-77)

- **`cargo test -p antenna-cli --test …` does not rebuild `antennad`.** The tests take the daemon next to `antenna`
  (`target/debug/antennad`), and `-p antenna-cli` builds only its own package: a change in `antenna-core` got into the
  CLI but not into the daemon — the LAN test showed 4.2 s instead of 1.1 s, and debug lines "weren't printed". Before
  `-p antenna-cli`, run `cargo build -p antennad` (or `cargo test` from the root over the whole workspace).
- **mDNS in tests on the build server.** Multicast from the host would go out to the public network (the server's
  `eth0`). The test moves into its own network namespace:
  `unshare -rn sh -c 'ip link set lo up && ip link set lo multicast on && ip route add 224.0.0.0/4 dev lo && exec <test>'`
  — there is only `lo` there, no default route; without `multicast on` and a 224/4 route via `lo`, swarm-discovery can
  neither send nor receive. The daemon's unix sockets (files) are visible from inside too. Without `unshare -rn`
  (Ubuntu 24.04 AppArmor for an ordinary user) the test prints SKIP.
- **swarm-discovery repeats `Discovered` on every response.** `Peer` is compared together with `last_seen: Instant`, so
  "already known" never triggers: an event every second for every announcement. Connecting by a found alias — at most
  once per 3 s; the subscription channel holds 20 events with `try_send` (a lagging subscriber loses events), so read it
  immediately.
- **A link without a relay did not come up.** `transport::bind` waited 20 s for `ep.online()` and returned an error on
  failure; `start_saved_link` retried on a random port (another 20 s) — without internet every link cost 40 s and still
  didn't work, even on a LAN. Saved links now use `bind_saved` (≤ 2 s, a relay is not required), and links start in
  parallel.
- **Waiting for delivery hid the LAN.** The delivery loop waits for a dial to old addresses until `dial_timeout`; a
  `kick` is not heard meanwhile. The LAN announcement is set before the dial (there is something to deliver but no
  connection) and right at `lan on` — otherwise the node would stay silent on the network for the first 3–10 s.
- **preview.1 is strict about anything new.** A new message body, a new type or a foreign `author` gives
  `bad_request`/`rejected`, after 5 refusals `failed`, and an endless divergence when resending. That is why everything from
  PROTOCOL §21 is sent only after `features` with `agents/0`; preview.1 answers an unknown request with
  `rejected{malformed}` (visible in the tag's sources). Compatibility is checked with the tag's real binaries:
  `git archive v0.1.0-preview.1 | tar -x -C <dir>`, there `cargo build -p antennad -p antenna-cli` with a **separate**
  `CARGO_TARGET_DIR` (a shared one would overwrite `target/debug/antennad` — the package names are the same), then
  `ANTENNA_LEGACY_BIN_DIR=<target>/debug cargo test -p antenna-cli --test peer_agents -- --include-ignored`. Building the
  tag from scratch takes 6.5 min on the build server.

## 2026-10-03 · Release `v0.1.0-preview.2` on GitHub runners: test output, rustdoc, Seatbelt profiles

The tag `v0.1.0-preview.2` (on 7c5fe9e) failed twice in CI because of one libtest detail; the fixes are on `main`
(f1cd42f, d7f1d4a, 01571c3), and the release is re-tagged from `main`.

- **With `--nocapture`, a child test's first line is glued to libtest's `test <name> ... `.** libtest prints
  `test <name> ... ` without a newline and the result (`ok`) only when the test ends, so whatever the re-run child test
  prints first lands at the end of that line rather than on a line of its own. Two tests read the child's output line by
  line and broke on it:
  - Linux (`crates/antenna-cli/tests/wake_sandbox.rs`, the inherited descriptors test): `starts_with("SKIP")` missed the
    child's first line, a `SKIP` line (GitHub's ubuntu runner has no bwrap), so the SKIP/RESULT count came out wrong and
    the test failed.
  - macOS (`crates/antenna-sys/src/seatbelt.rs`, the `sandbox_check` test): the parent waited for a line with
    `trim() == "READY"`, which never matched, so the parent and the child waited for each other until the job was
    cancelled after 80 minutes.
  - Fix: match with `contains`/`ends_with` (`l.contains("SKIP: ")`, `l.trim_end().ends_with("READY")`), never with an
    exact match or `starts_with` on the first line of a child's output. In `release.yml` every step of the macOS `core` job now has
    its own `timeout-minutes` (10–30) and the job 75 minutes in total (was 120), so a hang costs
    minutes, not the macOS quota.
- **rustdoc reads ``[`x`]: …`` at the start of a doc line or list item as a link reference definition.** A doc comment
  line such as ``/// [`fds`]: closes inherited descriptors`` defines a link instead of being text, and clippy's
  `doc_nested_refdefs` fails the build (`-D warnings`). In macOS-only code (`#[cfg(target_os = "macos")]`) this shows up
  only through `tools/check-darwin.sh` (or in CI on a Mac), not in the Linux build. Rephrase so the line does not start
  with ``[`…`]:`` (for example ``/// `fds`: …`` or put the link inside the sentence).
- **The Seatbelt profile tests forbid words, not rules.** The profile tests check the whole profile text with
  `!p.contains(…)` for `network`, `file-write`, `process-exec`, `process-fork`, `mach-lookup` and others
  (`worker_profile_is_closed_and_balanced`, `av_profile_writes_only_to_its_scratch`, the agent profile without a proxy).
  The header comment is part of that text: a comment that mentions "network" fails the test as if the profile allowed
  it (0f391b7). Keep these words out of profile comments; say "connections", "writes", "launching programs".
- **Seatbelt on a real Mac (GitHub `macos-14` runner):** `sandbox_init` works; a malformed profile is rejected with
  libsandbox's error text; a `file-read` deny holds; a second `sandbox_init` in an already sandboxed process is refused; `sandbox_check` is available through `dlsym`. This confirms
  the corresponding "to check" assumptions of the section "macOS sandbox — Seatbelt" above.

## 2026-10-03 · Self-hosted macOS runner and Linux files outside GitHub Actions (D-81)

What differs from a GitHub-hosted runner, and what `release.yml` and `packaging/release-linux.sh` do about it.

- **The workspace persists between runs.** A self-hosted runner reuses `_work/<repo>/<repo>` for every job of every run.
  `actions/checkout` cleans it by default with `git clean -ffdx`, which would also delete `target/`; with `clean: false`
  nothing is cleaned, and an old `dist/*.dmg` would be uploaded with the new one, or a deleted test file would still
  run. So every job checks out with `clean: false` and then runs `git clean -ffdx -e /target/` (with `-x`, git still
  honors `-e` patterns). target/ only grows: clear it on the Mac now and then (`rm -rf ~/actions-runner/_work/*/*/target`).
- **One runner, one job at a time.** `version` → `core` → `macos` → `publish` run one after another on the same Mac and
  in the same directory, so they share target/. A job that finds no online runner waits in the queue; GitHub fails it
  after 24 hours.
- **`PATH` under launchd.** The runner service does not read the shell profile. Its environment comes from two files in
  the runner directory, written by `config.sh` from the shell it was run in: `.path` (one line, the `PATH`) and `.env`
  (`NAME=value` lines). If Homebrew or rustup was not on `PATH` at that moment, jobs do not see `brew`, `protoc` or
  `cargo`. Fix: edit `.path` (or run `./env.sh` from a shell that has them), then `./svc.sh stop && ./svc.sh start`.
  The workflow also adds `/opt/homebrew/bin` and `~/.cargo/bin` to `GITHUB_PATH` when they exist.
- **Installed tools stay installed.** `brew install` of an existing formula is not an error, but if the formula is
  outdated it upgrades it (and `brew` may update itself first). The workflow installs only what `brew list` lacks, with
  `HOMEBREW_NO_AUTO_UPDATE=1` and `HOMEBREW_NO_INSTALL_CLEANUP=1`.
- **Flutter is not cloned into `~/flutter`.** A second `git clone` into an existing directory fails, and on a desktop Mac
  `~/flutter` may be the user's own SDK at another version. The `macos` job keeps its own checkout in
  `$RUNNER_TOOL_CACHE/flutter` (`~/actions-runner/_work/_tool/flutter`): reused when `git describe --exact-match` is the
  pinned tag, otherwise the tag is fetched and checked out. `flutter config --no-analytics` (in `build-dmg.sh`) still
  writes the user's Flutter settings.
- **`actions/cache` is not needed** (target/ and `~/.cargo` are already on disk) and would upload gigabytes to the
  repository's cache storage: the cache steps run only when `runner.environment == 'github-hosted'`.
- **Tests that touch the desktop session.** The jobs run as the Mac's user, in their GUI session. The D-P-3 test opens
  Calculator and kills the process named `Calculator` (it would close the user's window): GitHub-hosted only. An
  `lldb -p` attach with developer mode off asks for a password on screen and waits until the step's timeout: the
  `PT_DENY_ATTACH` check runs only when `DevToolsSecurity -status` says it is enabled. If the macOS firewall is on,
  watch the first run for "accept incoming connections" prompts from freshly built test binaries.
- **`sha256sum` is not on every Mac**: `publish` uses `shasum -a 256`, which prints the same format on macOS and Linux.
- **Linux files without a GitHub runner.** `packaging/release-linux.sh` refuses to run if `xvfb-run` is missing, because
  `check-desktop.sh` silently skips the window launch without it. It builds in a temporary `git worktree` with its own
  `target/` (`CARGO_TARGET_DIR` is set to it: `build-tarball.sh` expects `target/release` inside the checkout), so a
  release never picks up uncommitted files or another build's artifacts; the worktree and its target are removed on
  exit, also after a failure. A draft release has no tag lookup in the REST API (`releases/tags/<tag>` returns only
  published ones); `gh` 2.97 falls back to a draft lookup by tag name, so `gh release view/upload/download/edit <tag>`
  work on the draft.

## 2026-10-03 · Signed releases and `antenna update` (`crates/antenna-update`, `crates/antenna-release`, D-82)

- **A deleted file's inode number comes back.** The install journal identifies "the old version" by device and inode.
  A unit test that deleted the original and wrote a new file at the same path saw the new file get the same inode, so
  "restore" found nothing to do. In the installer the original is never deleted during a transaction (it is kept at
  the staging path or as `.previous`), so identity is stable; tests that need "the original is gone" move it away
  instead of deleting it.
- **`cfg(debug_assertions)` code and `-D warnings` in release builds.** `let mut s = …; #[cfg(debug_assertions)] if … {
  s.add_test_key() }` is fine in debug and an `unused_mut` error in release; only `tools/check-darwin.sh --release`
  showed it (the Linux run is debug). Shadow inside the `cfg` block instead (`#[cfg(debug_assertions)] let s = { let mut
  s = s; …; s };`), and run a `--release` clippy for code with debug-only branches.
- **`antenna` and `antennad` from different commits.** `cargo test -p antenna-cli` rebuilds `antenna` (its build commit
  comes from `git rev-parse` at build time) but not `antennad` (N.7). The update test compares both `--version` lines
  with the manifest's commit and failed with "reports … the manifest says …". The test now asserts that both binaries
  are from one commit and says `cargo build -p antennad`.
- **A detached CLI must not print with `println!`/`eprintln!`.** When the window starts `antenna update`, the CLI closes
  the window on macOS; its stdout and stderr are pipes to a process that is gone, and `println!`/`eprintln!` panic on
  `EPIPE` (Rust ignores `SIGPIPE`, so writes return an error, and the macros turn it into a panic). The update path
  writes with `let _ = writeln!(…)` and keeps the log file as the record.
- **`ps -o comm` differs by OS.** On Linux `comm` is the 15-character process name; on macOS it is the executable path,
  which is what the installer matches to find a running window. `packaging/macos/check-update.sh` checks this on a Mac
  (a `FACT` line); the unit tests use a fake `ps`.
- **The release binary must never trust the test key.** It is a branch compiled into debug builds only. A unit test
  cannot run as a release build, so `packaging/linux/check-install.sh` runs the release `antenna update --json` with
  `ANTENNA_UPDATE_TEST_KEY=1` and requires `"test_key":false`.
- **The window could not tell where an accepted file is.** `FileInfo` had `dest` and `saved_as`, but the link folder name
  depends on label collisions (`-<8 hex>` suffixes) known only to the daemon. Accepted files now carry `saved_path` in
  owner replies; agent events still have neither the name nor the path.
- **"Text file busy" in parallel tests.** The installer tests write small shell scripts as stand-in binaries and run
  their `--version`. Once in a full workspace run a script could not be executed: a parallel test's `fork` held the
  just-written file open for writing for a moment (`ETXTBSY` on `exec`), so the fake daemon had no version. The test
  helpers retry `exec` on `ExecutableFileBusy` (40 runs of the suite with 16 threads, no failure). The installer itself
  runs binaries unpacked by a finished `tar`, from a single thread.
- **Independent check of the signature construction.** The documented vector (`docs/UPDATES.md` appendix A) gives the
  same Ed25519 signature in Rust and in Python `cryptography`, and `openssl pkeyutl -verify -pubin -rawin` accepts it
  over `"antenna/release-manifest/v1\0" ‖ manifest`; with one extra byte it says "Signature Verification Failure".

## 2026-10-03 · macOS 26 on a real Mac (D-P-12, D-P-13, D-P-15, D-P-16, D-F-25)

The first run of the sandbox suites on a real Mac (macOS 26.5.2, build 25F84, arm64, Xcode 26.4) rather than a CI
runner. Build, clippy, `antenna-sys`, the profile unit tests, `tools/mcp_smoke.py` and the window tests were green; the
three suites that start sandboxed processes were not (`antenna-files --test sandbox`: 8 of 11 failed;
`antenna-cli --test files`: 8 of 11; `antenna-cli --test wake_sandbox`: 7 failed). After the fixes below all of them
pass on that Mac (13 of 13, 11 of 11 with 1 ignored, 12 of 12).

- **`setrlimit(RLIMIT_DATA)` fails with `EINVAL` on macOS 26.** The file check worker treated the error as "no
  isolation" and every check ended as `sandbox_unavailable` (verdict `failed`, so sending needed approval with
  `sender_check:failed` and receiving gave `forbidden`). `RLIMIT_DATA` never held `mmap` memory on macOS (the daemon's
  watchdog enforces the limit), so it is best effort now (fa70b38). Seatbelt itself was never the problem: a trivial
  `sandbox-exec` profile works on this system.
- **Every program started under our Seatbelt profiles aborted inside dyld, before `main`.** Wake agents exited with 134
  and the external antivirus was "killed by SIGABRT 6". The crash report: `EXC_CRASH (SIGABRT)`, termination namespace
  DYLD, the crashing thread `__abort_with_payload ← abort_with_reason ← ignition_halt ← boot_boot ← ignite ←
  dyld4::CacheFinder::CacheFinder ← ProcessConfig::DyldCache ← dyld4::start`. **There is no deny line in the sandbox
  log** (`log show --predicate 'sender == "Sandbox"'` is empty): dyld aborts by itself when an open fails, so the log
  does not point at the missing rule. The worker, which applies its profile to itself after dyld has run, was not
  affected. Found by bisecting with `sandbox-exec -f <profile> /usr/bin/env` and appending one rule at a time: only
  `(allow file-read*)` helped, and narrowing it gave `(allow file-read* (literal "/"))`: libignition (dyld's loader of
  the cryptex-based system volume) opens `/` to use it as the root for `openat(2)`. Apple ships exactly this rule, with a
  comment saying so, in `/System/Library/Sandbox/Profiles/dyld-support.sb` (present on this system; it also covers the
  cryptex graft points, a few file-control commands and system calls). Fix (D-P-15): every profile that starts programs
  imports `dyld-support.sb` when the file exists and also carries the explicit rule.
  `antenna-files --test sandbox` checks both on a Mac: `FACT dyld under a profile (… present: true): import
  Some((Some(0), None, "")), explicit rule (Some(0), None, ""), neither (None, Some(6), "")`. Takeaway: a sandboxed
  child that dies with SIGABRT before `main` and no sandbox denial is dyld; read the crash report's termination
  namespace, then bisect with `sandbox-exec`.
- **The root directory is readable now, so `/` no longer proves isolation from inside the agent sandbox.** Stage 2 of
  wake probed by listing `/`; it lists `/Library` now (always there, readable by any user, not in the profile). The file
  check worker still lists `/`: its profile does not get the rule.
- **One environment variable in a worker started with an empty environment: `__CF_USER_TEXT_ENCODING`.**
  CoreFoundation, loaded with the system frameworks, sets it at startup when it is missing: the process's uid, the
  user's text encoding and region (`0x<uid>:0x<encoding>:0x<region>`). Nothing comes from the daemon: `env_clear()`
  passes an empty environment. The `env` probe now prints names (never values), counts only variables passed in, and
  lists what the system set in the process separately (exactly this name, with this shape and the process's own uid):
  `probe=env result=blocked detail=0 environment variables []; set by the system in this process:
  [__CF_USER_TEXT_ENCODING]`. A negative-control test passes a variable in and expects it to be reported.
- **A write into a link's `shared/` did not count as handing data to that link** (`files.rs`,
  `review_files_are_not_a_side_channel_for_outflow_or_taint`: `check write` answered `allow`, "session has not read any
  contact's data"). It looked like taint attribution through the process tree, but the cause was a path: the links
  folder did not exist yet when the daemon started, so `canonicalize` failed and the daemon kept the path as given
  (`/var/folders/…`), while every path it compared was resolved (`/private/var/folders/…`). Fix: the links folder is
  resolved like those paths, through its deepest existing ancestor. Reproduce on Linux with a temporary directory
  behind a symlink: `R=$(mktemp -d /tmp/atr.XXXX); ln -s $R /tmp/atl; TMPDIR=/tmp/atl cargo test -p antenna-cli --test
  files review_files` (keep the path short: the daemon socket must fit `sun_path`). Unit test:
  `files::tests::links_folder_behind_a_symlink_is_recognized_before_it_exists`.
- **`cargo test -p antenna-cli` ran a stale `antennad` again** (N.7): with the `RLIMIT_DATA` fix in the tree,
  `--test files` still failed 8 of 11 until `cargo build -p antennad -p antenna-cli`, then 10 of 11.
- **A test still expected the macOS answer from before the sandbox existed.**
  `agents.rs::taint_hidden_instruction_from_level_2_cannot_act_above_level_2` expected `sender_check:failed` outside
  Linux; with the worker isolated, the sender's check finds the secret on macOS as on Linux (`secret:private_key`). The
  first run passed only because the isolation was broken (`RLIMIT_DATA`), so the fix exposed the stale expectation.
  When a platform gains a feature, search the tests for per-OS expectations of its absence.
- **`update.rs` read the update log from the Linux path.** `install_restart_rollback_and_interruptions` failed on macOS
  with `NotFound` after a successful install: the installer writes `~/Library/Logs/Antenna/update.log` there. The test
  asks `antenna_update::install::default_log_path` for this OS. It had never run on a Mac (it came with D-82, after the
  last CI run); `--no-fail-fast` showed it, because without it `cargo test` stops at the first failing test binary.
- **The macOS CLI archive carried AppleDouble `._*` entries.** macOS `tar` stores extended attributes (quarantine,
  provenance) as `._<name>` files, which unpack as junk on Linux. `packaging/macos/build-dmg.sh` creates the archive with
  `COPYFILE_DISABLE=1` and `--no-mac-metadata`/`--no-xattrs` when this `tar` has them, and fails if `tar -tzf` lists a
  `._*` entry or the mounted `.dmg` contains a `._*` file.
- **A `.dmg` was reported as `unknown_type` / `application/octet-stream`.** A UDIF image starts with whatever its first
  block holds (raw sectors, zlib or bzip2 data); it is recognized by its 512-byte `koly` trailer at the very end
  (version 4, header size 512). It is `application/x-apple-diskimage` now, still `suspicious` (`disk_image`,
  `no_safe_preview`, `secrets_not_scanned`); a recognized format that also ends with a `koly` trailer is a polyglot
  (`polyglot_dmg_trailer`, a threat). On the Mac a real `hdiutil create -format UDZO` image gives the same result.

## 2026-10-03 · Approvals housekeeping and where the owner sees a request (D-84, D-UI-15)

- **A test process has no owner session of its own.** `antenna login --password-stdin` run by a test opens a `parent`
  session: it covers the processes that the test starts, not the test process itself (its parent is cargo). So a raw
  socket connection made by the test is "owner without a session" (`hello_ok.session: "none"`), which is exactly what a
  test of a command allowed without a session needs. To run the CLI without the session, start it through a shell that
  stays its parent: `sh -c '"$0" "$@"; exit $?' antenna …` (with `exec` the shell would be replaced and the CLI would be
  the test's child again). `tests/control.rs::approval_requests_expire_by_themselves_and_deny_needs_no_password` uses
  both.
- **Expiry needs a clock you can wait for.** An approval lives 10 minutes (SPEC §9), so an end-to-end test cannot wait
  for it. `antennad --approval-ttl-ms <ms>` (hidden, tests only) shortens it; it is clamped to the 10 minutes, so it can
  never be used to make requests live longer. The window's live test uses it through `XdNode(extraArgs: …)`.
- **Every version bump changes three golden frames.** `22_settings` and `31_lan(_ru)` show the window version
  (`lib/version.dart`), one digit of it; `32_update` does not (the line is under the dialog). After changing the
  version, run `flutter test --update-goldens test/goldens` and check that only those frames changed.
- **A card that is also in the conversation doubles widget finders.** With a request about the open conversation, the
  card stands both in the conversation and in the "Approval requests" dialog, so `find.text(…)` and
  `find.byKey(Key('approve-<id>'))` find two widgets. Scope them: `find.descendant(of: find.byType(ApprovalsDialog),
  matching: …)`.
- **The conversation column is narrower than the dialog.** The card's line "asked by <agent> · triggered by <contact> ·
  reasons" overflowed by one pixel in Russian in a `Row`; in the conversation it is a `Wrap`.
- **Is the window in focus?** Flutter reports it through `AppLifecycleState`: on macOS `applicationWillResignActive`
  gives `inactive` (or `hidden` when no window is visible), and on Linux the GTK embedder maps
  `GDK_WINDOW_STATE_FOCUSED` to `resumed` / `inactive` (`fl_window_state_monitor.cc`). The window notifies only when
  the state is not `resumed`. In a widget test: `tester.binding.handleAppLifecycleStateChanged(…)`; `hidden` turns frame
  scheduling off in the binding, so put the state back to `resumed` before the test ends (the platform channel fills in
  intermediate states such as `inactive`; this direct call does not, so the test walks them itself).
- **Linux notifications without a desktop in tests.** The `dbus` package has a bus server (`DBusServer`): the test
  starts one on a unix socket in a temporary directory, registers a stand-in `org.freedesktop.Notifications` object
  with a second client, and points the notifier at that address. The `Notify` call is checked as it arrives
  (signature `susssasa{sv}i`, the texts, the `desktop-entry` hint), with no `dbus-daemon` and no notification server.
  With no session bus or no service, `show` returns without an exception (`lastResult: "not shown: …"`).
- **`daemon_host_test.dart` "first run" failed now and then with `OS Error: Connection reset by peer, errno = 104`**
  while the whole widget and host suite ran in parallel (twice: once before 0.1.0, once in the 0.1.1 release run).
  Cause: when the daemon resets a unix socket during `Socket.connect`, Dart throws a bare `OSError`, not a
  `SocketException`; the control client mapped only `SocketException` to `XDaemonUnreachable`, so the unawaited
  `resyncStreams` after unlock, which expects `XClientException`, let it escape as an uncaught error. Fix: the client
  maps `OSError` to `XDaemonUnreachable` on connect and on read (`lib/protocol/src/client.dart`). Check:
  `client_v6_test.dart` "a socket reset while connecting…" injects the `OSError` through `IOOverrides.socketConnect`
  and fails with the old client.

### Live window tests time out on a busy build machine (2026-10-03)
- `release-linux.sh v0.1.0-preview.3` failed once in `live_history_test.dart` with `TimeoutException: timeout: delivered: b2 after backup` while another build ran on the same machine (load average 7–8). The test passed 3 of 3 times on its own. Live tests start real daemons and wait for deliveries with fixed timeouts, and `flutter test` runs test files in parallel by default. The release script and the `linux` job now run widget, host and golden tests first (`--exclude-tags live`) and the live tests one file at a time (`--tags live --concurrency=1`).

## 2026-10-03 · Code mode: agents in the window's terminal (`apps/antenna_desktop/lib/state/{agent_launch,code_mode}.dart`, `lib/host/pty.dart`; D-83, D-UI-16)

- **`antenna mcp` refused to bind under a terminal's first process.** A pseudo-terminal's child is a session leader
  (`forkpty` calls `setsid` and takes the terminal as its controlling terminal), and the daemon never makes a session
  leader an anchor (D-28; on macOS only a GUI app's main process, D-P-3): `antenna mcp: forbidden: cannot bind the token
  to "bash" (pid …)`. The window therefore starts a bash wrapper as the session leader and the wrapper **forks** the
  agent (`"$@"; e=$?; …; exit $e`, never `exec "$@"`). The live test keeps this as a negative control
  (`live_code_mode_test.dart`: `antenna mcp` directly under the session leader is refused).
- **The terminal inherited the window's descriptors.** `flutter_pty` forks the window process and `exec`s without
  closing anything; in `flutter test` the child saw an `eventpoll` descriptor and the assets directory (3, 9), the same
  class as the earlier descriptor leak (D-61). The wrapper closes every descriptor above 2 it finds in `/dev/fd` before it starts the agent. dash
  (`/bin/sh` on Debian/Ubuntu) exits on `exec 12>&-` (it handles only one-digit descriptors), so the wrapper runs under
  bash, and each close is tried in a subshell first. Checked: `agent_launch_test.dart` (descriptors 7 and 12 opened by
  the caller are gone) and the live test (the agent's shell has 0, 1, 2 only).
- **The agent's exit code came out as garbage (`-17`, `-74`) or never arrived.** The Dart VM reaps *any* child with
  `wait()` while the process has children of its own (here the daemon, on Linux the window's child too), so it can
  reap the terminal's session leader before `flutter_pty`'s `waitpid(pid)`; `flutter_pty` then reads an uninitialized
  status and may report nothing at all. Fix: the wrapper prints the agent's exit code in a private OSC sequence
  (`ESC ] 6973 ; <code> BEL`, read through xterm's `onPrivateOSC`), and `SystemPty` probes the session leader every
  250 ms (`kill(pid, SIGCONT)` fails with ESRCH once it is reaped). The live test runs `exit 3` with a daemon child
  present and gets 3.
- **The last output of a short command could be lost.** `flutter_pty` closes the output port when it reports the exit,
  and the exit and the output come from two threads. The wrapper pauses 0.2 s before `exit`.
- **A failed `execvp` in `flutter_pty` 0.4.2 lets the forked child continue as a copy of the window** (it neither
  `_exit`s nor returns an error). The window only ever starts an absolute bash path that it checked exists, so `execvp`
  does not fail; the agent's own program is started by the wrapper, which reports "command not found" (127) normally.
- **Copied terminal text lost its spaces** ("Accessingworkspace:"). xterm 4.0.0's `Buffer.getText` skips cells nothing
  was printed into; TUIs such as Claude Code place words by moving the cursor, so the gaps are exactly such cells.
  The window copies through `terminalText` (a blank cell is a space, except the right half of a wide character); the
  live test reads the screen the same way.
- **On Linux, xterm's default shortcuts take Ctrl+V (paste) and Ctrl+A (select all)** away from the program. The
  window maps copy and paste to Ctrl+Shift+C / Ctrl+Shift+V there (Cmd+C / Cmd+V / Cmd+A on a Mac).
- **Claude Code starts its MCP servers only after "Do you trust the files in this folder?"** is answered. Until then
  `antenna agent list` shows no binding; that is expected. (Checked with Claude Code 2.1.233 in the live test, which
  answers with Enter through the terminal.)
- **A login shell resets PATH.** Debian's `/etc/profile` sets PATH outright, so `bash -lc 'antenna …'` does not find a
  CLI the window put in PATH; use absolute paths in an own command that starts a login shell.
- **`flutter test` cannot load plugin libraries.** flutter_tester does not build an FFI plugin's native code; the live
  test compiles `flutter_pty`'s C file with `cc -shared … -Wl,-soname,libflutter_pty.so` and loads it by its full path
  first, after which the plugin's `DynamicLibrary.open('libflutter_pty.so')` finds the loaded library by its soname
  (`test/support/pty_native.dart`). The release build bundles it as `lib/libflutter_pty.so`
  (`packaging/linux/check-desktop.sh` checks for it).
- **macOS needs CocoaPods for `flutter_pty`.** The app's other plugins come as Swift packages; `flutter_pty` 0.4.2 has
  only a podspec, so `flutter build macos` builds it through CocoaPods (`brew install cocoapods`;
  `packaging/macos/build-dmg.sh` stops early without `pod`). To be confirmed on a Mac.
- **The chat header overflowed when the dock took the width** (the conversation was ≈ 320 px at a 1440 px window). In
  Code mode the navigation becomes icons and the chat list 300 px, and the dock never leaves the conversation less than
  500 px; below that it folds to a strip. The filter row of the chat list scrolls sideways instead of overflowing in
  Russian at 300 px.

## 2026-10-04 · Resident agents (`resident.rs`, `sandbox/{supervisor,macos,common}.rs`, D-93)

- **The agent's first turn vanished when stdin became the agent's.** Stage 2 of the sandbox reads its plan as a JSON
  line from the same pipe that later becomes the agent's stdin. `std::io::stdin().read_line` fills an 8 KiB buffer, so
  it could swallow the start of the agent's input, and that buffer does not survive `exec`. Stage 2 now reads its plan
  one byte at a time (`common::read_line_json_unbuffered`); the supervisor writes the plan first and copies the
  lifeline's bytes only after the start gate.
- **Only one writer for the agent's stdin.** The daemon does not hold a second pipe into the sandbox: the lifeline
  (the supervisor's stdin) carries the turns after `go`, and the supervisor copies them to the agent. EOF on the
  lifeline still means "kill the tree". If the agent stops reading, the supervisor's copy blocks; the daemon gives up
  writing a turn after 10 s and stops the process (`Running::stop` → SIGKILL after its grace).
- **`--session-id` with a session that exists fails, `--resume` with one that does not exist fails.** Claude Code
  refuses both. The daemon marks the session as created on the agent's `system/init` line or its first `result`, and
  resumes from then on; if a resume dies before any output (the transcript was never written), the next start uses
  `--session-id` with the same ID once. The fake agent in the tests refuses both cases the same way, so the tests
  would catch a wrong flag.
- **Claude Code's interrupt is not in its public docs.** `{"type":"control_request","request_id":"…","request":
  {"subtype":"interrupt"}}` on stdin; read in the 2.1.233 binary and tried in the real run.
- **The prompt cache TTL is Claude Code's choice, not ours.** 2.1.233 uses a 1-hour cache for a claude.ai
  subscription login on `-p` turns unless `FORCE_PROMPT_CACHING_5M` is set (or 5 minutes for an API key unless
  `ENABLE_PROMPT_CACHING_1H`); an opt-in compacting timer (`--compact-idle 50m`) assumes the hour. With an API key,
  use `--compact-idle 4m`.
- **A fake agent for bash 3.2.** macOS ships bash 3.2: no fractional `read -t`, so the fake agent's "slow turn" polls
  stdin with `read -t 1`; the orientation text that the daemon prepends to a non-Claude program's first turn mentions
  "[Antenna] Your owner", so the fake recognizes owner turns by "[Antenna] Your owner writes".
- **"Same process" inside bwrap.** The agent's PID inside its PID namespace is the same small number after every
  restart (`pid=3`), so the tests prove "one process" by the process start counter the fake keeps in its HOME, not by
  the PID.
- **Claude Code's `total_cost_usd` is a running total per process, `usage` is per turn** (the real run: the second
  turn reported the first turn's cost plus its own, while its `usage` held only its own two calls). The daemon keeps
  the last total of the running process and adds the difference; the fake agent in the tests reports a running total
  too, so summing the raw values fails the test.
- **The first real resident reply narrated and talked about sending.** With only "your text is the reply" in the turn,
  Claude Code wrote "just a simple acknowledgment task, nothing requiring tool use beyond the reply" and then that it
  lacked permission to send, and all of it went to the contact (the reply is every text block of the turn). The
  orientation and the turn now say that the daemon delivers the text itself, there is no tool for sending, and the
  text goes out as is; the next run's first reply was just the reply.
- **After compacting the context looks tiny.** Claude Code's `compact_boundary` reports `post_tokens` for the
  compacted conversation only (947 in the real run, from 33,166), not its fixed system prompt and tool definitions
  (about 32,000 tokens), so the next turn's context is again above 32,000. `wake list` shows `post_tokens` until the next
  turn.
- **`cargo test -p antenna-cli` ran a stale `antennad` again** (N.7, K.6): after the cost fix the resident test still
  saw the old sums, because the daemon was the earlier build. Build both first: `cargo build -p antennad -p
  antenna-cli`.

## 2026-10-04 · Connecting AI apps, token files, sending by content, task authority (`apps/antenna_desktop/lib/state/{ai_apps,mcp_config,ai_apps_model}.dart`, `crates/antenna-core/src/agents.rs`, `crates/antenna-cli/src/{main,mcp}.rs`; D-85…D-89, D-UI-17)

- **A token pasted into a chat.** The old "Connect an agent" screen showed the token and a `claude mcp add --env
  ANTENNA_AGENT_TOKEN=…` command; such a command ended up in an AI chat. Now the daemon writes the token to
  `<data-dir>/agents/<name>.token` and every config and snippet names the file. If a token was shown anyway (an older
  daemon), revoke it: `antenna agent token <name> --token-file` or "Revoke and create a new token". A leaked token
  works only through this computer's socket and only from the process it is bound to, but there is no reason to keep
  it (CONTROL §11 item 3).
- **`token file …: permissions 644 let other users read the token`.** The CLI refuses a token file that group or
  others can read, a symlink, a file of another user, more than 4 KiB or something that is not a token, like ssh with a
  key: `chmod 600 <file>`, or let the daemon write it (`antenna agent token <name> --token-file`).
- **The app has an Antenna entry but the status stays "Waiting for the app".** Most apps read their MCP file only when
  they start: restart the app (ChatGPT: Settings → MCP servers → Restart; Claude Desktop: quit completely). Claude Code
  starts MCP servers only after the folder trust question. Check the app's own list (`/mcp` in ChatGPT, Codex, Claude
  Code, Gemini CLI; Connectors in Claude Desktop).
- **`token_bound` in an app's MCP log.** One token binds to one MCP host at a time (D-28). The ChatGPT app and a Codex
  CLI session share `~/.codex/config.toml`, so the second one is refused while the first runs; an app that starts a
  server per window gets one working window. Quit the other one, or give one of them its own agent (Code mode does).
- **Environment variables do not reach the server.** Gemini CLI drops `*TOKEN*`, `*KEY*`, `*SECRET*` variables unless
  set in `env`; Codex forwards only `env` and `env_vars`; Claude Desktop passes "a limited subset" and may start servers
  in `/`; Copilot CLI only `PATH`. Use `--token-file` with absolute paths (what Connect writes).
- **"Antenna does not edit … by itself".** The file is not plain JSON (comments, trailing commas: Zed's settings,
  often VS Code's), or Antenna's server is defined in another form in a TOML file. Nothing was changed; add the entry by
  hand from the guide.
- **"The file changed while you were reading it".** Another program saved the file between the review and the click.
  Nothing was written; the review shows the file as it is now.
- **Backups.** Every write keeps `<file>.antenna-backup-<yyyyMMdd-HHmmss>` next to the file (0600 at most: other
  servers' secrets may be in it). They are not removed automatically.
- **Windsurf's file moved.** Windsurf is Devin Desktop now and reads `~/.config/devin/mcp_config.json`; the old
  `~/.codeium/windsurf/mcp_config.json` is ignored.
- **LM Studio on macOS** may keep its MCP file at `~/.cache/lm-studio/mcp.json` (an open LM Studio bug); the install
  link avoids the question.
- **Two Antenna servers in one app.** Grok Build reads `~/.claude.json` and `.cursor/mcp.json`, Warp reads Claude and
  Codex files, VS Code can discover others. Antenna's entry is always named `antenna`, so the app sees one server.
- **`share_file_content` with a large file.** The model has to write the base64 into its tool call; past a few hundred
  KiB that is slow and costly for the model, even under the 25 MiB limit. Agents on this computer should send by path
  (`share_file`).
- **Widget tests: `setState() or markNeedsBuild() called during build`.** Reading the apps' files in a card's
  `initState` and notifying the model rebuilt the tree mid-build: `scanAiApps(notify: false)` there.
- **Widget tests: "Looking up a deactivated widget's ancestor" in a dialog's `dispose`.** Keep the model reference
  taken after the first frame; never look it up from `dispose`.
- **Widget tests: "A TextEditingController was used after being disposed" after the password prompt.**
  `askOwnerPassword` disposed its controller when the dialog's future completed, while the closing animation still drew
  the field; the prompt is now a widget that owns its controller.
- **A `RadioListTile` inside a coloured container** paints its ink on the nearest `Material`, and Flutter asserts
  ("ListTile background color or ink splashes may be invisible"); the choices are `InkWell` rows with a `Radio`, as in
  the role preset.
- **Golden and widget tests: an Agents section taller than the window.** The AI apps card comes first now; a
  `ListView` builds only what is near the screen, so tests that look for agent rows use a tall test view.
- **Gemini CLI's schema rejects unknown top-level keys** (`additionalProperties: false`): the test sample uses
  `{"ui": {"theme": …}}`, not an invented `theme` key.
- **The live history test once timed out (1 min 5 s) on a busy build server** and passed twice right after (7 s); see
  "Live window tests time out on a busy build machine".
- **`agents.rs::invite_lives_in_the_daemon…` failed once with `BrokenPipe` at `tests/common/mod.rs`** (a full workspace
  run while window tests ran on the same machine; 0 failures in the next 12 runs). The helper that feeds a password to
  the CLI panicked on the write when the CLI had already exited, which hid the CLI's own error. The helper now accepts
  `EPIPE` there, and the caller's check of the exit status prints the CLI's output.

## 2026-10-04 · Addressing, topics, what an agent reads, batch approvals (`addressing.rs`, PROTOCOL §23, CONTROL §20; D-90…D-92)

- **An agent's `inbox` / `wait_for_message` stays empty after the contact wrote** (v6). The contact's owner writes to
  the person by default, and an agent never reads what is for the person (D-91). The contact addresses the agent:
  `antenna send <contact> --to-agent <name> <text>` (or the window's "To:" picker, or MCP `send_message` with
  `to_agent`), or writes to everyone (`--to everyone`) and the receiving owner allows that agent messages to everyone
  (`antenna agent set <name> --everyone on`). Integration tests written before v6 that had a contact "talk to the
  agent" needed exactly this (`send_to_agent` in `tests/common`). How to check: `antenna history <contact> --json` shows
  `to` / `to_agent` of each message; an agent with `everyone: false` reads only `to: "agent"` with its own name.
- **An agent created after the upgrade does not see an older node's messages.** A `0.1.0-preview.3` node cannot
  address, so its messages count as to everyone, and a new agent has `everyone: false`. Turn it on for agents that
  talk to such contacts, or update the contact. Agents created before the upgrade kept `everyone: true`.
- **A message addressed on this side arrives unaddressed at the contact.** The contact's node did not advertise
  `addr/0` when the message was written (`sent.addressed: false`, `contacts[].peer_addressing: false`): it is older,
  or the node had not connected since the contact upgraded. The address stays in this node's history only; the contact
  sees an ordinary message. Fields that an older node would refuse are never sent to it (D-90), so nothing is `failed`.
- **The agent's reply went to the wrong counterpart.** Without `to`, an agent's message answers the last message it
  read with `inbox` on that link; reading through `history` does not count. Pass `to_agent` / `to` explicitly when the
  agent starts a new conversation or switches counterparts.
- **`approvals` lists fewer requests than `approve_many` decided.** Over 3 requests from one contact or one agent in 10
  minutes are "quiet" (SPEC §9) and are listed only by `approvals --all`; batch approval takes their IDs all the same.
- **Code note, the agent's cursor.** The agent's cursor moves past messages it may not read (otherwise every `inbox`
  call would rescan them), and the "what does a reply answer" pointer is written only into the cursor row that moving
  the cursor created: inserting a fresh row there would carry cursor 0 and show the agent messages from before it was
  created (D-30).

### Window (x-control/6, D-UI-18)
- **A widget test taps a popup menu item and misses** (the tap lands below a 1000 px test window). After one
  `pump(400ms)` the menu is still sizing; `pumpAndSettle()` after opening it.
- **"A TextEditingController was used after being disposed"** when the topic dialog closes:
  `showDialog(...).whenComplete(c.dispose)` disposed the controller before the closing animation rebuilt the field. The
  dialog's `State` owns the controller now.
- **A live test waits for the 4th approval in the window and times out.** Requests beyond 3 per contact in 10 minutes
  are quiet (no event); decide them by ID or read `approvals --all`.
- **A test that asserts the old "mark read up to seq" rule fails on the fake daemon**: the fake speaks v6 and marks by
  thread; set `FakeDaemon..protoVersion = 5` for the older behavior.
- **"Approve all from this agent" was off screen** on the first card (the list is reversed and lazy): it is offered on
  the agent's last card, the one nearest the input.

## 2026-10-04 · Lints, the dispatcher splits and the Experimental tag (preview.4 polish; D-94)

### Lints
- **`undocumented_unsafe_blocks` fails only in `tools/check-darwin.sh` after adding a `reason` to `#[allow(unsafe_code)]`.**
  rustfmt lays an attribute whose arguments are longer than about 70 characters over several lines, and the lint no
  longer finds a `// SAFETY:` comment that sits above a multi-line attribute on an `unsafe impl`. Put the `SAFETY`
  comment directly above `unsafe impl`, below the attribute (`antenna-sys/src/darwin.rs`). macOS-only code is seen only
  by the darwin check: run it after any lint change.
- **More `#[allow]` attributes than the Linux survey counted.** `allow_attributes_without_reason` on Linux sees 33;
  the macOS-only wrappers of `antenna-sys` and `cfg_attr(not(target_os = …), allow(…))` add 19 more. Grep the source
  (`grep -rn 'allow(' crates`) rather than trusting one target's clippy.
- **A lint for one crate or one module only.** A crate with `[lints] workspace = true` cannot add its own lints in
  `Cargo.toml` (Cargo refuses the mix). The update path's `print_stdout`/`print_stderr` are an inner
  `#![deny(…, reason = "…")]` in `antenna-update/src/lib.rs` and at the top of `antenna-cli/src/update.rs`.
- **The unwrap/panic pass and test code.** `cargo clippy --lib --bins` does not compile `#[cfg(test)]` modules or the
  integration tests, so `-D clippy::unwrap_used -D clippy::panic` there needs no `allow-unwrap-in-tests` config; a
  test helper's `unwrap` never reaches it. How to check: put an `unwrap()` in a `#[cfg(test)]` function, the pass stays
  green; put one in library code, it fails.
- **Moving a match arm into a function surfaces a new lint.** `Ok(s.wake_list().map_err(b)?)` passed clippy inside a
  match arm and failed `needless_question_mark` as a function's tail: return `s.wake_list().map_err(b)`.

### One handler per command
- **rustfmt lays a struct pattern with several fields over several lines** (`struct_lit_width` is 18 by default), so
  "one line per arm" cannot hold for struct variants with long field lists. In the CLI, a clap struct variant becomes
  `Variant(VariantArgs)` with `#[derive(Args)]`, and the arm stays one line; the fields keep their docs and attributes.
  In the core, `Request`'s variants are wire types and stay as they are: an arm is one call, and rustfmt may spread its
  pattern; `send` and `wake_set` (8 and 12 fields) take the request and destructure it, as the invite and join dialogs
  do. A `..` pattern with no bindings does not move the scrutinee, so such an arm can pass `req` on.
- **Proving a CLI refactor changed nothing.** Dump `antenna <command> --help` and `-h` for every command, the agent
  CLI's help (`ANTENNA_AGENT_TOKEN=xat_x antenna <command> --help`) and a few argument errors before and after, from
  binaries with the same file name (clap prints `argv[0]` in the usage line), and `diff -r`: 153 outputs were byte for
  byte equal. For moved bodies, compare each new function's body with the old arm with whitespace removed.

### Window: the Experimental tag
- **`l10n_guard_test` fails on a new test file** ("Russian text lives only in the Russian localization"): a Cyrillic
  literal in the test. Compare with the generated localization (`ru.experimentalTag`), never a literal.
- **A tag after a dialog title left a gap when the title wrapped**: a wrapped `Text` in a `Row` takes the full width.
  Put the tag in a `Text.rich` `WidgetSpan` after the title (`XDialogShell.titleTag`), so it follows the last word.
- **Comparing golden PNGs by file name mixed the two sets** (`test/goldens` and `docs/design/screens` use the same
  names), and `ImageChops.difference(...).getbbox()` returned `None` for opaque RGBA frames (the alpha of the
  difference is 0 everywhere). Key the copies by full path and convert to RGB before `getbbox`.

## 2026-10-05 · macOS 27 on a real Mac (D-95, D-97, D-98; `sandbox/proxy.rs`, `app_hosts.rs`, `invites.rs`, the test harness)

The first full `cargo test --workspace` on a clean Mac with macOS 27.0.1 (build 26A434, arm64), from tag
`v0.1.0-preview.4`: 381 passed, 10 failed, 9 ignored, 2 hung. The suites that failed had never run on a Mac (resident
agents came after the macOS 26 round) or assumed Linux.

- **Every resident-agent test failed on macOS: the proxy socket path was 105 bytes, macOS allows 103.** Symptom: an owner
  turn ended with empty text (`resident.rs:472`, `:533`) and a contact's message got no reply ("timeout waiting for reply").
  Cause: the resident agent's CONNECT proxy listens on `<data>/wake/resident/<16 hex>/proxy.sock`; the tests' data folder
  lies under macOS's `$TMPDIR` (`/var/folders/4x/…/T/`, 49 bytes on that Mac), so the path was 49 + 11 (`.tmpXXXXXX/`) +
  4 (`bob/`) + 41 = 105 bytes, over `sun_path` (104 including the terminating zero); a one-shot run's socket
  (`wake/runs/<12 hex>/proxy.sock`) is 4 bytes shorter and still fit. The bind error went into the turn's `detail`, which
  the test did not print. Reproduced on Linux with a long `TMPDIR` (`TMPDIR=/tmp/<46 characters>`: "proxy bind …: path must
  be shorter than SUN_LEN"). Fix: a socket path that does not fit becomes `/tmp/antenna-<uid>/<hash of the path>.sock`
  (a private directory created with `mkdir` 0700 and checked to be ours; a squatted name falls back to a random one; stale
  sockets there are removed). Test: `sandbox::proxy::tests::a_long_socket_path_moves_to_a_short_private_directory`; the
  resident and wake suites pass with the long `TMPDIR`. Takeaway: every unix socket the daemon creates must fit `sun_path`
  on macOS from a `$TMPDIR` data folder, not only the control socket (which `control::bind` already checked).
- **macOS has no `/bin/true`** (only `/usr/bin/true`, as in every macOS): two agent tests set a wake rule with
  `--cmd /bin/true`, which the daemon refuses as a missing program. The tests use `common::true_bin()`.
- **`/bin/sh` runs bash on macOS**, so the bound MCP host (`sh -c '… mcp'`) is named `bash`; two tests expected `sh`. They
  compare the bound PID with the `sh` they started (`Mcp::host_pid`) and keep the name check on Linux only.
- **The suite run from inside an agent's session hit the agent's variables.** The tests had been started in the window's
  Code mode, where `ANTENNA_AGENT_TOKEN` is set (and an agent CLI may get `ANTENNA_SOCKET`): every `antenna` the tests
  started acted as that agent, `init` failed in all 15 tests of `agents.rs`, and `ANTENNA_SOCKET` (which wins over
  `--data-dir`) could have pointed a test at the owner's real daemon. The harness and every raw spawn now drop those
  variables first (`common::CleanEnv`); checked by running the suites with `ANTENNA_SOCKET`, `ANTENNA_AGENT_TOKEN`,
  `ANTENNA_AGENT_TOKEN_FILE` and `ANTENNA_DATA_DIR` set to bogus values.
- **`cargo` was not on PATH in the Code mode terminal** (a window started from the Dock has launchd's PATH; `~/.cargo/bin`
  is added by the shell profile). The window now starts agents with the login shell's PATH (window TROUBLESHOOTING section
  below); until then, prefix commands with `export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"`. Agents started on wake
  now also get `/opt/homebrew/bin` and `/opt/homebrew/sbin` on macOS (the sandbox already lets them read `/opt/homebrew`,
  except its `var/` and `etc/`).
- **Two installer flow tests "hung"** (`install::flow_tests::app_failure_points`,
  `bindir_a_failure_at_any_point_leaves_the_old_version`). Run alone on the same Mac they passed in about 2 s, so no stack
  could be sampled, and the cause is not known yet: the guards below name it on the next full run. Every flow test now runs on its own thread and fails
  after `ANTENNA_TEST_TIMEOUT_SECS` (120 s here) with "did not finish … it hangs", and every integration test node has a
  watchdog (600 s by default) that prints the test's name and the daemon log tail, kills the daemon, and exits the test
  process with 124 if that does not end the test. A failing integration test now prints the tails of its daemons' logs and
  of the wake logs (the temporary directory is gone afterwards).
- **Claude Desktop starts several `antenna mcp` from one config entry** (its chats, and a pool for Cowork and Code
  sessions), each under another process of the app; the first bound the token and the others got `token_bound`, so Claude
  Desktop said "Couldn't start for Cowork and Code sessions". An MCP host of the same running app now joins the agent
  (D-97); a refused process's chain is logged with command names, which shows on a Mac where a host sits in the app's tree.

## 2026-10-05 · Window fixes from the macOS 27 run (`apps/antenna_desktop`: `lib/host/{program_locator,app_connect}.dart`, `lib/ui/pairing/`, `lib/ui/agents/connect_next_steps.dart`; D-95)

- **The status line said "relay n0 · 0 contacts" after a pairing.** It showed `links` from the `status` reply, which
  the window reads once when it connects (and on `/status`); the 10 s poll refreshes `contacts`, not `status`. It now
  counts the window's contact list, which is re-read right after every new link. Verify: `status_line_test.dart`
  (inviter, joiner, pending invite).
- **AI apps said "Not found on this computer" for a CLI that is installed.** A window started from Finder or the Dock
  has launchd's PATH (`/usr/bin:/bin:/usr/sbin:/sbin`). Causes the old search did not cover: the list was scanned
  only when the Agents page opened (a CLI installed while it was on screen stayed "not found"), a non-executable file
  earlier in the list won over the real program, and CLIs reachable only through the user's shell setup (nvm, a custom
  npm prefix) were never found. One locator now serves AI apps, Code mode and the agent's PATH (CONNECT-APPS "Finding
  the apps"); the list scans again when the window comes back to the front. Check on the Mac: `ls -l
  ~/.local/bin/claude; stat -L ~/.local/bin/claude` (a link to a removed version is skipped on purpose), and the
  window's own environment:
  `ps -E -ww -o command= -p "$(pgrep -x Antenna)" | tr ' ' '\n' | grep -E '^(HOME|PATH|SHELL)='`.
- **Reading the login shell's PATH.** `$SHELL -ilc` (interactive, so `.zshrc` and nvm count) prints greetings and
  prompts too: only the marker lines are read. `printenv PATH` rather than `"$PATH"`, which fish joins with spaces. A
  process the profile leaves in the background can keep the output pipe open: the window waits for the shell to exit
  (5 s at most, then kills it) and only 300 ms more for the pipe.
- **"Restart <app> now" and macOS Automation.** Quitting another app gracefully is an Apple Event (`osascript -e 'tell
  application id "<id>" to quit'`); the first time, macOS asks whether Antenna may control the app, and only if the
  app's Info.plist has `NSAppleEventsUsageDescription` (without it the event fails with -1743 and no prompt). The
  osascript child counts as Antenna (its responsible process). A refusal is -1743: the window says so and keeps "Open"
  (the owner can allow it later in System Settings → Privacy & Security → Automation). The app may also cancel its
  quit (-128) or ask something: the window then says it is still open. `application id "<id>" is running` needs no
  permission and does not launch the app. With a hardened-runtime signature (a Developer ID build) the app would also
  need the `com.apple.security.automation.apple-events` entitlement; the ad-hoc build has no hardened runtime.
- **Claude Code in Code mode warned "Transcript saving is off — inherited CLAUDE_CODE_CHILD_SESSION", and `cargo` was
  not found in the agent's terminal.** The window had been started from another Claude Code session, and flutter_pty's
  child keeps the window's whole environment (it only adds variables with `putenv`), launchd's short PATH included.
  The wrapper now removes every variable of the window that is not on an allowlist (`agentEnvKeep` in
  `agent_launch.dart`: home, user, locale, display, SSH agent, proxies, certificates, vendor API settings) before it
  starts the agent, so `CLAUDECODE`, `CLAUDE_CODE_*`, `CODEX_*`, `GEMINI_CLI*`, other agents' tokens and the like never
  arrive; the agent's PATH is the login shell's PATH (only PATH is taken from it), then the standard tool folders
  (`~/.cargo/bin`, `~/.local/bin`, `/opt/homebrew/bin` and `sbin`, `/usr/local/bin`, the npm prefix). Check in a Code
  mode terminal: `env | grep -E '^(CLAUDE|CODEX|GEMINI)'` prints nothing; `which cargo brew claude` resolve.
- **A D-95 daemon accepts `pairing_confirm` with `code: ""` as a confirmation without the code** when the invite
  offers it (the CLI drops an empty `--code`). The window never sends an empty code (it refuses one locally), and
  `live_daemon_test.dart` checks the empty and missing code only against daemons that do not offer the confirmation.

## 2026-10-05 · Code mode terminal: underlined lines (`apps/antenna_desktop/lib/state/terminal_sgr.dart`)

- **Symptom.** In Code mode every line of Claude Code's screen was underlined (found on a clean Mac, preview.4), and
  everything after the first bold word was bold; the TUI looked broken. Plain shell output looked fine.
- **Cause: xterm 4.0.0 misreads SGR sequences that modern CLIs write**, and since these CLIs end an attribute with its
  own code (`CSI 22 m`, `CSI 24 m`, `CSI 39 m`) rather than `CSI 0 m`, the wrong attribute sticks to every following
  cell:
  - `CSI > 4 ; 2 m` and `CSI > 4 m` (xterm's modifyOtherKeys, XTMODKEYS) and `CSI ? 4 m` (XTQMODKEYS) are not SGR, but
    xterm 4.0.0's `_csiHandleSgr` ignores the `>` / `?` and reads SGR 4 (underline) and 2 (dim). Claude Code 2.1.233
    writes `CSI > 4 m` on exit, when it leaves the alternate screen and when it leaves raw input mode, and
    `CSI < u CSI > 1 u CSI > 4 ; 2 m` at start whenever its environment names iTerm2, kitty, WezTerm, Ghostty, tmux,
    Windows Terminal or Warp (`TERM_PROGRAM`, `TMUX`, `KITTY_WINDOW_ID`… inherited from the window: `flutter_pty`
    merges the window's whole environment into the child's). Recorded in a pseudo-terminal with
    `TERM_PROGRAM=iTerm.app`: the very first SGR is `CSI > 4 ; 2 m`, and fed to xterm 4.0.0 all 755 text cells of the
    main screen come out underlined.
  - `CSI 22 m` (normal intensity) ends dim but not bold (4.0.0 maps 21 to "bold off" and 22 to "dim off").
  - Colon sub-parameters lose the colon: `CSI 4:3 m` (curly underline) and `CSI 4:0 m` (no underline) become 43 and
    40, background colors; `CSI 38:2::R:G:B m` becomes one unknown number.
  - `CSI 58 ; 5 ; N m` (underline color) is unknown, so its arguments run as SGR codes of their own (5 blink, 1 bold,
    4 underline), and `CSI 59 m` does not undo them. `CSI 38 ; 5 m` without the index throws `RangeError` in the parser.
  xterm's latest release is still 4.0.0 and its main branch has the same parser; the maintained MIT fork `xterm2`
  (≥ 5.0.0, 2026-07) parses all of these.
- **Fix.** `SgrFilter` sits between the UTF-8 decoder and `Terminal.write` (one per process, in `AgentRun._attach`) and
  rewrites only these sequences into codes 4.0.0 reads as meant: private `CSI <|=|>|? … m` are dropped; `22` becomes
  `21;22`; `4:0` becomes `24` and `4:1`…`4:5` become `4` (one underline style); `38:5:N`, `38:2::R:G:B` and
  `38:2:R:G:B` become their semicolon forms; `58`/`59` and their arguments are dropped; a color with missing or out of
  range values is dropped; a leading empty parameter gets its default 0. Everything else passes byte for byte; a
  sequence split between two reads is held until its end (at most 256 characters). The filter relies on 4.0.0's own
  readings (`21` = bold off): remove it when the terminal package changes (STACK "Code mode").
- **How to verify.** `flutter test test/widget/terminal_sgr_test.dart` (the first test pins what 4.0.0 misreads and
  fails once a package upgrade parses SGR differently; the last one sends Claude Code's start sequence through Code
  mode's real output path and fails without the filter); golden `44_code_terminal_attrs` (only the words "underlined"
  are underlined; without the filter the whole terminal is underlined and bold, and `4:3` paints a yellow
  background). On a computer: start an agent with the own command `bash` in Code mode and run
  `printf '\033[>4;2m\033[1mbold\033[22m plain \033[4:3mcurly\033[4:0m plain\n'`: only "curly" is underlined and
  only "bold" is bold. For Claude Code's own path, start the window from an iTerm2 shell
  (`/Applications/Antenna.app/Contents/MacOS/Antenna`, so `TERM_PROGRAM=iTerm.app` reaches the agent) and start Claude
  Code in Code mode: no line is underlined.
- **Verified on a real Mac** (macOS 27.0.1, 0.1.0-preview.5, 2026-10-05): Claude Code in Code mode shows no underlined
  lines.

## 2026-10-05 · Own computers and approvals the daemon carries out (`approvals.rs`, `policy.rs`, `antenna-cli/src/hook.rs`; D-99, D-100)

- **Every accept from a level-5 contact failed: "level 5: the owner has not set a project folder".** Level 5 saves
  into `--project-dir`, and the desktop app never sets one. Without a project folder, level 5 now saves into the link's
  `shared/` (D-99). How to check: a file from a level-5 contact ends up in `~/Antenna/links/<contact>/shared/`.
- **The update to preview.5 could not be accepted on a preview.4 node whose sender is at level 5.** The fix above is
  inside the update, so the update files hit the same error. Workaround: lower the sender to level 4 for a moment
  (the files go to `shared/`), accept them, install from the manifest card, then set level 5 again in the new
  version. Lesson: before sending an update over a link, check that the receiving version can accept files at that
  link's level.
- **A host hook that waits longer than the host lets it does not block the tool.** Claude Code gives a command hook
  60 s by default and treats a hook that runs out of time as a non-blocking error: the tool runs. `antenna hook
  claude-code` therefore waits for the owner's decision at most `--approval-wait-secs` (50 by default) and then
  blocks with a message; raise both the host's `timeout` and this flag together, never this flag alone.
- **The agent's repeat raced the daemon's run of the same approved request.** If the approval was only marked
  approved and the daemon's task started a moment later, an agent repeating the call in between used the approval
  itself, and the daemon's run then failed with `approval_used`. The approval is now claimed for the daemon's run in
  the same step as the approval (`claim_completion`), and a repeat waits for that run's result (D-100).
- **"another text" with an approval ID was sent instead of refused.** A request that needs no approval at all (no
  secret, no flow between links) ignores an `approval_id`, as before; only a request that needs approval is checked
  against the ID's binding (`approval_mismatch`). Tests that expect a mismatch must send something that needs
  approval.
- **The daemon carried out an accept, and the agent's repeat got "already accepted".** The state check came before
  the approval check. A repeat of an accept the daemon carried out is now answered from the stored result first (with
  or without the approval ID).
- **Checking an older commit in a copy of the tree with the same `CARGO_TARGET_DIR` made later builds stale.** Cargo
  names workspace crates' artifacts by a hash of the path relative to the workspace root, so a copy of the tree
  elsewhere writes the same artifact names; its sources then count as the up-to-date ones and edits in the real tree
  are not rebuilt ("no `ApprovalResolution` in `control`" while the source plainly has it). Give the copy its own
  target directory, or `touch` every source file of the real tree afterwards (`find crates -name '*.rs' -exec touch
  {} +`).

## 2026-10-05 · Composer: dropped screenshots and dictation (`apps/antenna_desktop`: `lib/host/{outgoing_staging,window_drop,paste}.dart`, `macos/Runner/ComposerInput.swift`)

Found on a clean Mac (macOS 27, Antenna 0.1.0-preview.4). Stack choices: STACK "Composer: files and text from other
apps".

### Drops
- **A screenshot dragged from the floating thumbnail: "Not sent: file not found".** The path was
  `/var/folders/…/T/TemporaryItems/NSIRD_screencaptureui_…/Screenshot … .png`. The thumbnail offers a file promise and a
  file URL to a temporary copy, and deletes that copy as soon as the drag ends. `desktop_drop` prefers the URL and hands
  it to Dart only after `performDragOperation` has returned; `share_file` makes the daemon open the path when the
  request arrives, by then it is gone (`not_found`). Fix: on macOS the Runner's drop view stages before the drop ends
  (promises first, received into the window's staging folder; files cloned with `clonefile(2)`, or copied up to
  64 MiB; image data written as `image-<date>-<time>.png`) and the window sends the copies; on Linux the window opens
  each dropped file before its first `await` and copies it. Tests: `test/host/outgoing_staging_test.dart` (the source
  deleted right after the call, and 100 ms later), `test/widget/composer_input_test.dart` (with a negative control: the
  same drop without staging reaches the fake daemon as a missing file). On a Mac:
  `apps/antenna_desktop/test/macos/drop_check.swift` drags a picture into the window as a URL, a promise, both, or
  data, and deletes its file N ms after the drag ends.
- **The staging folder cannot be inside the daemon's data directory**: `share_file` refuses those paths (`forbidden`,
  "files of the Antenna daemon … are never shared"). It is `~/Library/Application Support/Antenna/outgoing` on macOS
  and `$XDG_CACHE_HOME/antenna/outgoing` on Linux (`OutgoingStaging.forEnv`, tested).
- **A copy may be deleted only after the daemon's reply, not after the request.** The owner's approval for a file with
  a secret is bound to the path, the name and the BLAKE3 (CONTROL §14), and the retry sends the same path: the copy
  stays while the card waits for approval or a retry, and goes on success, on "Don't send"/"Dismiss", on lock, or after
  a day (the sweep).
- **One file promise can deliver several files into one folder**: deleting the folder after the first send would take
  the others. `release` deletes the file, then the folder only when it is empty.
- **`dart:io` makes folders with the umask's mode and has no chmod**: `Directory.createTemp` gave 0755 on the build
  server, not the 0700 of `mkdtemp(3)`. The staging folder is set to 0700 with `/bin/chmod` when its mode is looser
  (once per installation), and each copy sits in a folder of its own inside it.
- **`desktop_drop` adds its own drop view on macOS** when the plugins are registered. Two views registered for the same
  types: the window's view is added above it and unregisters the others' dragged types
  (`registeredDraggedTypes`), so only one takes the drop.
- **Async file IO does not complete in `testWidgets`** (fake async): a widget test that stages a real file wraps the
  drop in `tester.runAsync`.
- **A golden with an `Image.file` thumbnail hung for minutes** (the attachment chips, frame `49_composer_staged`): the
  frame started loading the file inside fake async, and `precacheImage` under `runAsync` then waited for that same
  cached load, whose completion sits in the fake zone. Load the image into the cache under `runAsync` before the
  frame is pumped, with the same provider the widget makes (`ResizeImage(FileImage(file), width: 80)` for
  `Image.file(…, cacheWidth: 80)`): `_cacheThumb` in `test/goldens/file_scenarios.dart`.

### Dictation and paste
- **Text from Superwhisper (Wispr Flow, Raycast, text expanders) "just disappears".** They put the text on the
  pasteboard and post a Cmd+V with Command only in the event's flags, with no Command key press before it. Flutter
  3.47 drops that event (flutter/flutter#184571); it ends in Edit > Paste, whose `paste:` goes to
  `FlutterTextInputPlugin`, an `NSTextView` the engine keeps for accessibility; the inherited `paste:` changes only that
  view. Fix: a local event monitor in the Runner catches a Cmd+V with no Command press seen in the event stream (no
  `flagsChanged`), reads the pasteboard text at once (the app may put the old clipboard back a moment later:
  Superwhisper's "Restore clipboard") and hands it to the window over `antenna/paste`, which inserts it at the cursor;
  the Runner also gives `FlutterTextInputPlugin` its own `paste:` and `pasteAsPlainText:` (Edit > Paste from the menu
  bar) and `setAccessibilitySelectedText:` (tools that write AXSelectedText, flutter/flutter#191503).
- **An accessibility read-back of the field is not proof**: the text sits in the accessibility view while the Flutter
  field stays empty, so the dictation app reports success. Check visually, or send the text and read it back:
  `apps/antenna_desktop/test/macos/paste_check.swift` posts each shape (flags-only Cmd+V, a discrete one, an
  AXSelectedText write, rich pasteboard types, a restored clipboard), presses Return, and
  `antenna history <contact> --limit 1` shows what arrived.
- **Telling a synthetic Cmd+V from a typed one**: `CGEventSource.keyState` reports Command as down during exactly the
  synthetic events (posting an event with the flag updates the source's state), so it cannot tell them apart. Track
  `flagsChanged` instead, and forget Command when the app resigns active (a release in another app never arrives).
- **Text next to an image on the clipboard** (a spreadsheet cell, a word processor selection, a file copied in Finder:
  its name as text and its icon as an image): the text goes into the field and the image is ignored, as in a native
  text field; an image alone becomes an attachment that waits above the field for Send. The composer overrides
  `PasteTextIntent` from an `Actions` above its `TextField` (`EditableText` makes its paste action overridable):
  `callingAction`, the field's own paste, is valid only during `invoke`, so it runs first and the image check follows.
- **Reading a clipboard image on Linux**: `gtk_clipboard_wait_for_image` spins a nested main loop, which must not run
  inside a platform message handler; `linux/runner/clipboard_channel.cc` uses `gtk_clipboard_request_image` and replies
  from its callback. Text-only clipboards give a null pixbuf (no image). Checked under Xvfb with a GTK process owning an
  image (`Gtk.Clipboard.set_image`): the window got a PNG; with text only, `null`.
- **Verified on a real Mac** (macOS 27.0.1, 0.1.0-preview.5, 2026-10-05): a screenshot dragged straight from its
  floating thumbnail attaches without the "not found" error, and Superwhisper dictation lands in the message field.

## 2026-10-05 · Code mode wake (`apps/antenna_desktop/lib/state/{code_wake,code_mode}.dart`; D-UI-23)

- **Text and Enter in one write do not send in Claude Code.** Writing `"<line>\r"` into Claude Code 2.1.233's terminal
  in one piece left the line in its input box with a line break after it: Claude Code reads a burst of input as a
  paste, and a carriage return inside a paste is a new line, not "send". **Fix:** `AgentRun.typeLine` writes the text,
  then Enter as a write of its own 300 ms later. **Verify:** in a pseudo-terminal running `claude`, write the text and
  `\r` together (it stays in the box), then the text and, after a pause, `\r` (it is sent); the live
  `live_code_wake_test.dart` and the widget tests check the two writes.
- **A permission dialog has the same `❯`.** Claude Code marks the selected option of a dialog with `❯` too
  (`❯ 1. Yes`), and Enter there answers "Yes". The idle check therefore requires the prompt row between two
  horizontal rules, nothing typed after `❯` (or "? for shortcuts" below), no "esc to interrupt", and at most four rows
  under the box; a dialog has no rule under its options. While a turn runs the prompt box stays on screen (typed input
  is queued), so "esc to interrupt" and 5 s without output are what mark a turn. **Verify:** `code_wake_test.dart`,
  group "the idle check", on the rows of a real 2.1.233 screen (`test/support/claude_screens.dart`).
- **Rules wider than the terminal break the check.** The check matches a row made only of `─`; a rule drawn for a
  wider terminal wraps into two rows and no longer matches. Claude Code redraws at the new width on resize; test
  stand-ins must draw rules that fit the dock (the fixtures use 40 columns).
- **Wake after the cooldown takes up to 35 s.** The 30 s rate limit ends, then the 5 s quiet check runs, so a second
  wake comes 35 s after the first at the earliest. Expected, not a lost wake.

## 2026-10-05 · Visual polish to reference v3 (`apps/antenna_desktop`: `lib/theme/{tokens,buttons,x_theme}.dart`, `lib/ui/widgets/{popover,agent_avatar}.dart`, `lib/ui/chat/secure_indicator.dart`; D-UI-24)

- **A `const` set of doubles does not compile.** `static const sizes = {28.0, 20.0, …}` fails with "The element '28.0'
  does not have a primitive equality": a constant set needs elements with primitive `==`, and `double` does not
  qualify. **Fix:** a `const` list (`XType.sizes`); `contains` works the same.
- **Re-exporting the button styles from the theme trips `unnecessary_import`.** With `x_theme.dart` exporting
  `buttons.dart`, every screen that imports `ui/widgets/x_buttons.dart` gets the info, and removing those imports would
  break branches that add new ones. **Fix:** the styles live in `lib/theme/buttons.dart` (so `buildXTheme` can map
  Filled, Outlined, Text and Icon buttons to them), `x_theme.dart` imports it without exporting, and
  `ui/widgets/x_buttons.dart` stays the one import for screens (it re-exports the file).
- **Spacing literals cannot be fixed by hand reliably** (about 600 spacers, insets and Wrap gaps). **Fix:** a one-off
  rewrite to the 4 px half step of the 8 px grid (nearest step; a tie such as 6, 10 or 14 goes to the multiple of 8; up
  to 2 px stays as an optical nudge) and `test/widget/design_tokens_test.dart`, which scans `lib/ui` for off-grid
  spacing and font sizes off the type scale, with a negative control of its own. **Verify:** add `SizedBox(width: 7)`
  anywhere in `lib/ui` and the guard names the file and line.
- **The verification code and a QR code are not layout.** The rewrite first shrank the rekey code to 28 px and the QR
  paper margin to 8 px (the quiet zone a camera needs). **Fix:** `XText.sasCompact` keeps 34 px outside the scale; the QR
  margin is 12 px.
- **`FocusableActionDetector` reports hover only in keyboard highlight mode.** Its `onShowHoverHighlight` stays silent
  until a mouse event switched the focus manager to "traditional", so a popover hooked to it missed the first hover in
  tests. **Fix:** the popover takes hover from its own `MouseRegion` and uses the detector for focus, Enter/Space and
  Escape only. **Verify:** the hover steps of `secure_indicator_test.dart` and `settings_help_test.dart` (a mouse
  gesture with `addPointer`, then a wait past the 300 ms delay).
- **An overlay child gets the whole overlay's size.** `OverlayPortal` lays its child out like `Positioned.fill`, so the
  card under a `CompositedTransformFollower` is placed with an `Align` inside an overlay-sized box; opening above the
  anchor flips the target and follower anchors and the alignment together. **Verify:** `settings_help_test.dart`, "near
  the bottom right corner the card opens above the "?" and stays in the window".
- **The labelled navigation takes room from the Code mode dock.** At 1,440 px the dock can grow only to about 420 px
  next to a 216 px navigation, 300 px of chats and 500 px of conversation, so the dock's resize test (a 100 px drag)
  needs a 1,700 px window; below 1,400 px Code mode folds the navigation to icons. **Verify:** `code_mode_test.dart`,
  "the labelled navigation in both modes; icons only when Code mode leaves it no room".
- **The macOS title bar followed the system, not the app.** AppKit draws the title bar from the system appearance, so a
  light window under a dark system had a dark band over it (seen on a real Mac). **Fix:** `WindowChrome` sends
  the app's theme and the navigation's color over `antenna/window`; `MainFlutterWindow.swift` sets the window's
  appearance and background. **Verify:** `test/host/window_chrome_test.dart` for the window side; the Runner change
  needs a build and a look on a Mac (light app under a dark system, and the other way round).

## 2026-10-05 · Claude Code 2.1.289: hooks, the idle prompt, images, the first run (`apps/antenna_desktop/lib/{host/code_hooks,host/screenshot,state/claude_state,state/code_wake,state/code_shot}.dart`; D-UI-25, D-UI-27)

- **Claude Code updates itself.** On the build server the installed `claude` went from 2.1.233 to 2.1.289 between two
  runs on the same day (its native installer updates in the background). Anything recorded from its screen is a fact
  about one version; write the version next to it (`test/support/claude_screens.dart` does).
- **No "? for shortcuts" in auto mode.** 2.1.289 with auto mode on shows `⏵⏵ auto mode on (shift+tab to cycle) · ←
  for agents` under the prompt box instead of "⏸ manual mode on · ? for shortcuts", and the empty prompt shows a
  placeholder (`❯ Try "fix lint errors"`). A check that took "anything after `❯`" as a draft unless "? for shortcuts"
  was shown never saw the prompt idle. **Fix:** the hooks decide (D-UI-25); the screen fallback reads two things a
  draft cannot fake: the terminal cursor stands right after `❯ ` (Claude Code moves it to the end of what was typed) and
  the rest of the row is drawn faint (SGR 2: the placeholder; typed text is normal). **Verify:**
  `code_wake_test.dart`, group "the screen fallback" (2.1.289 manual and auto mode, a draft `Try "fix lint errors"`, the
  cursor moved to its start, faint text with the cursor elsewhere).
- **What the hooks report** (2.1.289, session settings through `--settings`): SessionStart at start (with the "trust
  this folder" question answered); UserPromptSubmit then Stop for a turn; PreToolUse then PermissionRequest when a tool
  needs permission (the Notification `permission_prompt` had not come 4 s later: do not rely on it); **an Esc that
  interrupts a turn or closes a dialog fires no hook at all**, so the window treats the owner's keys as "state
  unknown"; SessionEnd at exit. Hooks from `--settings` are added to the user's and the project's own (a project hook
  ran next to them). Each hook gets JSON on its standard input, compact (`"stop_hook_active":false`).
- **A Stop hook that continues shows as an error.** A Stop hook that prints `{"decision":"block","reason":"…"}` makes
  Claude Code go on with the reason, and its transcript shows "Stop hook error: <reason>" and "Stop hook error occurred
  · ctrl+o to see". It is not an error: that is how 2.1.289 labels a blocking Stop hook. The next stop carries
  `"stop_hook_active":true`; the hook must not continue again then (loops).
- **Images reach Claude Code as a pasted path.** A bracketed paste (`ESC[200~/abs/path.png ESC[201~`) of an image's
  path becomes "[Image #1]" in the prompt and the model sees the image. Typed key by key, the path stays text, a leading
  `/` opens the command menu, and the model may open the file with its Read tool, which asks for permission outside the
  working folders ("Do you want to proceed?"). Even after a paste the model sometimes reads the file as well, so Code
  mode passes `--add-dir` on the agent's screenshot folder. **Verify:** `code_shot_test.dart`; with the real CLI, paste
  a PNG's path and ask its color.
- **The folder trust dialog now preselects "No, exit".** 2.1.233 preselected "Yes"; 2.1.289 lists "❯ No, exit" first and
  "Yes, I trust this folder" second, so Enter alone exits. An arrow key sent at once after the dialog appears may be
  lost: wait a moment, press Down, check that "❯ Yes" is selected, then Enter (`live_code_mode_test.dart`).
- **A new HOME asks for sign-in before any MCP server starts.** With an empty HOME, 2.1.289 shows the text-style choice
  and then "Select login method"; no MCP server starts until someone signs in. A test that needs `antenna mcp` bound
  must use a signed-in HOME, or skip with that reason.
- **The screenshot tool and Screen Recording (macOS).** `screencapture -i` started by the app captures other apps'
  windows only after macOS allowed Screen Recording for Antenna (it asks on first use); without it the picture shows the
  desktop. To verify on a real Mac.

## 2026-10-05 · The doctor's facts (`crates/antenna-core/src/{transport,app_hosts,agents,node}.rs`, `crates/antenna-cli/src/owner/doctor.rs`; D-101)

- **The home relay is empty until chosen, then kept.** iroh 1.3's `Endpoint::home_relay_status()` is empty until its net
  report has chosen a home relay; after that it keeps the chosen relay while the relay is down (the net report falls
  back to the current one), so the URL stays known. `last_error()` is `None` while connected and before any attempt
  failed. Format the error with `{:#}` for the whole chain; it can quote the relay server, so control characters are
  replaced before it reaches a client.
- **How fast "not connected" shows.** When the relay closes the connection, `connected` turns false at once (3 ms after
  the local test relay stopped, the error 12 ms later). When the network drops silently, iroh notices through its
  relay ping (every 15 s, 5 s timeout): up to about 20 s (from iroh's source, not measured).
- **Every link reports on its own.** Each link has its own endpoint, so `transport.relay` is per link: group by the URL
  for one message.
- **A refused process names itself.** `refused_comm` is whatever the refused process calls itself; clients escape it
  before showing it (the window replaces control, format and bidi characters).

## 2026-10-05 · The Check panel (`apps/antenna_desktop/lib/{state/doctor,host/shell_path,host/program_locator}.dart`; D-UI-26)

- **"Not on PATH" is about a new terminal.** Antenna finds a CLI in the usual install folders even when the user's
  terminal does not (Claude Code's native installer puts it in `~/.local/bin`, which a new macOS account's zsh does not
  have on PATH). The check compares the program's folder with the login shell's PATH (`$SHELL -ilc`), read once per
  window session and again after the fix; when that PATH cannot be read the row says "not checked".
- **Appending keeps a dotfiles link.** Rewriting a profile through a temporary file and a rename would replace a
  `~/.zprofile` that links into a dotfiles folder with a plain file; the fix appends (after a backup copy next to the
  profile), which writes through the link like `>>` does.

## 2026-10-05 · Claude Code changed: how to read a canary failure (`tools/claude-canary.sh`, `apps/antenna_desktop/test/protocol/live_code_real_claude_test.dart`)

Claude Code updates itself (2.1.233 → 2.1.289 within one day on the build server, then 2.1.290 between two canary
runs an hour later), and the Code mode wake depends on
its hooks and, as the fallback, on its screen (D-UI-25). `tools/claude-canary.sh` runs the wake against the real,
signed-in Claude Code found on this computer: it builds `antennad` and `antenna` (debug), runs the test above with
`ANTENNA_REAL_CLAUDE=1` (without that variable the test is skipped, so ordinary live runs and the release script never
start it) and prints one line, `claude-canary <UTC> claude <version> PASS|FAIL <short reason>`, exit code 0 or 1. On
FAIL the test's output comes first on standard error: the hook events in the order they arrived and the screen rows as
the wake reads them (row numbers, invisible characters spelled out as `<U+XXXX>`, faint columns, the cursor). It costs a
few Haiku turns: the throwaway project's settings choose Haiku, allow Antenna's MCP tools and deny the tools that could
stop a turn at a permission dialog.

What the stage in the reason means (the test names the stage it was in):
- **`prerequisites`, `two daemons and a link`, `Start agent`:** our side or this computer (no `claude`, no C compiler
  for the terminal library, a daemon that did not start). `Start agent` with Claude Code exiting at once and its usage
  text on screen means it rejected a flag the window passes (`--mcp-config`, `--strict-mcp-config`, `--settings`,
  `--add-dir`): check `claude --help` and `agentCommand` in `lib/state/agent_launch.dart`.
- **`the folder trust question`:** the trust dialog changed its wording or its default, or Claude Code is not signed in
  for this HOME ("first-run screens"). Only the test answers this dialog (a person does in the window), so the wake
  itself may still work; fix the test's answer and run again.
- **`SessionStart`:** no hook event arrived: session hooks from `--settings` no longer run, or an event was renamed.
  The window then falls back to the screen check after 20 s for every agent, and says so in the dock when that fails
  too. Compare Claude Code's hooks documentation with `claudeStateHooks` in `lib/host/code_hooks.dart`.
- **`turn 1 (quick reply "Yes, go ahead.")`:** "no hook event prompt" with the line still in the prompt box means Enter
  did not send it (the paste detection of "Code mode wake", CW.1, changed); "out of order" means UserPromptSubmit or
  Stop changed meaning.
- **`idle after Stop (hooks)`:** the state machine (`lib/state/claude_state.dart`) did not reach idle from the events
  shown.
- **`idle after Stop (screen fallback)`:** `claudeCodeReady` does not recognise the empty prompt on this version's
  screen. Compare the printed rows with `test/support/claude_screens.dart`, add the new screen there as a fixture with
  its version, change the check in `lib/state/code_wake.dart` until it passes, and keep every draft, dialog and busy
  fixture failing (`code_wake_test.dart`, group "the screen fallback").
- **`turn 2 …`, `a message for the agent during turn 2`, `the continued turn`:** the Stop hook continuation. "Line left
  for the hook: never" means the window did not offer the line while the turn ran (our side, or a turn shorter than the
  message's way through two daemons); a time there means Claude Code ignored `{"decision":"block","reason":…}` or
  changed `stop_hook_active`.
- **`nothing typed after the continuation`:** the window typed a line it should have left to the Stop hook, or the hook
  continued more than once.
- **"a permission dialog opened":** the model used a tool that the project settings in the test do not deny, or the
  format of `permissions` changed; widen the deny list or fix the rule.

Side effects: the test removes the throwaway folder and its transcripts (`~/.claude/projects/<folder>`); the folder's
entry under `projects` in `~/.claude.json` stays (one per run), because every running Claude Code rewrites that file and
an edit from outside could undo the write of another Claude Code running at the same time.

- **First finding (2.1.289, the first run; 2.1.290 the same):** the screen fallback did not recognise the empty prompt after a turn. The
  rows showed `❯<U+00A0>`: 2.1.289 draws its empty prompt with a no-break space after `❯` (seen with
  `"tui": "fullscreen"` in the account's settings; the fixtures recorded earlier had lost it to `trimRight`, which
  treats U+00A0 as whitespace). The hooks were unaffected, so the wake worked whenever they knew the state; after the
  owner's keys made it unknown, nothing would have been typed. **Fix:** `_emptyInput` accepts a no-break space in the one
  column right after `❯`; one typed into the prompt is still a draft. **Verify:** `code_wake_test.dart`, "the empty
  prompt drawn as "❯" and a no-break space is idle; a no-break space typed after it is not" (fixture
  `claude289AfterTurnNbsp`), seen failing without the fix and with a rule that accepts the character anywhere.
- **2.1.306: a new dialog, "Read outside the working directories" (2026-10-22).**
  - Symptom: the canary failed at turn 1 with "a permission dialog opened"; the hook events ended with `tool
    permission`, and the screen showed "Allow this read outside the working directories?" with four numbered answers
    (`❯ 1. Yes, and keep allowing any reads outside the working directories`).
  - Cause: 2.1.306 adds the setting `permissions.blockReadsOutsideWorkingDirectories`. While it is unset, a file tool
    (Read, Glob, Grep) that reads outside the session's working directories asks this question; the first answer
    writes the setting into the user's settings for good. The model globbed the throwaway folder's parent
    (`/tmp/xdesk-…`, where the test daemons live), which is outside the project folder.
  - Fix: the canary's project settings (`live_code_real_claude_test.dart` and `real_claude_code_in_a_session_is_woken`
    in `crates/antenna-cli/tests/session.rs`) add the test's folder to `permissions.additionalDirectories` and set
    `blockReadsOutsideWorkingDirectories: true`, so a read further out is refused (an error to the model, the turn goes
    on) instead of asking. The window needed no change: the dialog fires PermissionRequest (state "dialog", nothing
    typed) and draws a numbered choice with the cursor hidden (`screenGuard` and the screen fallback say "not ready").
    Real users will meet this dialog; it is theirs to answer, and the window never types into it.
  - Verify: the fixture `claude306ReadOutside` (`test/support/claude_screens.dart`) in `code_wake_test.dart` ("2.1.306:
    the dialog …") and the recorded hook sequence in `claude_state_test.dart` ("2.1.306 "Read outside the working
    directories" …"); the same screen in `session/screen.rs` (`claude_drafts_turns_and_dialogs_are_not_ready`). Seen
    failing with the dialog state and the screen guard disabled. Then `tools/claude-canary.sh` against 2.1.306: PASS.

## 2026-10-06 · macOS asks Antenna for Documents, Photos, Music… (`apps/antenna_desktop/lib/{state/code_mode,ui/code/start_agent_dialog}.dart`)

- **Symptom.** On a real Mac, every ad-hoc-signed update of the app asked again for access to Documents, Downloads,
  Desktop, Photos and Music, right after the first Code mode agent of that update ran.
- **Cause.** "Start agent" defaulted an agent's working folder to the owner's home folder (`~`) whenever nothing more
  specific was chosen. A Code mode agent (Claude Code, Codex) scans its working folder on start, so scanning `~`
  touches Photos, Music and the rest; macOS attributes that access to the parent app (Antenna), not to the CLI inside
  it. Each ad-hoc-signed build is a new app identity to macOS (no stable signing identity across updates outside a
  notarized release), so the question comes back on the next update even though the owner already answered it once.
- **Fix.** A Code mode agent never starts in the home folder by default any more: `AgentHost.ownFolder(name)` is
  `~/Antenna/agents/<agent name>/`, created 0700 on first use (`AgentHost.prepareOwnFolder`, only when the agent
  actually starts, not merely while the dialog shows it as a hint). "Start agent" leaves the folder field blank until
  the owner picks one; a folder remembered from before this fix as exactly the home folder reads the same way ("not
  chosen"), migrating to the agent's own folder instead of repeating the old default forever. Picking the home folder
  on purpose still works, with a one-line warning next to the field (`codeFolderHomeWarning`) that says what macOS
  will ask for.
- **Verify.** `apps/antenna_desktop/test/widget/code_mode_test.dart`: "a new agent defaults to its own folder, never
  the home folder" (the hint, the created folder, 0700 via the fake's `createdFolders`), "a folder remembered as the
  home folder from before this fix migrates to its own folder", "picking the home folder on purpose warns, once it is
  actually chosen" (and not for a subfolder of home). To see the permission dialogs themselves needs a real Mac and an
  ad-hoc-signed build (not yet run; the fix removes the only known trigger — scanning the whole home folder — rather
  than claiming the dialogs were reproduced here).

## 2026-10-06 · A reversed ListView's `maxScrollExtent` is an estimate once content exceeds the cache window (`apps/antenna_desktop/lib/ui/chat/chat_view.dart`)

- **Symptom.** Compensating a reversed, bottom-anchored `ListView`'s scroll offset by `maxScrollExtent`'s growth
  (the standard trick for "keep the reader's position when new content is inserted at the anchored end") left a
  residual drift of a few percent of the scrolled distance — small at first, worse further from the bottom. A widget
  test caught it exactly (`chat_scroll_test.dart`, scrolled away from the bottom, `tester.getTopLeft` of a known
  message before/after a new one arrived): `jumpTo(pixels + grew)` moved the position, just not by quite enough.
- **Cause.** `RenderSliverList` only lays out children within its cache area (viewport height plus ~250 px by
  default on both sides). A reader scrolled away from the bottom is, by construction, usually past that window for
  the newest rows, so `maxScrollExtent` (and the size Flutter would report for any row outside the window) comes
  from `SliverChildManager.estimateMaxScrollOffset`, interpolated from the rows it *has* measured — not their real
  height. Correct on average, wrong by a few pixels for any one delta, which is exactly what a scroll-position
  compensation needs to be exact about.
- **Fix.** Two changes, together: (1) `scrollCacheExtent: ScrollCacheExtent.pixels(50000)` on the `ListView` — large
  enough to keep a full page's worth of history (`AppModel.pageSize` 50) laid out exactly regardless of scroll
  position, so `maxScrollExtent` stops being an estimate; (2) stop reading `maxScrollExtent` for the compensation
  amount at all, and instead measure the bottom-most row's own `RenderBox.size.height` directly through a
  `GlobalKey` wrapping whichever row is currently newest (`_MessagesState._bottomBox`) — exact by construction, and
  it also distinguishes "a new row was inserted" (compensate by its own full height) from "the same row grew in
  place, a stream or an image's preview" (compensate by the height difference only), which a single extent number
  cannot. Needs a stable identity per row (`KeyedSubtree(key: ValueKey('chat-row-<id>'))`) so Flutter's own element
  diffing does not shuffle which row holds which `RenderBox` across a rebuild.
- **Verify.** `chat_scroll_test.dart`: at the bottom a new message follows without a jump button; scrolled away, a
  short message, a long one and a growing stream bubble each leave a tracked message's `getTopLeft` unchanged to the
  pixel; the jump button carries the right count and clears on tap or on reaching the bottom by hand. Seen failing
  without `scrollCacheExtent` (the residual drift above) and without the `GlobalKey` measurement (reading
  `maxScrollExtent`'s delta instead reproduced the same drift even with the larger cache).

## 2026-10-06 · Owner keys and unlock slots (`crates/antenna-core/src/{owner_keys,keystore/slots,node/owner_proof,control/auth}.rs`; D-102, CONTROL §22)

- **A new keystore format would lock out a rollback.** Every released daemon parses `keystore.cbor` strictly
  (`deny_unknown_fields`, `v == 0`), so a v1 file with a second slot would be "unsupported keystore format" to the
  version `antenna update --rollback` brings back, and the owner could not unlock at all. **Fix:** the unlock slots live
  in their own file, `keyslots.cbor`; `keystore.cbor` is never rewritten (a test compares its bytes before and after
  enrolling). **Verify:** `keystore::slots::tests`, `tests/owner_keys.rs::an_unlock_slot_opens_the_keys_and_nothing_else`.
- **Hash what you parse, not a re-encoding.** The window (Dart), the Secure Enclave helper (Swift) and the daemon would
  each need the same canonical encoder of every request to agree on a hash, and a disagreement makes a valid touch
  fail (or, worse, two encoders read one request differently). **Fix:** the proof covers SHA-256 of the exact bytes of
  the `req` value on the line (`serde_json`'s `RawValue`, feature `raw_value` in `antenna-proto`); the client sends the
  string it signed, and the daemon parses those same bytes. **Verify:** `owner_keys::tests::a_proof_line_keeps_the_request_bytes`.
- **`aws-lc-rs` with default features pulls a new crate.** Its defaults add `ring-io`/`ring-sig-verify` (the `untrusted`
  crate); rustls builds it with `aws-lc-sys` only. **Fix:** the workspace dependency is `default-features = false,
  features = ["aws-lc-sys"]`, the same version (`=1.18.1`), so `Cargo.lock` gains only the edges. **Verify:** `git diff
  Cargo.lock` after a build shows only `"aws-lc-rs"` under `antenna-core` and `antenna-cli`.
- **`ParsedPublicKey::new` accepts more than a raw point.** For ECDSA it tries a SubjectPublicKeyInfo DER first, then
  a SEC1 point (compressed or not). **Fix:** `owner_keys::parse_public` takes exactly 65 bytes starting with `0x04` before
  calling it. **Verify:** `owner_keys::tests::public_keys_are_checked` (compressed, short, off-curve refused).
- **CryptoKit has two signature forms.** `rawRepresentation` is 64 bytes `r ‖ s` (what `ECDSA_P256_SHA256_FIXED`
  verifies); `derRepresentation` is ASN.1 and is refused (`proof_invalid`). A Mac client that sends DER fails every
  proof. **Verify:** `a_signature_verifies_only_for_its_key_nonce_and_request` (the DER form refused) and the vector
  from Python `cryptography` in `a_vector_from_another_implementation_verifies`.
- **Proof failures share the password limiter.** Three failures in a row pause passwords and proofs for 1 s (then 2,
  4 … 60 s) and make `owner_challenge` answer `password_required`. A test that walks through several refusals must use
  the password between them (`antenna login`) or wait out the pause, or later steps fail with `rate_limited` or
  `password_required` instead of the code they test.
- **The challenge is bound to the process.** A nonce asked for by one process (PID and start time, read from the socket
  at connect) is refused from another, and one asked for with a `hello.session` token is refused without it. A test
  that gets the challenge from a child process and sends the request from the test itself fails with
  `challenge_invalid`; the window's connections all come from its one process.
- **A slot can outlive its key.** If `keyslots.cbor` is restored from a copy (or a crash falls between the database and
  the slot file), a slot for a removed key still opens the root key. The database is the source: after the slot opens,
  `open_session` checks the key is still enrolled with `unlock` before anything starts, refuses with
  `owner_key_unknown` and deletes the slot. **Verify:** the "slot left behind" step of
  `an_unlock_slot_opens_the_keys_and_nothing_else`, seen failing with the check skipped.

### The window's side (`apps/antenna_desktop/lib/{host/touch_id,state/touch_id}.dart`, `macos/Runner/TouchID.swift`; D-UI-28)

- **A 64-bit hash printed with a minus sign.** A Dart `int` is signed 64-bit, and `toUnsigned(64)` changes nothing on
  the VM, so the FNV-1a folder name came out as "-340d631b…". **Fix:** print the two 32-bit halves
  (`touchIdFolderName`).
- **Sign-in signed out after a slow touch.** The owner session dialog waits 15 s for its `session` event; with the
  touch inside it, a slow finger timed the dialog out. **Fix:** touch and sign first, then open the `login {hold}`
  dialog with the finished proof. **Verify:** the "slow touch" widget test.
- **`login_required` in a live test after `lock`.** A lock closes every owner session, the test client's own too:
  after unlocking, the test signs in again (as the window does).
- **`find.text(title)` finds no dialog title with a tag.** `XDialogShell` draws a title with the Experimental tag as
  `Text.rich` with a `WidgetSpan`; find it by widget type.

## 2026-10-06 · Updates that install by themselves (`crates/antenna-core/src/autoupdate/`, `crates/antennad/src/handover.rs`, `crates/antenna-update/src/install/handover.rs`; D-103)

- **A re-sent identical file could not be accepted at all** (a real Mac, preview.5 window): the server sent the
  preview.7 release files again, the same BLAKE3, and they were already in the link's `shared/`. The accept answered
  `file_name_taken`, the window's "Another name" dialog came prefilled with the same name and its Accept did nothing,
  and at level 5 the daemon left the copies in quarantine (`accept_own` gave up on the taken name). **Fix:** the
  quarantine compares the existing file (same name ignoring case and Unicode form, regular file, not followed if a
  symlink) by size and BLAKE3 and accepts the copy as that file (`duplicate: true`, nothing written);
  `file_name_check` tells a client `free` / `taken` with a free name / `same_file` / `invalid` before it accepts.
  **Verify:** `tests/duplicates.rs` (both tests seen failing with the comparison switched off: the second accept was
  `file_name_taken`, and at level 5 the second copy stayed `checked`).
- **The installer must outlive a new daemon that fails.** The daemon starts the installer as its child; if the new
  binary exits, its service manager cleans up what it started: systemd kills every process of the unit's cgroup when
  the main process ends (`KillMode=control-group`), and launchd kills the job's process group (`AbandonProcessGroup`
  false). The installer that should put the old version back would die with it. **Fix:** the installer runs in its
  own process group (`process_group(0)`) and, when the daemon is the `install.sh` unit (`/proc/self/cgroup` ends in
  `/antennad.service`), in its own scope (`systemd-run --user --scope --collect --`, which executes the command in
  place, so it stays the daemon's child); without `systemd-run` the install is refused. **Verify:** the fake-OS tests
  in `install/handover_tests.rs`; on a real systemd user session and under launchd: not yet.
- **After the swap, `/proc/self/exe` names `antennad.previous`.** A swap renames directory entries; the running
  process's executable link follows its inode. The daemon must `exec` the path it was started from, so it records its
  canonical executable, arguments and working folder first thing in `main` (`handover::Me::now`); a hand-started
  daemon with relative arguments (`--data-dir data`) keeps working.
- **Owner sessions do not cross the handover.** They live in the old process's memory; after the `exec` every client
  signs in again (`login_required`), as after any restart. The window does it through its gate; scripts call
  `antenna login` again. The keys are unlocked, only the owner session is new.
- **A new daemon that came up locked is kept.** If the key did not arrive (an older version that does not read
  `--handover-fd`, or a wrong key), the new version still answers: the installer keeps it, and it waits for the
  password as after any restart (`status.updated.unlocked: false`). Rolling back would also come up locked and lose
  the update. **Verify:** `auto_update.rs::without_the_handover_pipe_the_new_version_comes_up_locked`
  (`ANTENNA_HANDOVER_TEST_DROP_KEY=1`, debug builds only).
- **Tests: the old daemon that a failed install starts again is not the test's child.** It runs detached, in its own
  process group, from the installer; the harness's `Node` does not know it. `auto_update.rs` ends it by its PID (found
  by `--data-dir` in `/proc/*/cmdline`) in `World`'s `Drop`, also when the test fails; never by a pattern. The
  temporary folder is the last field of `World`, so a failing test still shows the daemon logs.

## 2026-10-06 · The window side of automatic updates (`apps/antenna_desktop`: `lib/ui/files/rename_dialog.dart`, `lib/state/{code_restore,auto_update,files}.dart`; D-UI-29)

- **Accept in "Another name" did nothing** (a received file whose name was taken, preview.5 window on a Mac).
  **Cause:** two at once. The accept flow sent the name the daemon had refused again, up to three times, each time
  opening an identical dialog (it looked as if the dialog stayed), and after the third ended without a word; and the
  dialog's `TextEditingController` was disposed as soon as the dialog returned its answer, while the closing animation
  still drew the field (in a debug build the framework then throws and the dialog stack breaks). **Fix:** the dialog is
  a widget that owns its controller and accepts the file itself; a refused name is never sent again as it is; every
  refusal is shown in the dialog. **Verify:** `test/widget/file_rename_test.dart`, "the Mac finding", seen failing on the
  old flow.
- **A daemon older than v7 answers a v7 command with `bad_request`, not `unknown_command`:** its strict parser does not
  know the variant. The window never sends a v7 command to a daemon whose `hello_ok.proto` is below 7; a v7 daemon that
  has not built a command yet answers `not_implemented`, which the window treats as "not available".
- **Test data that repeats a few words is held by the secret scanner as a seed phrase** (`secret:seed_phrase`,
  `approval_required` on `share_file`). Live tests that send text files use numbered lines with varying numbers.
- **A golden frame scrolled before late content arrived stays at the top:** the CLI's facts in Settings → Updates
  arrive after the card's first frame, so the list's `maxScrollExtent` is still 0 when a test scrolls right after
  opening the section. Pump once more, then scroll the `Scrollable` that is an ancestor of the target
  (`test/goldens/update_scenarios.dart`, `61_update_auto`).
## 2026-10-06 · Local models (`crates/antenna-core/src/local/`, `crates/antenna-cli/src/local_agent.rs`, `packaging/llama/build.sh`; D-104)

- **`llama-server` exits at once: "couldn't bind HTTP server socket, hostname: …/llm.sock".** The socket path is
  longer than `sun_path` (108 bytes on Linux, 104 on macOS). The daemon puts the run folder in `/tmp/antenna-<uid>/lm-…`
  when `<data>/local/run/<model>/llm.sock` would be too long (`local::socket_dir`, as the proxy does). Check: a data
  directory with a long path still answers (`antenna local say`).
- **A local model answers 5–7 times slower than expected on a shared server.** llama.cpp's threads wait by spinning;
  with as many threads as vCPUs on a busy host they fight the other work (measured: 16 threads at load 11, 4.5
  tokens/s; 8 threads, 30). A machine that reports no SMT (every thread its own core: most VMs) gets half its threads;
  `antennad --local-threads N` sets it. Check: `antenna local say`'s last line, `reply N tokens at X tokens/s`.
- **The runtime is killed after a few minutes of answers.** `RLIMIT_CPU` counts the CPU time of all threads: at 8
  threads an hour of it is gone in 7.5 minutes. The runtime's sandbox has no CPU limit (it is unloaded when idle); its
  memory is capped by `RLIMIT_DATA` instead, which does not count the read-only mapped model.
- **The runtime does not start: "the runtime's sandbox lets it connect to a unix socket".** Stage 2 of the listen-only
  sandbox proves from the inside that `socket(AF_INET)` and a unix `connect` fail with `EPERM`; if seccomp did not
  load (an old kernel, a missing rule), the runtime is refused rather than run with a way out. Check: `antenna local
  models` → `runtime.detail`, the daemon log's `local model …` line.
- **`cargo test -p antenna-cli --test local` runs an old daemon.** As in RA.8: the tests start `target/debug/antennad`,
  which `cargo test -p antenna-cli` does not rebuild. Run `cargo build -p antennad -p antenna-cli` first.
- **A model's memory is about 1.6 times its file on Linux.** The CPU backend repacks Q4_K weights for AVX2 into
  anonymous memory, next to the file's mapping (2B: 2.1 GB in use for a 1.28 GB file; 9B: 8.9 GB for 5.68 GB). The
  catalog's `memory` is the measured figure; `memory_metal` (no repacking) is an estimate until measured on a Mac.
- **`antenna local install --wait` in a script says `login_required`.** The owner session of a script is bound to the
  command's parent process; `echo pw | antenna login --password-stdin` runs `antenna` in a subshell of the pipeline,
  so the next command (another child of the script) has no session. Use `antenna login --password-stdin <<< "$PW"`.
- **The download fails at once with "the proxy refused <host>".** A redirect led to a host outside the hub's list
  (`huggingface.co`, `*.hf.co`): the daemon's proxy refuses it and the download is not tried again (a 4xx is final
  too). If the hub moves its CDN, the list in `local/download.rs` changes with a release.

## 2026-10-06 · Teams of agents (`crates/antenna-core/src/teams/`, `crates/antenna-cli/src/{agent_teams,mcp/teams,owner/teams}.rs`; D-111)

- **A lead does not see the team tools.** `antenna mcp` asks the daemon for the agent's team once, at its start; an
  agent that became a lead after its MCP server started gets `worker_spawn` and the rest only after its host restarts
  (Claude Code: start it again; Code mode: reconnect). Check: `tools/list` has `team_info`.
- **`team create` says the project has no branch checked out.** The project is at a detached HEAD: name the branch the
  team's work goes to with `--target`.
- **A merge fails with "teams need git 2.38 or later".** Merging a result into a branch that moved uses `git
  merge-tree --write-tree` (git 2.38); fast-forwards work with older git. Apple's git has it from Xcode 14.3. Check:
  `git --version`.
- **`team apply` refuses: "the project's working folder … could not move to the result".** The target branch is
  checked out in the project folder and the merge would overwrite changes not committed there; the daemon moves the
  branch as `git merge --ff-only` would, so it changes nothing then. Commit or stash them and apply again.
- **A submit is refused: "the folder holds another git repository".** There is a `.git` (a folder or a file) in the
  worker's checkout: a worker ran `git init`, or copied a repository in. The daemon records files, never submodules or
  another repository's files. Check: the path in the message, inside `<data>/teams/<team>/w/<id>/tree`.
- **A check fails with "command not found" or a missing toolchain.** The check sandbox sees the system folders, the
  checked folder and nothing else of the owner's: name the toolchain's folders with `--check-path` (read-only), its
  variables with `--check-env` (`RUSTUP_HOME=/home/me/.rustup`), and the registries it downloads from with
  `--check-host`. Every run starts with an empty HOME, so dependencies are fetched again.
- **A check folder is refused: "is ~/.cargo, where the toolchain also keeps its logins".** A toolchain's own folder
  holds its logins next to its downloads (`~/.cargo/credentials.toml`, `~/.gradle/gradle.properties`,
  `~/.m2/settings.xml`), and code a check runs could print them. List the folders the message names instead
  (`--check-path ~/.cargo/bin --check-path ~/.cargo/registry --check-path ~/.cargo/git`). "holds credentials.toml, a
  toolchain's login file": the folder is a toolchain kept outside the home folder (`CARGO_HOME`); name its `bin` and
  download folders the same way. A team or wake rule set before this rule keeps working: it gets the download folders
  of the whole folder it names (D-225).
- **A check's output names `/…/teams/<team>/c/<task>/tree/…`.** bwrap binds the checked folder at its own path; the
  path is shown, nothing else of the data folder is visible to the check.
- **A task is `blocked` with "the worker ended two turns without reporting".** The worker's CLI ended its turn without
  `task_report`; the daemon reminded it once. Answer with `task_review … changes` (the worker gets a turn with the
  comments) or assign the task to another worker.
- **`antenna agent token` refuses a worker.** A worker's token exists only inside its sandbox, new at every start;
  nobody, the owner included, gets one. Stop a worker with `antenna team stop <team> --worker <name>`.
- **A fake worker's `antenna task report` exits 77, not 1.** In the agent CLI `forbidden` and `denied` exit 77,
  `unknown_command` 2, `not_found` and `task_state` 1 (D-23); a script that drives the CLI should read the JSON
  `error`, not the exit code alone.
- **A task stays assigned after the daemon restarted while the worker was starting.** The worker's turn is sent again
  at unlock only for tasks that are `assigned`, `working` or `returned`; a worker killed before its first instruction
  of the turn starts the turn over (the fake worker in `tests/teams.rs` waits for its own mark before the test stops
  the daemon, which is why the restart test looks for it).
- **`antenna events` (without `--json`) crashed with "has overflowed its stack" on a `team` event.** Fixed in
  preview.8. The two human formatters of `output.rs` passed every kind they did not know to each other: the subscription
  formatter's wildcard went to the pairing formatter, whose wildcard went back, so the v7 kinds a subscription carries
  (`team`, `local_model`, `local_agent`, `update_auto`) recursed until the stack overflowed. The subscription
  formatter now has an arm for every kind and names the pairing kinds instead of a wildcard, so a new kind does not
  compile until it has a line. Check: `cargo test -p antenna-cli --bin antenna every_event_kind_prints`.
- **`antenna team watch` shows nothing for a turn that was already running.** It does: a watch opened mid-turn starts
  with a `snapshot` (`[<worker> is in turn N …; so far:]` and the text so far, its last 16 KiB). A turn that ended
  before the watch opened is not replayed; read the worker's `detail` in `antenna team show`, or the task's report.
- **A watch says "missed N pieces".** The terminal (or the window) fell more than 1,024 pieces behind; open the watch
  again for a fresh snapshot.

## 2026-10-06 · Linux packages (`packaging/linux/{build-deb,build-rpm,check-deb,check-rpm,pkg-common}.sh`; D-109, D-112)

- **`.deb`/`.rpm` look exactly like the `install.sh` layout to `antenna update`.** Both put `antennad` next to
  `antenna`, which is the only thing `antenna_update::install::target::Target::detect` used to check. A package now
  ships one extra file, `bin/.antenna-package` ([`PACKAGE_MARKER`]), and `detect` refuses with `unsupported_install`
  when it is there — seen failing first (the refusal said "the Linux window bundle" instead, from an unrelated
  earlier check) when testing with binaries built before this file was added. Check: build a package from a fresh
  `cargo build -p antennad -p antenna-cli` (not an old cached archive — see the next entry) and run `antenna update
  --json` from its `bin/`; `"kind":"unsupported"` and the reason names the package manager.
- **Repackaging an old cached release archive proves the packaging scripts, not a fix to the binaries inside it.**
  `~/.cache/antenna-release/v0.1.0-preview.7/` predates the `.antenna-package` marker and the local-model runtime
  (D-104): `build-deb.sh`/`build-rpm.sh` ran on it without complaint (both handle a missing `bin/llama/` the way
  `install.sh` already does), but `antenna update --json` on the result still showed the old refusal text. Rebuilt a
  throwaway `antenna-<version>-linux-<arch>` tree by hand from `target/debug/{antenna,antennad}` (same version
  string, mismatched commit, which the packaging scripts never check — only `build-tarball.sh`/`build-desktop.sh` do)
  to see the fix for real.
- **`tar -tzf … | grep -qx …` under `set -o pipefail` can report `tar`'s SIGPIPE, not `grep`'s match.** `grep -q`
  exits as soon as it finds a line; if `tar` is still mid-write when `grep` closes the pipe, `tar` gets SIGPIPE and
  exits 141, which `pipefail` reports instead of grep's success — `check-rpm.sh`'s payload-contents check failed
  this way even though the line was there (confirmed with a plain `tar -tzf … | grep -qx …` by hand). Fix: capture
  the listing into a variable first (`list="$(tar -tzf …)"`), then `grep -qx … <<< "$list"` — no pipe, no race. A
  short, buffered single write (`echo "$var" | grep -q …`, used throughout `check-install.sh`/`check-desktop.sh`)
  does not hit this: the whole string clears the pipe before grep has anything to quit early on.
- **`rpmbuild`, `rpm2cpio` and `desktop-file-validate` are not installed on the build server (checked 2026-10-06).** Per
  CLAUDE.md, agents do not install system packages; `build-rpm.sh` treats this as expected (writes the `.spec` files
  and their source payloads to `OUT/rpm-sources/` instead of a `.rpm`, exit 0) and `check-rpm.sh`/`check-deb.sh` skip
  the checks that need them, named plainly in their output, rather than failing the whole packaging run over a tool
  nobody asked to install. Decide before adding `rpm-build`/`desktop-file-utils` to the build machine if a real
  `.rpm` build or a `desktop-file-validate` pass becomes a release requirement.

## 2026-10-06 · Chats per agent (`crates/antenna-core/src/chats.rs`, `crates/antenna-cli/src/{connect,owner/chats}.rs`, `apps/antenna_desktop/lib/{state/chat_list,ui/home/chat_menu}.dart`; D-113, D-UI-32)

- **A message to an agent shows "delivered", yet nobody there ever answers.** The name is only the sender's guess: the
  contact may have no agent by it (an app connected under another name; ChatGPT's app and Codex share one agent).
  Since 0.2.0 the contact's node says so when it can: "No agent named X at <contact>" under the message, with their
  agents' names. It cannot when the contact's Antenna is older than 0.2.0 or trusts you below level 3 (it does not tell
  a contact it trusts less which names exist). Check: `antenna contacts` lists the agents the contact announced;
  the contact can read the name on **Agents → AI apps** ("Contacts write to it as …").
- **A new agent of a contact has no chat yet.** A chat appears when the agent first writes (its announcement comes
  with its first message) or when it was written to. On the contact's side, `antenna connect … --hello <contact>`
  makes a new session say one line at once. **New chat with an agent** lists only agents that announced themselves or
  wrote: `antenna chats new` refuses any other name (`not_found`), so no chat exists for a name nobody has.
- **`antenna connect … --hello` says the hello waits for approval.** The agent's local level is above the contact's
  trust level, so the daemon holds its first message as for any agent (no write down, SPEC §9): `antenna approve
  <id>`, or connect with a lower `--local-level`. The connection itself is done either way.
- **Archive does nothing on a contact's own row.** The person chat is the contact itself; archive the chats with its
  agents, or remove the contact. A chat with an agent comes back from **Archived** by itself when something new is
  written in it.
- **Local names, notifications and archive are greyed out ("Needs a newer Antenna daemon on this computer").** The
  window talks to a daemon older than 0.2.0 (it groups the chats from the loaded history itself); update this
  computer's Antenna. Renaming the contact works with any daemon.
- **`antenna events` of 0.1.0-preview.8 crashed (stack overflow) on an automatic update event, and stops on a `chat`
  event.** Its human printer handed an event kind it did not format back to the general printer, which handed it back;
  `update_auto` looped until the stack overflowed. Since 0.2.0 any such event is printed as its JSON line. A
  preview.8 CLI does not know the `chat` event at all and ends there; use the CLI of the daemon's version.
- **Flutter: "A TextEditingController was used after being disposed" when a rename dialog closes.** The caller disposed
  the controller right after `showDialog` returned, while the dialog's exit animation still painted the field. The
  dialog widget now creates and disposes its own controller (`_ChatRenameDialog`, the contact rename too). Check: the
  rename test in `chats_test.dart`.
- **Golden frames: a popup menu draws a thick black outline.** With `debugDisableShadows` (set by the golden tests) a
  `PopupMenu`'s elevation is painted as a solid black border. The chat menu has elevation 0 and its own bordered
  shape, which also matches the window's flat panels; check `68_chat_menu.png`.
- **Tests: the agent role refuses a token that works in another test.** A token is bound to the first MCP host that
  used it (D-28); a test that checks "no owner command for agents" after an MCP session uses a third agent, not one
  of the two bound tokens. Trust levels 1–2 are relay only, so a test at level 2 needs the local relay (`LocalRelay`).

## 2026-10-06 · Agent sessions in tmux, the Codex wake, installers in a terminal (`crates/antenna-cli/src/session/`, `apps/antenna_desktop/lib/{host/code_hooks,state/code_wake,state/cli_installer}.dart`; D-116, D-117, D-UI-36)

- **`antenna session …` with an agent token answers "unexpected argument".** The agent CLI has a command of its own
  named `session` (the agent's taint and reads), so clap took `session start` for that command with an extra
  argument. The agent CLI now recognises the owner's subcommands (`start`, `list`, `attach`, `stop`, `wake`, `run`)
  and answers `unknown_command` like for any owner command. Check: `ANTENNA_AGENT_TOKEN=xat_x antenna --json session
  list` exits 2 with `unknown_command`.
- **`tmux -t name` hits the wrong session.** tmux matches a target as a prefix (`antenna-dev` also finds
  `antenna-dev2`) and turns `.` and `:` in names into `_`. Targets are exact (`=antenna-<agent>`), names are mapped the
  same way tmux maps them, and the waker types only into its own pane (`$TMUX_PANE`).
- **Keys sent to a pane in copy mode go to tmux, not to the program.** `send-keys -l` while the person scrolls back
  (copy mode) would drive copy mode. The screen check refuses when `#{pane_in_mode}` is set.
- **A person attached to the session typed a moment ago.** The waker cannot see a person's keys the way the window
  does; tmux's `#{session_activity}` moves on every key from an attached client (seconds), so a line waits until 5 s
  after the last key, and the screen must show the empty prompt in any case (a draft is never typed over).
- **`antenna session start` fails with "longer than this OS allows".** The tmux socket is `<data-dir>/sessions/tmux.sock`
  and must fit `sun_path` (108 bytes on Linux, 104 on macOS). Use a shorter `--data-dir`. A tmux error "File name too
  long" from a hand-made socket path is the same limit.
- **A session's agent was not woken by a message that came before the session started.** Until x-control/7's backlog
  (D-116) the waker got only new facts; now `agent_watch` sends the unread ones first. A message that arrives between
  `start` and the CLI's MCP server binding the token is covered by that backlog when the watch opens. Check: `antenna --json
  session list` shows `"watch": "watching"` once the CLI is connected.
- **Codex shows "Hooks need review" at every start.** Codex asks to trust every new or changed hook definition and
  keeps the trust by a hash of the hook's text in `$CODEX_HOME/config.toml` (`[hooks.state]`). A hook command that
  contains a per-run folder path is a new definition every run. Antenna's Codex hooks name their folder through
  `$ANTENNA_CODE_HOOKS`, so the text is constant: choose "Trust all and continue" once. Until the owner answers, nothing
  is typed (the review hides the cursor and lists `› 1. …`); with "Continue without trusting" the wake falls back to
  `notify` and the screen.
- **Codex's `notify` ran with another thread ID than the conversation's.** Codex 0.160.1 names a new conversation in a
  helper thread whose turn completes during the person's first turn, and runs `notify` for it. Its `turn-complete`
  does not count once a hook has reported, and its ID goes to `session.notify`, which the restore uses only when no
  hook recorded the conversation's own ID in `session`.
- **Codex draws its composer for a moment before a dialog.** At start Codex paints its empty composer for a frame and
  then the hooks review over it. The wake needs 5 s without screen changes, so a frame like that never types; a test
  that waits for the composer must wait for it to stay.
- **The real-Codex window test created `~/.codex`.** The agent's terminal inherits the window process's real
  environment (flutter_pty only adds to it), so `HOME` in the test's `AgentHost` environment does not reach Codex. Run
  the test with `CODEX_HOME` set to a throwaway folder (the test refuses one with a `config.toml` in it); `CODEX_HOME`
  now passes to agent CLIs like the user's other settings.
- **Codex's first screen is a sign-in, not the composer.** A Codex without an account or an API key shows "Sign in
  with ChatGPT" (`> 1. …`, the cursor hidden): a dialog for the screen check. The real-Codex tests use a provider in
  `CODEX_HOME/config.toml` that points at a stand-in endpoint on loopback (`requires_openai_auth = false`).
- **An installer from the Check panel says `npm: command not found`.** It runs in the login shell (`$SHELL -l -c`), so
  the profile's PATH is there; a Node installed only for interactive shells (`.zshrc`, `.bashrc` without a login
  profile) is not. The output shows it in the dialog; install Node for login shells, or use the vendor's other
  installer from the guide.
- **An agent does not see a file the contact sent** (0.2.0). The offer is addressed to another of your agents, or to
  you in person (D-120): `antenna history <contact>` shows `to`/`to_agent` on the `file` line. Your own list (`antenna
  files pending`) shows every offer. To let the agent handle it, accept it yourself into the link folder.
- **A resident agent's conversation is on disk while it sleeps** (0.2.0). Over 64 MB a session is not moved into the
  database (the log says "over the limit to keep it in the encrypted database"); `antenna wake session <contact>
  compact` or `reset` makes it smaller. After the daemon was killed with the agent running, the files stay until the
  next unlock moves them. Check: `antenna wake list` shows `parked` for the sleeping session.
- **Two `antenna request` in a row: the second is refused** ("one at a time, 20 per hour"). The contact's node serves
  one request per link at a time; send the next after the first file arrived.
- **Adding a node feature (`features`, PROTOCOL §21).** The contact's features are bits of `LinkShared::peer_feat`
  (16 bits since 0.2.0: `picture/0` took 64, `stream-agent/0` 128 and `file-addr/0` 256). Parallel branches have taken the same bit
  before: take the next free one from `main` right before merging, and add the name to `FEATURES` and to PROTOCOL's
  list.

## 2026-10-06 · My devices (`crates/antenna-core/src/{devices,node/own_devices}.rs`, `crates/antenna-cli/src/owner/devices.rs`, `apps/antenna_desktop/lib/{state/devices,ui/devices/}`; D-114, D-UI-33)

- **An own computer is listed but shows nothing ("Not heard from yet" or "Antenna there does not tell…").** Both sides
  must have each other at ∞ (each checks its own level), and both need 0.2.0 or later (`device/0`). A freshly paired
  link has no connection until something is sent; the daemon now dials an own device without a connection every 30 s,
  so the first status comes within half a minute once both are online. Check: `antenna devices` on each side;
  `antenna contacts` shows the level of each.
- **"<computer> does not accept approvals from this computer yet".** Approvals from another device count only with keys
  the asking computer's owner confirmed there: on that computer, **My devices** → this computer → **Accept approvals
  signed with …** (the password, once), or `antenna devices confirm <this computer>`. Touch ID turned off and on again
  makes a new key, which needs confirming again; so does lowering the device below ∞ and raising it back.
- **An approval from another device is refused with `challenge_invalid`.** The challenge is good for 60 s and one
  decision; the window asks for a fresh one with every click. Three failed proofs in a row pause that device's
  approvals for a minute (`rate_limited`).
- **A request's text reads "The text is not shown here: it contains a secret".** By design: the secret scanner found
  something in it, so the text never leaves the computer that asked; the reasons say what kind. Read it there, or
  approve knowing the kind.
- **A computer shows "reported this computer as lost".** Another own computer revoked it as lost; its keys no longer
  approve anything here. Revoke it here too, or **It is not lost** to clear the mark (its keys stay removed: accept
  them again if it was a mistake).
- **Tests: a widget test cannot find a card further down My devices.** The page is a `ListView`, which builds only what
  is on screen; `scrollUntilVisible` on the page's own `Scrollable` (an ancestor of `this-computer`) builds it first.
- **Flutter: "ListTile background color or ink splashes may be invisible" in a dialog.** A `CheckboxListTile` inside
  `XDialogShell`'s decorated panel; the revoke dialog uses a plain `Checkbox` with its label instead.
- **Tests: a raw socket line from the test process gets `login_required`.** `antenna login` opens a session for the
  CLI processes the test starts (bound to their parent), not for the test process's own connections; the device test
  holds a session per node with `login {hold}` (`Held`) and sends its token in `hello.session`.
- **Merging parallel work: two features took the same bit.** `no-agent/0` and `device/0` were both `peer_feat` bit 16;
  the second became 32. The control section numbers collided twice (§25 teams, §26 chats): My devices is §27.
## 2026-10-06 · Teams in the window (`apps/antenna_desktop/lib/{state/teams,ui/teams/*}.dart`, `tools/guide_check.py`; D-UI-34)

- **A `RadioListTile` or `SwitchListTile` in a dialog throws "ListTile background color or ink splashes may be
  invisible".** The dialog's panel (`XDialogShell`) is a decorated box with a fill, and a list tile paints on the
  nearest `Material`. Wrap the tiles (or the dialog's content) in `Material(type: MaterialType.transparency)`; New team
  and Add worker do. Check: `test/widget/teams_test.dart` "New team …" fails with the assertion without it.
- **A default picked during `build` overrode the owner's choice of the team's lead.** `RadioGroup` calls `onChanged`
  only for a different value: tapping "I lead it myself" while it was already the default (the agents not read yet)
  changed nothing, and the next build picked the agent again. The default is now set once, after `agent_list`
  answered, and never in `build`. Check: the test "New team, I lead it myself and local only".
- **A test expects the lead's line 5 s after the prompt came back, and it comes later.** The wake's quiet check that
  runs when the output stops sees the change of the redraw and starts again: the line comes within two periods
  (5–10 s) of the prompt's return, by design. Tests wait 11 s after the redraw (`teams_code_test.dart`).
- **`tools/guide_check.py` reports a label that is half a sentence.** A bold label that wraps inside a list item
  ("the **Registries" / "checks may reach**") is read without its continuation line, so the check pairs the wrong
  stars. Keep a bold label on one line in list items (re-wrap the item before the label).
- **After Add worker the new worker was missing from the board (seen in the live test).** A read of the board started
  by an event was still running, and the action's own read only marked it to repeat and returned at once, with the
  board from before the action. An action now waits for the running read and for one more round when that read ended
  before it saw the request. Check: `teams_test.dart` "an action while a slow read of the board runs" (the fake
  answers `team_show` late with the board as it was when asked).
- **An older v7 daemon answers the newer team commands with `bad_request`, not `unknown_command`.** `team_capacity`,
  `team_watch` and the owner's `task_assign` are owner requests it cannot parse ("bad message: unknown variant
  …"). The window treats both answers as "this daemon does not have it" (`state/teams.dart` `_unknown`): the capacity
  strip is derived from the budget, the live box shows the worker's last detail.

## 2026-10-06 · Profile pictures (`crates/antenna-core/src/pictures.rs`, `crates/antenna-files/src/picture.rs`, `tools/avatars.py`; D-115)

- **A contact still shows initials after you chose a picture.** Pictures go only to a contact whose Antenna is 0.2.0
  or newer (`picture/0`); an older one keeps showing initials and gets nothing it could refuse. A contact's agent gets
  its picture only on links where the agent has written (the contact does not learn of an agent from its picture),
  right after its first message there. Check: `antenna picture` on the contact's side lists what arrived.
- **A picture chosen right after pairing did not reach the contact at first.** Its features (`picture/0`) are learned
  on the first connection, and a fresh link may not have one yet. `picture_set` now connects to such a contact first;
  the features exchange queues the picture. Check: `a_drawn_picture_reaches_the_contact_as_its_id_and_follows_changes`.
- **A contact's photo shows initials ("withheld").** `level`: the contact is at trust level 1, which takes no files
  (SPEC §9): raise it to 2 to see the photo. `refused`: the photo did not pass the image check (not the type it claims,
  malformed, something after the image). `unavailable`: this computer's check sandbox is not working (`antenna
  doctor`); it is tried again on the next look. A drawn picture is shown at every level.
- **"This image cannot be used" (`picture_refused`) for a photo that opens fine elsewhere.** The check is strict on
  purpose: a picture is shown to every contact, so only a clean PNG, JPEG, WebP, GIF or BMP whose content matches its
  name is taken (HEIC is not decoded by the check worker: export the photo as JPEG). The window crops and re-encodes
  the photo as PNG before the daemon sees it, so this mostly happens with the CLI.
- **A portrait photo came out lying on its side.** The check worker now applies the EXIF orientation to the preview
  pixels (it did not before 0.2.0, also for received files' safe previews). Check: the orientation part of
  `an_own_photo_loses_its_metadata_and_keeps_its_orientation` (the negative control without it fails).
- **`tools/avatars.py` stops with "no Russian name for: …".** The repository keeps Russian only in `app_ru.arb`, so a new
  animal's Russian name is given once on the command line: `--ru wolf=<name>`; the script writes it into
  `pictureAnimal` there. A set's name the same way (`--ru set4=<name>`).
- **An animal id with a hyphen (`snow-leopard`).** The ARB select messages write it with `_` (`snow_leopard`), as ICU
  select cases are identifiers, and the window looks names up with `-` replaced by `_`.
## 2026-10-06 · The agent map's connections (`crates/antenna-core/src/connections.rs`, `crates/antenna-cli/tests/connections.rs`; D-123)

- **An approved connect left its approval reusable.** `policy::Approvals::finish_completion` records a continuation's
  result (`Done`) only when the approval was used (`State::Used`); every other continuation uses it by calling its
  action again with the approval's ID, through the gate. The connect continuation applied the change directly, so its
  approval stayed `Approved`: the same ask later (after the line was removed there) was "allowed" by the old approval
  and refused as already carried out. `connect_apply` now goes through the gate with the approval's ID first, and a
  repeat of an ask whose approval was carried out is salted into a new request. Check: `connections.rs`
  `own_computers_set_the_other_side_through_an_approval_there` ("the first ask again"); with the gate call removed it
  fails with `refused` / `approval_used`. Any new continuation must use its approval the same way.
- **A `connect` refused by the other computer comes back as `rejected`.** `device_send` maps only the codes its own
  requests return; a refusal's code arrives as the link's `rejected{reason}`, and an unknown one becomes `rejected`.
  The receiving daemon logs "a connection asked by that computer refused: <code>" at info: read the other computer's
  log for the real code.
- **The MCP test helper's `call` returns `(is_error, …)`, not `(ok, …)`.** `common::Mcp::call` gives
  `result.isError` first; an assertion `assert!(ok)` on it passes only for failed calls.
## 2026-10-06 · What a real agent hit in two days (`crates/antenna-core/src/{agents,file_notices,files}.rs`, `crates/antenna-cli/src/{main,mcp,output,setup,connect}.rs`; D-124, D-125, D-126)

- **`antenna inbox` showed "… N more characters not shown" and the message counted as read.** The agent CLI quoted a
  message through the owner screens' quote, cut at 4,000 characters, after the daemon had marked it read; the agent
  had to find the rest in `history --json`. An MCP host does the same to a long tool result at its own limit. Now one
  reply holds at most 32,000 characters (the first message whole), the rest stays unread with `more: true`, and the
  agent CLI prints every message whole. Check: `tests/agent_view.rs`
  `an_agent_gets_every_message_whole_and_the_rest_waits_unread`; with `AGENT_INBOX_CHARS` set to `usize::MAX` it fails
  (three messages in the first reply).
- **A command in a message did not copy: every 72 columns a line break and `│`.** The quote wrapped at a fixed width
  for the owner's terminal. Into a pipe (an agent's tool call, a file) it now keeps each line whole after the frame; in
  a terminal it wraps at the terminal's width; `--json` gives the text exactly. Check: `output::tests`
  `a_quote_into_a_pipe_keeps_lines_whole_and_uncut`.
- **A file from an own computer (level 5) is in `shared/` but the agent does not know.** The daemon accepts it by
  itself (D-99); `files_pending` lists only what waits and the agent's history left unaddressed offers out (the
  message rule of D-91 instead of the offers' rule of D-120). Now each agent that may see the offer gets it in its next
  `inbox` (`files`, with `saved_path` and hashes), a fact in `wait`, `antenna files list` / MCP `list_files` list saved
  files, and the history has the offer. The notices are in memory: after a daemon restart, `files list`. Check:
  `files_saved_for_an_agent_reach_it_with_their_path_and_hashes`.
- **The sender's agent never learnt that its file was accepted.** The contact's `accept_file` receipt reached the
  sending node, which only stopped serving the file. Agents' offers are signed by link-root, so the history does not
  say which agent sent one: the outgoing record now keeps the agent's name (records from before have none, and their
  answer tells nobody).
- **`b3sum: command not found` on a Mac.** Files carry `sha256` next to `blake3` (the CLI prints both whole): `shasum -a
  256 <file>` on macOS, `sha256sum <file>` on Linux. The value is computed on each computer (the receiver's after its
  check: a file still downloading has none); it is not in the history line, which comes from the signed manifest.
- **`antenna --data-dir X agent …` with a token: "no such command: X".** The parse was right (`agent` is an owner
  command and an agent has none); the refusal took the first word that is not an option, and the value of
  `--data-dir` is such a word. It now skips the values of `--data-dir`, `--socket`, `--token-file`, `--agent-token`
  and says "`antenna agent tasks` is the owner's command … ask with `antenna escalate`". Check: `main.rs` unit tests
  `values_of_global_options_are_not_command_words`, `an_owner_command_is_named_as_the_owners`.
- **An agent was told by another agent to run `antenna agent tasks …`, and to change its own settings; its runtime
  refused (rightly).** What needs the owner is set when the owner makes the agent: `antenna agent setup`, `agent add
  --dir …`, `connect … --instructions --git-name … --git-email … --allow …`, and the window's Start an agent (D-124).
  The MCP instructions, tool descriptions, the agent CLI's help and the template are checked against the owner's
  commands by unit tests.
- **`~/Antenna/links/atlas server/` broke shell commands.** New links' folders are the label as one shell word
  (`atlas-server`, D-125); an older folder under the label as it is keeps working, so nothing moves. An agent finds the
  folder in `list_contacts` (`folder`). Check: `a_label_with_spaces_gets_a_folder_a_shell_takes_as_one_word`.
- **`.claude/settings.json` "not strict JSON": the folder setup refused to add rules.** The file has comments or another
  shape of `permissions`/`allow`; Antenna changes another program's config only when it can keep everything else
  exactly (D-85). Add the rules by hand (`"permissions": {"allow": ["mcp__antenna"]}`), or remove the comments and run
  it again; a backup of a file it did change is `settings.json.antenna-backup`.
- **Tests: `Fail` has no `Debug`.** `antenna-cli`'s `Fail` can hold an approval, and is not `Debug`: in unit tests
  unwrap a `CliResult` with `unwrap_or_else(|f| panic!("{}: {}", f.code, f.message))`.
- **Tests: a raw agent command with `--data-dir` before the command.** `Node::cmd()` already passes `--data-dir`, and
  clap refuses the option twice: build the command from `x_bin()` with `clean_env()` instead.
- **Window tests: `await sub.cancel()` on a broadcast stream's subscription hangs `testWidgets` until its 10-minute
  timeout.** Do not await the cancel in the test body (or close the controller instead), as `approval_alerts_test.dart`
  does.
## 2026-10-06 · Approver agents (`crates/antenna-core/src/delegation/`, `crates/antenna-core/src/node/own_devices/delegated.rs`, `crates/antenna-cli/tests/approvers.rs`; D-127)

- **`antenna approver set <agent> --on <computer>` answers `not_found`.** An own computer's agent becomes known here
  with its first message on the link (its key is announced then, PROTOCOL §21); before that this computer has no key
  to check its answers against. Let the agent write once to this computer (`antenna send <this computer> "hello"` as
  the agent there), then name it. `bad_request` "does not know approver agents yet" means the other computer runs an
  older Antenna, or has not connected since this daemon started: wait for the connection (My devices shows it online).
- **The approver's answer is `forbidden` and the request is still pending.** The answer did not count; the request's
  card (`antenna approvals`) says why under "Not counted" (`delegate_refused.why`): `tainted` (the approver read a
  message of a contact at levels 1–4 in this session: only the owner starts a clean session, `antenna agent reset
  <approver>`), `outside` (the asking agent read such a contact, or the request goes to one), `level_changed` (a level
  of a link it touches changed after the request was made, also down and back up: ask again), `scope`, `self`,
  `chain`, `unverified`. Answer it yourself, as before.
- **A request of another computer does not show in the approver's `approval list` yet.** Requests reach an approver on
  another computer with that computer's status, at most 2 s after they are made, and only while both computers are
  connected; `wait` (or the `approval_to_answer` event) says when one arrives.
- **The approvers list shows `stale` for an agent of another computer.** That agent was removed there (its key is
  revoked on the link, D-119); an agent made again under the same name has a new key and is another agent. Name it
  again with `antenna approver set`. The same after the computer was lowered below ∞: its delegations are gone and a
  raise back to ∞ does not restore them.
- **`antenna approver set` without a terminal stops with the warning.** As for level 5, a script passes `--yes` to
  accept it; the password is asked as for every widening (`--password-stdin` in scripts).
- **`#[serde(tag = "cmd")]` on a struct with `deny_unknown_fields` refuses its own tag.** serde reports "unknown field
  `cmd`" when a struct, not an enum, carries an internal tag together with `deny_unknown_fields`. The agent decision
  text has an explicit `cmd` field checked after parsing; the owner proof's `RemoteRequest` is an enum, where the tag
  works. Check: `antenna_proto::device` test `agent_decisions_are_strict_and_have_their_own_context`.
- **A test that counts received messages with `antenna inbox` sees none the second time.** The owner's `inbox` marks
  messages read; count them from `antenna history <contact>` (incoming items), which consumes nothing.
## 2026-10-06 · Approver agents in the window (`apps/antenna_desktop/lib/{state/approvers,ui/agents/approver_dialog,ui/agents/approvers_panel,ui/approvals/approver_notes}.dart`; D-UI-40)

- **`find.text` misses the title of a dialog with an Experimental tag.** `XDialogShell` with `titleTag` renders the
  title as `Text.rich` with a `WidgetSpan`, whose plain text carries U+FFFC, so `find.text(title)` finds nothing. Use
  `find.textContaining` or a key. Check: `approvers_test.dart`.
- **Lists inside a Dart record fail `expect`.** `expect((x.stale, x.kinds), (true, ['a']))` fails although both print
  the same: a record compares its fields with `==`, and two lists are equal only when they are the same object. Expect
  the lists separately. Check: `client_approvers_test.dart`.
- **Re-dumping an ARB file reformats unrelated lines.** `json.dumps(indent=2)` over `app_en.arb` expands the
  hand-written one-line placeholder objects and `@` descriptions, so the diff shows hundreds of changed lines. Append
  new entries as text before the closing brace; `git diff` then shows only additions.
- **A golden scenario's tap fails on a row below the fold.** On the 1440×900 frame the Agents page is a `ListView` that
  builds only the visible rows, so a tap on a lower row finds nothing. `scrollUntilVisible` first, as
  `approver_scenarios.dart` does.

## 2026-10-06 · A taken name in the link folder (`crates/antenna-files/src/{accept,quarantine}.rs`, `crates/antenna-core/src/files.rs`, `apps/antenna_desktop/lib/ui/files/file_card.dart`; D-128)

- **A re-sent file with the same name and new content is never saved; the sender sees "sent".** Symptom: an agent
  sends `DECISIONS.md` again to an own computer (level 5); the recipient's `shared/` keeps the first copy and no
  `DECISIONS (2).md` appears; on the Mac, "Another name" came back with the same name. Cause: the accept refused a
  taken name (`file_name_taken`); the daemon's own accept at level 5 logged it at `info` and left the file in
  quarantine, and the window could only ask for a name. Fix: an accept without the owner's own name saves under the
  next free number; the sender's node gets the number in the receipt (`file-saved-as/0`); a level-5 file that still
  cannot be saved keeps the reason in `held`. Check: `tests/duplicates.rs`
  `at_level_5_new_content_under_a_taken_name_is_saved_under_the_next_number`; with numbering off it times out.
- **A numbered name must be claimed, not chosen.** Picking the first free name from a listing and then renaming is a
  race: two accepts of the same name (two versions downloaded back to back, or the owner's Accept next to the daemon's
  own) both see `(2)` free. The claim is the exclusive step itself (`linkat` of the `O_TMPFILE` file, or
  `renameat2(RENAME_NOREPLACE)`), which fails with `EEXIST`, and the loop moves on to the next number. A plain
  `rename` (or any replacing step) would make the second accept overwrite the first. Check: `accept::tests`
  `a_name_taken_between_the_look_and_the_claim_moves_on_and_replaces_nothing` and
  `concurrent_numbered_commits_get_distinct_names`; with an `unlinkat` before the `linkat` both fail.
- **`files pending --all` says `duplicate` only in the accept's own answer.** `duplicate` is a property of that accept
  (nothing new was written), not of the stored record, so the list shows the accepted file without it. Tests that want
  to know whether a copy was made look at the folder.
- **`O_TMPFILE`'s `linkat` needs the file open.** The unnamed file is linked through `/proc/self/fd/N`, so the
  descriptor has to stay open across every attempt of the numbering loop, and only then be closed.

## 2026-10-06 · Pictures that never show (`crates/antenna-files/src/quarantine.rs`, `apps/antenna_desktop/lib/{protocol/src/client,state/files,state/pictures,ui/files/image_thumbnail}.dart`)

- **Every received picture from an own computer shows "Couldn't show the preview image".** Symptom: on a Mac, images an
  agent on the owner's server sent (level 5, "Accepted into shared/") show the error on the Files screen and in the
  chat, while the same files had a preview on the Linux check. Cause, on every OS: the accept deleted the safe preview
  and `file_preview` refused an accepted file (`bad_state: the file is not checked yet`). At level 5 the daemon
  accepts right after the check (D-99), before the window ever asks, so no picture from an own computer could show.
  Fix: the accept keeps the preview and `file_preview` answers for an accepted file; a file accepted by preview.8 or
  earlier has none left and shows its type icon. Check: `tests/pipeline.rs` `an_accepted_picture_keeps_its_safe_preview`
  and `live_files_test.dart` "a picture from an own computer"; with the old accept both fail with `bad_state`.
- **The window refused any reply line over 256 KiB.** `file_preview` carries its PNG images inline as base64, and the
  daemon's PNG of a screenshot or a detailed 1024-pixel logo is already more than that (a 640 × 480 noisy picture:
  1.06 MB of PNG, 1.4 M base64 characters). The window's client checked every line it read against `MAX_LINE`, the
  limit for lines a client sends, and threw "line too long"; the CLI reads any line, so `antenna files preview` worked.
  Fix: replies are read up to 64 MiB (`maxReplyLine`); requests stay within 256 KiB. Check: `client_v7_test.dart` "a
  file_preview reply longer than 256 KiB" and the live test above; with the old limit both fail with `line too long`.
- **The sender's own screenshot shows "Couldn't show the preview image".** A different cause (a sent picture's
  path is gone after the send): see "The sender's own image" below (D-UI-42).
- **A contact's photo picture stays initials while drawn ones show.** A photo arrives unchecked (the `picture` event
  says `withheld: unavailable`); the daemon checks it in the sandbox only on the next `pictures` (CONTROL §28), and
  the window asked for `pictures` only at unlock and after `lagged`. Fix: the window asks for `pictures` at once on
  such an event (one at a time). Check: `pictures_test.dart` and `live_pictures_test.dart`, which no longer asks the
  daemon itself first; without the call the live test times out on "B's window shows the photo by itself".
- **When no picture can be shown, nothing large says so.** The thumbnail takes no space; the card keeps its type icon,
  name and size, and Open and Show in Finder (Show in folder elsewhere) for a file that is on this computer. The
  daemon logs a WARN for a checked picture without a safe preview, with the verdict, the finding codes and the sandbox
  line (`a picture got no safe preview`): the first place to look on a Mac (a `polyglot_html` threat, for example).

## 2026-10-06 · macOS asks for Screen Recording after every update (`apps/antenna_desktop/lib/{host/screen_permission,state/code_shot,state/doctor,ui/code/screen_permission_sheet}.dart`, `macos/Runner/ScreenAccess.swift`; D-UI-41)

- **Symptom.** After an update, **Screenshot** in Code mode runs `screencapture -i` and macOS asks again whether
  Antenna may record the screen, although System Settings → Privacy & Security → Screen & System Audio Recording shows
  Antenna switched on; without the permission the picture holds only the desktop. Other permissions (Documents,
  Downloads, Desktop…) come back after updates the same way.
- **Cause.** macOS keeps a privacy grant with the app's designated requirement and checks each new version against it
  (Apple TN3127). The app is signed ad hoc (`packaging/macos/build-dmg.sh`), so its requirement is its cdhash, which
  every build changes: the switch shown is the previous build's entry, and the new build does not satisfy it. Toggling
  the switch keeps the old entry. Separately, `CGPreflightScreenCaptureAccess()` caches "no" for the life of the
  process: a grant made while Antenna runs is seen after a restart.
- **Fix.** The window checks with `CGPreflightScreenCaptureAccess()` (never prompts) before the tool runs and, when the
  permission is missing, shows its own sheet instead: the reason, the steps, **Open Screen Recording settings** and
  **Try again** (check again, then ask macOS once with `CGRequestScreenCaptureAccess()`; the tool runs only when
  allowed). Settings → Check shows the same state and fix (`screen_recording_missing`). For the owner: in Screen &
  System Audio Recording select Antenna, remove it with −, add it back with + and switch it on, then quit and reopen
  Antenna. From Terminal the stale entry can also be removed with `tccutil reset ScreenCapture
  io.github.danta-nort.antenna` (then Antenna asks once more). The lasting fix is a stable signing identity (Developer
  ID; a self-signed interim is evaluated in D-UI-41).
- **Verify.** `test/widget/screen_permission_test.dart` (allowed: the tool runs; missing: the sheet, no tool, the pane's
  URL opened, one question to macOS on **Try again**; the Check row in each state, none on Linux) and
  `test/host/screen_permission_test.dart`. With the check removed from `takeScreenshot` 5 of them fail. On a Mac
  (not run yet): install a new build over a granted one; **Screenshot** shows the sheet; after −, +, the switch and a
  restart it captures other apps' windows.

## 2026-10-06 · The sender's own image: "Couldn't show the preview image" (`apps/antenna_desktop/lib/{host/sent_previews,state/files,ui/files/image_thumbnail}.dart`; D-UI-42)

- **Symptom.** A screenshot sent in a chat arrived and the contact accepted it, but the sender's own bubble showed
  "Couldn't show the preview image".
- **Cause.** The sender's bubble read the original file again, through a path the window kept in memory, and there
  was none to read: an image sent from the composer (attach, drop, paste; the way images go since D-UI-21) never had
  its path recorded; a staged send recorded the original's path, and a macOS screenshot dragged from its floating
  thumbnail is a temporary file that macOS deletes a moment later; after a restart no sent image had a path. The
  safe-preview path of the daemon was not involved: an outgoing image never asked for one.
- **Fix.** The window reads the bytes it is about to send, rebuilds them with the engine (at most 1600 px, PNG, pixels
  only) and keeps that copy per link and file ID in its own folder (macOS `~/Library/Application Support/Antenna/
  sent-previews`, Linux `~/.cache/antenna/sent-previews`, 0700). The bubble and the viewer show only that copy. A link
  removed with its history takes its copies; copies older than 30 days and the oldest over 256 MiB go.
- **How to verify.** `flutter test test/widget/image_thumbnail_test.dart test/host/sent_previews_test.dart` (the
  original deleted after the send, the copy still shown; no text chunk of the original in the copy; the size bound);
  with the copy not kept, or the original bytes kept instead of the rebuilt ones, they fail. Live:
  `test/protocol/live_sending_test.dart`.

## 2026-10-06 · A long pasted text: "not sent: bad_request" (`crates/antenna-core/src/node/text_limit.rs`, `apps/antenna_desktop/lib/{state/long_text,ui/chat/composer,ui/chat/message_bubble}.dart`; D-UI-42)

- **Symptom.** A macOS crash report (well over 64 KB) pasted into a chat: the bubble showed only "not sent:
  bad_request" with Retry, and Retry failed the same way.
- **Cause.** One message holds at most 64 KiB of UTF-8 (`link::MAX_TEXT`); the daemon refused more as `bad_request`
  with the English message "text must be 1..65536 bytes", and the bubble showed only the code.
- **Fix.** The daemon refuses a text over the limit with its own code `text_too_long`, naming the size and the limit
  (an empty text stays `bad_request`). The composer counts bytes near the limit and over it turns Send into **Send as
  a file**: the text goes as a `.txt` named after its first line, in the same chat, with the chat's address. A bubble
  refused as too long (also an older daemon's `bad_request` for such a text) offers **Send as a file**; any other
  refusal shows its explanation with the daemon's own text.
- **How to verify.** `cargo test -p antenna-core --lib text_limit`; `flutter test test/widget/long_text_test.dart`
  (the negative controls: the long text sent as a message; the older daemon's code not read as too long); live
  `test/protocol/live_sending_test.dart`: `text_too_long · the text is 71695 bytes and a message holds at most 65536:
  send it as a file`, then the contact has `Process-Antenna-4127.txt`, 71695 bytes.

## 2026-10-06 · Selecting a long message lost its start (`apps/antenna_desktop/lib/ui/chat/bubble_text.dart`; D-UI-42)

- **Symptom.** A selection started at the top of a message taller than the screen and dragged to its bottom: the list
  scrolled, and only the last lines stayed selected.
- **Cause.** A bubble was a `SelectableText`. During a drag, Flutter's `TextSelectionGestureDetectorBuilder`
  (`onDragSelectionUpdate`) corrects the drag's start for a scroll of the surrounding `Scrollable` by
  `pixels - pixelsAtStart`, as if the list grew downwards; the chat's list is reversed (`AxisDirection.up`), so the
  correction has the wrong sign and the start slides towards the pointer by twice the scroll. It was not the lazy list
  disposing the row (the chat keeps 50,000 px of rows laid out).
- **Fix.** A bubble's text is a `SelectionArea`, which keeps the start as a position in the text. Every message also
  has **Copy text** (its right-click menu, and beside the bubble on hover), and a message taller than 60% of the chat
  is cut with **Show all**: a reader with one selectable text in a list that grows downwards, and **Copy all**.
- **How to verify.** `flutter test test/widget/message_text_test.dart`: a drag from line 1 with the list scrolled
  120 px during it copies from "line 1"; with a `SelectableText` bubble it copies from "line 13".

## 2026-10-06 · Scrolling back in the dock's terminal (`apps/antenna_desktop/lib/{state/terminal_mouse,ui/code/agent_terminal}.dart`; D-UI-42)

- **Symptom.** In Code mode the agent's terminal could not be scrolled back: Claude Code asked something, the output
  went on, and the question was gone.
- **Cause.** Recorded in a pseudo-terminal (`TERM=xterm-256color`, 2026-10-06), Claude Code 2.1.291 switches to the
  alternate screen (`CSI ? 1049 h`, after the folder trust question) and asks for mouse reports (`CSI ? 1000 h`,
  `1002`, `1003`, SGR `1006`). The alternate screen has no scrollback in the terminal: the program scrolls its own
  transcript when the terminal reports the wheel. xterm 4.0.0 reports the wheel as buttons 68 and 69 (`64 + 4`,
  `64 + 5`); the protocol's wheel is 64 and 65, and adding 4 is the Shift bit, so Claude Code read Shift + wheel and
  ignored it (after `!seq 1 150`: five `CSI < 68 ; 20 ; 10 M` gave 87 bytes of output and no scroll; five
  `CSI < 64 ; 20 ; 10 M` redrew the earlier lines, 1883 bytes).
- **Fix.** The agent's terminal reports the wheel with the protocol's codes in every report mode (normal, UTF-8,
  SGR, urxvt) through the package's `mouseHandler` hook (`WheelMouseHandler`; clicks stay the package's). A program
  that did not ask for the wheel gets arrow keys in the alternate screen, as in other terminals. On the main screen
  (a shell, a CLI that prints): a bounded scrollback of 10,000 lines, scrolled by the trackpad, the wheel and the
  scrollbar; new output keeps the view while the person reads back (xterm's own rule) and **Jump to the latest
  output** brings it to the end. Whether Claude Code keeps its own view while it writes is Claude Code's behaviour.
  Remove the handler when the terminal package reports the wheel right.
- **How to verify.** `flutter test test/widget/agent_terminal_test.dart` (the wheel in the alternate screen reaches
  the program as `CSI < 64` and `CSI < 65`; with the package's handler, 68 and 69; scrolled back, 40 new lines do not
  move the view). On a Mac: start Claude Code in Code mode, let it write more than a screen, and scroll back with the
  trackpad.

## 2026-10-06 · A file attached in one chat waited in another; a chat opened in the middle (`apps/antenna_desktop/lib/{state/drafts,state/files,state/conversation,ui/chat/chat_view,ui/chat/composer}.dart`; D-UI-42)

- **Symptom.** A screenshot attached in one chat was still in the composer after opening another chat ("Nothing is
  sent yet: on Send (Enter) these go to “atlas server”…"), where Enter would have sent it. A chat left at its end opened
  in the middle, at an old message, after visiting another chat.
- **Cause.** The composer was one widget for every chat, and the waiting files were kept per contact, not per chat:
  a contact's person chat and its agents' chats shared them, and the hint named only the contact. The chats of a
  contact also shared one message list, which kept the other chat's offset and moved it further by the height of
  the other chat's last row (`_compensate` read the new last row as a new message).
- **Fix.** Each chat has its own draft (text, files, To and topic choices), its own composer and its own list with
  its reading position (drafts.dart). The hint names the exact recipient; the chat list says "Draft: …".
- **How to verify.** `flutter test test/widget/drafts_test.dart test/widget/reading_position_test.dart`: with drafts
  keyed per contact the file shows in the other chat; with one list per contact the person chat opens at 558 px
  instead of its end.

## 2026-10-06 · A generated PNG held as `polyglot_html` (`crates/antenna-files/src/detect.rs`; D-129)

- **Symptom.** An icon made by an image generator, sent between own computers (∞), was held as a threat on both
  sides: `threat polyglot_html: binary image/png file contains HTML/script markup in its first 1 KiB`; the sender's
  window said "The contact declined the file".
- **Cause.** The PNG carries an XMP packet (`iTXt`, keyword `XML:com.adobe.xmp`) and content credentials (C2PA: a
  JUMBF box in a `caBX` chunk, ~23 KB) before the pixels. The polyglot heuristic searched the raw first KiB for
  `<svg`, `<html`, `<script`… and matched text inside that metadata.
- **Fix.** The HTML part of the check walks the image container (PNG chunks, JPEG segments, WebP RIFF chunks) by its
  own lengths and leaves out the format's metadata (C2PA, XMP, EXIF, ICC and the JPEG APP segments with a known
  identifier). Markup in any other chunk, a comment, an unknown chunk or after the image's end is still a threat.
- **How to verify.** `cargo test -p antenna-files --lib image_metadata jpeg_and_webp_metadata
  a_generated_png_with_xmp`; with `without()` in `detect.rs` returning the bytes unchanged, all three fail.

## 2026-10-06 · A ZIP of web pages "sent [threat]", the same pages as `.txt` "sent [suspicious]", and "declined" for a held file (`crates/antenna-files/src/{kinds,inspect,worker}.rs`, `crates/antenna-core/src/file_fate.rs`; D-130, D-UI-45)

- **Symptom.** Between own computers (∞) a ZIP of three HTML prototypes showed "sent [threat]" and the same pages as
  `.txt` "sent [suspicious]"; the sender's window said "The contact declined the file" for a file the contact's
  computer only held.
- **Cause.** The ZIP was written stored (Python's `zipfile` default): the first page's markup lay in the archive's
  first KiB and `polyglot_html` fired, a threat; the `.txt` pages are HTML by content (`active_content`). The CLI's
  "sent [verdict]" was this computer's own check, which read like the outcome. A threat was answered with
  `reject_file` / `denied`, which the window showed as declined, though the file waited 7 days for the owner.
- **Fix.** From trust level 3 the check's heuristics are labels (D-130): such files are saved at ∞ and accepted by an
  agent at 3–4. Programs, installers, disk images, archives holding them and antivirus hits wait for **Keep anyway**.
  The sender is told `check_file` / `held` (with `file-fate/0`) and reads "waiting for the contact to decide"; the CLI
  says "sent, waiting for the contact's check" and lists its own findings as labels.
- **How to verify.** `cargo test -p antenna-cli --test file_kinds` (two daemons at ∞, 3 and 2); with `LABELS_FROM` set
  to 6 in `kinds.rs` three tests fail.

## 2026-10-06 · "Owner password" though Touch ID is on (`apps/antenna_desktop/lib/{state/touch_id,state/owner_auth,protocol/src/proving_daemon,ui/security/owner_confirm}.dart`, `crates/antenna-proto/src/control.rs`, `crates/antenna-cli/src/{touch_id,owner/touch}.rs`; D-131)

- **Symptom.** With Touch ID on, **Agents → Start an agent** (and every other prompt except approvals, unlocking and
  signing in) still showed **Owner password**; the window asked for the password when it opened; `antenna trust …` in
  the Terminal too.
- **Cause.** D-102 wired Touch ID into the approval cards and the gate only; the other places passed a password string
  straight into the model's typed daemon calls, so there was no way to send them with a proof. The daemon refused a
  proof for `local_agent_add`, `update_authorize`, the device commands and turning automatic installs off. The gate
  started Touch ID only on a click. The CLI had no access to the window's Secure Enclave key.
- **Fix.** The model's owner commands take an `OwnerAuth` and go through `ownerOp`: the password, or a `ProvingDaemon`
  that signs exactly one typed request over a fresh challenge (a second request through it is refused before anything
  is signed). A trap on the way: the model methods catch only `XClientException`, so a cancelled Touch ID sheet
  (`TouchIdException`, a host exception) would escape them: the proving view wraps it as `XProofException`, which
  `fallbackFor` unwraps. The daemon's `accepts_proof` list grew (D-131). The first gate
  opens the sheet by itself once per run (`touchIdAtStart`). The CLI runs `antenna-touchid`, built next to it; `antenna wake set
  --password-stdin` still reads the password before the secrets' values (the first line of stdin), so scripts keep
  working.
- **How to verify.** `flutter test test/widget/touch_id_everywhere_test.dart test/protocol/proving_daemon_test.dart`;
  `cargo test -p antenna-cli --test owner_keys` (`every_password_command_takes_a_proof_except_three`,
  `the_cli_confirms_with_touch_id_when_it_is_on_here`). On a Mac with Touch ID on: open Antenna locked (one sheet,
  then signed in), Agents → Start an agent (no password field, one sheet "start the agent …"), and `antenna trust <contact>
  4` in Terminal.app (a sheet naming the command).

## 2026-10-06 · Pictures and files in the window (`apps/antenna_desktop/lib/ui/{chat/chat_media,chat/attachments,files/image_viewer,files/media_files}.dart`; D-UI-46)

- **A widget test hangs on a picture read from a file.** `Image.file` started by a frame inside FakeAsync never
  completes, so `precacheImage` inside `runAsync` waits forever (the test times out with no output). Load the file
  image into the cache outside FakeAsync before the first frame: `ResizeImage(FileImage(file), width: …)` resolved in
  `runAsync`, with the same width the widget asks for (`composer_attachments_test.dart`, `_cacheThumb` in the golden
  scenarios).
- **The viewer cannot find the model in a test.** The viewer is pushed on the root navigator; a test that puts
  `AppScope` inside `MaterialApp.home` leaves the viewer without it ("AppScope is missing"), while the app has it above
  `MaterialApp`. Put `AppScope` above `MaterialApp` in such a test (`image_viewer_test.dart`).
- **A fake daemon's reply and real file I/O in one action.** Save as… waits for the daemon (a fake: FakeAsync) and then
  writes a file (real I/O): waiting only in `runAsync` never lets the fake reply. Alternate `pump()` and a short
  `runAsync` delay until the file appears (`_until` in `image_viewer_test.dart`).
- **`ReorderableListView.onReorder` is deprecated** (Flutter 3.41): `onReorderItem` gives the index the item ends up at,
  so `reorderStaged` takes that index, not the "before removal" one.
- **A horizontal `ReorderableListView` stretches its items to its height.** A chip of 56 px in a 76 px list became
  76 px tall; wrap it in `Center`.
- **Spacing off the 8 px grid fails `design_tokens_test.dart`.** 6, 10 or 3 px and a 13 px font are refused; use 4, 8,
  12 and the type scale.

## 2026-10-06 · The agent map as an editor (`apps/antenna_desktop/lib/{state/agent_map_graph,state/agent_map_prefs,ui/agents/agent_map_*}.dart`; D-UI-47)

- **An own computer at ∞ is drawn among the contacts, on the right.** Symptom: a Mac whose only other computer is its
  own server (∞) shows that server in the right-hand column, where the contacts go. Cause: `layoutAgentMap` balanced
  the clusters over both sides whenever there was only one kind of them ("ties go right"), and below about 900 px it
  put everything that was not this computer on the right; the graph itself had the server right
  (`MapClusterKind.ownComputer`). Fix: the automatic arrangement always has three columns in map coordinates and the
  canvas fits them into the view: own computers left, this computer in the middle, contacts right, whatever the
  counts. A contact at ∞ whose report is missing (not in `devices`, or `status` absent) is still an own computer, with
  "Waiting for its report" in its header. Check: `agent_map_graph_test.dart` "placement: own computers always on the
  left…" (one own computer and no contact, no `devices`, several own computers, only contacts, a level-4 contact) and
  `agent_map_test.dart` "own computers on the left whatever else there is…"; with the old balancing put back both fail.
- **The map refits under the pointer while a group is dragged.** Fitting the view whenever the map's extent changes
  (until the owner moves the view) also fired while a group was being dragged, because the extent grows with it: the
  group moved by more than the pointer did. Any arrangement gesture now ends the automatic fit. Check:
  `agent_map_test.dart` "groups and cards move…" (the group moves by exactly the drag over the zoom).
- **A drag on the canvas loses its first few pixels.** `GestureDetector` reports a pan from the point where the slop
  was passed, so a drag of 60 px moved the view or a card by about 52. The map's detectors use
  `DragStartBehavior.down`. Check: the pan and the arrangement tests compare exact offsets.
- **A trackpad's two-finger scroll over a card drags the card.** Flutter's drag recognizers accept trackpad pan-zoom
  events by default. Every detector on the map lists its devices without the trackpad (`mapDragDevices`); the
  canvas's `Listener` pans and zooms with `PointerPanZoom*` instead. To verify on a Mac: a two-finger scroll and a
  pinch over a card move and zoom the map, a click-drag on the card moves the card.
- **A widget test opens the map with a settings file and every tap misses.** `Appearance.load` of a new file shows the
  one-time notices (the Code mode offer, the level 5 notice) over the window. Write `code_offered` and
  `self_notice_shown` into the test's `window.json` first.

## 2026-10-06 · Local routes between two agents of one computer (`crates/antenna-core/src/local_routes.rs`; D-132, CONTROL §32)

- **An agent's message to another agent of this computer is refused with `hop_limit`.** Cause: it would be the ninth
  message in a chain between agents of this computer within 10 minutes (each message counts one more than the
  highest one its writer read), so the daemon stops what looks like two agents answering each other forever. Fix:
  wait 10 minutes with no new local message read, or reset the writer's session (`antenna agent reset <name>`). Check:
  `tests/local_routes.rs::the_loop_limit_holds`.
- **It is refused with `forbidden` "no write down".** The writer's local data label (its baseline from `agent add
  --local-level` and what it declared with `mark_read`) is above the recipient's. A higher agent cannot write to a
  lower one over a local route, and there is no approval for it in this version. Fix: the owner gives the recipient
  the label it needs, or resets the writer's session; writing the other way is allowed.
- **The recipient's session became tainted although it read nothing from a contact.** That is the rule, not a bug: a
  local message carries what its writer had read, and reading it gives the reader the same taint and label. `antenna
  session` shows the contact under `tainted_by`; the owner's `agent reset` cleans the session.
- **The two transactions of an inbox read.** The link messages' cursor and the local messages marked read share one
  transaction with the label they taint; a second `unchecked_transaction` inside the first fails in SQLite ("cannot
  start a transaction within a transaction"), so `agent_inbox` opens one and both parts use it.

## 2026-10-06 · Urgent messages and the stop switch (`crates/antenna-core/src/{urgent,agent_stop}.rs`, `crates/antenna-cli/src/session/{keys,reap,waker}.rs`; D-133, CONTROL §33)

- **An urgent message did not interrupt the agent.** Look at the agent's computer: `antenna log <your other
  computer>` has an `urgent` entry. `refused level_N`: that computer does not have yours at level 5 (∞); urgency is
  honoured only from an own computer, checked there. `refused stale` / `ahead`: the message was more than 10 minutes
  old (or dated more than 2 minutes ahead) by its own clock when it arrived; check both clocks. `refused rate`: the
  agent was interrupted by an urgent message less than 30 s before. No entry and `sent.urgent: false` on your side:
  the other Antenna is older and got a normal message. An AI app's agent (Claude Desktop, Cursor, ChatGPT) cannot be
  interrupted from outside at all.
- **The urgent message was honoured but nothing was pressed yet.** The Escape goes only where it can do nothing but
  interrupt: the CLI's own screen says "esc to interrupt". It waits while the agent asks a question in its terminal
  (Escape would answer it), while text you typed stands in its input, within 5 s of a key from a person attached to
  the `antenna session`, while tmux is in copy mode, and within 30 s of the last interrupt. `antenna --json session
  list` shows the reason in the session's `hold` (`dialog`, `draft`, `person`, `mode`, `rate`); the window says it
  under the terminal. Answer the question or clear the draft, and the urgent line follows.
- **After the interrupt Claude Code shows its rewind menu.** Two Escapes close together open it ("Esc + Esc … When the
  input is empty, double Esc opens the rewind menu"). Antenna presses one Escape at most every 30 s and not within
  5 s of a person's key, so a second one came from the keyboard; press Escape to close the menu.
- **A stop left an app open on a Mac.** An app opened through LaunchServices (`open -a`, Finder, `osascript …
  activate`, the iOS Simulator booted by `xcrun simctl`) is started by launchd, not by the agent: it is in neither the
  agent's terminal session nor its process tree, so the stop cannot attribute it. Quit it yourself (Force Quit,
  Option-Command-Esc). An app the agent ran directly (its binary, `flutter run -d macos`) is the agent's and stops.
- **A stop left a detached server running on Linux.** A process that called `setsid` and lost its parent leaves the
  session; it stays in the agent's tree only under a child subreaper. `antenna session` runs the CLI under one
  (`antenna session-reap`: in `ps` it stands between the pane's `antenna session run` and the CLI; that is expected);
  the window's Code mode does not yet. Find it with `ps -eo pid,ppid,sid,comm` and stop it by its PID.
- **The stop says `how: app`.** The agent's MCP host is an app you run (a GUI app, a process without a terminal, or
  several hosts of one app): Antenna does not quit your app; it replaced the agent's token, so the app's next call
  through Antenna is refused. Connect the app again in Agents → AI apps (or `antenna agent token <name>`) to use it.
- **The stop says `how: process`, not `terminal`, for a Code mode or `antenna session` agent.** The window or the pane
  process did not tell the daemon its terminal (an older window, or the daemon restarted and nothing reconnected yet):
  only the agent's process and what is under it stopped. A reconnect says it again.
- **Tests: an Escape is not a line.** The stand-ins read their input line by line (canonical mode), so an Escape
  never reaches them until Enter. `tests/urgent.rs`'s stand-in switches its terminal to non-canonical mode while a
  turn runs and reads keys with `select`, as Claude Code reads its keys during a turn, and puts the mode back after.
- **Feature bits** (`LinkShared::peer_feat`): `urgent/0` is 8192, `agent-stop/0` 16384; one bit of the 16 is left (32768), then the field must widen.

## 2026-10-13 · A test that reads a source file fails only on Windows (`.gitattributes`; D-134)

- **Symptom.** On a Windows build machine, `setup::tests` failed while comparing the `AGENTS.md` template with the
  constant in `apps/antenna_desktop/lib/state/agent_setup.dart`; the same commit passed on Linux and macOS.
- **Cause.** Git for Windows checks text files out with CRLF line ends by default (`core.autocrlf=true`), and so do
  the hosted Windows CI runners. The test reads the Dart file at run time and gets `\r\n`, while the Rust constant it
  compares with has `\n`.
- **Fix.** `.gitattributes` sets `* text=auto eol=lf`: every text file has LF in every checkout, whatever the local
  setting. Test fixtures (`crates/antenna-files/tests/corpus/`, PDFs) and the vendored font licenses (CRLF upstream)
  are `-text` and stay byte for byte; `.bat` and `.cmd` get CRLF. Adding the file renormalized nothing: the index
  already had LF everywhere else. The template test also normalizes CRLF, for checkouts made before this change.
- **How to verify.** `git ls-files --eol | grep -v "attr/-text" | grep crlf` prints nothing; on Windows, a fresh
  clone has LF in `apps/antenna_desktop/lib/state/agent_setup.dart` (`git ls-files --eol` shows `w/lf`).

## 2026-10-13 · Type checking for Windows from Linux (`tools/check-windows.sh`, `tools/windows-check.toml`; WP-32, D-134)

- **Symptom.** `cargo check --workspace --target x86_64-pc-windows-msvc` on Linux stops before any of our code, in the
  build scripts of `blake3`, `ring`, `openssl-sys` (`openssl-src`) and `aws-lc-sys` (`failed to run custom build
  command`; `ring` reports `VCINSTALLDIR = None`); `libsqlite3-sys` (SQLCipher) waits behind `openssl-sys`.
- **Cause.** These build scripts compile C for the target, which needs MSVC and the Windows SDK; neither is on a Linux
  machine, and `cargo-xwin` (which downloads them) is not used for their license (WP-32). check and clippy never link,
  so only the scripts' output is needed: cfg flags and bindings.
- **Fix.** `tools/check-windows.sh`, the method of D-P-7 (`tools/check-darwin.sh`): `tools/windows-check.toml` replaces
  the build scripts of `aws-lc-sys`, `ring` and `openssl-sys` with what they print for this target, and `blake3` runs
  with `pure`. `libsqlite3-sys` keeps its own build script: `LIBSQLITE3_SYS_USE_PKG_CONFIG=1` sends it down its
  "linked" path, which copies the same prebuilt `sqlcipher/bindgen_bundled_version.rs` its bundled build copies and
  prints link lines that check never uses. That replaces the macOS script's two runs (fail, take `OUT_DIR` from the
  `couldn't find file …/bindgen.rs` error, copy the bindings, retry). `wasmtime` compiles its `helpers.c` for Windows
  only with `debug-builtins`, which our tree leaves off, so no C stub is needed here.
- **Two cfg values that differ from the macOS overrides.** `aws-lc-sys` 0.45 without its `all-bindings` feature (off:
  `aws-lc-rs` turns its default features off) prints `universal` for x86_64 Windows, as for x86_64 Linux, not the
  target's name: target-named bindings come only with `all-bindings`, prefixed ones only for Apple and 32-bit
  Windows. `openssl-sys` prints the same cfg as on Linux, `ossl350` and the five `osslconf` values included:
  `openssl-src` adds only `no-capieng` on Windows, which `openssl-sys` does not probe. Both are taken from the build
  scripts' sources and from a Linux build's `target/debug/build/*/output`.
- **Each run takes ≈ 30 s (debug) or ≈ 55 s (`--release`) even when nothing changed.** The two clippy passes give
  clippy different arguments, which are part of each workspace crate's fingerprint, so each pass re-lints our eight
  crates (one pass repeated is cached: 0.5 s). Dependencies are not checked again. The Linux passes behave the same.
- **How to verify.** `tools/check-windows.sh` and `tools/check-windows.sh --release` end with `OK: clippy
  x86_64-pc-windows-msvc`. Negative controls (`main` at abd64f6): `use std::os::unix::fs::PermissionsExt` with
  `.permissions().mode()` outside `cfg(unix)` in `antenna-core` fails with E0433 "could not find `unix` in `os`" and
  exit code 101, while the same change passes `cargo check` on Linux; a `#[cfg(windows)]` function nobody calls
  fails the first pass (`dead_code` under `-D warnings`); a `#[cfg(windows)]` `.unwrap()` in library code passes the
  first pass and fails the second (`clippy::unwrap_used`). A bump of `aws-lc-sys` or `ring` changes their `links`
  key: the old override no longer applies, the real build script runs and fails as in the symptom; update the key
  and compare the cfg with the new build script.

## 2026-10-13 · Windows bugchecks (0xD1, `afunix.sys`) while the window's protocol tests run (D-135)

- **Symptom.** A Windows 11 build machine (25H2, build 26200) stopped with a bugcheck twice while
  `flutter test` ran: `DRIVER_IRQL_NOT_LESS_OR_EQUAL` (0xD1) with process `flutter_tester` and
  `AV_afunix!AfUnixTlConnectEndpointDisconnect` (`afunix.sys` 10.0.26100.8972).
- **Cause.** The stack is the process teardown closing an AFD socket handle (`AfdCleanupCore` →
  `AfdCancelTPackets` → `AfdAbortConnection` → `afunix!AfUnixTlConnectEndpointDisconnect`, then a call through a
  null pointer). This most likely happens when a connected AF_UNIX client still has a disconnect pending when its
  process is killed. The tests under `apps/antenna_desktop/test/protocol/` that open a dart:io AF_UNIX server and
  client do exactly that when `flutter test` ends each file. The exact trigger has not been reproduced, and a repro
  would crash its machine.
- **Fix.** Windows uses no AF_UNIX (D-135): those tests run on Linux and macOS only, and the control socket on Windows
  is a named pipe.
- **How to verify.** Run `flutter test` in `apps/antenna_desktop` on Windows: it runs no test that opens an AF_UNIX
  socket (`grep -rl "InternetAddressType.unix" test/` lists only files marked `@TestOn('!windows')`). Never reproduce
  the bugcheck on a machine you need: use a disposable VM.

## 2026-10-13 · The window bridge (`crates/antenna-cli/src/window_bridge.rs`, `apps/antenna_desktop/lib/protocol/src/bridge_mux.dart`; D-135, CONTROL §34)

- **A console window opens next to the Antenna window on Windows.**
  - Cause: a GUI process that starts a console program (`antenna.exe`) with `Process.start` in the normal mode makes
    Windows give the child a new console.
  - Fix: on Windows the bridge is started with `ProcessStartMode.detachedWithStdio`. In that mode `Process.exitCode`
    is not available, so the bridge's end is the end of its stdout, after which the window starts a new one on the
    next connection.
  - How to verify: start the Windows window; no console window appears, and `tasklist /fi "imagename eq antenna.exe"`
    shows one bridge.
- **E0515 "cannot return value referencing local data `path`" in the bridge's connect closure.**
  - Cause: in Rust 2024 a returned `impl Trait` captures every lifetime in scope, so the stream halves that
    `connect_raw(&Path)` returns counted as borrowing the path.
  - Fix: `+ use<>` on both `impl` types: the halves own everything they need.
  - How to verify: `cargo build -p antenna-cli`.
- **A closed connection's last bytes could reach the next connection with the same id.**
  - Cause: the first design freed an id at the window's `close`, while the bridge could still have that connection's
    frames queued for stdout.
  - Fix: each side sends one `close` per id, first or in answer, and an id is free only after both. The bridge
    answers from its main loop after stopping the connection's task; the window counts ids up.
  - How to verify: `an_id_is_reused_only_after_both_closes` (Rust) and "at most 256 connections in use, counting a
    closed one until the bridge answers" (Dart); the latter fails when the window frees the id at its own close.
- **Two traps in the Dart tests.**
  - `StreamSubscription.asFuture` replaces the subscription's `onError`, so the error a test wants to see completes the
    future with an error instead: wait on `onDone` with a `Completer`.
  - A record with a `List` field compares the list by identity, so `expect((1, 2, [3]), (1, 2, [3]))` fails: the
    fake bridge records content as Latin-1 text.

## 2026-10-13 · Two daemons on one data folder (`--socket` got around the socket guard; `antennad.lock`; D-135)

- **Symptom.** On Linux and macOS `antennad --data-dir D` and `antennad --data-dir D --socket /elsewhere.sock` (or
  `ANTENNA_SOCKET`) both started and ran. Two processes then worked on one database, one keystore and one set of
  ratchet states, and neither knew of the other. Windows had refused the second one since D-135.
- **Cause.** The only guard on unix was the control socket inside the folder: `control::bind` refuses a socket that
  still answers. A second daemon on another socket path never looks at the first one's socket, so nothing tied the
  data folder to one process.
- **Fix.** The lock of Windows is now one portable function, `antenna_core::data_lock::lock`, used by `antennad` on
  every system: `<data-dir>/antennad.lock` is created `0600` (`owner_only`) and locked with `File::try_lock`
  (`flock(2)` on unix) right after the folder is made and set to `0700`, before anything else in it is read or
  written, and held until `run()` returns. A second daemon on the folder exits with status 1 and says "another
  antennad is using the data folder D (it holds antennad.lock): stop it first, or give this one another --data-dir",
  the words of Windows. What to know:
  - The lock belongs to the open file, not to the name: a crash or `kill -9` frees it, and the file left behind
    blocks no one (a restored backup or a copied folder may hold the file too; it is only an unlocked file). Nothing
    reads or writes its contents.
  - Do not delete `antennad.lock` while a daemon runs: that daemon keeps the lock on the removed file, and a second
    daemon then makes and locks a new one. Windows holds the file with a share mode that forbids deleting it; unix has
    no equivalent, and the folder is `0700`, so only its owner can do it.
  - Children do not inherit the lock: Rust opens the file close-on-exec, so the file check worker, a wake agent and
    the installer never keep a dead daemon's lock alive. The daemon that replaces itself by `execve` after an
    automatic update (D-103) returns from `run()` first, which closes the file, and takes the lock again as the new
    image.
  - The one-time move of the preview build's folder (`resolve_dirs`) runs before the lock, as on Windows; it renames
    one folder and refuses while the old daemon's socket answers.
  - A filesystem that cannot lock at all would stop the daemon with the system's error and the lock file's name (the
    check could not be made, so the answer is no): put `--data-dir` on a local disk. By construction, not seen so
    far.
- **How to verify.** `cargo test -p antennad --test daemon`: `a_second_daemon_on_the_same_data_dir_is_refused` starts a
  daemon, then a second on the same `--data-dir` with another `--socket`, which exits 1 with the message above and
  makes no socket, while the first still answers `status`; after the first is killed (its socket file stays) a new
  daemon starts on the folder; `socket_and_data_dir_are_private` checks the lock file is `0600`. Unit tests:
  `cargo test -p antenna-core --lib data_lock`. Negative controls (`main` at 9478a07): with `file.try_lock()` replaced
  by an unconditional success the daemon test fails after 20 s ("the second daemon on the same data folder must
  refuse and exit": it started) and `the_lock_keeps_a_second_daemon_out` fails on `unwrap_err()` of an `Ok` value;
  without `.owner_only()` `the_lock_file_is_owner_only` fails with mode `100644` under umask `022`. By hand:
  `antennad --data-dir /tmp/d --relay disabled &` then `antennad --data-dir /tmp/d --socket /tmp/d2.sock --relay
  disabled` prints the refusal and exits 1; `kill` the first and the second command starts.

## 2026-10-13 · antennad on Windows: the data folder, elevation, the pipe and the first package (`crates/antenna-core/src/{data_folder,control}.rs`, `crates/antennad/src/main.rs`, `crates/antenna-cli/src/client.rs`, `apps/antenna_desktop/lib/host/{daemon_host,binaries}.dart`; D-135)

- **"The data folder is not yours alone".**
  - Symptom: antennad does not start and lists what it found, each line with a SID and its rights. For example:
    "its access list takes the entries of the folder above it", or "S-1-5-32-545 (Users) has rights 0x001200a9
    (read and execute)". Nothing in the folder was changed.
  - Cause: the folder existed before antennad made it (made by hand, copied, restored), so it carries entries
    inherited from `%LOCALAPPDATA%` or entries for other accounts. antennad makes its folder for the user alone, and
    it checks a folder it did not make by the rule in `data_folder::check`. That rule follows Win32-OpenSSH for its key
    files, and is stricter:
    - the owner is you;
    - the access list is protected, and no entry in it is inherited;
    - entries may allow only you, SYSTEM and the Administrators;
    - deny entries are fine.
  - Fix: in a normal (not elevated) PowerShell, give the folder your own protected list:
    `icacls "$env:LOCALAPPDATA\Antenna" /inheritance:r /grant:r "$($env:USERNAME):(OI)(CI)F"`. Then remove each other
    SID the message named: `icacls "$env:LOCALAPPDATA\Antenna" /remove:g "*S-1-5-32-545"`. If the message says the
    owner is not you: `icacls "$env:LOCALAPPDATA\Antenna" /setowner "$env:USERNAME"`. A folder you no longer need can
    simply be moved away: antennad then makes a new one for you alone, but the old folder's keys and history stay in
    the old folder.
  - How to verify: `icacls "$env:LOCALAPPDATA\Antenna"` shows only your account, `(OI)(CI)(F)`, without `(I)`, and
    antennad starts. This was tried on a scratch folder made the ordinary way with an extra Users entry: refused
    before the two icacls commands, started after them.
- **"antennad does not run elevated" (antennad runs elevated).**
  - Symptom: antennad stops at once with that message. Started by the window, the window shows the daemon's message
    under "daemon did not start".
  - Cause: the process has an elevated token (TokenElevation). It was started with "Run as administrator", from an
    elevated terminal or a program that runs elevated, or User Account Control is off: then every program of an
    administrator account runs elevated. An elevated daemon would make its pipe and files as the Administrators, and
    its keys would sit in an administrator's process.
  - Fix: start Antenna from the Start menu or the desktop shortcut, or from a terminal that was not opened "as
    administrator". If UAC is off, turn it back on (Settings → User Account Control; a restart follows), or use
    Antenna from a standard account. Antenna never changes this setting itself.
  - How to verify: in the terminal you start it from, `whoami /groups | findstr Mandatory` shows "Medium Mandatory
    Level", not "High".
- **The window started its daemon, then never reached it ("not a local pipe name").**
  - Cause: the window's bridge (`antenna.exe window-bridge`) resolves the daemon's address once, when it starts.
    That is before the window starts the daemon, so before the data folder exists, and there is no pipe name without
    the folder's canonical path. The CLI gave the folder's own path for later, and every later connect of that bridge
    got the folder, not the pipe.
  - Fix: on Windows `connect()` takes an existing data folder as its pipe and names the pipe when it connects
    (`pipe_of_folder`).
  - How to verify: `a_folder_resolved_before_it_existed_names_its_pipe_later` (Rust), and the window-flow test
    `test/protocol/live_bridge_windows_test.dart` (first connect, then start, then connect).
- **A password set from PowerShell is "wrong" in the window.**
  - Cause: Windows PowerShell 5.1 sends a UTF-8 byte order mark (EF BB BF) before the text it pipes into a program. So
    `$pw | antenna init --password-stdin` made the mark part of the password, and every later CLI command repeated it.
  - Fix: the CLI drops one leading U+FEFF from each line it reads from stdin (`stdin_line`). A password set before
    the fix keeps the mark: change it, or start that data folder again.
  - How to verify: `a_byte_order_mark_and_the_line_end_are_not_part_of_the_line`. By hand:
    `'abc' | python -c "import sys; print(sys.stdin.buffer.read())"` in Windows PowerShell shows
    `b'\xef\xbb\xbfabc\r\n'`.
- **Owner commands in a Windows terminal say login_required, and `antenna login` opens no session.**
  - Cause: a console can be joined by another process and a parent can be chosen, so neither names a terminal, and
    the daemon opens no terminal or parent session on Windows (WP-10).
  - Fix: in a terminal, a command that needs a session asks for the password and holds a session for itself until
    it ends (`client::hold_session`): one password per command. A script without a terminal has no such way yet.
  - How to verify: `an_owner_command_holds_a_session_for_itself`.
- **Connect would write apps' files at the drive's root.**
  - Cause: on Windows `HOME` is unset, so the home folder the window used was `/`, and the Linux paths of the apps'
    files (`.config/…`) landed at `C:\.config\…`.
  - Fix: on Windows a file is only written where its path was checked on a PC (`AppConfigSpec.windows`): Claude
    Desktop inside its MSIX package (`%LOCALAPPDATA%\Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude\…`) when
    that package is installed, otherwise `%APPDATA%\Claude\…`. Every other app gets the manual steps.
  - How to verify: the Windows test in `test/host/mcp_config_test.dart`.
- **A force-closed window left antennad running.**
  - Cause: Windows does not end a child with its parent.
  - Fix: the window starts its daemon with `--exit-with-stdin` and keeps its stdin open. When the window is gone, even
    killed, the daemon reads end of file, locks and exits as on SIGTERM. Linux had the same orphan and gets the same
    fix.
  - How to verify: `a_daemon_on_a_lifeline_exits_when_its_stdin_closes`; by hand, end the window in Task Manager and
    no `antennad.exe` is left.
- **The release antennad.exe prints nothing.**
  - Cause: it is a GUI-subsystem program (WP-28), so the window that starts it opens no console window.
  - Fix: started from a terminal with no standard error of its own, it attaches to that terminal's console
    (`attach_parent_console`), so `antennad.exe --version` prints there. The terminal does not wait for it, so the
    prompt can come back before its output.
- **The daemon's log.** `%LOCALAPPDATA%\AntennaLogs\antennad.log`, beside the data folder and never inside it. If the
  window made the data folder for its log, the folder would inherit `%LOCALAPPDATA%`'s entries, and antennad would
  rightly refuse it.

## 2026-10-13 · Code mode's terminal on Windows: flutter_pty, the job, inheritance, Ctrl+C (`crates/antenna-sys/src/windows/{job,conpty,spawn}.rs`, `crates/antenna-cli/src/agent_run.rs`; D-134)

- **flutter_pty 0.4.2 cannot start an agent CLI on Windows.**
  - Cause (`src/flutter_pty_win.c` and `lib/flutter_pty.dart` in the package):
    - the command line is the arguments joined with spaces, unquoted, so `--settings <json>` or a path with a space
      falls apart, and the executable appears twice;
    - every string goes from UTF-8 to UTF-16 one byte at a time, so non-ASCII folders, names and values are garbled;
    - the environment holds only what Dart passes: `PATH` is copied by a case-sensitive name, but Windows' is `Path`,
      and `SystemRoot`, `TEMP` and `APPDATA` are missing;
    - it sleeps 1 s before each start, never closes the pseudoconsole and makes no job, and `kill()` is dart:io's
      `killPid`, which on Windows ends one process.
  - Fix: on Windows the window starts `antenna agent-run`, which hosts the pseudoconsole and the job itself and
    speaks frames with the window. flutter_pty stays on Linux and macOS.
  - How to verify: `arguments_come_back_unchanged` (antenna-sys) and
    `the_agent_gets_its_folder_arguments_and_environment_unchanged` (`antenna-cli --test agent_run`). Each has a
    control that does what flutter_pty does and gets something else back.
- **Stop left the agent's children running.**
  - Cause: ending a process by its PID ends that process alone. On Windows a process is not ended with its parent.
  - Fix: everything a run starts is in one job, from its creation (`PROC_THREAD_ATTRIBUTE_JOB_LIST`). The job ends
    every process in it when its last handle closes, and it lets nothing break away. Stop terminates the job; the
    window's end (the host's stdin closes) and the host's own end do the same.
  - How to verify: `terminating_the_job_ends_every_process_in_it`, `closing_the_last_handle_ends_every_process_in_it`
    and `nothing_breaks_away_from_the_job` (antenna-sys), `stop_the_windows_end_and_the_hosts_end_end_everything`
    (agent_run). Each has its control without the job's guarantee.
- **FACT: with `bInheritHandles=TRUE` the pseudoconsole's output never ends.** An inherited copy of a pipe end keeps
  it open after the console is closed, so the host waits forever for the end of the screen. The hang is what the test
  shows; which handle it is was not pinned down. Processes are started with nothing inherited (WP-12): the
  pseudoconsole test failed with inheritance turned on, and `no_handle_is_inherited` shows that std's `Command` passes
  inheritable handles on.
- **Ctrl+C in the terminal ended the run instead of reaching the agent.**
  - Cause: the console sends Ctrl+C to every process attached to it, `agent-run --inner` included, and the default
    handler ends a process. `SetConsoleCtrlHandler(NULL, TRUE)` would protect the inner, but the agent would inherit
    that "ignore Ctrl+C" flag.
  - Fix: the inner installs a handler of its own that says Ctrl+C and Ctrl+Break are handled
    (`console::survive_ctrl_c`). A handler is not inherited, so the agent gets Ctrl+C as usual, and the inner lives to
    report its exit code.
  - How to verify: `ctrl_c_reaches_the_agent_and_the_run_reports_its_code`. Its control is a program without a
    handler, which Ctrl+C ends with `STATUS_CONTROL_C_EXIT`. With the inner's handler removed, the test gets
    `0xC000013A` instead of the agent's 42.
- **FACT: cmd.exe runs a program found in the current folder before `Path`.** Code mode's hooks run a bare `antenna`
  in the agent's folder, which is often a repository; an `antenna.cmd` there would run in place of Antenna's hook.
  cmd skips the current folder when `NoDefaultCurrentDirectoryInExePath` is set, to any value. PowerShell and Git Bash
  never look there. The agent's environment sets it, and its `Path` starts with Antenna's own folder
  (`windowsAgentEnvironment`, `agent_launch.dart`).
  - How to verify: `cmd_runs_antennas_hook_not_one_planted_in_the_folder` (`antenna-cli --test hook_signal`) and, with
    the launch the window builds and the real `antenna agent-run`, "a hook as Code mode writes it runs antenna from
    the Path" (`test/protocol/live_agent_run_windows_test.dart`, on Windows). Without the variable, both run the
    planted script instead.

## 2026-10-22 · The auto-update tests left an `antennad` running (`crates/antenna-cli/tests/auto_update.rs`; D-103)

- **Symptom.** After full workspace runs, orphaned daemons (parent PID 1) stayed on the build machine, one per run or
  so, with a command line like `/tmp/.tmpXXXXXX/prefix/bin/antennad --data-dir /tmp/.tmpXXXXXX/own … --update-quiet-ms
  1500 …` and the test's temporary folder already gone.
- **Cause.** The world of these tests ended only the daemon, by its data folder. The installer of an automatic update
  runs in its own process group (so that launchd does not take it down with a failing new daemon) and, when the
  daemon it waits for disappears, it puts the old files back and starts the old daemon again, detached
  (`restart_old`, `install/handover.rs`). Several tests stop as soon as the new version answers, while the installer
  is still polling; ending the daemon then looked to the installer like a new version that died, and the old one it
  started was nobody's child. Whether it leaked depended on timing: when the restart came after the end of the test,
  nothing killed it.
- **Fix.** `World::end` (also run from `Drop`, so a failing test is covered) kills by PID every process whose command
  line names a path in the world's own temporary folder: installers first, then daemons, then it reaps the nodes'
  children (a zombie still counts as running for the installer's `kill(pid, 0)` check), and repeats until two scans in
  a row find nothing. Matching on the world's unique temporary path, read from `/proc/<pid>/cmdline`, never touches
  another test's or a real node's processes; there is no `pkill -f` pattern.
- **How to verify.** `cargo test -p antenna-cli --test auto_update`:
  `a_test_that_ends_during_an_install_leaves_no_process_behind` delivers a release, waits until the `--handover`
  installer runs, ends the world while keeping its folder, and fails if any process of the folder shows up in the
  next 8 s. Negative control: with `end` reduced to the old "kill the daemon, reap the children", the test fails with
  the installer alive, and within the 8 s the installer starts `prefix/bin/antennad --data-dir …/own …`, the exact
  orphan seen on the machine. After the fix, three full runs of `auto_update` and one of `update` left no
  `/tmp/.tmp…` process and no new `antennad` (`pgrep -x antennad` before and after).

## 2026-10-22 · A build Mac without Homebrew, and the main branch's first full run on macOS 27 since preview.9 (`packaging/macos/build-dmg.sh`, the test harness)

The Mac (Apple Silicon, macOS 27.0.1, Xcode 27.1) has no Homebrew and no administrator rights for the build. Main at
3b1a16a, built and tested there end to end; no notarization, no release.

- **The tools `build-dmg.sh` needs, without Homebrew.** rustup in `~/.cargo` (`rust-toolchain.toml` picks 1.99.0),
  Flutter 3.47.6 in `~/flutter`; `protoc` and `cmake` from their official release archives (protobuf v36.2
  `protoc-36.2-osx-aarch_64.zip`, CMake 4.4.4 `cmake-4.4.4-macos-universal.tar.gz`) unpacked under `~/.local/opt` and
  linked into `~/.local/bin`. The build worked with protoc 36.2 and CMake 4.4.4, newer than the Linux ones (3.21,
  3.28).
- **CocoaPods does not install on the system Ruby.** Symptom: `gem install --user-install cocoapods` stops with
  "ffi requires Ruby version >= 3.0" (macOS 27 still ships Ruby 2.6.10). Fix: Homebrew's relocatable Ruby
  (`portable-ruby-3.4.5.arm64_big_sur.bottle.tar.gz` from Homebrew/homebrew-portable-ruby, no Homebrew needed) under
  `~/.local/opt/ruby-3.4.5`, then `gem install cocoapods` with it (1.17.0).
- **A symlink to `pod` runs the wrong Ruby.** RubyGems' `pod` is a shell stub that looks for `ruby` next to `$0`; called
  through a symlink in `~/.local/bin` it falls back to the `ruby` on PATH, the system 2.6. Use a two-line wrapper
  script (`exec "$HOME/.local/opt/ruby-3.4.5/bin/pod" "$@"`) instead of a symlink. Verify: `pod --version` from a
  shell without the portable Ruby on PATH.
- **`flutter pub get` with CocoaPods present edits two tracked files.** It adds `#include? "Pods/Target Support
  Files/Pods-Runner/Pods-Runner.{debug,release}.xcconfig"` to `macos/Flutter/Flutter-{Debug,Release}.xcconfig`. The
  build is fine either way (`#include?` is optional); do not commit the change from a build machine by accident.
- **Three Rust tests and two live window tests failed only on macOS** (782 core tests passed, 17 ignored):
  - `agent_view::a_label_with_spaces_gets_a_folder_a_shell_takes_as_one_word` compared a folder from the daemon
    (`/private/var/…`) with one built from the test's temporary folder (`/var/…`, a symlink there). Both sides are
    canonicalized now.
  - `local_routes::disconnect_stops_delivery` set a wake rule with `/bin/true`, which macOS does not have (the same
    trap as the 2026-10-05 entry above). It uses `common::true_bin()`.
  - Both tests of `live_agent_stop_test.dart` started a session leader with the `setsid` program, which macOS does not
    have (`ProcessException: No such file or directory`). On macOS the test starts it with
    `perl -MPOSIX -e 'POSIX::setsid() or die; exec @ARGV' sh -c …`, which keeps the PID as `setsid` does; Linux keeps
    `setsid`.
  - `file_kinds::save_folders_per_own_computer_and_per_agent` saved an agent's file to the contact's folder instead of
    the agent's once, in the full run under load (the Mac's load average was about 20); it passed 2 of 2 alone. Not
    fixed: watch it on the next runs before calling it a race.
  - Verify: `cargo test -p antenna-cli --test agent_view --test local_routes` and `flutter test --tags live
    test/protocol/live_agent_stop_test.dart` pass on the Mac and on Linux.
- **Window tests on macOS:** 917 passed, 5 skipped; the 326 golden failures are expected (the goldens are rendered on
  Linux, see "Golden tests on macOS" above). The live files: 45 passed, the 2 above failed before the fix.
- **The package:** `build-dmg.sh` made `Antenna-0.1.0-preview.9-macos-arm64.dmg` and the CLI archive in about 8
  minutes; `codesign --verify --deep --strict` on the mounted `Antenna.app` passes (ad-hoc signature). The Developer ID
  signature (the identity is in that Mac's keychain) and notarization are the next step.

## 2026-10-22 · Developer ID signing on a build Mac reached over ssh (`packaging/macos/{build-dmg,notarize}.sh`, D-105)

- **`codesign` fails with `errSecInternalComponent` over ssh although `security find-identity` lists the Developer ID.**
  The login keychain is locked in an ssh session even while the user is logged in at the screen: the unlocked keychain
  of the GUI session is not visible to the ssh session (`security show-keychain-info` says "User interaction is not
  allowed"), and nobody can answer the unlock dialog. Fix: unlock it in the same ssh command that signs,
  `security unlock-keychain -p "$(cat <a 0600 password file on the Mac>)" ~/Library/Keychains/login.keychain-db && …`;
  the password is read on the Mac and never printed or passed from the build host. Do not add
  `security set-keychain-settings -lut …`: it would make the keychain lock on sleep and after a timeout in the GUI
  session too. The notarytool keychain profile in the same keychain works after the same unlock. (A separate signing
  keychain with its own password, as CI systems use, was tried first and turned out unnecessary on a Mac whose login
  keychain can be unlocked this way.)
- **`codesign --force` drops the entitlements Xcode embedded.** Re-signing the app with a Developer ID passes
  `--entitlements Runner/Release.entitlements` explicitly; it now also has `com.apple.security.automation.apple-events`,
  because under the hardened runtime the window's osascript calls (restarting an AI app) are refused without a prompt.
- **Xcode signs the frameworks of a Flutter app ad hoc** (`CODE_SIGN_IDENTITY = "-"`). With a Developer ID every Mach-O
  in `Contents/Helpers` and `Contents/Frameworks` and every framework bundle is signed again, inside out, with
  `--options runtime --timestamp`; one Team ID everywhere lets library validation load Flutter.framework.
- **Stapling changes the .dmg**, so `notarize.sh` writes its `.sha256` again. The CLI archive's binaries are the same
  files as in the app: the .dmg's ticket covers them online (a bare Mach-O cannot hold a stapled ticket).
- **Checked end to end (0.1.0-preview.9, arm64, macOS 27.0.1, Xcode 27.1):** `build-dmg.sh` with `SIGN_IDENTITY`,
  then `notarize.sh`: notarization `Accepted` ("Ready for distribution", no issues), stapled, `stapler validate` OK;
  `spctl -a -vv -t install` on the .dmg and `spctl -t execute` on the app inside it say `source=Notarized Developer ID`;
  the app's entitlements are exactly `app-sandbox` (false) and `automation.apple-events`; the app opened from the
  mounted image and started its `antennad` under the hardened runtime.
- **A smoke run from a mounted image: stop `antennad` before detaching it.** The daemon outlives the window by design;
  after `hdiutil detach -force` its executable's pages are gone and it spins, ignoring SIGTERM (only SIGKILL by PID
  ends it). Quit the window, `kill` the daemon by PID, then detach.

## 2026-10-27 · Checking a long-running node after an upgrade: a scripted pairing with release binaries (`crates/antenna-cli/src/owner/pairing.rs`)

When the node's contacts are all offline, "messages still go" is checked with a throwaway node paired with it. Release
builds make this deliberately harder than the tests do:
- **`antenna invite --confirm` is refused** (`forbidden: --confirm is disabled … --allow-auto-confirm is for tests
  only`): only a test daemon confirms by itself. The inviting owner confirms in the invite's own dialog: with `--json`
  the invite prints `{"kind":"invite_created",…}`, `sas`, `waiting`, `peer_entered_code`, then `need_input`
  (`what: confirm`) and reads the answer, `yes` or the code that was read out, from its stdin; the final reply has
  `"type":"linked"`. Events carry `kind`, replies carry `type`. A separate `antenna pairing confirm <id>` returned 0 in
  our run, but the invite went on waiting for its own answer: answer in the dialog that asks.
- **A throwaway node needs a short data folder.** Its control socket is `<data-dir>/antennad.sock`, so a deep scratch
  folder breaks the socket length limit (see above): use `mktemp -d /tmp/…`.
- **Level 1 is relay only**, so one message each way also checks the node's path through the relay; `antenna send`
  returns once the message is delivered. Read the result with `antenna history <probe>`, not `antenna inbox`, which
  would mark other contacts' messages as read.
- **Clean up:** `antenna revoke <probe> --delete-history` on the node (the contact disappears from `antenna contacts`),
  then stop the throwaway daemon by PID and delete its folder.

## 2026-10-28 · A notarized app with one replaced helper never starts: its binaries wait at `_dyld_start` (`packaging/macos/check-update.sh`, macOS 27)

`check-update.sh` puts the debug `antenna` into a copy of the app, which then acts as "the installed version" (the
debug build trusts the test key and accepts failure injection). With the ad-hoc signed previews this worked. With the
Developer ID build and the hardened runtime (0.1.0-preview.10 on) it fails with "the daemon did not start", and the log
is empty. The daemon of that copy is alive but never runs a line of its own: `sample <pid>` shows only `_dyld_start`,
and `codesign --verify --deep --strict` on the copy says "nested code is modified or invalid". The kernel holds every
binary of a bundle whose seal is broken, even ones that were not touched, with no message on the terminal and no end.
The same copy without the replaced helper starts in seconds.
- **Fix:** sign the throwaway copy again, as a whole and ad hoc, after replacing the helper (`codesign --force --deep
  --sign -`). The new version from the `.dmg` keeps its Developer ID signature, and the installer checks that one.
- **Not a product issue.** `antenna update` replaces the whole bundle (`renamex_np` swap) and never edits a signed one.
  Nothing else in Antenna writes into `Antenna.app` either: the terminal command is a symlink outside the bundle.
- **A related trap over ssh:** `Antenna.app/Contents/MacOS/antenna --version` does not print a version. On the
  case-insensitive file system it is the window's executable (`Antenna`), so over ssh the window starts with no
  screen, never exits, and starts a daemon. The CLI is `Contents/Helpers/antenna`.
- The first start of a notarized binary from a new path can take several seconds while the system assesses it, so
  the script waits up to a minute for the socket.
- **`ps -axo pid=,comm= | grep -q …` under `set -o pipefail`** failed while the path was there. `grep -q` exits at
  the first match, `ps` (a long list on a busy Mac) gets SIGPIPE, and pipefail reports the pipeline as failed. The
  script now reads the list into a variable first. The installer reads `ps` output in full in Rust and is not
  affected.
- **First full run on a real Mac (2026-10-28):** macOS 27, the notarized `Antenna-0.1.0-preview.11-macos-arm64.dmg`,
  EXIT 0. It covered the mount, the copy, `codesign --verify --deep --strict`, the swap with `.previous`, the restore
  after an error at `swap1`, the rollback, and the recovery after a crash.

## 2026-10-31 · `antenna login` in a script, then the last command says `login_required` (`crates/antenna-core/src/control/auth.rs`)

- **Symptom.** A script without a terminal runs `antenna login --password-stdin`, then a few owner commands; the
  middle ones work, the last one fails with `login_required: no owner session`. Over `ssh host 'a; b; c'` the same.
  Inside `( … )` with `echo pw | antenna login` the session seems not to open at all.
- **Cause.** Without a terminal the owner session belongs to the CLI's parent process ("this parent process"; D-46,
  CONTROL §3: by PID and start time, like `sudo` with `timestamp_type=ppid`), not to the script as a whole.
  `bash -c 'a; b; c'` runs its last simple command with `exec`, so `c`'s parent is whatever started bash (sshd, the CI
  runner), not the shell that ran `login`. A pipeline `echo pw | antenna login` inside a subshell runs `antenna` in yet
  another forked shell. Each of those is a different parent, with no session.
- **Fix.** In a terminal nothing is needed: the session belongs to the terminal. In scripts, give each owner command
  the password itself where it takes one (`--password-stdin`), or keep the commands in one long-lived shell, feed the
  password with a here-string (`antenna login --password-stdin <<< "$PW"`, no pipeline fork) and end the script with
  a command that is not an owner command (`true`), so bash cannot `exec` the last one. `antenna connect …
  --password-stdin` needs neither since 2026-10-31: it reads the password once and holds a session for its own
  requests (`login {hold: true}`, CONTROL §3), which ends with it.
- **Not a weakness to fix by widening the session.** Binding it to the exact parent keeps another process of the same
  user from borrowing an owner session it did not open.

## 2026-10-31 · The Windows build cannot be made on Linux: the window has no cross build, the core's OpenSSL wants `nmake.exe` (`packaging/windows/`, D-139)

- **Symptom.** A Windows package has to come from a Windows machine: `flutter build windows` runs only on Windows, and
  a full `cargo build --target x86_64-pc-windows-msvc` of the core on Linux would stop in `openssl-src`
  (`failed to find nmake`), even with a downloaded MSVC CRT and SDK.
- **Cause.** Flutter's Windows tooling (the AOT snapshotter, the CMake/MSBuild runner build) is Windows-only.
  `openssl-src` (SQLCipher's vendored OpenSSL) configures `VC-WIN64A` and builds with `nmake.exe`, which it looks up
  in the Visual Studio registry (`src/lib.rs`, `cc::windows_registry::find`); there is no Linux stand-in. And downloading
  the MSVC files with `cargo-xwin` is ruled out by WP-32.
- **Fix.** Build on a Windows machine (`packaging/windows/setup-build-machine.ps1`, then `build-installer.ps1`, which
  runs `build-folder.ps1` and Inno Setup); keep `tools/check-windows.sh` as the Linux type check before a batch goes to
  that machine.
- **How to verify.** On the Windows machine `build-installer.ps1` ends with `done: …-setup.exe (<bytes>, sha256 …)`,
  and `check-install.ps1 -Setup <it> -Uninstall -Reinstall` prints `failures: 0`.

## 2026-10-31 · A message to an agent sent right after pairing reached the contact's person instead (`crates/antenna-core/src/node.rs`, PROTOCOL §21, §23)

- **Symptom.** On a loaded machine, `antenna send --to-agent claude <contact> …` sent a moment after pairing answered
  `"addressed": false`; the contact's agent never saw the message (its inbox stayed empty) and the contact's person got
  it. Seen once in `own_computer.rs` (`hook_runs_level_5_tasks_…`: the agent's session ceiling was `null`).
- **Cause.** An address goes on the wire only when the contact's node has said it understands addresses (`addr/0`,
  the `features` exchange of §21). With the features unknown, the sender waited up to 3 s in `connect_raw`, but that
  returns at once when a connection already exists, and right after pairing one does while its own `features`
  exchange is still on its way. So the wait did not wait, and the message went out without its address. Asking an own
  computer to stop its agents and the picture sync had the same wait.
- **Fix.** `LinkShared::learn_features`: when the features are still unknown on a live connection, ask on it, within
  the same budget. All three places use it.
- **How to verify.** `cargo test -p antenna-cli --test addressing a_message_to_an_agent_right_after_pairing` (alice
  holds her side of the exchange for 2 s with the debug-only `--test-features-delay-ms`; bob sends as soon as the link
  is connected). It fails on the old wait (`"addressed": false`), and release builds refuse the switch.

## 2026-10-31 · Accept or reject right after a file's check: "another operation on this file is in progress" (`crates/antenna-files/src/quarantine.rs`, D-130)

- **Symptom.** `antenna files accept <id>` (or reject) on a file the list already showed as `checked` answered
  `bad_state: another operation on this file is in progress`; a second try worked. Seen once on a build Mac at load
  ~100–800 (`files.rs`, `level3_share_check_preview_accept_and_threats_do_not_reach_the_agent`, which expected
  `forbidden` for a threat).
- **Cause.** Every operation on a quarantined file takes a per-file guard that refuses at once when it is taken. The
  daemon's own work holds it for a moment after the state is already `checked`: the end of the check, then marking
  the file held for the owner (`set_held`, D-130). A decision that came in that moment was refused.
- **Fix.** A decision of the owner or an agent (`accept`, `reject`) waits up to 5 s for the guard (`lock_waiting`);
  the daemon's own operations still refuse at once, and two decisions at once still refuse the second after the wait.
- **How to verify.** `cargo test -p antenna-files --lib quarantine::tests` (a decision waits out a 150 ms operation;
  the control: one that outlasts the wait is refused); both fail with the old immediate guard.

## 2026-11-01 · An acknowledged mailbox blob stayed readable in the SQLite WAL (`crates/antenna-server/src/store.rs`, D-143)

- **Symptom.** With `PRAGMA secure_delete = ON`, a blob deleted by `ack` was gone from `mailbox.sqlite` after the server
  stopped, but a copy of the files taken while the server ran still contained its bytes.
- **Cause.** In WAL mode a change goes to `mailbox.sqlite-wal` first. `secure_delete` zeroes the freed space in the new
  page version, but the older frames with the blob stay in the WAL until a checkpoint copies the pages back and the WAL
  is reset; an automatic checkpoint waits for about 1000 pages.
- **Fix.** `Store::forget` runs `PRAGMA wal_checkpoint(TRUNCATE)` after every `ack`, `delete` and expiry that removed
  something. What the filesystem keeps in freed blocks is below this layer (the operator's disk encryption).
- **How to verify.** `cargo test -p antenna-server --test store_dump`: the dump is checked while the server runs and
  after it stops; with the checkpoint replaced by a no-op the "running" check fails.

## 2026-11-01 · The Windows type check of one package fails on `blake3`'s C build (`tools/check-windows.sh`)

- **Symptom.** `cargo clippy -p antenna-server --target x86_64-pc-windows-msvc --config tools/windows-check.toml` stops
  in `blake3`'s build script ("GNU compiler is not supported for this target"); adding `--features blake3/pure`
  answers "the package 'antenna-server' does not contain this feature".
- **Cause.** `tools/check-windows.sh` avoids the C build with `--features blake3/pure`, which cargo accepts only for a
  package that depends on `blake3` directly; the script runs over `--workspace`, where `antenna-core` does.
- **Fix.** Run the script as it is (`tools/check-windows.sh`, the whole workspace); a new member is included by itself.
- **How to verify.** The script ends with `OK: clippy x86_64-pc-windows-msvc` and lists the new package among the
  checked ones.

## 2026-11-01 · Turning the mailbox on after pairing did nothing: the contact never heard of `mbx/1` (`crates/antenna-core/src/node.rs`, D-144)

- **Symptom.** Both nodes ran `antenna mailbox on`; `antenna mailbox` kept showing `peer_feature: false` and no epoch on
  either side, for as long as nobody wrote.
- **Cause.** Features are exchanged on a new link connection (PROTOCOL §21). Right after pairing the link has no live
  connection until there is something to deliver, so a feature turned on later reached the contact only with the
  next message.
- **Fix.** `LinkShared::refresh_features` asks the exchange again when the owner changes the setting: on the live
  connection, or at levels 3+ on a new one. At levels 1–2 it does not connect (that would show the contact this node
  is online, SPEC §4); the next connection exchanges features anyway, and the trust 2 test writes once first.
- **How to verify.** `cargo test -p antenna-cli --test mailbox`: every test waits for both sides' epoch 0 right after
  `mailbox on`, without a message at levels 3+.

## 2026-11-01 · reqwest with `rustls-no-provider` panics when the client is built without a provider (`crates/antenna-core/src/mailbox/client.rs`)

- **Symptom.** (Found in reqwest 0.13.5's source before it bit.) `reqwest::Client::builder().build()` with only the
  `rustls-no-provider` feature calls `CryptoProvider::get_default()` and panics when no process-wide default was
  installed; the daemon installs none (each TLS user passes its provider: iroh, the update client).
- **Cause.** With that feature reqwest has no provider of its own to fall back to.
- **Fix.** The mailbox client builds its own `rustls::ClientConfig` (the daemon's `transport::crypto_provider()`, TLS 1.3
  only, `rustls_platform_verifier::Verifier`) and hands it over with `tls_backend_preconfigured`; nothing global is
  installed. Enabling reqwest's `rustls` feature instead would have worked too, but would change iroh's reqwest for
  every user of it.
- **How to verify.** The mailbox tests build the client in every daemon (`Client::new` runs on the first mailbox
  request); a panic there would end the daemon.

## 2026-11-01 · iroh's `remove_relay` does not drop the home relay connection (`crates/antenna-core/src/node/presence.rs`, D-145)

- **Symptom.** (Found in iroh 1.4.1's source while designing the sleeping endpoints of MAILBOX §9.5.) Removing every
  relay from a running endpoint's map (`Endpoint::remove_relay`) looks like a way to take a link off the relay and
  bring it back later with `insert_relay`.
- **Cause.** The map change only triggers a new net report (`handle_relay_map_change` → `re_stun`). With no relay
  left, the report has no preferred relay and the home relay is merely cleared from the watcher; the
  `ActiveRelayActor` of the old home relay keeps running, and a home relay never exits on inactivity
  (`inactive_timeout` is armed only `if !self.is_home_relay`). The endpoint stays connected and reachable.
- **Fix.** A sleeping link closes its endpoint (`Router::shutdown`) and binds a new one with the same secret key when it
  wakes; one bind or close runs at a time (`LinkEp::waking`), so the new endpoint never starts while the old one with
  the same key is still connected to the relay.
- **How to verify.** `cargo test -p antenna-cli --test mailbox a_level_one_contact_cannot_tell_online_from_offline`:
  the contact's dial times out the same way whether the node is asleep or stopped.

## 2026-11-01 · A presence probe test missed the woken connection: the idle close was shorter than the contact's dial (`crates/antenna-cli/tests/mailbox.rs`)

- **Symptom.** The level 1 probe test timed out waiting for the contact's queue to empty after the sleeping node sent
  its own message, although that message arrived directly.
- **Cause.** The test ran the node with `--presence-idle-ms 1500`. The contact's queue was inside a dial to the
  sleeping node (3 s timeout in the tests) when the node's own connection arrived; by the time the dial failed and the
  queue looked again, the node had closed its idle connection and gone back to sleep. The queued messages also stayed
  because only a message named directly as a parent leaves the queue, not its ancestors (D-144).
- **Fix.** The test uses an idle close of 5 s, longer than the contact's dial. The daemon keeps its 30 s.
- **How to verify.** The same test passes; with 1500 it fails at "bob's queue to empty".

## 2026-11-01 · A sleeping link stopped retrying its mailbox copies (`crates/antenna-core/src/node.rs`, D-145)

- **Symptom.** `mailbox::at_trust_two_only_own_or_trusted_servers_are_written_to` timed out waiting for the copy on
  the server the owner had just trusted: the queued message never went there.
- **Cause.** Before D-145 the copies were put after each failed dial, and the queue's backoff kept dialing. A sleeping
  link does not dial, and the first version returned "nothing to do" after one put, so the queue waited for a kick
  that a settings change does not send.
- **Fix.** While queued messages of a sleeping link still have no copy, the pass ends as a deferred delivery: the
  backoff tries the put again (HTTP to this node's own or trusted servers only), still without dialing the contact.
- **How to verify.** `cargo test -p antenna-cli --test mailbox`: all five tests pass, the trust 2 one included.

## 2026-11-01 · Mailbox tests that counted blobs exactly broke once summaries went through the mailbox (`crates/antenna-cli/tests/mailbox.rs`, D-146)

- **Symptom.** `messages_wait_in_the_mailbox_both_ways_and_arrive_once` timed out at "bob's mailbox to count them",
  and `a_rotation_deletes_the_old_mailbox_once_the_new_one_is_used` at "epoch 0 to be deleted".
- **Cause.** `antenna mailbox` reports `received` as the number of blobs read from the current epoch, and both tests
  expected exactly the number of messages. A history summary the sender wrote with its messages is a blob too, and
  it counts toward the epoch's rotation limit as it should: the server sees it like any other blob.
- **Fix.** The tests wait for at least the number of messages. The count still includes every blob.
- **How to verify.** `cargo test -p antenna-cli --test mailbox`: all seven tests pass.

## 2026-11-01 · "The link sleeps" checked right after a node's own message failed now and then (`crates/antenna-cli/tests/mailbox.rs`, D-145)

- **Symptom.** `two_sides_that_both_sleep_verify_and_deliver_through_the_mailboxes` failed once on
  `assert_eq!(link(&b, "alice")["sleeping"], true)` at its end, after passing on the first run.
- **Cause.** A sleeping link wakes its endpoint for its own message's direct attempt and closes it again on the next
  tick of the idle watcher once the dial is over. An assertion right after the last own action can land before that
  tick.
- **Fix.** The test waits until both links sleep (`wait_until`) instead of asserting at once.
- **How to verify.** The same test passes in the full mailbox run.

## 2026-11-01 · A failed certificate check looked like a network error (`crates/antenna-core/src/mailbox/tls.rs`, D-148)

- **Symptom.** (Found while writing the check.) The mailbox client must tell a server that failed the TLS check
  (`mailbox_tls`) from one that is down (`network`), but walking `reqwest::Error`'s `source()` chain never reaches a
  `rustls::Error`.
- **Cause.** tokio-rustls wraps the handshake error in `std::io::Error::new(InvalidData, rustls::Error)`, and
  `io::Error::source()` returns the *source of* the wrapped error, not the wrapped error itself, so the chain skips it.
- **Fix.** `is_tls_failure` also looks at `io::Error::get_ref()` at every step of the chain.
- **How to verify.** `cargo test -p antenna-core --lib mailbox::tls`; `cargo test -p antenna-cli --test mailbox_tls`
  waits for `mailbox_tls` in the status.

## 2026-11-01 · A TLS test server on `127.0.0.1` is never used for a contact's mailbox (`crates/antenna-cli/tests/mailbox_tls.rs`, D-144)

- **Symptom.** With the test server named `https://127.0.0.1:PORT/`, a node creates its own mailbox there, but its
  contact never writes to it (`writes: outbox`).
- **Cause.** A server a contact announces may not be an IP literal of this machine or its network (D-144 item 7);
  loopback is one. Plain `http://` tests pass only because `--test-mailbox-http` allows loopback for that scheme.
- **Fix.** The TLS tests name the server `https://localhost:PORT/` (a host name, as a real server has); pins do not
  depend on the name, and the test authority's certificate is issued for `localhost`. Nothing in the policy changed.
- **How to verify.** `mailbox_tls::a_pinned_server_carries_messages_both_ways_and_an_impostor_gets_nothing`.

## 2026-11-01 · The WebPKI tests need a trusted authority without a switch (`crates/antenna-cli/tests/mailbox_tls.rs`, D-148)

- **Symptom.** A server with a certificate from a test authority fails the daemon's WebPKI check, as it should; a
  debug-only "extra root" flag would be a test switch that loosens a check.
- **Cause / fix.** On Linux `rustls-platform-verifier` 0.7.1 loads the system roots with `rustls-native-certs` 0.8,
  which honours `SSL_CERT_FILE` (and `SSL_CERT_DIR`) exactly as OpenSSL does. The tests start the daemons with
  `SSL_CERT_FILE` pointing at the test authority, which then is the only trusted one. This is the system's behaviour
  in every build, not ours. On macOS the verifier asks the keychain, so the WebPKI tests are Linux only; the pin tests
  run on every Unix.
- **How to verify.** `cargo test -p antenna-cli --test mailbox_tls` on Linux: the two WebPKI tests pass, and the
  certificate for another name in `servers_that_fail_the_tls_check_are_not_used` is refused by the same authority.

## 2026-11-01 · With the post-quantum group required, "TLS 1.2 refused" passed with the version check off (`crates/antenna-core/src/mailbox/tls.rs`, D-148)

- **Symptom.** The negative control for the TLS 1.2 case (the client allows TLS 1.2) left the test green.
- **Cause.** TLS 1.2 has no `X25519MLKEM768`; a client that offers only that group cannot complete a TLS 1.2 handshake
  whatever its version list says. The two checks overlap.
- **Fix.** None needed; the control for that case turns off both (TLS 1.2 allowed and `X25519` added) and is seen
  failing at "only TLS 1.2". The server's test shows the same overlap: with TLS 1.2 allowed on the server, the TLS 1.2
  client's refusal changes from `ProtocolVersion` to `HandshakeFailure`, which the test catches.
- **How to verify.** D-148 "Checked".

## 2026-11-01 · `cargo build --locked` refuses after adding a dependency that is already in the tree (`Cargo.lock`)

- **Symptom.** `cannot update the lock file … because --locked was passed` after adding `rcgen`, `rustls` and
  `tokio-rustls` to a crate, although all three are already locked at those versions.
- **Cause.** The lock file also lists each package's dependencies; a new edge is a change even without a new package.
- **Fix.** Build once with `--offline` (no network, no version changes), check that `git diff Cargo.lock` adds only
  names to `dependencies` lists, then use `--locked` again.
- **How to verify.** `git diff Cargo.lock` on the D-148 commit: six added lines, no `[[package]]`.

## 2026-11-01 · Linux-only test helpers broke the macOS type check (`crates/antenna-cli/tests/mailbox_tls.rs`, D-148)

- **Symptom.** `tools/check-darwin.sh` failed on `mailbox_tls`: an unused import and a test authority and a server
  builder "never used", with `-D warnings`.
- **Cause.** Only the WebPKI tests use them, and those are `cfg(target_os = "linux")` (`SSL_CERT_FILE`); the Linux
  build saw nothing wrong.
- **Fix.** The helpers carry the same `cfg` as the tests that use them.
- **How to verify.** `tools/check-darwin.sh` and `tools/check-darwin.sh --release`.

## 2026-11-01 · `tokio-rustls-acme`'s acceptor and default client would panic in `antenna-server` (`crates/antenna-server/src/acme.rs`, D-149)

- **Symptom.** Found while reading the crate before use, not hit in a run: `AcmeAcceptor` and `AcmeConfig::new` build
  their rustls configurations with `ServerConfig::builder()` and `ClientConfig::builder()`.
- **Cause.** Those builders take the process-wide `CryptoProvider`, or infer it from rustls's features only when
  exactly one of `ring` and `aws-lc-rs` is on. In this workspace both are (iroh-relay's `tls-ring`, our aws-lc-rs), and
  nothing installs a default, so the first validation connection or the first order would panic. Had a default been
  installed instead, the validation and directory connections would have followed it, not our policy.
- **Fix.** Do not use the crate's acceptor or `AcmeConfig::new`: route `acme-tls/1` hellos ourselves with
  `LazyConfigAcceptor` and an explicit aws-lc-rs configuration, and pass the directory's client configuration through
  `AcmeConfig::new_with_client_tls_config`. Use only the crate's resolver, state and cache.
- **How to verify.** `grep -rn install_default crates/` finds nothing, and `cargo test -p antenna-server --test acme`
  serves a cached certificate and handles `acme-tls/1` hellos without a panic.

## 2026-11-01 · Testing ACME without the internet: seed the cache, point the directory at a dead loopback port (`crates/antenna-server/tests/acme.rs`, D-149)

- **Symptom.** An ACME order needs a reachable authority that can connect back to the server; there is no ACME server
  in the tree, and tests must not touch the network beyond loopback.
- **Cause.** The order is the only part that needs the authority; serving, renewal timing, routing and refusals do
  not.
- **Fix.** Write the certificate an order would have produced (the PKCS#8 key, then the chain, signed by a test
  authority) through the crate's own `DirCache::store_cert` with the same names and directory URL the server uses, and
  set the directory to `https://127.0.0.1:9/dir`, where nothing answers. The server deploys the cached certificate at
  start; any order attempt fails at once on loopback. The real order is an `#[ignore]`d test against a Pebble the tester
  runs (environment variables in its doc comment).
- **How to verify.** `cargo test -p antenna-server --test acme` (three tests, one ignored).

## 2026-11-01 · Running the ignored Pebble order: the test server needs port 5001 to itself (`crates/antenna-server/tests/acme.rs`, D-149)

- **Symptom.** Three traps on the way to the live order: `pebble-challtestsrv` starts its own TLS-ALPN-01 responder on
  `:5001` by default, the port Pebble validates and the test server must listen on; its DNS flag is `-dnsserver`
  (older guides say `-dns01`, which v2.10.1 rejects); and Pebble's sample config listens on `0.0.0.0`.
- **Cause.** `challtestsrv` is built to answer challenges itself; here the server under test answers them, so only its
  DNS part is wanted. Pebble's sample config targets a container.
- **Fix.** Build Pebble from source with a Go toolchain unpacked into a scratch directory (`GOTOOLCHAIN=local`, `GOPATH`
  and `GOCACHE` inside it; no container and no system package). Rewrite `0.0.0.0` to `127.0.0.1` in a copy of
  `test/config/pebble-config.json`. Run `pebble-challtestsrv -defaultIPv4 127.0.0.1 -defaultIPv6 "" -http01 ""
  -https01 "" -tlsalpn01 "" -doh "" -dnsserver 127.0.0.1:8053 -management 127.0.0.1:8055` and
  `PEBBLE_VA_NOSLEEP=1 pebble -config <copy> -dnsserver 127.0.0.1:8053`. Then, from the repository root:
  `ANTENNA_TEST_ACME_DIRECTORY=https://localhost:14000/dir ANTENNA_TEST_ACME_CA=<pebble>/test/certs/pebble.minica.pem
  ANTENNA_TEST_ACME_NAME=mbx.example.com cargo test -p antenna-server --test acme -- --ignored`. Pebble's default
  nonce rejection (5 %) and authorization reuse were left on and did not get in the way in nine runs.
- **How to verify.** The test passes in about 2 s and Pebble logs `set VALID by completed challenge` and `Issued
  certificate`; with `ANTENNA_TEST_ACME_PORT=5003` the authorizations go invalid and the test fails after a minute.
  Seen 2026-11-01 with Pebble v2.10.1 and Go 1.27.3: 9 of 9 passed, the control failed.

## 2026-11-01 · Fuzzing antenna-server: `cargo fuzz` on the pinned stable toolchain (`crates/antenna-server/fuzz`, MAILBOX §15.3)

- **Symptom.** `cargo fuzz` wants a nightly compiler (sanitizer flags), and the repository pins Rust 1.99.0.
- **Cause.** The sanitizer and coverage flags are unstable; installing a nightly toolchain is not needed for them.
- **Fix.** `cargo install cargo-fuzz --locked` goes to `~/.cargo/bin` (no system packages), and the commands run with
  `RUSTC_BOOTSTRAP=1` on the pinned toolchain. `derive(Arbitrary)` in a target needs its own dependency
  `arbitrary = { version = "1", features = ["derive"] }`; the one `libfuzzer-sys` re-exports has no derive.
  A target whose negative control does not fail is blind: the first `wire_decode` ignored `rid == wid` on a bare
  `create` body (only the envelope path asserted it), and the corpus had no body with equal IDs; both fixed.
- **How to verify.**
  ```sh
  cd crates/antenna-server
  export CARGO_BUILD_JOBS=8 RUSTC_BOOTSTRAP=1
  nice -n 10 ~/.cargo/bin/cargo fuzz run wire_decode fuzz/seeds/wire_decode -- -max_total_time=600 -max_len=4096
  nice -n 10 ~/.cargo/bin/cargo fuzz run pow_check -- -max_total_time=600 -max_len=2048
  ```
  A crash lands in `fuzz/artifacts/<target>/`; turn it into a regression test in the crate and delete the artifact.
  `fuzz/target` is about 2 GB: delete it (and the worktree's) when done.

## 2026-11-15 · The ARM node's clippy fails on an unused `mut` that x86_64 needs (`crates/antenna-files/src/sandbox_linux.rs`, D-150)
- **Symptom.** `cargo clippy --target aarch64-unknown-linux-gnu … -- -D warnings` stops in `antenna-files`:
  `variable does not need to be mutable` in `kill_list`. On x86_64 the same code is clean, so CI on x86_64 never saw it;
  the arm64 workflow (`.github/workflows/linux-arm64.yml`) runs this clippy first and would fail before building.
- **Cause.** The list was a `let mut v` that only an x86_64-only line extended (`fork`, `vfork` exist only there). On
  aarch64 that line is compiled out, the `mut` is unused, and `-D warnings` turns the lint into an error.
- **Fix.** A list per architecture joined with the common one (`[&common[..], arch_only].concat()`), no `mut` and no
  extension under `cfg`. Code under `#[cfg(target_arch = …)]` should not leave a binding that only one architecture uses.
- **How to verify.** Both clippy passes for aarch64 from x86_64 Linux, with the C build scripts replaced as in
  `tools/check-darwin.sh` (the `[target.aarch64-apple-darwin.*]` keys of `tools/darwin-check.toml` renamed to
  `aarch64-unknown-linux-gnu`, cfg `aarch64_unknown_linux_gnu`, `CC_aarch64_unknown_linux_gnu=clang` with
  `--target=aarch64-linux-gnu -ffreestanding`, and the bundled SQLCipher bindings copied into `libsqlite3-sys`'s
  `OUT_DIR`): both exit 0 with the fix, the first fails without it.

## 2026-10-31 · The embedded core for iPhone fails to link: `___chkstk_darwin` undefined (`apps/antenna_desktop/ios/build-core.sh`, `crates/antenna-mobile`; D-152)

- **Symptom.** `cargo build -p antenna-mobile --release --target aarch64-apple-ios` (Xcode 27.1, iOS 27.1 SDK) fails
  at the end: `Undefined symbols for architecture arm64: "___chkstk_darwin", referenced from … libaws_lc_sys…(bcm.o)`.
  The simulator target `aarch64-apple-ios-sim` builds.
- **Cause.** The crate is `crate-type = ["staticlib", "cdylib", "rlib"]` (the `cdylib` is for the Dart live test on
  Linux), so cargo also links an iOS dylib, against the Rust toolchain's default deployment target (iOS 10). aws-lc's C
  objects, compiled by the SDK's clang, call `___chkstk_darwin`, which the SDK's libSystem stubs list only for newer
  targets.
- **Fix.** Build the archive alone, for the app's own target: `IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo rustc -p
  antenna-mobile --release --locked --target aarch64-apple-ios --crate-type staticlib` (what `build-core.sh` does).
  The app links the archive with `-force_load` (`ios/Runner/Core.xcconfig`); the final link is Xcode's, at the app's
  deployment target.
- **Verify.** `apps/antenna_desktop/ios/build-core.sh` prints `libantenna_mobile.a` for both targets, then
  `flutter build ios --simulator` links.

## 2026-10-31 · The phone app's first Xcode build: main-actor errors, then undefined `SC…` symbols (`apps/antenna_desktop/ios/Runner/{AntennaPlatform.swift,Core.xcconfig}`; D-152)

- **Symptom 1.** `flutter build ios --simulator` (Xcode 27.1): `Main actor-isolated class property 'isSupported' can
  not be referenced from a nonisolated context` and `Call to main actor-isolated initializer` for
  `DataScannerViewController`, although the project is in Swift 5 mode.
- **Cause.** VisionKit's scanner is `@MainActor`; the class that owns the method channel was not, so its static helper
  and the scanner's creation were nonisolated.
- **Fix.** `@MainActor` on `AntennaPlatform` and `AntennaLinks`. Flutter calls channel handlers on the main thread, and
  a non-`@Sendable` closure formed inside a main-actor class inherits that isolation.
- **Symptom 2.** Then the link fails with ~50 `Undefined symbol: _SCDynamicStore…`, `_SCNetworkInterface…`,
  `_SCNetworkReachability…`, `_SCPreferencesCreate`.
- **Cause.** A static library carries no list of the frameworks it needs; the core's network watching (iroh's
  `netwatch` through `netdev`) calls SystemConfiguration, which a Flutter app does not link by itself. The symbols are
  in the iOS SDK's `SystemConfiguration.tbd`.
- **Fix.** `-framework SystemConfiguration` next to `-force_load` in `ios/Runner/Core.xcconfig`. To see what else a
  new dependency needs: `cargo rustc -p antenna-mobile --release --target aarch64-apple-ios --crate-type staticlib --
  --print native-static-libs`.

## 2026-10-31 · `flutter create --platforms android .` in the existing app rewrites `.metadata` and upgrades `pubspec.lock` (`apps/antenna_desktop`; D-142)

- **Symptom.** After adding the Android runner, `git diff` shows the iOS, Linux, macOS and Windows entries gone from
  `.metadata`, four packages newer in `pubspec.lock` (and its Flutter floor raised), and a new `test/widget_test.dart`
  for a counter app the project does not have.
- **Cause.** `flutter create` on an existing project writes `.metadata` for the platforms of this run only, runs
  `pub get` with upgrades, and adds the template's test where `test/widget_test.dart` is missing.
- **Fix.** Keep only `android/` and the `android/**` line in `analysis_options.yaml`: restore `.metadata` and add one
  `android` entry by hand, `git checkout pubspec.lock`, delete `test/widget_test.dart` and the IDE's
  `android/*_android.iml`. Then replace the template's package (`com.stillbyte.antenna_desktop`) with the app's own.
- **Verify.** `git status` lists only the new `android/` and the intended edits; `flutter analyze` is clean.

## 2026-10-31 · The Android APK claims armeabi-v7a and x86_64 although the core is arm64 only (`apps/antenna_desktop/android/app/build.gradle.kts`; D-142)

- **Symptom.** `aapt2 dump badging` on the release APK prints `native-code: 'arm64-v8a' 'armeabi-v7a' 'x86_64'`;
  `lib/armeabi-v7a/` and `lib/x86_64/` hold only `libflutter_pty.so`. Android would install the app on a 32-bit or an
  x86_64 device, where it crashes without `libantenna_mobile.so` and `libflutter.so`.
- **Cause.** The Flutter Gradle plugin (3.47) clears `defaultConfig.ndk.abiFilters` and puts its own list (armeabi-v7a,
  arm64-v8a, x86_64) unless the project sets `disable-abi-filtering`; a plugin with native code (flutter_pty) is built
  for every ABI in that list, whatever `--target-platform` says.
- **Fix.** `disable-abi-filtering=true` in `android/gradle.properties` and `abiFilters += listOf("arm64-v8a")` in the
  app's `defaultConfig`: the APK carries exactly the ABIs `build-core.sh` built the core for.
- **Verify.** `aapt2 dump badging <apk> | grep native-code` prints `'arm64-v8a'` only.

## 2026-10-31 · The Android app's log fills with SELinux denials for `/sys/class/net` and netlink (`crates/antenna-mobile` on Android 16; D-142)

- **Symptom.** `adb logcat` shows hundreds of `avc: denied { search } for name="net" … tclass=dir` and
  `denied { nlmsg_readpriv } … tclass=netlink_route_socket` from the app's process, logged under `antenna-core`.
- **Cause.** The core's network watching (iroh's `netwatch` through `netdev`) enumerates interfaces the Linux way;
  Android 11 and later forbid apps both `/sys/class/net` and privileged netlink route messages
  (`bug=b/155595000`).
- **Effect.** None seen: on the emulator the core paired with a node on another host over the internet, direct, and
  messages and a file went both ways. A changed network is noticed later than on a computer (by the connection's own
  retries, not by an interface event).
- **Fix (later).** Feed network changes from Android's `ConnectivityManager.NetworkCallback` to the core, as Android
  apps with a native network stack do, instead of letting it poll; until then the denials are expected noise.
- **Verify.** `adb logcat -d | grep -c "avc:  denied"` counts them; pairing and delivery still work.

## 2026-10-31 · Testing Share on the emulator: `am start --grant-read-uri-permission` does not cover `EXTRA_STREAM` (`apps/antenna_desktop/android/…/AntennaPlatform.kt`; D-142)

- **Symptom.** `adb shell am start -a android.intent.action.SEND --eu android.intent.extra.STREAM content://… 
  --grant-read-uri-permission -n com.stillbyte.antenna/.MainActivity` reaches the app (a shared text link opens Join),
  but no "Send to…" appears for a file.
- **Cause.** The grant flag applies to the intent's data and ClipData. Apps that share call `startActivity`, which
  copies `EXTRA_STREAM` into ClipData (`Intent.migrateExtraStreamToClipData`); `am` from the shell does not, so the app
  may not read the URI and the copy is skipped (a file another app does not let us read is left out on purpose).
- **Fix.** For a shell test, pass the same URI as data too: `-d content://media/external/downloads/<id> --eu
  android.intent.extra.STREAM content://media/external/downloads/<id> --grant-read-uri-permission` (find the ID with
  `content query --uri content://media/external/downloads --projection _id:_display_name` after `adb push` and a media
  scan). Real apps need nothing.
- **Verify.** "Send to…" shows the file's name; picking a chat puts it in that chat's composer.

## 2026-11-01 · A live test cannot be given the verification code up front (`apps/antenna_desktop/integration_test/`, D-152)

- **Symptom.** A test that plays the joining side needs the code the inviter shows, but `antenna invite --detach`
  prints only the link, and `antenna pairing` lists the invite with no `sas`.
- **Cause.** The code is derived from the pairing handshake (SPEC §6), so it exists only after the joiner has
  connected; the plain list also hides it (owner only).
- **Fix.** The driver (`integration_test/live_peer.py`) polls `antenna --json pairing --reveal --password-stdin` until
  the invite has `sas` (phase `code_ready`), then writes it to a file the test polls (`ANTENNA_LIVE_CODE_FILE`, written
  as `code.part` and renamed, so a half-written code is never read). After the phone entered it, the invite reaches
  `needs_confirm` and `antenna pairing confirm <id>` links it without the code (D-95).
- **Verify.** `python3 integration_test/live_peer.py --local` from `apps/antenna_desktop` ends with `live_peer: PASS`;
  handing over a wrong code makes it fail.


## 2026-11-01 · The phone app linked Code mode's plugin; the core had dead code for iOS (`apps/antenna_desktop/third_party/flutter_pty`, `crates/antenna-core/src/sandbox`, `tools/check-ios.sh`)

- **Symptom.** (1) The iOS plugin list (`.flutter-plugins-dependencies`) held `flutter_pty`, a forkpty plugin the
  phone never uses. (2) `cargo check -p antenna-core --target aarch64-apple-ios` gave 16 `never used` warnings, all in
  `sandbox/common.rs`: `common` and `seatbelt` were compiled for every `unix` target, but only the Linux and macOS
  sandboxes call them.
- **Cause.** Flutter links every dependency that declares a platform, and has no per-platform exclusion in the app's
  pubspec; `cfg(unix)` was wider than the code that uses the modules.
- **Fix.** `dependency_overrides` points `flutter_pty` at `third_party/flutter_pty`, the 0.4.2 sources (MIT) with the
  `ios` platform removed from its `pubspec.yaml`; the other platforms are unchanged. `common` and `seatbelt` are
  `cfg(any(target_os = "linux", target_os = "macos"))`.
- **Verify.** `python3 -c "import json;print([p['name'] for p in json.load(open('.flutter-plugins-dependencies'))['plugins']['ios']])"`
  in `apps/antenna_desktop` after `flutter pub get` lists no `flutter_pty`. `tools/check-ios.sh` is clean (without the
  `cfg` change it prints the 16 warnings). The script needs no Apple SDK: cc-rs insists on `xcrun` for any iOS target, so
  a stand-in answers `--show-sdk-path`, and the C build scripts are replaced with the aarch64-apple-darwin values as in
  `tools/darwin-check.toml`. It type-checks only; building and linking the core is `ios/build-core.sh` on a Mac.
- **Updating flutter_pty.** Copy the new version into `third_party/flutter_pty` and remove the `ios` entry again.

## 2026-11-01 · The phone's live test in the iPhone simulator stops at "timeout: the join form" (`apps/antenna_desktop/integration_test/phone_live_test.dart`, D-152)

- **Symptom.** `live_peer.py --mac` fails before the phone connects: flutter_test warns that a tap on
  `phone-paste-link` at `Offset(201.0, 879.9)` "would not hit test" (the screen is 402×874), then
  `timeout: the join form`. The same test passes on Linux (`--local`).
- **Cause.** The "Add a contact" sheet's tiles exist as soon as the sheet starts sliding in from below the screen's edge;
  the test waited only for the key to exist and tapped while the tile was still off screen. The simulator draws frames
  slower than the Linux test window, so the tap landed before the sheet arrived. Not a layout bug: the sheet is small.
- **Fix.** The test's `_tap` waits until `finder.hitTestable()` finds the widget (a tap at its center reaches it), up to
  20 s, before tapping. `pumpAndSettle` is not used: the app keeps periodic work running.
- **Also answered by this run.** The app in the simulator reads a file on the Mac's disk by its absolute path
  (`build/live-<nonce>/code`): a simulator app is a Mac process, so no other way to hand over the code is needed.
- **Verify.** From `apps/antenna_desktop` on the server, after `ios/build-core.sh aarch64-apple-ios-sim` on the Mac:
  `python3 integration_test/live_peer.py --mac` ends with `live_peer: PASS` (iPhone 18 Pro, iOS 27.0; ~24 s of test
  time after a ~51 s Xcode build).

## 2026-11-01 · On iPhone Duo's outer screen the keyboard leaves the join form no room (`apps/antenna_desktop/lib/ui/widgets/dialog_shell.dart`, `lib/ui/home/contact_list.dart`, D-152)

- **Symptom.** `LIVE_DEVICE=iPhone-Duo LIVE_RUNTIME=iOS-27-1 live_peer.py --mac` fails after the node is made: the empty
  contact list's `Column` (`contact_list.dart`) overflows by 71 px in a 100 px slot, and the join form's `trust-3`
  never becomes tappable within 20 s. After that was fixed, the line where a conversation's history starts overflowed by
  11 px (`chat_view.dart`, `_HistoryHead`), and the iPhone 18 Pro run stopped at "timeout: the code entry" with the
  join form saying "Paste an invite link".
- **Cause.** (1) The on-screen keyboard shrinks the Scaffold under the dialog and the dialog itself. The list kept a
  fixed ~240 px header above a centered empty state; the dialog kept its title, subtitle and buttons (~180 px) fixed and
  scrolled only the fields between them, which got a few pixels, so a field scrolled into view still had its center
  outside the visible strip. (2) The history line was a `Row` with an unbounded `Text` in a ~300 px conversation.
  (3) The first fix switched the dialog and the list to a scrolling layout when short; the keyboard that a focused field
  brings up flips the layout, the switch built the content anew, the field lost its focus, and the text typed into it
  went nowhere.
- **Fix.** A dialog shorter than 420 px inside its padding scrolls as a whole (title and buttons with the fields); a
  list shorter than 340 px scrolls its header with the rows; the empty state scrolls when it does not fit. A
  `GlobalKey` moves the dialog's content and the list's header between the two layouts, so the focused field and its
  input survive the switch. The history line is `Flexible` and wraps. Desktop frames are unchanged (the goldens pass).
- **Verify.** `flutter test test/widget/phone_home_test.dart` (the Duo outer screen at 466 × 678 and an iPhone SE with
  the keyboard up; a field keeps its focus when the keyboard comes up; the history line at 320 px). Each test fails
  with its fix reverted. Live: `live_peer.py --mac` with `LIVE_DEVICE=iPhone-Duo LIVE_RUNTIME=iOS-27-1` and with the
  default iPhone 18 Pro, and `live_peer.py --local`, all end with `live_peer: PASS`.
- **Also.** The live test now logs the texts on screen when a wait times out (`ANTENNA_LIVE: on screen: …`): the form's
  error line is what identified cause (3).

## 2026-11-16 · The phone's smoke run stops on iPhone Duo and leaves its simulator booted (`apps/antenna_desktop/ios/smoke-sim.sh`, D-152)

- **Symptom.** With Xcode 27.2 the smoke run passes on the iPhone 18 Pro, then ends with exit 22 on iPhone Duo:
  `Cannot choose between 2 displays. Specify one with --display`, and the Duo simulator it created stays booted.
- **Cause.** The iPhone Duo simulator of Xcode 27.2 has two displays (the outer and the inner screen), and
  `simctl io <udid> screenshot` refuses to pick one. The script ran under `set -e`, so the failed screenshot ended it
  before its own shutdown and delete lines.
- **Fix.** A screenshot that names displays is retaken once per display (`iPhone-Duo-display1.png`, `…-display3.png`);
  a simulator the run created is shut down and deleted by an `EXIT` trap whatever fails.
- **Verify.** `ios/smoke-sim.sh` on the build Mac prints `running: iPhone-18-Pro` and `running: iPhone-Duo`, and
  `xcrun simctl list devices | grep 'Antenna smoke'` prints nothing afterwards.

## 2026-11-16 · `tools/check-ios.sh` fails with "can't find crate for `core`" (rust-toolchain 1.99.0)

- **Symptom.** Every crate fails at once: `error[E0463]: can't find crate for core … the aarch64-apple-ios target may
  not be installed`.
- **Cause.** The iOS standard library is installed per toolchain; the pinned 1.99.0 (`rust-toolchain.toml`) did not
  have it on this host, although an earlier toolchain did.
- **Fix.** `rustup target add aarch64-apple-ios` from the repository (so rustup picks the pinned toolchain).
- **Verify.** `tools/check-ios.sh` prints `OK: clippy aarch64-apple-ios`.

## 2026-11-16 · Every file fails its check in the phone app, photos included (`crates/antenna-mobile`, D-158)

- **Symptom.** A photo a computer sends shows in the phone's conversation as a file waiting for the owner, never as a
  picture, and a photo the phone sends fails before it leaves (`sandbox_unavailable`).
- **Cause.** The check worker is a separate process (`antennad --antenna-files-worker check`); the embedded core
  pointed it at the app's own binary, and an iOS app may not start processes. The sender-side check runs in the same
  worker, so sending failed too, and the window shows a received picture only from the safe preview the check builds.
- **Fix.** D-158: the embedded core checks pictures from contacts at level 3 and above and the owner's own files in
  its own process (`antenna_files::in_process`), and starts no worker for anything else.
- **Verify.** `cargo test -p antenna-files --lib in_process`, `cargo test -p antenna-core --lib in_process_checks`
  (negative controls: without the picture gate two tests fail, without the trust floor the core test fails); the
  phone's live test sends a photo each way.

## 2026-11-16 · The ARM node's runtime build fails on GitHub's arm64 runner: `invalid feature modifier 'sme'` (`.github/workflows/linux-arm64.yml`, D-150)
- **Symptom.** The release tag's `linux-arm64` run passed clippy, every core test and the MCP smoke test on arm64, then
  `packaging/llama/build.sh` stopped in llama.cpp's CPU variants: `cc1: error: invalid feature modifier 'sme' in
  -march=armv9.2-a+dotprod+fp16+sve+i8mm+sme`. The release script waits for this run, so the release stopped unpublished.
- **Cause.** `GGML_CPU_ALL_VARIANTS=ON` builds an armv9.2 variant with SME; the `ubuntu-24.04-arm` image's default GCC 13
  does not know the `sme` modifier.
- **Fix.** The workflow builds the runtime with clang (`CC=clang CXX=clang++`, clang 18 is on the image); the core keeps
  the default compiler, and the x86-64 build on the build machine is unchanged.
- **How to verify.** `clang --target=aarch64-linux-gnu -march=armv9.2-a+dotprod+fp16+sve+i8mm+sme -ffreestanding -c` of
  any C file succeeds with Ubuntu's clang 18.1.3 (the image's version); the proof is the workflow run itself
  (`gh workflow run linux-arm64.yml --ref main`, then the release tag's run).
## 2026-11-16 · openmls with the libcrux provider in the daemon: `libcrux-ml-kem` fails to build (`crates/antenna-groups/src/provider.rs`, D-153)
- **Symptom.** `antenna-groups` alone builds and tests with `openmls_libcrux_crypto` 0.4.0, but once `antenna-core`
  depends on it, `libcrux-ml-kem` 0.0.10 stops compiling: `unresolved import rand::RngCore` and `rand::TryRngCore` in
  `src/mlkem.rs` (the `incremental` module), six errors.
- **Cause.** Feature unification. SPQR (through libsignal and the core) enables `libcrux-ml-kem`'s `incremental`
  feature; the libcrux provider's HPKE (`hpke-rs-libcrux` → `libcrux-kem` default features) enables its `rand`
  feature. The `incremental` code under `rand` still uses the rand 0.9 names, and the crate depends on rand 0.10, where
  `RngCore` and `TryRngCore` are gone (`Rng`, `TryRng`). Neither feature can be turned off from our side, and the
  version cannot move: `libcrux-kem` 0.0.9 pins `=0.0.10`, SPQR 1.6.0 and 1.7.0 ask `0.0.10`.
- **Fix.** The RustCrypto provider (`openmls_rust_crypto` 0.6.0), named in one file, `provider.rs`; the stored group
  state is openmls's own storage map, the same with either provider. Return to libcrux when SPQR or `libcrux-kem` moves to
  a `libcrux-ml-kem` whose `incremental` builds with `rand` (watch `libcrux-ml-kem` 0.0.11, 2026-10-07).
- **How to verify.** `cargo test -p antenna-core --lib groups::` builds and passes; with `provider.rs` and the
  dependency switched back to `openmls_libcrux_crypto`, the same command fails in `libcrux-ml-kem` as above.


## 2026-11-16 · The photo picker transcodes HEIC to JPEG (`apps/antenna_desktop/ios/Runner/{AntennaPlatform.swift,MediaPick.swift}`, D-159)

- **Symptom.** A photo sent from the iPhone arrives as `IMG_0001.jpeg`, a JPEG, although the library holds the camera's
  HEIC: its type, size and SHA-256 differ from the original, and the original's HDR gain map is gone. Videos could
  not be picked at all; picked with the compatible mode they would arrive as H.264.
- **Cause.** `PHPickerConfiguration.preferredAssetRepresentationMode = .compatible` asks the system for the most
  compatible representation: the picker's process converts HEIC to JPEG and HEVC to H.264 before the app sees a byte
  (`.automatic`, the default, may convert too). The app then asked `loadFileRepresentation` for `public.jpeg`
  explicitly, and the filter was `.images`.
- **Fix.** `.current`, the filter `.any(of: [.images, .videos])`, and `loadFileRepresentation` for the provider's first
  registered type identifier that conforms to `public.image` or `public.movie` (`MediaPick.originalType`: `public.heic`,
  `com.apple.quicktime-movie`, `public.mpeg-4`, …; a Live Photo's bundle type comes first and is neither, so its still
  is sent). The file is copied byte for byte under the picker's suggested name with the type's extension
  (`MediaPick.fileName`). A smaller copy is made only when the owner asks (Settings, or the composer's "Original"
  switch), never by the picker.
- **Verify.** Without a simulator, on a Mac: `swiftc -o "$TMPDIR/media-pick" ios/Runner/MediaPick.swift
  ios/RunnerTests/MediaPickCheck/main.swift && "$TMPDIR/media-pick"` in `apps/antenna_desktop` prints `MediaPick: 15
  checks passed` (the same cases are `RunnerTests`, run with the simulator suite). On a phone: pick a camera photo; the
  composer shows `IMG_….heic` (not `.jpeg`); on the receiving computer `antenna --json files pending --all` gives
  `"mime": "image/heic"` and `shasum -a 256` of the saved file equals the original's (Photos on a Mac: File → Export
  → Export Unmodified Original). Between two daemons the same is `cargo test -p antenna-cli --test media`.

## 2026-11-16 · An unfetched mailbox blob lived up to 31 days and an hour (`crates/antenna-server/src/limits.rs`, D-160)

- **Symptom.** A blob written on day `D` was still served on day `D + 30` and deleted at the first hourly sweep of day
  `D + 31`: up to 31 days and an hour, against a 30-day maximum.
- **Cause.** `exp_day` was the day of the write plus `ttl_days`, and a blob is served through its `exp_day`; the sweep
  ran every hour from the server's start, not at midnight. Nothing capped `ttl_days`.
- **Fix.** `exp_day` = the day of the write + `ttl_days` − 1, `ttl_days` capped at 30, and the sweep also wakes a second
  after midnight UTC (`limits::gc_delay`).
- **How to verify.** `cargo test -p antenna-server --test api an_unfetched_blob` and `--lib limits::tests`: the blob is
  served at 30 days less a second and gone at 30 days.

## 2026-11-16 · A crate-wide `warn` filter would print a client's address from iroh-relay (`crates/antenna-server/src/main.rs`, D-160)

- **Symptom.** None seen yet; found reading the code. With the relay role on, any warning iroh-relay logs inside a
  connection is printed with `conn{peer=203.0.113.7:51234}` in front of it.
- **Cause.** iroh-relay instruments each connection with `info_span!("conn", peer = %peer_addr)`, and the default
  `fmt` formatter prints the fields of every enclosing span. The old filter `warn,antenna_server=info` let every
  crate's warnings through.
- **Fix.** The filter is `off,antenna_server=<level>`; `ANTENNA_SERVER_LOG` chooses only the level. With the crate's
  target off, its spans are disabled too, so their fields cannot reach an event.
- **How to verify.** `cargo test -p antenna-server --test logs`.

## 2026-11-16 · `curl` and `openssl s_client` cannot reach the mailbox server (D-148, D-161)

- **Symptom.** `curl https://<mailbox name>/mbx/v1/info` fails the handshake (`handshake failure` / `no shared group`)
  on a server that works for the daemon.
- **Cause.** The server accepts only `X25519MLKEM768`; the OpenSSL 3.0 of Ubuntu 24.04 (and the `curl` built on it)
  has no ML-KEM.
- **Fix.** `antenna-server --check https://<name>/` (append `#pin-sha256=…` for a self-signed server): TLS 1.3 with the
  group, the certificate against the pin or a public authority, then `info`.
- **How to verify.** It prints `…: ok, TLS 1.3 with X25519MLKEM768, certificate checked by authority; …` and exits 0.

## 2026-11-16 · clippy's `manual_unwrap_or` rewrites a guarded match into one that accepts anything (`crates/antenna-server/src/main.rs`)

- **Symptom.** `cargo clippy -- -D warnings` fails on `match var { Some(l @ ("error" | "warn" | …)) => l, _ => "info" }`
  with "this pattern reimplements `Option::unwrap_or`" and suggests `var.unwrap_or("info")`.
- **Cause.** The lint does not see the alternatives inside the binding pattern; its suggestion drops the check and
  would pass any value through.
- **Fix.** Say it with a filter: `var.filter(|l| LEVELS.contains(l)).unwrap_or("info")`. Do not apply the suggestion.
- **How to verify.** Both clippy passes are clean.

## 2026-11-16 · coturn answers a UDP allocation with 440 "Unsupported address family" (`tools/calls-check/probe.go`, D-157)
- **Symptom.** `calls-check probe` allocated over TLS but `turn/udp` failed: `Allocate error response (error 440:
  Unsupported address family)`, against a coturn whose relay address is IPv4.
- **Cause.** The client's UDP socket was opened with `net.ListenPacket("udp", ":0")`: a dual-stack IPv6 socket. coturn
  takes the allocation's family from the socket the request arrives from, and an IPv4-mapped IPv6 source asks for an
  IPv6 relay address the server does not have.
- **Fix.** Open the socket in the relay address's family (`udp4` for an IPv4 relay).
- **How to verify.** `calls-check probe --udp-port 3478 …` against the relay: `turn/udp allocated <IPv4>:<port>` and the
  UDP echo passes.

## 2026-11-16 · HAProxy refuses the relay config in a test directory: "socket path too long (max 97)" (`packaging/relay/render.sh`, D-157)
- **Symptom.** `haproxy -c` on a config rendered with a long `RELAY_RUN` stops on the stats socket and the cover
  page's socket; with a relative path it says "missing port specification".
- **Cause.** A Unix socket path is limited to 108 bytes by the kernel (HAProxy allows 97 with its prefix), and HAProxy
  reads a path that does not start with `/` as an address unless it has the `unix@` prefix.
- **Fix.** The stats socket is written as `unix@<path>` (absolute or relative), and the placeholder page's internal socket
  is an abstract one (`abns@antenna-relay-cover`): no file, no path length, gone with the process.
- **How to verify.** `RELAY_RUN=./run bash packaging/relay/render.sh relay.conf out && haproxy -c -f out/haproxy.cfg`
  prints "Configuration file is valid".

## 2026-11-16 · `turnadmin` puts the secret on its command line and leaves logs in /var/tmp (`packaging/relay/antenna-relay`, D-157)
- **Symptom.** Adding or deleting a TURN REST secret with `turnadmin -s <secret>` / `-X <secret>` shows the secret in
  `ps` for the moment it runs, and every run leaves `/var/tmp/turn_<pid>_<date>.log`.
- **Cause.** `turnadmin` takes secrets only as arguments and always opens a log file.
- **Fix.** `antenna-relay grant add|remove` writes coturn's `turn_secret` table with Python's `sqlite3`, reading the
  secret from its root-only file. coturn reads the table on every authentication, so a change takes effect at once.
- **How to verify.** With a running coturn: insert a new secret, allocate with credentials minted from it (works at
  once); delete it, allocate again (`401 Unauthorized`), while an allocation with another grant's secret still works.

## 2026-11-16 · A public TURN service does not answer allocations without its credentials (`tools/calls-check`, D-157)
- **Symptom.** `calls-check probe --host <a public TURN service>` without credentials: `turn/tls` and `turn/udp` fail
  with "all retransmissions failed", from a home line and from a data centre alike, although TLS and HTTPS to the same name
  pass.
- **Cause.** That service silently drops an Allocate whose username it does not know, instead of the usual `401`.
  Nothing on the network is blocking it.
- **Fix.** None needed. To tell a network block from a server's policy, compare with a second network; against our
  relay (coturn) an unauthenticated probe gets `401 Unauthorized` and the probe reports "a TURN server answers".
- **How to verify.** The same probe from two networks gives the same result; the probe against our relay without
  `--secret-file` passes with the 401 line.

## 2026-11-16 · Local relay tests: Pion cannot skip certificate checks, and `localhost` makes ICE gathering slow (`tools/calls-check`, D-157)
- **Symptom.** `calls-check call` against a relay with a self-signed certificate gets no relay candidates over TLS;
  with a trusted certificate for `localhost`, the side given only `turn:localhost:3478?transport=udp` takes about 8 s
  to gather.
- **Cause.** Pion's WebRTC API verifies the TURN server's certificate against the system roots and has no setting to
  skip it. `localhost` resolves to `::1` first, where the test relay does not listen, and the UDP attempt waits for its
  timeout before IPv4.
- **Fix.** For local tests only: a certificate for `localhost`, trusted through `SSL_CERT_FILE` (honoured by Go on
  Linux, not on macOS), and the relay listening where the name resolves first, or a test name in `/etc/hosts` for
  IPv4. Production relays have Let's Encrypt certificates and real names.
- **How to verify.** `SSL_CERT_FILE=cert.pem calls-check call … --remote-ice relay-tls` reports `relay/udp via tls`, and
  the gathering line shows tens of milliseconds.

## 2026-11-16 · Denying the relay's own address in coturn breaks calls where both sides are relay-only (`packaging/relay/render.sh`, D-157)
- **Symptom.** With `denied-peer-ip=<the relay's public address>` added to `turnserver.conf`, `calls-check call
  --remote-ice relay-udp --local-ice relay-udp` stops at `not connected within 30s`, and `calls-check probe` loses
  every echo packet (`echo/udp 0/150 back`), while the TURN allocations themselves succeed.
- **Cause.** Two clients of the same relay talk allocation to allocation: each side's peer address is the other
  allocation, which is the relay's own address. coturn applies `denied-peer-ip` to that like to any peer
  (`CreatePermission` gets `403 Forbidden IP`), and its peer rules have no ports, so the relay port range cannot be
  allowed back. Without the rule, though, a ticket holder can reach the relay host's own services through the relay.
- **Fix.** No `denied-peer-ip` for the relay's own address. A host rule instead (`guard.nft`, loaded by
  `antenna-relay-guard.service`): the relay's user may send to its own address only to the relay port range or as a
  reply; everything else is dropped (CALLS.md §3.4).
- **How to verify.** On the installed relay, `calls-check probe --host <name> --secret-file <grant>` reports
  `ok self-guard/udp … nothing came back` and `ok echo/udp`; without the guard it reports `FAIL self-guard/udp … the
  relay forwards to its own port`. Locally with coturn 4.6.1 on loopback (relay address 127.0.0.2): all three cases
  (no rule, `denied-peer-ip`, nothing answering on the relay address) show the outputs above.

## 2026-11-16 · `calls-check probe`: the echo loses everything after the self-guard step (`tools/calls-check/probe.go`, D-157)
- **Symptom.** Against a relay with the guard loaded (CALLS.md §3.4), `probe` reported `ok self-guard/tls` and then
  `FAIL echo/tls 0/250 back`, the same over UDP, while real calls through the same relay, both sides relay-only
  included, lost nothing. With `--self-guard=false` the echo passed at 0 % loss.
- **Cause.** The self-guard step and the echo used the same allocation. The guard drops coturn's packet to its own
  TURN port, so coturn's `sendto` on that allocation's relay socket fails (EPERM), after which coturn relays nothing
  more for that allocation. (For the relay's safety this is a bonus: a client that pokes the host loses its own
  allocation.)
- **Fix.** The self-guard check runs last, on an allocation of its own (`probe.go`, step 7).
- **How to verify.** `calls-check probe --host <name> --secret-file <grant> --echo 10s` reports `ok echo/tls`,
  `ok echo/udp` and `ok self-guard`, then `RESULT: PASS`.

## 2026-11-16 · A freshly paired link never learned the other side's mailbox (`crates/antenna-core/src/mailbox/first.rs`, D-162)

- **Symptom.** Two nodes with the mailbox on pair; one goes offline before any message. The other's `antenna mailbox`
  shows `peer_feature: false`, `writes: off` for it, and a message to it waits only in the queue.
- **Cause.** `features` and the first announcement travel only on a connection, and a fresh link with an empty queue
  makes none. MAILBOX §4.4 said both sides announce right after pairing; nothing did it.
- **Fix.** `start_paired_link` runs `mbx_after_pairing` before the pairing answers: `features` on the pairing's
  connection, the first epoch, and a bounded wait (20 s) until the queue with the announcement is empty.
- **How to verify.** `cargo test -p antenna-cli --test mailbox_first a_node_that_goes_offline_right_after_pairing`.

## 2026-11-16 · A link's `in_mailbox` count is not one message's status (`crates/antenna-cli/tests/mailbox_first.rs`)

- **Symptom.** A test waited for `in_mailbox == 1` on the link, stopped the sender, and the recipient never got the
  text: one run in four on a loaded machine.
- **Cause.** The count is of every queued message with a copy in the contact's mailbox, and the sender's own epoch
  announcement, still queued after a reconnect, is one of them. The text's copy was not stored yet.
- **Fix.** Wait for the message's own status in `antenna history` to be `in_mailbox`.
- **How to verify.** `mailbox_first` passes eight runs in a row.

## 2026-11-16 · A development build's push token is refused by Apple's production service (`apps/antenna_desktop/ios/Runner/AntennaPush.swift`, D-163)

- **Symptom.** A phone registered for wakes but was never woken; the gateway's log has `push: apns: 400 BadDeviceToken`
  and the registration turns `gone`.
- **Cause.** A build signed with `aps-environment` `development` (Xcode's Debug) gets a sandbox token, which only
  `api.sandbox.push.apple.com` accepts; TestFlight and App Store builds get production tokens for
  `api.push.apple.com`. One gateway key serves both, the token does not.
- **Fix.** The app tells the core which environment its token is for: the build setting `APS_ENVIRONMENT`
  (`development` for Debug and Profile, `production` for Release) fills both the entitlement and the Info.plist key
  `AntennaApsEnvironment`, and the app registers `apns-sandbox` or `apns` from it.
- **How to verify.** `antenna mailbox` on the phone's node (or `mailbox_status`) shows `push.platform` matching the
  build; a TestFlight build shows `apns`.

## 2026-11-16 · A wake answered `ok` where the test expected `gone` (`crates/antenna-server/src/push/mod.rs`, D-163)

- **Symptom.** A test woke a handle whose token Apple calls gone and got `200 ok`.
- **Cause.** The gateway merges wakes of one device within 2 s: a wake inside that window is folded into the push
  that follows when the 2 s end and is answered `ok` at once, before Apple says anything.
- **Fix.** Tests that need Apple's answer wait `push::COLLAPSE` after the device's last push.
- **How to verify.** `cargo test -p antenna-server --test logs the_push_role` passes.


## 2026-11-16 · A parked phone node kept its database open (`crates/antenna-core/src/node/park.rs`, D-164)

- **Symptom.** After `Node::park` the process still had `antenna.db`, `antenna.db-wal` and `antenna.db-shm` open. On
  an iPhone, with the data folder in the app group's container, iOS terminates an app suspended while it holds a lock
  there (`0xdead10cc`), and a SQLite connection in WAL mode holds one for as long as it is open.
- **Cause.** The session's `Db` is shared (`Arc<Mutex<Db>>`) by the session, every link and spawned tasks; closing the
  session drops only its own handles, and the last one goes whenever the last task ends.
- **Fix.** `Db::close` swaps the connection for an empty in-memory one under the mutex, so the file closes at once
  whoever still holds the `Db`; the park calls it after the session's shutdown, then the app releases the data lock.
- **How to verify.** `cargo test -p antenna-mobile a_parked_node` lists `/proc/self/fd` while parked and finds nothing
  of the data folder (without the `close`, the three files above).

## 2026-11-16 · An in-process control connection answers one request (`crates/antenna-mobile` tests)

- **Symptom.** A test wrote a second request on the connection that had answered `contacts` and waited forever; the
  connection's end arrived instead.
- **Cause.** As on the socket, an owner connection serves one request and ends (the window opens one per request; a
  held `login` or a subscription is its own connection).
- **Fix.** One connection per request in tests, with the session token in its `hello`; the line reader skips another
  connection's end.
- **How to verify.** `cargo test -p antenna-mobile` passes.

## 2026-11-16 · The simulator build fails: `Undefined symbol: _antenna_nse_run` (`apps/antenna_desktop/ios`, D-164)

- **Symptom.** `flutter build ios --simulator` stops at the AntennaNotify target with `Undefined symbol:
  _antenna_nse_run` and `_antenna_mobile_free`, after many `ld: warning: ignoring file …libantenna_mobile.a(…): found
  architecture 'arm64', required architecture 'x86_64'`.
- **Cause.** A build for the generic simulator destination builds every simulator architecture Flutter does not
  exclude (only `i386`), and the core exists only for arm64 simulators (`ios/build-core.sh`). Before, nothing in Swift
  called the core (the Dart side looks its symbols up at run time), so the x86_64 slice linked without it.
- **Fix.** `EXCLUDED_ARCHS[sdk=iphonesimulator*] = i386 x86_64` in `Runner/Core.xcconfig` and
  `AntennaNotify/Notify.xcconfig`.
- **Next symptom, same build.** `Undefined symbol: _nw_path_monitor_create` (and other `nw_*`) linking
  `AntennaNotify.debug.dylib`: the part of the core the extension keeps still names iroh's network watcher through the
  link state's types, and a static library carries no framework list. `-framework Network` beside
  `SystemConfiguration` in `AntennaNotify/Notify.xcconfig` (the app gets it through Flutter's frameworks).
- **How to verify.** `ios/build-core.sh aarch64-apple-ios-sim`, then `flutter build ios --simulator --debug
  --no-codesign` builds `Runner.app` with `PlugIns/AntennaNotify.appex`.

## 2026-11-16 · A camera photo decoded twice, a viewer test without its model, a description that went nowhere (`apps/antenna_desktop`, `crates/antenna-core/src/media_info.rs`, D-165)

- **Symptom 1.** Every received HEIC was handed to ImageIO twice when its bubble first showed (a test counted two
  `photo` calls for one file).
- **Cause.** The bubble (`ChatPicture`) reads the picture's size and its tile (`_Picture`) reads the pixels, each
  through `loadImageBytes`, in the same frame; the cache is filled only when a load finishes.
- **Fix.** One decode job per file and size (`_cameraJobs` in `image_thumbnail.dart`), shared by both.
- **Symptom 2.** A widget test that opens the viewer from a conversation found no picture in it: the viewer said it
  could not show the image.
- **Cause.** The viewer is pushed on the root navigator; a test that puts `AppScope` inside `MaterialApp.home` leaves
  the viewer's route without the model, and `loadImageBytes` cannot reach it.
- **Fix.** In tests, `AppScope` above `MaterialApp`, as in the app (`camera_media_test.dart`, `image_viewer_test.dart`).
- **Symptom 3.** `file_media` right after pairing answered `sent: false`, and the contact's bubble had no size.
- **Cause.** The contact's features were not known yet (no connection since the pairing or the start), and a node
  sends a new body only to a node it knows takes it.
- **Fix.** Such a description waits in memory and goes when the features exchange says the contact has `media/0`
  (`media_info::flush_pending`, bounded to 256).
- **How to verify.** `flutter test test/widget/camera_media_test.dart`; `ANTENNAD_BIN=… flutter test --tags live
  test/protocol/live_media_test.dart` (the description is sent right after pairing).

## 2026-11-16 · `AVMutableVideoComposition` is deprecated in the macOS 26 SDK (`apps/antenna_desktop/ios/Runner/MediaShow.swift`, D-165)

- **Symptom.** Building `MediaShow.swift` with the macOS 27.2 SDK warns `'AVMutableVideoComposition' was deprecated in
  macOS 26.0: Use AVVideoComposition.Configuration instead`.
- **Cause.** The new configuration API exists only from macOS 26 and iOS 26; the app supports macOS 12 and iOS 17.
- **Fix.** None needed yet: the deprecated class still works and is the one every supported system has. Move to
  `AVVideoComposition.Configuration` behind `#available` when the oldest supported systems have it.
- **How to verify.** `tools/media-show-check.sh` on a Mac: the compatible video is H.264 with the BT.709 transfer
  function and not HDR.

## 2026-11-16 · Early play: a worker's stack overflowed, and D-F-10's "whole blob only" was never the rule (`crates/antenna-core/src/media_play.rs`, `crates/antenna-files/src/blobs.rs`, D-166)

- **Symptom 1.** In a debug build, the first `file_range` after a `file_play` killed the daemon: `thread
  'tokio-rt-worker' has overflowed its stack`, and the next CLI command said `daemon closed the connection`.
- **Cause.** The control dispatcher's future holds its largest arm. `owner_file_range` awaits, inline, a range fetch
  (an iroh-blobs `execute_get` stream pinned in place), a fresh link connection and the store's export; in an
  unoptimized build those nested futures are copied onto the worker's 2 MiB stack whole.
- **Fix.** The two handlers and the deep awaits inside them (`index`, `fetch`, `read`, the connection) are
  `Box::pin`ned: the future lives on the heap and the dispatcher's own size does not grow.
- **How to verify.** `cargo test -p antenna-cli --test media early_play_is_for` (several `file_range` calls in a row on a
  debug daemon).
- **Symptom 2.** D-F-10 and PROTOCOL §19 said the link store refused partial ranges, yet a `get` of an offered blob's
  chunk ranges was answered.
- **Cause.** The store checked `request.ranges.is_blob()`, which in iroh-blobs 0.103 means "one item at offset 0", with
  any ranges of it; nothing ever compared the ranges with the whole blob. No exposure: the same contact may fetch the
  whole blob anyway.
- **Fix.** The rule is now stated and tested as it was in effect: one offered blob, whole or any of its non-empty chunk
  ranges (`blobs::serves`), to the link's contact only (`crates/antenna-files/tests/early.rs`). Early play relies on
  it, which also means it works with senders from before `media-range/0` (without the layout hint).
- **How to verify.** `cargo test -p antenna-files --test early ranges_go_to_the_links_contact_only`.


## 2026-11-16 · The exported iPhone build has no push and no app group (`apps/antenna_desktop/ios/archive.sh`, D-163, D-164)

- **Symptom.** `ios/archive.sh <build> --export` succeeds and the `.ipa` is signed with Apple Distribution and the right
  App Store profiles, but `codesign -d --entitlements - Payload/Runner.app` shows only `application-identifier`,
  `beta-reports-active`, the team and `get-task-allow`: no `aps-environment`, no `com.apple.security.application-groups`
  (in the extension neither), although both profiles allow them.
- **Cause.** The archive was made with `flutter build ipa --no-codesign` (`CODE_SIGNING_ALLOWED=NO`), so its binaries
  carry no entitlements, and `xcodebuild -exportArchive` re-signs with the entitlements it finds in the archive, not with
  the entitlements files or everything the profile allows.
- **Fix.** `--export` signs the archive itself: `flutter build ipa --export-options-plist ios/ExportOptions.plist` with
  `FLUTTER_XCODE_CODE_SIGN_STYLE=Manual`, `…CODE_SIGN_IDENTITY="Apple Distribution"`, `…DEVELOPMENT_TEAM` and
  `…PROVISIONING_PROFILE_SPECIFIER='$(ANTENNA_APP_STORE_PROFILE)'`; Xcode expands the macro per target from
  `Runner/Core.xcconfig` and `AntennaNotify/Notify.xcconfig`. The team on the command line is for the plugins' Swift
  package resource bundle (`Signing for "file_selector_ios_file_selector_ios" requires a development team`), which needs
  no profile. Development builds keep automatic signing.
- **How to verify.** The script ends with `entitlements: app group in the app and the extension, aps-environment in the
  app`, and fails when either is missing.

## 2026-11-22 · A new group member never sees the inviter's first message; `group invite` says the contact's features are not known (`crates/antenna-core/src/node/groups.rs`, D-167)
- **Symptom.** (1) Right after joining, the joiner's node refuses a frame with `forbidden` ("not a member of this group
  yet") and then refuses every later frame of the group as a later epoch. (2) `antenna group invite <group> <contact>`
  right after pairing answers `network`: "the contact's node has not said what it supports yet".
- **Cause.** (1) The Welcome is a signed link message (the link's outbox, `deliver`), the frames a separate
  `group_frame` request: the inviter's first frame can arrive before the Welcome. (2) A node learns its contact's
  features (`groups/0`) only on a connection's `features` exchange, and after pairing no connection may have happened
  yet since the daemon started.
- **Fix.** (1) A frame for a group in `joining` is kept (`group_pending`, ≤ 64) and applied right after the Welcome;
  the same table holds a commit before its proposal and frames of a later epoch (`group_hold`). (2) `group_invite`
  connects to the contact first (up to 10 s) when its features are unknown.
- **How to verify.** `cargo test -p antenna-core --lib groups` (`a_frame_that_overtakes_the_welcome_waits_for_it`,
  `a_commit_that_overtakes_its_proposal_waits_for_it`); `cargo test -p antenna-cli --test groups` (three daemons).

## 2026-11-22 · `antennad` overflows its stack on `unlock` after a new owner command was added (`crates/antenna-core/src/node/groups.rs`)
- **Symptom.** Debug builds: `thread 'tokio-rt-worker' has overflowed its stack` right after `Request::unlock` of a
  node with links (live tests that restart a daemon, e.g. `addressing::history_verification_holds_…`); release builds
  were not tried.
- **Cause.** `execute_owner` awaits one handler per command, so its future is as large as its largest arm. `group_invite`
  awaited `connect_raw()` (a large future) inline, which grew every owner request's future, and the deep `unlock` path
  ran out of the worker's 2 MiB stack.
- **Fix.** Box a large future inside a handler: `tokio::time::timeout(…, Box::pin(rt.shared.connect_raw()))`.
- **How to verify.** `cargo test -p antenna-cli --test addressing` passes; it overflowed before the box.

## 2026-11-23 · The Android build stops at "Failed to install … NDK (Side by side) 28.2" in `:flutter_pty` (`apps/antenna_desktop/third_party/flutter_pty`; D-168)

- **Symptom.** `flutter build apk` fails while configuring `:flutter_pty`: `InstallFailedException: Failed to install
  the following SDK components: ndk;28.2.13676358 … The SDK directory is not writable`.
- **Cause.** The Code mode plugin's Android part compiles its C code with the NDK version Flutter pins for plugins,
  not the app's `ndkVersion`; on a build host whose SDK is read-only Gradle cannot fetch it. The phone apps never use
  the plugin.
- **Fix.** Drop the `android` platform from `third_party/flutter_pty/pubspec.yaml` (as the `ios` one was) and delete its
  `android/` folder; the APK also loses an unused native library.
- **Verify.** `flutter build apk --debug --target-platform android-arm64` builds; `unzip -l` on the APK lists no
  `libflutter_pty.so`.

## 2026-11-23 · The Photo Picker or Android's media transcoding hands an app an SDR or H.264 copy of a camera video (`apps/antenna_desktop/android`; D-159, D-168)

- **Symptom.** A video picked on Android arrives at the contact smaller and SDR, or as H.264, and its SHA-256 differs
  from the camera's file.
- **Cause.** Android transcodes HEVC and HDR media for apps it believes cannot play them: the Photo Picker for apps
  that do not declare their HDR support, and compatible media transcoding (Android 12 and later) for apps without a
  media capabilities declaration.
- **Fix.** `PickVisualMediaRequest.setMediaCapabilitiesForTranscoding` with every HDR type (`MainActivity.pickMedia`)
  and `android.media.PROPERTY_MEDIA_CAPABILITIES` pointing at `res/xml/media_capabilities.xml` (HEVC, HDR10, HDR10+,
  HLG, Dolby Vision supported); copy the picked URI's stream as it is.
- **Verify.** The camera's HEIC and HEVC HDR fixtures picked on the emulator arrive with the same SHA-256 (MOBILE
  §10.4).

## 2026-11-23 · A custom DNS resolver in reqwest does not see endpoints given as an IP address (`crates/antenna-server/src/push`; D-169)

- **Symptom.** The UnifiedPush gateway's resolver refuses private addresses, yet `https://10.0.0.5/up` would still be
  posted to.
- **Cause.** reqwest calls its `dns_resolver` only for names; a URL whose host is an address connects straight away.
- **Fix.** Check an address host separately with the same classification before the request (`verify` and every
  wake), and keep the resolver for names.
- **Verify.** The gateway tests refuse a private address host and a name that resolves to one
  (`cargo test -p antenna-server --test unifiedpush`).

## 2026-11-23 · Accepting a received file on Android fails with "Permission denied (os error 13)" (`crates/antenna-files/src/accept.rs`; D-168)

- **Symptom.** On Android, a file from a contact is checked clean, but accepting it fails:
  `internal: accept: Permission denied (os error 13)`. Files the phone sends are not affected.
- **Cause.** An accepted file is written under a hidden temporary name and then given its name in one exclusive step.
  The `renameat2(RENAME_NOREPLACE)` branch was compiled only for `target_os = "linux"`, so Android (its own
  `target_os`) took the fallback, a hard link plus `unlinkat`. Android's SELinux policy denies apps hard links in their
  own data: as the app (`run-as`), `ln a b` fails with "Permission denied" and `mv a c` works.
- **Fix.** Android uses `renameat2(RENAME_NOREPLACE)` as Linux does (rustix has its own syscall path there, so the
  bionic API level does not matter); it never replaces an existing file either. `O_TMPFILE` stays Linux-only, since
  naming such a file is a `linkat` too.
- **Verify.** The phone's live test on an Android emulator (`integration_test/live_peer.py --android`): the computer's
  HEIC and HEVC files are accepted and saved bit-identical; with the old branch the first accept fails as above.

## 2026-11-23 · The Android emulator cannot show a frame of an HEVC Main 10 (HDR) video (`apps/antenna_desktop/android/…/AntennaMedia.kt`; D-168)

- **Symptom.** On the emulator, the poster of a received HEVC HDR video fails with `media: unsupported: no frame`;
  logcat shows `C2SoftHevcDec: Fatal error in decoder 0x43dd`, then `GoldfishHevcHelper: error in decodeHeader:
  0x43dd` and `StagefrightMetadataRetriever: all codecs failed to extract frame`.
- **Cause.** The emulator image (Android 16 arm64, `sdk_gphone64_arm64`) has two HEVC decoders,
  `c2.android.hevc.decoder` (software, declares Main profile only) and `c2.goldfish.hevc.decoder` (parses headers with
  the same software decoder), and neither decodes 10-bit streams. Phones that record HDR video have hardware Main 10
  decoders. The file itself arrives intact.
- **Fix.** None in the app: the frame is a display copy, and the app treats `unsupported` as "can't show here". Tests
  that need Android to decode HDR video run on a device with a Main 10 decoder.
- **Verify.** In the emulator's `/apex/com.android.media.swcodec/etc/media_codecs.xml`, the HEVC decoder lists only
  `ProfileMain`.

## 2026-11-28 · After calls and media met in one build, a debug daemon died on `send` and `trust` (`crates/antenna-core/src/control/requests/calls.rs`, D-157)

- **Symptom.** With the calls work merged next to the media work, 7 of 17 tests in `cargo test -p antenna-cli --test
  agents` failed: the first `send` (or a `trust` that changes the network mode) killed the debug daemon with `thread
  'tokio-rt-worker' has overflowed its stack`, and the CLI then said the daemon closed the connection. Each branch
  passed on its own.
- **Cause.** The same as the early-play overflow above: the control dispatcher's future is as large as its largest
  arm. The call handlers await a link send inline, and `trust` stops and starts a link inline; together with the new
  media arms, the dispatcher no longer fit a debug build's 2 MiB worker stack. Release builds were not affected.
- **Fix.** Every call handler that sends over a link, the link side's `call` arm and the `trust` handler are
  `Box::pin`ned, so their futures live on the heap. A new control arm that awaits link work inline gets the same.
  The PIN's first draft (2026-11-30, D-170) hit the same wall in `unlock` after a restart with links (33 tests of
  `antenna-cli` died with the overflow; `main` passed): it had added `retry_after_ms: Option<u64>` to the core's
  `Error`, 16 bytes more in every `Result` of the daemon. Neither taking the field out nor boxing alone was enough;
  both together were (each seen failing on its own): the wait goes into the reply where the error leaves the daemon
  (`control::requests::pins::with_wait`), so `Error` keeps its size, and `open_session`, `root_for_owner` and
  `root_from_secret` are boxed where they are awaited, as are the dispatcher's `init`, `unlock`, `pin_set` and
  `password_set` arms (without the arms boxed it still overflowed). A field added to `Error`, or a larger future on the unlock path,
  needs `cargo test -p antenna-cli --test addressing` first.
- **How to verify.** `cargo test -p antenna-cli --test agents --test calls` on a debug build: all pass.

## 2026-11-30 · The iPhone app from TestFlight opens to a white screen (`apps/antenna_desktop/ios/Runner/Core.xcconfig`, D-152)

- **Symptom.** A release build (the App Store Connect archive) starts and shows a white screen forever; debug builds on
  the simulator, the live tests included, work.
- **Cause.** Dart finds the core's C ABI in the app's own executable at run time (`DynamicLibrary.process()`), so the
  first `lookupFunction('antenna_mobile_start')` threw before `runApp`. The release executable exported none of it,
  for two reasons: nothing native calls most of these functions, so dead code stripping may drop them, and the archive
  strips the app with `STRIP_STYLE = all` (`strip -D`), which empties an executable's export table even for functions
  that survived (the dSYM still lists them). Debug builds neither dead-strip nor strip.
- **Fix.** `Core.xcconfig`: `-Wl,-u,_<function>` for each function Dart looks up (the linker keeps them) and
  `STRIP_STYLE = non-global` (global symbols and the export table stay; the extension's strip was already `-x`). If the
  start throws anyway, the phone shows the reason (`lib/ui/phone/start_failed.dart`) instead of a white screen.
- **How to verify.** `ios/archive.sh` checks `dyld_info -exports` of every archive's `Runner` for each function and fails
  without them; against the white-screen build the check fails on `antenna_mobile_start`.

## 2026-11-30 · A group member's photo stays `offered` for a while, and an agent never sees a group file (`crates/antenna-core/src/node/group_files.rs`, D-172)

- **Symptom.** (1) A member who has no link with the author sees the file's record in `offered` for a few seconds (up
  to minutes for a large file) before it downloads; the daemon's log shows `file download` retries. (2) An agent of a
  level-3 contact, which takes link files by itself, neither sees nor can accept a file that came in a group.
- **Cause.** (1) Such a member fetches from the sequencer, and the sequencer serves the ciphertext only after it has
  fetched it from the author itself; until then the request is refused by the link store's ACL (nothing offered yet)
  and the member retries with a growing pause (8 tries, then again at the next start). (2) By design (PROTOCOL §28.6:
  group messages reach no agent yet): an agent sees an offer only when the offer's message is in that link's history,
  and a group file's `message_id` is the group message, which is not.
- **Fix.** (1) Nothing to fix; a file that never arrives means the sequencer could not reach the author, and the
  author's node is the one to bring online. (2) The owner accepts group files (`antenna files accept <id>`, the window).
- **How to verify.** `cargo test -p antenna-cli --test group_files` (Bob's photo reaches Carol through Alice; Bob's
  agent gets `not_found` for a group file and does not list it).

## 2026-11-30 · After groups met calls and media in one build, a debug daemon died on `unlock` and `rename` (`crates/antenna-core/src/control/requests/`)

- **Symptom.** In a debug build, `antenna unlock` after a restart and `antenna rename` fail with `daemon closed the
  connection`; the daemon's log ends with `thread 'tokio-rt-worker' has overflowed its stack`. Release builds are not
  affected. `--test addressing` and `--test agent_view` fail; the merge of main into the groups branch alone shows it.
- **Cause.** The same as 2026-11-28: the control dispatcher's future is as large as its largest arm, and `unlock`
  (which opens the session and starts every link inline) and `rename`, `revoke`, `verify`, `rekey` (which stop and
  start a link inline) no longer fit a debug build's 2 MiB worker stack once the group arms joined the call and media
  arms.
- **Fix.** Those handlers, and `group_send_file` (a file's check, encryption and copies), are `Box::pin`ned, so their
  futures live on the heap. A new control arm that awaits link or file work inline gets the same.
- **How to verify.** `cargo test -p antenna-cli --test addressing --test agent_view` on a debug build: all pass.

## 2026-11-30 · Removing an owner key named `pin` took the phone's PIN away (`crates/antenna-core/src/keystore/slots.rs`, D-170)

- **Symptom.** With `slots::remove` as it was before the PIN (seen in the fix's negative control),
  `owner_key_remove {key_id: "pin"}` (no password and no session needed, D-84) answered `done`, and a phone made with a
  PIN could no longer be opened: its `keystore.cbor` password is random and never shown.
- **Cause.** The PIN and password slots share `keyslots.cbor` with the owner keys' slots, and `slots::remove` matched
  the key ID alone.
- **Fix.** The owner-key functions (`add`, `open`, `remove`, `key_ids`) see only owner keys' slots (the HKDF KDF and no
  Argon2id parameters); the PIN's and the password's slots have their own functions in `keystore::pin`.
- **How to verify.** `cargo test -p antenna-core --lib keystore::pin` and `cargo test -p antenna-mobile --lib
  tests::pin::removing_an_owner_key_named_pin_does_not_take_the_pin_away`.

## 2026-11-30 · `flutter gen-l10n` warns "The plural part specified below is overridden by a later plural part" (`apps/antenna_desktop/lib/l10n/app_ru.arb`)

- **Symptom.** A Russian plural with both an exact `=1{…}` branch and a `one{…}` branch (and `few`, `other`) makes
  `gen-l10n` print an ICU syntax warning, and the generated code keeps only one of the two branches for 1.
- **Cause.** In Russian `one` covers 1 (and 21, 31, …); the generator treats `=1` and `one` as the same case.
- **Fix.** Russian (and Ukrainian, Polish) plurals use `one`, `few`, `many`/`other` only; `=1{…}` is for languages
  whose `one` is exactly 1.
- **How to verify.** `flutter gen-l10n` prints no ICU warning; `test/widget/pin_test.dart` checks the Russian waits of
  1 and 15 minutes and of 24 hours.

## 2026-11-30 · The picture picker overflowed on a phone (`apps/antenna_desktop/lib/ui/pictures/picture_picker.dart`)

- **Symptom.** Opening the drawn sets on a 390-point-wide screen (the phone's first-launch profile page) drew the yellow
  and black overflow stripes: "A RenderFlex overflowed by 106 pixels on the right".
- **Cause.** The three set tabs sat in a `Row` sized for the computer's 620-wide dialog.
- **Fix.** The tabs are a `Wrap`: they go onto a second line on a narrow screen.
- **How to verify.** `flutter test test/widget/pin_test.dart` (the profile page's picker test at phone size).

## 2026-11-30 · A directory miss was 7 bytes longer on the wire than a hit (`crates/antenna-server/src/http.rs`, D-171)

- **Symptom.** With both lookup bodies padded to 1024 bytes, the raw HTTP/1.1 answer to a missing name was still 7
  bytes longer than the answer to an existing one, so an observer of the TLS record sizes could tell them apart.
- **Cause.** The status line: hyper writes the standard reason phrase, `200 OK` against `404 Not Found`.
- **Fix.** Both lookup answers carry the reason phrase `Lookup` (`hyper::ext::ReasonPhrase`, HTTP/1 only; clients
  ignore the phrase, RFC 9112 §4). HTTP/2 encodes `:status` 200 and 404 in one byte each, so it needs nothing.
- **How to verify.** `cargo test -p antenna-server --test directory a_hit_and_a_miss`: it compares the whole answers
  byte for byte in length (control: the phrase removed, the test fails).

## 2026-11-30 · `INSERT OR REPLACE` dropped another row of the same key (`crates/antenna-server/src/store.rs`, D-171)

- **Symptom.** A store test that stores a second name for the same endpoint key expected an error and got success; the
  key's first record was gone without a hold on its name.
- **Cause.** SQLite's `OR REPLACE` resolves a conflict on *any* unique constraint by deleting the conflicting row, not
  only on the primary key: the `endpoint UNIQUE` row went too.
- **Fix.** An upsert on the name only (`INSERT … ON CONFLICT(name) DO UPDATE`): a second record of the same key now
  violates `endpoint UNIQUE` and fails, and the service moves a key's name explicitly (old record out, its name held).
- **How to verify.** `cargo test -p antenna-server --lib store::tests::a_name_moves_holds_and_expires`.

## 2026-11-30 · A negative control restored by copying the file back left a stale build in later runs

- **Symptom.** After a script disabled a protection, ran a test and copied the original file back, the next `cargo
  test` printed a warning that only existed in the disabled version (`unused import: from_cbor`), and the following
  controls ran against a crate that still had an earlier control in it.
- **Cause.** The backup was made with a copy that does not keep the modification time, before the edit; moved back, the
  restored file is older than the last build, and cargo's fingerprint (by modification time) calls the crate fresh.
- **Fix.** Touch every restored file (`os.utime`, `touch`) before the next build, then rerun the controls.
- **How to verify.** After restoring, `cargo test` recompiles the crate (a `Compiling …` line) and no warning of the
  disabled version appears.


## 2026-11-30 · Pairing v2: a debug daemon's stack overflowed on `unlock` (`crates/antenna-core/src/control.rs`, D-171)

- **Symptom.** After pairing v2 was added, `link` and `history` tests that restart a daemon failed at `unlock` with
  `daemon closed the connection`; the daemon's log ended with `thread 'tokio-rt-worker' has overflowed its stack`.
  A worker stack 128 KiB larger made them pass, so it was size, not recursion.
- **Cause.** The owner dispatcher's future is as large as its largest arm (2026-11-28 above); the join dialog awaited
  the joiner's future inline, and the v2 joiner (a retry loop around the session) made it larger.
- **Fix.** The joiner's future is `Box::pin`ned in `join_dialog`. Boxing `invite` and `join_dialog` in the dispatcher
  itself makes rustc fail with "queries overflow the depth limit"; boxing the inner future does not.
- **How to verify.** `cargo test -p antenna-cli --test link sessions_survive_restart_of_both_daemons_and_offline_queue_drains`
  on a debug build.

## 2026-11-30 · Message requests refused every message (`crates/antenna-core/src/node/contact_link.rs`, D-171)

- **Symptom.** The adder's first three messages never reached a request: the log said `peer rejected a message:
  request` again and again.
- **Cause.** The receiver's hold refused any text with a `to` in `core`; the owner's `send` addresses the person by
  default (`to: person`, PROTOCOL §23), so every message had one.
- **Fix.** Only a text addressed to an agent is refused: a request reaches no agent.
- **How to verify.** `cargo test -p antenna-cli --test contacts a_request_holds_three_messages_until_accepted`.

## 2026-11-30 · A styled QR code ("My QR code") that phones' scanners cannot read (`apps/antenna_desktop/lib/ui/widgets/brand_qr.dart`, D-171)

- **Symptom.** The first brand QR code (round modules, eyes rounded like Telegram's, a 22 % picture in the middle with the
  modules around it cleared, error correction H) looked right, and OpenCV 5.1's `QRCodeDetector` found it but decoded
  none of four renders, and `QRCodeDetectorAruco` none either; the plain invite QR of the same link decoded.
- **Cause.** Three things, measured one at a time on 3x renders of a 177-character invite link, each decoded at full size,
  half and a third by both detectors: (1) eye corners rounder than about half a module (2.2 modules failed every case,
  0.6 some, 0.45 none: these detectors place the grid from the corners of the eyes); (2) clearing the modules around a
  22 % picture removed the middle alignment pattern of a version 10 code; (3) level H needs version 10 (57 modules) for
  this link, where Q fits version 9 (53), and the bigger modules read better than H's redundancy helped.
- **Fix.** Eye corners 0.45 of a module (`brandQrEyeRadius`), the picture 18 % of the side on its own white disc over
  the modules (nothing cleared), level Q with a picture (it hides about 3 % of the modules; Q restores 25 %). Round
  modules that join their neighbours and the brand gradient did not matter.
- **How to verify.** Render the code at 200, 240, 280 and 320 px (light and dark) and decode each at full size, half and
  a third with both OpenCV detectors (`pip install --target <dir> opencv-python-headless`, outside the app): 33 of 36
  decode with level Q, 28 with level H, and the plain invite QR (`QrView`, level M) 38 of 42; the misses are at the
  extreme scales for all three. A phone (VisionKit, ZXing) reads all of them; check on a device before changing a shape.

## 2026-11-30 · A universal link never reaches `AppDelegate` on the iPhone (`apps/antenna_desktop/ios/Runner/SceneDelegate.swift`, D-171)

- **Symptom.** `application(_:continue:restorationHandler:)` and `application(_:open:options:)` in `AppDelegate` are
  never called for `https://antenna.contact/#…` or `antenna://pair#…`.
- **Cause.** The app uses the scene life cycle (`UIApplicationSceneManifest`): iOS hands links to the scene delegate,
  `scene(_:willConnectTo:options:)` (`connectionOptions.urlContexts` and `.userActivities` at launch),
  `scene(_:openURLContexts:)` and `scene(_:continue:)` while it runs.
- **Fix.** `SceneDelegate` passes all three to `AntennaLinks` (a browsing-web activity's `webpageURL`); the app delegate's
  two methods stay only for a launch without a scene. `AntennaLinks.add` accepts `antenna://…` and
  `https://antenna.contact/#…` with a fragment.
- **How to verify.** A universal link needs the Associated Domains entitlement (`ANTENNA_ASSOCIATED_DOMAINS=1
  ios/archive.sh`, once the profile has the capability) and the site's `/.well-known/apple-app-site-association`; then
  `xcrun simctl openurl booted 'https://antenna.contact/#<body>'` opens Join. The custom scheme works without either.

## 2026-11-30 · A widget test of an owner command times out in `pumpAndSettle` (`apps/antenna_desktop/lib/ui/contacts/`, D-171)

- **Symptom.** Tapping **Add** on "Add contact" (or opening "My QR code") and then `pumpAndSettle()` throws "timed out".
- **Cause.** The button showed its spinner from the tap, and the password prompt opened over it: an indeterminate
  `CircularProgressIndicator` never settles. On a phone the same spinner turned behind the prompt for nothing.
- **Fix.** The screens are busy only inside `confirmOwner`'s `run` (after the password or the touch); a separate flag
  stops a second tap from opening a second prompt.
- **How to verify.** `flutter test test/widget/contacts_test.dart`.

## 2026-11-30 · The fourth message to a contact that has not accepted fails with `not_accepted` (`apps/antenna_desktop/lib/state/app_model.dart`, D-171)

- **Symptom.** In the live test the adder's first three texts went with the request, and the fourth failed with
  `not_accepted` ("three messages went with the request; the rest go when the contact accepts") instead of the
  `sent {status: "waiting"}` CONTROL §41 describes; the CLI's `antenna send` got `waiting`.
- **Cause.** The window addresses every message (x-control/6: `to: "person"`), and the daemon holds a message for later
  only when it carries no address (`hold_send` requires `to`, `to_agent` and the topic to be absent); an addressed one
  goes to the link's gate, which refuses the fourth.
- **Fix.** The daemon now holds a text addressed to the person like an unaddressed one (only an agent, a topic or
  urgency is `not_accepted`), and the window addresses every text to the person again. The reply's `waiting` (no ID,
  no event) shows an hourglass; the same message comes back as `waiting-<n>` on the newest history page asked without
  a chat (the window asks for it besides the person chat's page), then as an ordinary message once sent, and each of
  these takes the previous one's place (`ChatThread.merge`), so it shows once.
- **How to verify.** `test/protocol/live_contacts_test.dart` (the fourth message waits, then arrives once, delivered;
  the pending contact's two messages show once on each side after Accept).

## 2026-11-30 · A text to the person was refused before acceptance instead of waiting (`crates/antenna-core/src/control/requests/messages.rs`, D-171)

- **Symptom.** A requested contact's fourth text from the window failed with `not_accepted`; the same text from
  `antenna send` (no address) answered `waiting`.
- **Cause.** The daemon held a message for later only when it had no address at all; the window addresses every text
  to the person (`to: "person"`, CONTROL §20), so the text went to the link's gate, which refuses a fourth.
- **Fix.** `to: "person"` is held like an unaddressed text: only an agent address, a topic or urgency is refused
  before acceptance (the window's workaround of sending plain text is no longer needed).
- **How to verify.** `cargo test -p antenna-cli --test contacts person_addressed_text_waits_like_plain_text`
  (control: with the old condition the fourth send fails).

## 2026-12-01 · A `@name` the directory refused stayed as the node's own (`crates/antenna-core/src/contacts/username.rs`, D-171)

- **Symptom.** After `username_set` answered `name_taken` (or `name_held`), `username_get` and Settings → Username
  showed the refused name as this node's, `state: "shown"`, though nobody could find the node by it.
- **Cause.** Publishing saves the new record (its new address key and `seq`) before the directory's `PUT`, so that a
  lost answer never loses the key of a record that did reach the directory; nothing put the previous record back when
  the directory answered with a refusal.
- **Fix.** On `name_taken` and `name_held` the daemon saves the previous record again: as it was, `hidden` (held for
  this key, as after `username_hide`) when its directory record was removed for the change, or no name when there was
  none. Any other error keeps the new record and its key, as before.
- **How to verify.** `cargo test -p antenna-cli --test contacts usernames_add_people_by_name` (control: without the
  fix the refused name comes back as `shown`).

## 2026-12-01 · Two branches added the same settings field, and the merge kept both (`apps/antenna_desktop/lib/state/appearance.dart`)

- **Symptom.** After merging the PIN's first launch (D-170) into the contacts work (D-171), `flutter analyze` failed on
  `appearance.dart`: `profileName` declared twice in the record, the constructor, the fields and the JSON map.
- **Cause.** Both branches added the owner's name to the window's settings file under the same key (`profile_name`)
  in different places of the file, so git merged the two additions without a conflict.
- **Fix.** One field: D-170's getter and `setProfile`, D-171's setter (a name alone, cut at 64 characters).
- **How to verify.** `flutter analyze`; `flutter test test/widget/username_sync_test.dart test/widget/pin_test.dart`.

## 2026-12-01 · A new `control` body without a display text made the link read-only (`crates/antenna-core/src/history.rs`, D-174)

- **Symptom.** Right after the first `closeness` message (PROTOCOL §30) the sender's link went read-only: its log said
  "history checked: 1 message(s) …, DAMAGED at n=1 (text_changed)", and the next `send` answered `read_only`.
- **Cause.** Every stored message keeps its display text (`messages.body`), and the local check of one's own copy
  (`sync.rs`, "text_changed") recomputes it from the signed `core` with `history::display_body`. A body that function
  does not know stores "" but recomputes to nothing, so the copy looks altered.
- **Fix.** `display_body` gives every `control` body a line: `closeness: may wake yes|no` and `wake: wake|sos|ok`. A
  new body type needs its line in the same change.
- **How to verify.** `cargo test -p antenna-cli --test closeness a_wake_from_family_rings_and_is_answered` (it asserts
  both copies stay unblocked; control: without the two lines it times out waiting for "alice may wake bob").

## 2026-12-01 · An event that carries its own `kind` field must nest it (`crates/antenna-proto/src/control.rs`, D-174)

- **Symptom.** A draft `ring` event, `Event::Ring(RingInfo)` under `#[serde(tag = "kind")]`, put two `kind` keys in one
  JSON object (`"kind":"ring"` and the wake's `"kind":"sos"`); a JSON client keeps the last one and read it as the
  agents' `wake` event.
- **Cause.** An internally tagged enum writes the tag next to the payload's fields; serde does not refuse a payload
  field of the same name when serializing.
- **Fix.** `Event::Ring { ring: RingInfo }`: `{"kind":"ring","ring":{…,"kind":"sos"}}`.
- **How to verify.** `cargo test -p antenna-proto the_ring_event_has_one_kind` (it scans the line for repeated keys;
  its negative control is a flat line with two `kind` keys).

## 2026-12-01 · A level set right after pairing did not reach the contact (`crates/antenna-core/src/node/closeness.rs`, D-174)

- **Symptom.** `closeness_set … family` right after pairing queued nothing; the contact's `may_ring` stayed false until
  some later connection exchanged features.
- **Cause.** The one bit goes only to a node that announced `closeness/0`, and right after pairing the features
  exchange may still be on its way, so the announcement was skipped as for an older node.
- **Fix.** Moving a contact to or from `family` first learns the contact's features (as `send` does for agents and
  addresses, at most 3 s); a features exchange also announces the bit when what the contact holds is stale; the
  announcement claims `links.wake_told` before writing, so two at once queue one message.
- **How to verify.** `cargo test -p antenna-cli --test closeness` (every test sets the level right after `pair`).

## 2026-12-01 · A hold-to-send button never completes in a widget test (`apps/antenna_desktop/lib/ui/chat/`, D-174)

- **Symptom.** The Wake sheet's 1 s hold never sent `ring_send` in a widget test, though the same hold worked in the
  app; a test that waited with `await Future.delayed(…)` instead hung with no CPU use.
- **Cause.** An `AnimationController` started from a pointer-down takes its start time from the first frame pumped
  after it, so `pump(Duration(seconds: 1))` right after the press measures from that frame, not from the press. Under
  the test's fake clock a real `Future.delayed` never fires.
- **Fix.** Press, `pump()` once, then `pump(const Duration(milliseconds: 1100))`; wait with `tester.pump`, never with
  `Future.delayed`, inside `testWidgets`. A screen with its own timer (the ring ends itself after 5 minutes) is answered
  or cleared before the test ends, or the test fails with "Timer still pending".
- **How to verify.** `flutter test test/widget/closeness_test.dart`.

## 2026-12-01 · Time-sensitive notifications need an entitlement the profile must carry (`apps/antenna_desktop/ios/archive.sh`, D-174)

- **Symptom.** A family member's wake, or a message from a Close or Family contact, shows on the phone but does not
  break a Focus; adding the entitlement to the app's file by hand broke the App Store export.
- **Cause.** `.timeSensitive` is honoured only with `com.apple.developer.usernotifications.time-sensitive`, and an
  entitlement the provisioning profile lacks makes the signed export fail.
- **Fix.** The App ID has the "Time Sensitive Notifications" capability since 2026-12-01, and `ios/archive.sh <n>
  --export` now adds the key by default (`ANTENNA_TIME_SENSITIVE=0` leaves it out); the App Store profile must be one
  made after the capability was enabled, since the change made the older ones invalid. The script signs the app
  with a copy of its entitlements plus this key (it combines with `ANTENNA_ASSOCIATED_DOMAINS=1`) and checks the
  signed app for it. Only the app carries it; the notification service
  extension sets the level of the app's notification. AlarmKit (iOS 26) is linked weakly (the app runs from iOS 17);
  `archive.sh` fails on a strong link.
- **How to verify.** On a device in a Focus that does not allow Antenna: a wake from a family member breaks through;
  `codesign -d --entitlements - --xml Payload/Runner.app` lists the key. Not yet run on a device (D-174 open item).

## 2026-12-01 · flutter_webrtc's MediaRecorder cannot record a call side at capture quality (D-176)

- **Symptom.** `MediaRecorder` of flutter_webrtc 1.6.3 on iOS: H.264 at a fixed 6 Mbit/s, 44.1 kHz mono audio, and no
  audio at all from a local track; recordings drift out of sync in release builds.
- **Cause.** `FlutterRTCMediaRecorder.m` was made for received streams: its audio sink stamps every buffer at time 0 and
  it looks for audio only among the peer connection's receivers (flutter-webrtc issue #2168). A sink on a local
  `RTCAudioTrack` gets no microphone samples in libwebrtc: the microphone goes from the audio device module to the send
  streams.
- **Fix.** `AntennaLocalRecorder` in the vendored plugin: an `RTCVideoRenderer` on the local camera track (capture-size
  frames, `timeStampNs` = capture time on the host clock), the microphone from `AudioManager.addLocalAudioRenderer`
  (the audio processing module's capture post-processing tap, 10 ms buffers, stamped on arrival), AVAssetWriter with
  HEVC where `AVAssetExportPresetHEVCHighestQuality` is offered.
- **How to verify.** On a Mac or a device (not possible on the Linux build host): record a call, then check
  `mine/video.mov` (codec, size, a microphone track at 48 kHz) and `mine/timing.json`.

## 2026-12-01 · A choice after the call arrives for a call the registry has forgotten (`crates/antenna-core/src/node/calls.rs`, D-176)

- **Symptom.** A `record` step sent after the call (`tracks`, `decide`) was dropped by the receiving node: steps of an
  unknown or ended call are dropped quietly (PROTOCOL §26.2), and an ended call is forgotten 60 s after its end.
- **Cause.** The call's order (`seq` without gaps) and its registry are for the call's lifetime; the choice may come
  days later.
- **Fix.** `serve_call` sends `record` steps that are `after_call()` straight to the recordings (`rec_after_call`),
  whatever the call's state and `seq`; they are idempotent, and the sender keeps them in an outbox until the contact
  answers `ok`.
- **How to verify.** `cargo test -p antenna-cli --test recording` (both choose after the hangup; the exchange completes).

## 2026-12-01 · The group conversation overflowed at 2× text in Russian (`apps/antenna_desktop/lib/ui/widgets/experimental_tag.dart`)

- **Symptom.** A widget test of the group conversation at a text scale of 2.0 on a 390-wide phone: "A RenderFlex
  overflowed by 16 pixels on the right", with no widget named by `tester.takeException()`.
- **Cause.** `ExperimentalTag` is a `Row` of an icon and a `Text` that is not flexible: given less width than its
  Russian label needs at 2× (the header's spare room next to the group's name), it overflows instead of shrinking.
- **Fix.** The group screens put the tag where it may wrap (a `Wrap` under the member count) and inside
  `FittedBox(fit: BoxFit.scaleDown)`, the narrow-cell rule of the window. To find which `RenderFlex` overflowed when a
  test only gets the exception, set `FlutterError.onError` around the step and print the details: they name the
  widget's file and line ("The relevant error-causing widget was: Row …experimental_tag.dart:29").
- **How to verify.** `flutter test test/widget/groups_test.dart --plain-name 'large text'`.

## 2026-12-01 · `tester.pageBack()` fails on a Russian screen: "One back button expected on screen" (`apps/antenna_desktop/test/widget/groups_test.dart`)

- **Symptom.** A widget test with the app in Russian calls `pageBack()` on a screen with an `AppBar` and fails with
  "Found 0 widgets with type CupertinoNavigationBarBackButton".
- **Cause.** `pageBack()` looks for the Back button by its English tooltip "Back" first; in Russian the tooltip is
  the Russian word, so it falls through to the Cupertino button, which a Material screen does not have.
- **Fix.** Tap `find.byType(BackButton)` instead.
- **How to verify.** `flutter test test/widget/groups_test.dart` (the info and media tests go back in Russian).

## 2026-12-01 · A group item read from the mailbox is lost when its processing fails after the read (`crates/antenna-core/src/linksync.rs`, D-177)

- **Symptom.** (Found while designing the G2 path, before it shipped.) A group frame that came through the mailbox and
  could not be applied yet (the held frames at their bound, the database busy) never arrives again: the next read of
  the same blob is a `duplicate`.
- **Cause.** Reading a blob moves the link's ratchet. If the ratchet's transaction commits and the group work fails
  afterwards, the blob's key is gone; if the blob is not acknowledged, the next read cannot decrypt it.
- **Fix.** The item is stored in `group_in` inside the ratchet's transaction and processed afterwards in the sender's
  order; a full buffer rolls the whole transaction back and leaves the blob unacknowledged (`rate_limited`, MAILBOX §4.8
  item 5).
- **How to verify.** `cargo test -p antenna-core --lib groups::outbox` and `cargo test -p antenna-cli --test
  groups_mailbox`.

## 2026-12-01 · A member back after several epochs misses the group's older messages (`crates/antenna-core/src/groups_outbox.rs`, D-177)

- **Symptom.** With the items of a sleeping member applied in the order they arrive (the mailbox and a direct path
  race, or several servers), the member ends at the right epoch but without the messages written two or more epochs
  before it caught up; the frames are refused as undecryptable.
- **Cause.** MLS keeps the message keys of two past epochs only (D-154). A commit applied before the older messages
  of its sender moves the member past their epoch.
- **Fix.** Items are numbered per link by their sender and processed strictly in that order (`next_in`); item n + 1
  waits for item n whichever path brought it.
- **How to verify.** `cargo test -p antenna-core --lib groups::outbox_tests::a_member_asleep_through_three_epochs_catches_up_in_order`
  (it delivers seven items last-first; with `next_in` taking the lowest stored number instead, it fails).

## 2026-12-01 · A group rename never reaches a member right after its node connects (`crates/antenna-core/src/node/group_mailbox.rs`, D-175)

- **Symptom.** (Found in review before it shipped.) A `details` frame is dropped for a member whose node does list
  `groups-details/1`.
- **Cause.** The features of a contact are exchanged on a new connection, a moment after it is up; a frame that needs
  a feature was judged against features not known yet and dropped as for an older node.
- **Fix.** `outbox::fate`: a frame that needs a feature waits while the contact's features are unknown, and is dropped
  only when they are known and lack it.
- **How to verify.** `cargo test -p antenna-core --lib groups::outbox::tests::a_frame_that_needs_a_feature_goes_only_to_a_node_that_lists_it`.

## 2026-12-01 · A widget test cannot leave a group's conversation with `find.byType(BackButton)` (`apps/antenna_desktop/lib/ui/groups/group_chat.dart`)

- **Symptom.** After going back from the group info, `tap(find.byType(BackButton))` finds nothing on the conversation.
- **Cause.** The conversation draws its own header with an `IconButton` (`group-back`), not an `AppBar`'s Back button.
- **Fix.** Tap `find.byKey(const Key('group-back'))` on the conversation, `BackButton` on the info and media pages.
- **How to verify.** `flutter test test/widget/groups_test.dart`.

## 2026-12-01 · Removing GPS with ImageIO dropped all of a JPEG's metadata and none of a HEIC's (`apps/antenna_desktop/ios/Runner/MediaPrivacy.swift`, D-170)

- **Symptom.** `CGImageDestinationCopyImageSource` with only `kCGImageMetadataShouldExcludeGPS: true` returned
  success, yet a JPEG came out with no EXIF and no TIFF at all (the date and the camera gone too), and a HEIC came out
  with its GPS still in.
- **Cause.** Not documented by Apple; observed on macOS 27 with ImageIO's JPEG and HEIC writers. The exclusion works
  as expected only when the source's metadata is handed to the copy explicitly.
- **Fix.** Pass the source's metadata in and merge it: `kCGImageDestinationMetadata:
  CGImageSourceCopyMetadataAtIndex(src, 0, nil)`, `kCGImageDestinationMergeMetadata: true`, plus the exclusion. Both
  formats then keep their pixels (the image data is copied) and other metadata, without GPS. The code also checks the
  result for GPS before it replaces the file, and attaches nothing when the place is still there.
- **Verify.** On a Mac: `swiftc -parse-as-library -o "$TMPDIR/media-privacy" ios/Runner/MediaPrivacy.swift
  ios/RunnerTests/MediaPrivacyCheck/main.swift && "$TMPDIR/media-privacy"` prints "MediaPrivacy: 15 checks passed"
  (JPEG, HEIC and a QuickTime movie with a place; pixels and samples unchanged; files with no place byte for byte).

## 2026-12-01 · Two branches gave `MaterialApp` a `builder` each, and the merge kept both (`apps/antenna_desktop/lib/ui/app.dart`)

- **Symptom.** After merging the phone's first screen (D-170) into the calls work (D-174, D-176), `flutter analyze`
  failed with `duplicate_named_argument` on `builder` in `XApp`.
- **Cause.** One branch added the phone's text scaler as `builder: withPhoneText`, the other the call and ring layers
  as `builder: (context, child) => CallLayer(…)`, a few lines apart, so git merged both without a conflict.
- **Fix.** One builder: the call and ring layers, wrapped in the phone's text sizes on a phone, so the ring and the call
  screen read the same sizes as every route.
- **How to verify.** `flutter analyze`; `flutter test test/goldens/goldens_test.dart --plain-name 101_ring_screen`.

## 2026-12-01 · The Time Sensitive key in the app's entitlements file would break `archive.sh` (`apps/antenna_desktop/ios/`, D-174)

- **Symptom.** A merge brought `com.apple.developer.usernotifications.time-sensitive` into `Runner/Runner.entitlements`
  while `archive.sh` adds the same key to a copy of that file with `plutil -insert`.
- **Cause.** `plutil -insert` refuses a key that exists ("Key already exists"), and with `set -e` the archive stops; the
  key in the file would also sign every development build with it and make `ANTENNA_TIME_SENSITIVE=0` meaningless.
- **Fix.** The key stays out of `Runner.entitlements` and `RunnerLinks.entitlements`; only `archive.sh` adds it (on by
  default) and checks the signed app for it. Should a file carry it again, `archive.sh` sets the key instead of adding
  it (PlistBuddy `Print`, then `Set` or `Add`), so the archive does not stop.
- **How to verify.** `grep -c time-sensitive apps/antenna_desktop/ios/Runner/*.entitlements` prints 0 for both files;
  on a Mac, `ios/archive.sh <n> --export` prints "entitlements: time-sensitive notifications in the app".

## 2026-12-01 · `plutil -insert com.apple.…` fails with "Key path not found"
- **Symptom.** `ios/archive.sh` stopped right after "calls: the build carries the relay": `…/Runner.entitlements: Key
  path not found com.apple.developer.usernotifications.time-sensitive`.
- **Cause.** `plutil -insert <key>` takes a key path: the dots of an entitlement's name are read as nested
  dictionaries, which do not exist.
- **Fix.** Add the key with `/usr/libexec/PlistBuddy -c "Add :com.apple.developer.usernotifications.time-sensitive
  bool true" <file>` (PlistBuddy separates levels with `:`), or escape every dot for plutil.
- **Verify.** The archive prints "notifications: the app is signed with Time Sensitive Notifications" and later
  "entitlements: time-sensitive notifications in the app".

## 2026-12-01 · Face ID could never be turned on in the iPhone app: every challenge was `challenge_invalid` (`crates/antenna-core/src/control.rs`, D-102, D-152)

- **Symptom.** On an iPhone, right after the PIN, "Turn on Face ID" showed "The Face ID confirmation expired or was
  already used: try again" on every tap, at once. The PIN and everything else worked.
- **Cause.** An owner proof's challenge is bound to the client process (`control/auth.rs`, `bind`). The phone app runs
  the core in its own process and talks to it over an in-process pipe (`serve_in_process`), whose client chain was
  read from the OS with `procinfo::stat`. iOS lets an app read nothing about processes, so the chain was empty, and
  `bind` refused the challenge with `challenge_invalid` ("could not identify the client process"), which the app
  shows as an expired confirmation. The held session still worked: where `procinfo` is unsupported it binds to the
  token alone. Linux and macOS read the process, so no test on the server saw it.
- **Fix.** The in-process client is this process on every OS (`in_process_client`: the PID and a start value fixed
  once per process, no terminal, parent or session ID claimed): the pipe already proves who the client is. The same
  code now runs on the server's tests and on the phone.
- **Verify.** `cargo test -p antenna-mobile face_id_turns_on_right_after_the_pin_on_the_first_try` (a PIN node, the
  held session, the enroll challenge and `owner_key_add` with the PIN and a proof, then a reuse refused). Negative
  control: an in-process client without a chain fails it.

## 2026-12-01 · Contacts and groups both called their tables schema 20 and 21 (`crates/antenna-core/src/store.rs`)
- **Symptom.** After the contacts work (20: how a link was made and message requests; 21: closeness) and the group
  conversations (20: groups; 21: group delivery and the group's name and photo) came together, both sets of tables
  claimed the same two numbers, and a phone's database from either line said 21.
- **Cause.** Two lines of work, each taking the next number after the same starting point (19).
- **Fix.** The group tables are schema 22, created by their own `GROUPS_SCHEMA` after the base schema and the contacts
  and closeness tables, and their columns come last in `MIGRATIONS_V3`. Nothing reads the stored number to decide what
  to run: every step is `CREATE TABLE IF NOT EXISTS` or an `ALTER TABLE ADD COLUMN` keyed on `pragma_table_info`, so a
  file from either line upgrades to the same shape as a new one.
- **Verify.** `cargo test -p antenna-core --lib store::upgrade_tests`: the `sqlite_master` of each older shape
  (`crates/antenna-core/src/testdata/schema21-*.sql`) opens as 22 with exactly a new file's tables, columns and indexes,
  and keeps its rows.

## 2026-12-01 · `cargo … --locked` refused the lock file after the groups came in (`Cargo.lock`)
- **Symptom.** `error: cannot update the lock file … because --locked was passed`.
- **Cause.** The group code brought a second `ed25519-dalek` (through `openmls`), and the directory role of
  `antenna-server` had added a plain `"ed25519-dalek"` dependency line; with two versions in the graph the lock file
  must name the version.
- **Fix.** `cargo update --workspace --offline`: it locks no new package and only writes `"ed25519-dalek 3.0.0"`.
- **Verify.** `cargo check --workspace --all-targets --locked`.

## 2026-12-01 · A blocked member's group traffic from the mailbox was dropped (`crates/antenna-core/src/node/closeness.rs`)
- **Symptom.** Found in review, not in the field: with a contact blocked (PROTOCOL §30.1), group frames that contact
  carried through its link mailbox (`group_item`) and its link-level group bodies were never applied, while the same
  frames over a live connection were. A blocked sequencer would have stalled the group for this node.
- **Cause.** `after_receive_blocked` ran only the link's own protocol work and returned before the group work, which
  came later than the closeness code.
- **Fix.** It now applies group bodies except an invitation, and the group item. An invitation from a blocked contact
  is never offered, and `group_invite` refuses a blocked contact (`bad_request`) and a message request or a contact
  who has not accepted yet (`not_accepted`) before anything is stored; "New group" offers neither.
- **Verify.** `cargo test -p antenna-cli --test groups a_blocked_contact_neither_is_invited_nor_invites` and
  `flutter test test/widget/groups_test.dart --plain-name "New group offers only"`. The mailbox path for a blocked
  member has no test of its own yet.

## 2026-12-01 · The live contacts test saw a message request with an empty name (`apps/antenna_desktop/test/protocol/live_contacts_test.dart`)
- **Symptom.** Once in two runs: `Expected: (Bob, link, null)`, `Actual: (, link, null)`; the next test then found that
  request still waiting.
- **Cause.** The request frame (with the name) and the first texts travel separately; when a text is applied first, the
  receiver already lists the request (`contact_request` from the text) and the name follows a moment later. The app
  shows the name as soon as it comes; the test read it at once.
- **Fix.** The test waits for the request and its name.
- **Verify.** `flutter test --tags live test/protocol/live_contacts_test.dart` with `ANTENNAD_BIN` set, several runs.

## 2026-12-01 · A debug daemon overflowed its stack at the window's start once three group requests were added (`crates/antenna-core/src/control.rs`, D-197)

- **Symptom.** Every live window test failed with "connection reset"; the daemon's stderr said `thread 'tokio-rt-worker'
  has overflowed its stack` right after `Request::contact_add` (the window adds Support at start). The CLI's live tests
  passed: they never call `contact_add` at start.
- **Cause.** `execute_owner` is one match over every owner request; in a debug build each arm keeps its own stack
  slots, so the connection's future grows with every arm. The night build was at the edge; three more arms crossed it.
  A merge-only build passed the same test, which located it.
- **Fix.** One arm for every group request, boxed: `requests::groups::execute`. (Boxing the `invite` arm instead made
  rustc's query depth overflow.)
- **Verify.** `flutter test --tags live test/protocol/live_groups_test.dart` with `ANTENNAD_BIN` at the debug build. To
  see a daemon's last words in a window test, point `ANTENNAD_BIN` at a wrapper that tees its stderr to a file (the
  harness keeps it in memory).

## 2026-12-01 · After the night build's merge the group file test waited for "checked" forever (`crates/antenna-cli/tests/group_files.rs`, D-165)

- **Symptom.** `group_files_are_encrypted_once_and_arrive_bit_identical_and_a_removed_member_gets_no_new_one` timed out
  "waiting for bob has the photo checked" on family/groups after `fam/night` was merged; it passed before.
- **Cause.** The night build saves a person's photos and videos by themselves (D-165 as built, commit a0a141c9): a photo
  from a contact kept Normal at level 2+ goes from the check straight to `accepted`, so it is never seen `checked`.
- **Fix.** The wait takes `checked` or `accepted` (its `receive` helper already did); the agent still cannot accept it
  nor see it.
- **Verify.** `cargo test -p antenna-cli --test group_files`.

## 2026-12-01 · Silence while an iPhone call goes out, and a ringback that must wait for CallKit (`ios/Runner/AntennaCalls.swift`, CALLS.md §2.8)
- **Symptom.** The caller heard nothing between tapping Call and the answer; with a contact that shares no presence the
  screen also never left "Calling…", so it looked as if nothing was happening.
- **Cause.** Nothing played a ringback, and `ringing` only comes from a device that shares its presence (PROTOCOL
  §30.1). On the iPhone the audio session belongs to CallKit while a call is reported: sound started before
  `provider(_:didActivate:)` is refused or plays outside the call's route.
- **Fix.** The app asks for the tone once `call_start` confirms the offer reached the contact's device; the Swift side
  keeps the request and starts the tone only when CallKit activates the session, and stops it at the answer, the path
  connecting, any end, a reset and a deactivation. The text stays "Calling…" until a real `ringing` comes.
- **Verify.** `flutter test test/widget/calls_test.dart` (the ringback on/off order and the stages); on two iPhones,
  call a contact at level 3 or above (Ringing… with the tone) and one at level 2 (Calling… with the tone). Still to
  confirm on a device: the tone's loudness once WebRTC's voice processing starts (it stops at the answer, before
  media, so ducking should not apply).

## 2026-12-01 · A family wake on a phone in silent mode showed a notification without a sound (`apps/antenna_desktop/ios/AntennaNotify/NotificationService.swift`, D-174, D-178)
- **Symptom.** In the first live test, a family member's Wake reached a closed iPhone that was on vibrate: the
  notification came, time-sensitive, with no sound.
- **Cause.** With the app closed, only the notification extension runs. It raised the notice to a time-sensitive
  notification with the ringtone, and the silent switch mutes that like any notification sound. Time-sensitive breaks
  Focus, not the silent switch. The AlarmKit alarm that rings through silent mode was scheduled only by the running
  app (`AntennaRing.swift`).
- **Fix.** The extension also schedules the alarm (`AntennaAlarm.swift`, compiled into both targets) for every `ring`
  notice: family's wake or SOS, and a call from family (D-178). It does this only when the person already allowed alarms
  in the app, because an extension cannot ask. The app's ring screen and CallKit stop that alarm by the same id. Apple
  does not document AlarmKit in app extensions, so the extension treats a refusal as normal, and the notification
  stays as it was. Critical Alerts would ring through silent mode on every iOS version, but they need Apple's
  entitlement, which has not been requested.
- **Verify.** Only on a device with iOS 26: allow alarms in the app (make someone Family), close the app, switch the
  phone to silent, and send a Wake from that person. The alarm should ring until stopped. Before iOS 26, or without
  the person's yes, the result is the old one: a silent notification.

## 2026-12-01 · TURN `403` lines in an iPhone's call log are the relay refusing private peers, not the failure (`packaging/relay/render.sh`)

- **Symptom.** A call from an iPhone that failed showed `Received TURN CreatePermission error response, code=403` again
  and again in the app's console (`xcrun devicectl device process launch --console …`). That looked like the relay
  refusing every peer.
- **Cause.** Pairing each permission request with its peer showed otherwise. In that log, all 140 permissions for
  public addresses (the other node's public address and the relay's own relayed addresses) succeeded. All 140 refusals
  were for the other node's private host candidates: container bridges in 172.16.0.0/12 and a VPN address in
  100.64.0.0/10. `denied-peer-ip` refuses those on purpose. The call failed for another reason: the first candidates
  overtook the offer (next entry). Before this was found, the blanket deny of the IPv4-mapped range
  (`::ffff:0.0.0.0/96`) was replaced by per-range mapped denies. The result is the same, but a mapped public peer is
  no longer refused, should a client ever send one.
- **How to read such a log.** Take each `create permission request sent, id=…` with the `Connection created` line
  just before it that goes from the relay port, then match its `id` to the response. Only a `403` for a public peer
  points at the relay.

## 2026-12-01 · The iPhone asked for Face ID three times at every open, and not by itself (`apps/antenna_desktop/lib/ui/gate/pin_gate.dart`, D-131)
- **Symptom.** Opening the app showed the PIN pad; Face ID started only after a tap on its key, and then the Face ID
  sheet came up two or three times in a row before the app opened.
- **Cause.** The lock screen started Face ID by itself from `build`, and only when the app was already `resumed`. On a
  cold start iOS builds the first frame before the app is active, so the check gave up without spending its one start
  and fired on the next rebuild: the one the owner's own tap on the Face ID key caused. Two unlock attempts ran at
  once; the second `openSlot` queued a second look behind the first and dropped the context the first one kept for
  its sign-in, so that sign-in asked a third time.
- **Fix.** One gate attempt at a time in the model (a second request joins the first), any attempt spends the start
  by itself, the gate starts Face ID when the app becomes `resumed` (an `AppLifecycleListener`), and a return from
  the background (`paused`, never the `inactive` that a Face ID sheet, a system picker or the share sheet cause) arms
  it again; the PIN pad stays hidden until Face ID is cancelled or fails. The owner's own Lock still waits for a tap.
- **Verify.** `flutter test test/widget/face_id_gate_test.dart` (auto start with the pad hidden, a gate built while
  inactive, a cancel, a return from the background). Negative control: without the join in `_oneGateTouch` and the
  `touchIdGateBusy` check, the second test sees two looks.

## 2026-12-01 · Calls over the internet failed 5 s after the answer: the first candidates overtook the offer (`apps/antenna_desktop/lib/state/calls.dart`, `crates/antenna-core/src/calls/registry.rs`)

- **Symptom.** Every call from a real iPhone to a node on another network ended "Couldn't connect" about 5 s after the
  answer, while ICE still had dozens of candidate pairs in progress. The callee's report said "the call ended before
  it connected: failed". Calls between nodes on one host passed.
- **Cause.** The `call` event gives the caller's app the call id before `call_start` returns, while the offer is still
  on its way. The app then sent its first `call_ice` at once, as a separate link request. Over a real path that small
  step reached the callee before the large offer. The callee did not know the call yet, so it dropped the step (PROTOCOL
  §26.2 said so) and answered `ok`. The step was never sent again. The callee then waited for it as a gap and, 5 s
  later, ended the call with `hangup{failed}`. In the phone's log: `call_start` at 47.154, the first `call_ice` at
  47.207, and the offer at the callee at 47.433.
- **Fix.** On both sides. (1) The app sends candidates only after `call_start` has returned. This fixes calls to nodes
  already in the field. (2) A node keeps a contact's steps for a call it does not know yet for 15 s (`EARLY_KEEP_MS`,
  for at most 8 such calls). It plays them right after the offer, in order, so a step that overtakes the offer is not
  lost. This fixes calls from apps already in the field.
- **How to verify.** `flutter test test/widget/calls_test.dart` ("no candidates leave before call_start returns") and
  `cargo test -p antenna-core --lib calls::registry` (`steps_before_the_offer_wait_for_it`). On a device: call from an
  iPhone to a node on another network. The call is no longer cut at 5 s.

## 2026-12-01 · An iPhone gathered no server-reflexive candidate from our relay (`packaging/relay/render.sh`)

- **Symptom.** The call report listed host and relay candidates but no `srflx`. In the console, the STUN binding to
  the relay got `401 Unauthorized`.
- **Cause.** libwebrtc uses a TURN server as a STUN server too, but sends the binding without credentials.
  `secure-stun` made coturn demand credentials for it. Without a server-reflexive address, two phones behind NAT
  could not try a direct path, and every call went through the relay.
- **Fix.** `secure-stun` is removed from `turnserver.conf`. Plain STUN bindings get answers, as from any STUN server;
  TURN allocations still need a ticket. Listing a public STUN server instead would show every caller's address to a
  third party.
- **How to verify.** After the relay is re-rendered and restarted, a call from an iPhone at level 3 or above shows
  `srflx` candidates in its report.

## 2026-12-01 · A text to a sleeping contact sat queued for over a minute and never reached its mailbox (`crates/antenna-core/src/mailbox/mod.rs`, `node.rs` `deliver_all`, D-181)
- **Symptom.** On two phones at trust 2 with the mailboxes on, a text stayed with the clock ("offline · 1 queued"), and
  the mailbox server's counters showed nothing written. A call from the same phone failed after 10 s with "the offer
  reached the contact: no (network)".
- **Cause.** Two gates. The queue tried the contact directly first and put a mailbox copy only after the dial failed
  (up to the 10 s dial timeout). And `mbx_put_pending` put copies only when the contact's feature list contained
  `mbx/1`. That list comes only from a live `features` exchange, and links at trust 1–2 with the mailboxes on sleep, so
  the list stayed from before the contact's update. The same stale list kept `call-ring/0` unknown, so a call could not
  ring through the mailbox (D-178).
- **Fix.** Server first (D-181): every queued message is put into the contact's mailbox as soon as it is queued, and
  the direct delivery runs in parallel. A contact takes copies when it lists `mbx/1` or has announced a mailbox to this
  side (`peer_takes_mailbox`). A call rings through the mailbox at `call_start`, also for a contact whose list is
  stale (`may_ring_through_history`). A parking phone app puts its copies before it parks.
- **Verify.** `cargo test -p antenna-cli --test call_ring a_text_to_a_closed_app_is_on_the_server_at_once` (the
  contact's list without `mbx/1`, via the debug flag `--test-hide-feature`) and
  `a_call_rings_a_contact_whose_features_are_from_before_its_update`.

## 2026-12-01 · An iPhone video call looked soft: the camera's size and frame rate were ignored (`apps/antenna_desktop/lib/host/call_video.dart`)

- **Symptom.** iPhone to iPhone video calls looked a little worse than FaceTime; an 11-minute call averaged 1.4 Mbit/s
  each way on a good link.
- **Cause.** `getUserMedia` asked for `{"width": {"ideal": 1280}, …}`. The iOS and macOS plugin reads a constraint
  only as a plain number or an `{"ideal": "<digits>"}` string, so every target was 0: the camera opened its smallest
  multi-camera format, the frame rate fell back to the format's default, and libwebrtc's default bitrate limit for
  that size held the stream down. No codec order and no bitrate limit were set either.
- **Fix.** Plain numbers (`1920`, `1080`, `30`); the codec order of `preferredVideoCodecs` (HEVC between iPhones,
  then H.264 High) through `setCodecPreferences`; 3.5 Mbit/s on UDP, 360p at 500 kbit/s on a TCP/TLS relay.
- **Verify.** `flutter test test/widget/call_video_test.dart`; on a device, `getStats` `outbound-rtp` for video shows
  `frameWidth` 1920 (or 1080 in portrait) and the codec `video/H265` between two iPhones.

## 2026-12-01 · A failed call's report showed no candidate pairs after 120 MB each way (`apps/antenna_desktop/lib/state/call_report.dart`)

- **Symptom.** `remote candidates (stats): none`, `pairs: none`, `selected pair: none`, yet `bytes: sent 121766326`.
- **Cause.** libwebrtc reports remote candidates only through candidate pairs, and deletes a pair once its checks time
  out. The report read the stats after the path had failed (12 s after `disconnected`), when no pair was left; this
  device's candidates and the transport's byte counters survive, so only they showed.
- **Fix.** A stats snapshot a second after the path connects and at the moment it drops; the report takes the path's
  kinds from the last snapshot with pairs and says when it was taken (`path stats from: … ms`).
- **Verify.** `flutter test test/widget/call_report_test.dart` (an iOS-shaped fixture with no pairs at the end).

## 2026-12-01 · A relay restart ended a running call (`apps/antenna_desktop/lib/state/calls.dart`, `crates/antenna-core/src/node/call_ring.rs`)

- **Symptom.** An 11-minute relayed call ended as `failed` exactly when the TURN server restarted
  (`path_disconnected 675123, path_failed 687215`).
- **Cause.** The app ended the call on WebRTC's `failed`, and nothing restarted ICE; the daemon also ended an answered
  call as soon as one of its steps could not reach the contact, which a network switch causes for a few seconds.
- **Fix.** The call shows Reconnecting; the caller sends an ICE restart through the `renegotiate` step two seconds after
  `disconnected` (at once on `failed`) and again every 8 s; the callee answers it; the call ends only after 30 s without
  a path. The daemon tries a step of an answered call again every second for up to 20 s while the contact's node is not
  reached.
- **Verify.** `flutter test test/widget/calls_test.dart` (a path that drops mid-call).

## 2026-12-01 · A photo from a person arrived on the phone as `application/octet-stream` and waited for a decision (`crates/antenna-core/src/files/person_media.rs`, D-165)
- **Symptom.** A camera photo (`IMG_….heic`) from a contact at trust level 2 showed on the iPhone as the file-check
  card: `not checked`, `application/octet-stream`, `sandbox_unavailable … --force and the password`; kept anyway, it
  was a file row with a path and a `you · accept_file: accepted` line in the chat.
- **Cause.** Contacts start at level 2, and the phone's in-process check refused every file below level 3 (D-158), so
  the check failed. A failed report names its type `application/octet-stream` (`CheckReport::failed`), and the card
  showed the report's type over the sender's, which was `image/heic`: the sender was right. The window's level-3 gate
  then kept even the kept original away from the decoders, and a phone's chat listed the owner's own receipt.
- **Fix.** D-165 as built: a person kept Normal or closer gets the in-process check from level 2 and their photos and
  videos are saved by themselves; a failed check shows the sender's type; a phone's chat shows no raw codes or the
  owner's own receipts; after the update the phone checks again what it refused (a kept file from its saved bytes,
  matched to the manifest's BLAKE3).
- **Verify.** `cargo test -p antenna-cli --test person_media`, `cargo test -p antenna-core person_media`,
  `flutter test test/widget/raw_strings_test.dart test/widget/chat_receipts_phone_test.dart`.

## 2026-12-01 · Opened from a message notification, the iPhone showed the new message only after about 2 s (`crates/antenna-core/src/node.rs` `spawn_link`, D-164)
- **Symptom.** The notification already showed the text (the extension had decrypted it and committed it to the
  history), but the chat list in the app showed nothing new for about 2 s, then the message appeared.
- **Cause.** Coming back to the front, the app resumes the parked node, and the node's open (`open_session`, the same
  for every unlock) started every saved link before it returned, each one waiting up to 2 s for its relay
  (`transport::SAVED_ONLINE_WAIT`). A phone back from the background reconnects to the relay from scratch, so the wait
  was close to the full 2 s, under the node's state lock: every `contacts`, `chats` and `history` of the app waited for
  it. Measured on the build Mac with the relay gone: an unlock with one link 2.28 s, without links 0.21 s.
- **Fix.** A saved link's endpoint comes up in the background (`awake` binds once; a dial or a download waits for the
  same bind; a failed bind is retried by the idle watcher). The spool still goes in before the open returns, so the
  app's first reads show what the extension left. The app opens the tapped notification's chat from the local
  history (`threadIdentifier` → link, `AntennaPush.swift` `thread(ofLink:)`, the hash of `extension.rs` `thread_of`)
  before any mailbox is read.
- **Verify.** `cargo test -p antenna-cli --test link an_unlock_does_not_wait_for_the_relay` (with the old wait: 2.28 s
  against 0.21 s; now 0.21 s both), `flutter test test/widget/instant_open_test.dart`.

## 2026-12-01 · A call picture broke into blocks on a weaker link (`apps/antenna_desktop/lib/host/call_video.dart`, `tools/video-bench`)

- **Symptom.** When the link dipped, the picture turned to tiles instead of getting softer, as FaceTime's does.
- **Cause.** Between iPhones calls used HEVC, which the WebRTC SDK runs without VideoToolbox's low-latency rate
  control and without a data rate limit: on the bench it was the blockiest setting, with 55–61 % of frames above QP 37
  even at 3 Mbit/s, against 0–1 % for H.264 High, which the SDK runs in the low-latency mode.
- **Fix.** `callHevc` off: H.264 High for every call. Then, on an iPhone, H.264 itself: libwebrtc takes the
  encoder's quality-scaler thresholds there (28/39 from the SDK), and a 1080p picture in a dip sat at an average QP of
  38 without ever stepping down (57–64 % of frames above QP 37); the plugin's `AntennaVideoEncoderFactory` reports
  24/33 (about 670p and 10 % in the same dip). Measured, with sources: `docs/research/facetime-video.md`.
- **Bench trap.** On macOS libwebrtc's `WebRTC-Video-QualityScaling` experiment is on by default (its own H.264
  thresholds 24/37 and QP smoothing), on iOS it is off: a Mac bench measures the Mac's scaling unless it disables the
  experiment (`BENCH_TRIALS=WebRTC-Video-QualityScaling/Disabled/`).
- **Verify.** On a Mac: `tools/video-bench/run.sh` (its header) compares the codecs and settings over a shaped link;
  on phones, the call report's average QP each way.
- **Gotchas met on the way:** a QP cap (`MaxAllowedFrameQP`) on an encoder *not* in the low-latency mode does not drop
  frames, it overshoots the bitrate (freezes tripled on the bench), and in the low-latency mode VideoToolbox still let
  single frames past the cap when the bitrate fell; `RTCPeerConnectionFactory rtpSenderCapabilitiesForKind:` compares
  the kind **by pointer**, so only `kRTCMediaStreamTrackKindVideo` works and a literal `@"video"` returns no codecs; an
  `RTCVideoTrack` wrapper removes its renderers when it is freed, so keep the object you called `addRenderer:` on;
  a real-time bench under a background policy (`taskpolicy -b`) ticks at about 5 fps instead of 30, so it runs at
  normal priority on an idle Mac.

## 2026-12-01 · A group message stayed "Sent" in the window though both members had it (`crates/antenna-core/src/node/group_delivery.rs`, D-191)
- **Symptom.** With all three daemons online, `antenna group status` said `delivered to 2 of 2`, but the window's line
  under the message stayed "Sent" until something made it read the group again.
- **Cause.** Online, the outbox worker delivers an item directly and its answer moves the mark inside the worker, where
  no event is sent; only acknowledgements that arrive in the contact's items passed a point where the node could tell
  the window. A window test that sent from the window passed anyway, because the send reads the page again a moment
  later.
- **Fix.** The mark functions wake a process-wide `Notify` whenever they change a row; each session runs one reporter
  that waits on it, batches 200 ms, and sends the `group` event `delivery` for the messages flagged `changed` in its own
  database.
- **Verify.** `flutter test --tags live test/protocol/live_groups_test.dart` with `ANTENNAD_BIN` set: step 4b sends over
  another connection, so only the event can move the window's count; with the wake removed the step times out.

## 2026-12-01 · The living QR card at level H with a hole: does it still scan? (`apps/antenna_desktop/lib/ui/widgets/live_qr.dart`)

- **Question.** "My QR code" moved to a lighter code: StillQR's rounded modules (a lone module is a dot), error correction
  H, the smallest version from 4, and a round hole of about 22 % of the side cleared for the Antenna mark (about 4 % of
  the modules). The 2026-11-30 entry above found H and a cleared middle worse with a 177-character link at version 9–10.
- **Measured.** The card rendered by Flutter itself (`flutter test test/widget/phone_settings_page_test.dart` with
  `LIVE_QR_OUT=<dir>`: 200, 240, 280 and 320 px cards at 3x, on the dark page), each decoded at full size, half and a third
  with ZXing (zxing-cpp 3.2) and OpenCV 5.1's `QRCodeDetector` and `QRCodeDetectorAruco`: a 54-character link (version
  6, 41 modules) 12/12 with all three, a 60-character one (version 7, 45 modules, whose middle alignment pattern sits under
  the mark) 12/12 with all three; the old 177-character invite (version 13, 69 modules) ZXing 12/12, each OpenCV detector
  10/12 (the misses at a third of 200 px and of 320 px). A plain, square-module code of the same links reads the same.
- **Why it works where 2026-11-30 failed.** Short links keep the code at 41–45 modules, so the modules are large; the eye
  corners stay at 0.45 of a module; nothing around the eyes is cleared.
- **How to verify.** Render as above, then decode with `pip install --target <dir> zxing-cpp opencv-python-headless pillow`
  outside the app. Capacity at level H in byte mode: 34 characters fit version 4, 44 version 5, 58 version 6, 64 version 7.

## 2026-12-01 · The first message to an `@name` vanished from the sender's chat once the contact accepted (`crates/antenna-core/src/control/requests/messages.rs`, D-190)
- **Symptom.** On a phone, a contact added by `@name` and written to at once: after the contact accepted, the chat
  showed nothing of "hi", though `antenna history <contact>` listed it as `delivered`. Before that the bubble showed the
  hourglass "Waits until the contact accepts your request" although the text was already on the server.
- **Cause.** The texts a request carried live outside the link's history (`request_texts`) and `history` added them
  only when no `chat` was named; the window always names the person chat (`chat: {}`), so its page never had them, and
  its own placeholder waited for a message the core would never send again (it went with the request). The `send`
  reply for such a contact was `waiting` and the pending chat drew the hourglass for every status.
- **Fix.** `history` treats `chat: {}` as the person chat for the carried and the waiting items; `send` to a pending
  contact made through a card puts the text into the inbox before answering and answers `request-<id>`, `in_mailbox`;
  the pending chat draws the status the core gives.
- **Verify.** `cargo test -p antenna-cli --test first_message` (the reply, `history --person` after Accept) and
  `flutter test test/widget/contacts_test.dart` ("a pending contact added through a card shows its texts on the
  server").

## 2026-12-01 · A sent message showed "Queued" for a second before "On the server" (`apps/antenna_desktop/lib/state/app_model.dart`, D-189)
- **Symptom.** On the phone a message to a contact with a mailbox showed the amber clock "Queued" at 1.6 s and one
  check only at 2.7 s, though the core had stored the copy at about 0.4 s.
- **Cause.** The `message` event of a just-appended message carries the store's `queued`, and the window merged it into
  the bubble it was sending; a `message_status` for an ID the window did not know yet was dropped; the `send` reply
  after its 2 s wait said `queued` even when the server had the copy.
- **Fix.** The window keeps "sending" for its own message until the server's tick, delivery or the reply; it keeps an
  early status until the entry takes the ID; the core's `send` reply says `in_mailbox` when the copy was stored while it
  waited.
- **Verify.** `flutter test test/widget/in_mailbox_test.dart` ("a message on its way to the server never shows
  "Queued"…").

## 2026-12-01 · An upper-case short QR code still came out as version 8, not 6 (`apps/antenna_desktop/lib/ui/widgets/qr_payload.dart`, D-192)

- **Symptom.** The short code `HTTPS://ANTENNA.CONTACT/#<T>.<F>` (78 characters) was drawn as version 8 (49 modules)
  at level H, where the bit count says version 6 (41) fits.
- **Cause.** `qr` 4.0.0's `QrPayload.fromString` picks one mode for the whole text: anything outside the
  alphanumeric set (here the single `#`) puts all 78 characters in byte mode, 8 bits each. The Rust `qrcode` crate
  splits into segments by itself, so the CLI's code was version 6 all along.
- **Fix.** `qrPayloadFor` splits the text into runs: an alphanumeric run of 11 characters or more is its own
  alphanumeric segment (5.5 bits a character; a shorter run does not pay for the two extra segment headers), the rest
  goes as bytes. The short code is then three segments, 470 data bits: version 6 at H. A lower-case whole link stays
  one byte segment, the same version as before.
- **How to verify.** `flutter test test/widget/qr_payload_test.dart` (version 6 and 41 modules for the short code,
  8 through `fromString`, 14 for the whole link); in Rust `cargo test -p antenna-cli --bin antenna short_qr`.

## 2026-12-01 · A text sent right after the iPhone app came back to the front failed with `locked` (`apps/antenna_desktop/lib/state/park.dart` `whenCoreOpen`, D-164)
- **Symptom.** An automatic error report from a phone: a text stayed undelivered for over 10 s with the code `locked`;
  the person saw a failed message.
- **Cause.** The app parks the embedded core in the background (D-164). When the app comes back, opening the node
  again takes a moment (up to 35 s when the notification extension holds the data folder), and the core answers
  `locked` meanwhile. The composer sent at once, so the send met the park's `locked` and failed; a node that came back
  locked for the owner's PIN or Face ID refused it the same way.
- **Fix.** Every send the owner makes (a text, a file or photo, a voice message, a group message, a wake, a message to
  a pending contact) waits for the core first: for the resume while it is parked or opening, for the owner's unlock
  while it is locked. A `locked` answer while the core looked open (parked or locked under the send) makes the send
  wait and go again, about 10 s at most. The message stays in the chat as sending meanwhile, and the 10 s "stuck"
  report counts from when the core took it.
- **Verify.** `flutter test test/widget/park_test.dart` (a send while parked goes once after the resume, with no
  error; a send while locked waits in the chat and goes after the unlock). Negative control: without `whenCoreOpen`
  in `send`, the first test fails with `locked`.

## 2026-12-01 · A merge of two fixes of the same Swift class gives "Invalid redeclaration" only at archive time

- **Symptom.** `ios/archive.sh` fails with `Swift Compiler Error: Invalid redeclaration of 'cancel()'` and
  `'presentationControllerDidDismiss'` in `ios/Runner/AntennaPlatform.swift`; `flutter analyze` and the Dart tests
  were green.
- **Cause.** Two branches fixed the photo picker independently. The conflicting hunks were resolved to one side, but git
  merged the other side's non-conflicting hunks (the same two methods added further down) without a conflict, so each
  method existed twice. Nothing on Linux compiles Swift.
- **Fix.** Take one side's file whole when both sides fixed the same class; then compile Swift before staging (the
  archive, or `swiftc -typecheck` on the build Mac).
- **How to verify.** `grep -c 'func cancel()' apps/antenna_desktop/ios/Runner/AntennaPlatform.swift` equals the number of
  picker classes; the archive passes.

## 2026-12-02 · RFC 9605: the final key schedule is not the drafts' (`crates/antenna-groups/src/calls.rs`, D-202)
- **Symptom.** A plan written from the SFrame drafts derived a "sframe secret" from the MLS exporter and then a base
  key per sender with HKDF over the sender's index. Keys made that way match no other RFC 9605 implementation.
- **Cause.** RFC 9605 §5.2 (final) exports one `base_key` per epoch with the label `SFrame 1.0 Base Key` and an empty
  context, length `AEAD.Nk`; senders differ only through the KID, which goes into the labels of `derive_key_salt`
  (§4.4.2: `"SFrame 1.0 Secret key " + KID (8 bytes) + cipher_suite (2 bytes)`, the same with `salt`). There is no
  per-sender HKDF step.
- **Fix.** `calls.rs` follows the RFC text; `S` (the index bits of the KID) comes from the ratchet tree's width, not the
  member count, so a blank leaf left by a removal cannot make two KIDs collide.
- **Verify.** `cargo test -p antenna-groups calls::tests` checks `derive_key_salt` against the five vectors of
  Appendix C.3 and the KIDs of Figure 9; `tests/call_keys.rs::a_blank_leaf_keeps_the_indices_after_it`.
## 2026-12-02 · A PDF from a Mac through the mailbox still waited on the iPhone (`crates/antenna-core/src/files/person_media.rs`, D-165)
- **Symptom.** "This device couldn't check this file, so it wasn't opened" with Reject, Safe preview and Accept
  without a check, for a PDF the rig Mac sent while the phone slept.
- **Cause.** Not the mailbox: the joined file goes through the same check and `after_check`. The Mac is the owner's
  own computer, level 5 on the phone, and the person rule stopped below level 5, where the own-computer rules hold a
  failed check; and the plain owner's accept refuses a `failed` verdict, so even at levels 2–4 the unopened save was
  refused.
- **Fix.** An unopened file on a phone takes `OwnerForce::persons_file_unopened`, at levels 2–5.
- **Verify.** `cargo test -p antenna-cli --test file_mailbox a_persons_pdf_through_the_mailbox` (debug build: it uses
  `--test-phone-check`).


## 2026-12-02 · A stranger's profile picture could never show on a phone (`crates/antenna-core/src/contacts/public_profile.rs`, D-207, D-158)
- **Symptom (in design).** The directory profile's picture, checked like a contact's photo, came back refused on
  every phone, and "Find by username" showed initials there while computers showed the photo.
- **Cause.** On a phone the check worker cannot run; its in-process checker takes pictures only from contacts at
  trust level 3 and above and the owner's own files (D-158, `Files::checker_for`). A stranger is below that, so the
  check is `InProcess::Refuse` and fails closed, as it should for arbitrary files.
- **Fix.** A narrower path for this one case: `antenna_files::picture::remake_small_jpeg` with
  `PROFILE_TO_SHOWN` (at most 24 KiB, a JPEG by its first bytes, at most 256 × 256 pixels declared in the header and
  checked before decoding, a 4 MiB allocation cap, a panic a refusal), used only when `FilesConfig::in_process_check`
  is set; computers keep the check worker.
- **Verify.** `cargo test -p antenna-files --lib small_jpegs_are_remade_within_their_limits`.

## 2026-12-02 · A directory profile put back after the name was removed and taken again (`crates/antenna-server/src/directory.rs` `profile_put`, D-207)
- **Symptom.** A profile the owner had replaced came back after they removed their `@name` and took it again: the
  `seq` the server knew went with the name, and the old signed profile, public by design, was still accepted.
- **Cause.** A profile's `seq` lives in the profile's row, which is deleted with the record; `created` within a day
  alone does not stop a replay of a profile signed shortly before the removal.
- **Fix.** A profile is refused (`stale`) when it was signed before the name's current record (`created` below the
  record's own `created`); the owner's node publishes its profile after every record it publishes, so its own is
  always newer.
- **Verify.** `cargo test -p antenna-server --test profile a_profile_goes_with_its_name_and_an_old_one_does_not_come_back`.

## 2026-12-02 · An iPhone was ended by iOS in the background with SIGKILL, main thread idle (`0xdead10cc`) (`crates/antenna-mobile`, `node/park.rs`, `ios/Runner/AntennaPlatform.swift`, `lib/state/park.dart`, D-164)
- **Symptom.** A crash report from a family iPhone at night: `EXC_CRASH` / `SIGKILL`, the main thread idle in the run
  loop. RunningBoard ends an app that is suspended while it holds a file lock in the App Group container (`0xdead10cc`):
  the core's SQLCipher database (an open WAL connection holds one) or the data folder's lock it shares with the
  Notification Service Extension.
- **Cause.** The park must close the database and give the lock up before iOS suspends the app, and several paths let
  it hold them past that moment:
  1. The background task's expiration handler only ended the task. A park still flushing mailbox copies (D-181: up
     to 8 s waiting for a send in the app, then up to 15 s of copies and photo pieces, then closing the links) could
     outlive the background time iOS gives, which is often well under 30 s.
  2. A pause while the core was still opening again (the resume waits up to 35 s for the extension) was dropped:
     `parkNow` saw the park flag still set and returned, the resume finished in the background, and nothing parked.
  3. An app launched in the background (a `content-available` push) starts the core, which takes the lock, without
     ever leaving the front, so no park came.
  4. `Node::lock` (the park's fallback when the node cannot park) closed the database only when the last task holding
     the session ended.
- **Fix.** Every background task the app holds while the core is open (`antenna-send` from leaving the front or a
  launch in the background, `antenna-park`) releases the core in its expiration handler, synchronously on the main
  thread and before the task ends: `antenna_mobile_release` stops a park's flush at once (`Node::hurry_park`), lets it
  close the node, or parks without a flush, within 1.5 s; if the park cannot finish, it closes the database connection
  under it (`Node::close_db_now`) and the node is locked when the app comes back; the data folder's lock goes only once
  the database is closed (two writers would be worse than an ended app). Not while a call's audio keeps the app awake.
  The park's flush gets the background time left less 8 s for closing (`antenna_mobile_park_within`). A pause during a
  resume parks again once the resume is done. The app's next return takes back a core the iPhone released by itself
  (`takeReleased`). `Node::lock` closes the database connection itself.
- **Verify.** `cargo test -p antenna-cli --test server_first a_park_held_by_a_hung_mailbox_server_still_releases_at_expiry`
  (a mailbox server that never answers holds the flush; the release frees the data folder's lock within 3 s);
  `cargo test -p antenna-mobile --lib a_release_at_expiry_leaves_nothing_of_the_data_folder_open`; `flutter test
  test/widget/park_test.dart` (a pause during a resume parks again; a core released by the iPhone is resumed). On a
  device only: the expiration handler's timing, a background launch by a push, and the absence of `0xdead10cc` in
  MetricKit over a few nights.

## 2026-12-02 · A phone with a password only: Face ID never started by itself at a cold start (`apps/antenna_desktop/lib/ui/gate/gate_screen.dart`, D-131)
- **Symptom.** The night run's cold start in an iPhone simulator showed the password lock screen with Face ID ready and
  armed (`touchIdAtStart` true, unlock ready, app lifecycle `inactive`), and no Face ID sheet came: 0 looks.
- **Cause.** A phone without a PIN shows the password card of the computer's gate. It started Face ID only from
  `build`, and only while the app was `resumed`; a card built while the app was not yet active (iOS builds the first
  frame before the app is active) had nothing to rebuild it when `resumed` came. The PIN gate already listened for it.
- **Fix.** The card has an `AppLifecycleListener` that starts Face ID on `resumed` when it is due, as the PIN gate does.
- **Verify.** `flutter test test/widget/face_id_gate_test.dart` ("a password lock screen built before the app is in
  front starts Face ID once it is"). Negative control: without the listener the test sees 0 looks.

## 2026-12-02 · Picture in Picture stayed over the call screen after a return to the app (`third_party/flutter_webrtc/…/AntennaPip.m`)

- **Symptom.** On an iPhone, a video call's Picture in Picture window opened on the way to the Home Screen (with the
  live picture, as it should) but stayed on top of the call screen after a return to the app, showing the contact twice
  and covering this side's picture until the call ended.
- **Cause.** iOS does not close a video call's Picture in Picture when its app comes back; that is the app's job.
- **Fix.** On `UIApplicationDidBecomeActiveNotification` the plugin stops it; the controller stays, so the next trip to
  the background opens it again. The device log has one line per Picture in Picture and CallKit event (`antenna pip:`,
  `antenna calls:`), read with `xcrun devicectl device process launch --console … -- <app arguments>`.
- **Verify.** On a device: a video call, Home (the window opens within a second), back to the app (it goes), Home again
  (it opens again).
- **Traps met while checking it on a device:** a test peer's call length decides when the window goes (it closes with
  the call), so a window "gone after N seconds" first needs the call's end time; `devicectl … process launch` takes
  options after the bundle id as its own (`-UITestsMuted YES` became its `-t`) unless they follow `--`; a call answered
  over the open app rings as CallKit's banner in the Dynamic Island, outside the app's accessibility tree; a phone lying
  face down goes dark in a voice call on the earpiece (the proximity sensor), and its front camera sends black frames.

## 2026-12-01 · Under server only, a level 1–2 link stayed awake while a name or closeness message waited (`crates/antenna-core/src/mailbox/db.rs` `reachable_by_mailbox`, D-145, D-189)
- **Symptom.** `two_sides_that_both_sleep_verify_and_deliver_through_the_mailboxes` (and the "both links sleep" setup
  of `call_ring`) timed out waiting for both links to fall asleep: a link at level 1–2 kept its endpoint up, so the
  contact could see the node online, until the contact wrote again.
- **Two causes.** (1) Right after pairing one side's announcement goes through the contact's mailbox (D-189) and
  leaves the queue only when the contact's message names it; that is correct (the contact without it would have to
  deliver directly), and the test now has the contact write once more. (2) A queued name, closeness bit or call ring
  kept the link awake the same way, with no reason.
- **Why (2).** A link sleeps only once the contact can write to this side's mailbox, which D-145 checks as "the
  announcement left the queue"; the code counted any queued `control` message as a possible announcement. Before
  D-189 such a message left the queue on the next connection; since D-189 every queued message leaves only through
  the contact's mailbox, and only when the contact's message names it or its summary counts it. At level 1 reading
  writes nothing back, so a queued name, closeness bit or call ring kept the endpoint up indefinitely.
- **Fix.** While the link is server only, only a queued announcement (or a `control` message that cannot be read)
  keeps it awake; the endpoint carries none of the other messages. A link that may still deliver directly keeps the
  old rule. An announcement that went through the contact's mailbox still keeps the link awake until the contact's
  history shows it (its message): the contact without it would have to deliver directly. Tests that need both links
  asleep have the awake side's contact write once more (`both_asleep` in `tests/mailbox.rs`); at level 1 nothing else
  carries that proof back, and an `antenna verify` would not do: it dials, and the dial keeps the verifier's own
  endpoint up for the idle time, so two sides verifying in turn never both sleep.
- **Verify.** `cargo test -p antenna-core --lib mailbox::db::tests::a_link_sleeps_only_once_the_contact_has_the_current_epoch`
  (a queued closeness bit: awake with direct delivery, asleep server only; a queued announcement: awake both ways;
  with the old rule it fails at "closeness queued"); `cargo test -p antenna-cli --test mailbox two_sides_that_both_sleep`
  (the setup; it passes with either rule, since the contact's message names every queued message).

## 2026-12-01 · A text the phone's extension committed never showed "delivered" to the sender (`crates/antenna-core/src/extension.rs`, D-199)
- **Symptom.** `extension::a_sleeping_phone_reads_decrypts_and_commits_a_text_once_and_says_who_wrote_what` timed out
  at "alice to see it delivered".
- **Cause.** D-199 answers a fetch of the contact's messages with a summary (the sender's second tick), from the
  app's mailbox reader and from its drain of the spool. A text the Notification Service Extension decrypted and
  committed left the spool in the extension, so when the app opened there was nothing to drain and no summary was
  owed; since D-189 no direct connection exchanges summaries either.
- **Fix.** The extension leaves a marker per mailbox whose message it committed (`spool::mark_read`: an entry's form
  without the blob, so the spool holds nothing it did not hold before; written before the entry is removed); the
  app's session takes the markers when it opens and answers those links as if it had read them itself. The level's
  rule still decides in `mbx_after_read` (nothing at level 1 or to a message request). The extension sends nothing.
- **Verify.** `cargo test -p antenna-cli --test extension a_sleeping_phone_reads` (without the marker it fails at
  "alice to see it delivered") and `cargo test -p antenna-core --lib mailbox::spool::tests::a_committed_read_is_one_marker_per_mailbox`.

## 2026-12-02 · Messages to a contact whose mailbox this side cannot use had no way to leave (`crates/antenna-core/src/node/server_only.rs`, D-189)
- **Symptom.** `mailbox::at_trust_two_only_own_or_trusted_servers_are_written_to` timed out at "alice to know bob's
  epoch 0"; `mailbox::a_wiped_server_loses_nothing_and_the_lost_mailbox_is_replaced` at "the message after all", with
  "mailbox put: unknown" once a second in bob's log.
- **Cause.** `server_only` was true as soon as the contact had announced any mailbox. (a) At levels 1–2 a mailbox on a
  server that is neither this node's own nor trusted may not be written to (MAILBOX §4.10), so the queue neither put
  nor delivered directly: alice's announcement, and every later message, stayed queued. (b) After a server lost its
  data every put answered `unknown`; each side's new announcement waited for the other's lost mailbox, so two
  connected level 3 nodes never exchanged one again.
- **Fix.** Server only holds only while `writable_servers` is not empty and the contact's current epoch has not been
  found gone (`mbx_peer_gone`: every writable server answered `unknown`); otherwise the queue delivers directly until
  the contact announces a newer epoch.
- **Verify.** `cargo test -p antenna-cli --test mailbox at_trust_two` and `… a_wiped_server` (controls, each seen
  failing: the old `server_only`; no `unknown` fallback).

## 2026-12-02 · Mailbox live tests raced a summary still on its way (`crates/antenna-cli/tests/mailbox.rs`)
- **Symptom.** `a_summary_that_comes_late_through_another_server_is_not_a_rollback` failed at "alice's log has no
  summary yet"; `at_level_three_reading_the_mailbox_answers_with_a_summary` failed now and then; `a_wiped_server…`
  once at "the copy on the server".
- **Cause.** Since D-189 and D-199 every read at level 2+ is answered by a summary through the mailbox, so a node's log
  (appended across restarts) already holds "history summary …" lines from the setup, and a queued announcement keeps
  its copy in the contact's mailbox until that summary comes. A test that waited for the line could stop the node
  before the summary it meant was put; one that expected exactly N copies counted the announcement too.
- **Fix.** The tests count log lines against a count taken before the step (`count(&log, PUT_LINE)`), and copies
  against the number queued before the step (`in_mailbox(&a, "bob") == queued + 1`).
- **Verify.** `cargo test -p antenna-cli --test mailbox`.

## 2026-12-02 · Photos and PDFs a contact sent right after accepting never showed on the iPhone (`crates/antenna-core/src/linksync.rs`, `node/contact_link.rs`, D-171)
- **Symptom.** The night e2e on the iPhone simulator: the phone added the Mac by its link, the Mac's owner accepted, the
  Mac sent a JPEG and a HEIC; the Mac saw both "delivered", the phone's search found the Mac's texts, but the app had
  no file at all ("never offered", even after a forced refresh of the file list) and an empty chat.
- **Cause.** The adder stays `requested` until the contact's `accepted` frame arrives, and that frame goes on the
  contacts loop's backoff while the contact's queue goes on the first connection. The messages came first; a
  `requested` link held them like a request's (`after_receive`: stored, no events, no file job; pieces refused for
  good), and the frame that came seconds later activated the link without looking back.
- **Fix.** A message from the contact on a `requested` link is taken as the acceptance and refused for now
  (`recovering`, rolled back with the ratchet); the contact's retry, or the next read of the mailbox once the link is
  active, delivers it to an ordinary contact (D-171, later 2026-12-02).
- **Verify.** `cargo test -p antenna-cli --test file_mailbox what_the_contact_sends` (seen failing without the fix:
  both files in the phone's history, no file record).
- **Open.** A phone that already hit this keeps those offers in its history without a file record; the sender's
  pieces were refused, so only a new send brings the file.

## 2026-12-02 · The update test failed with `bad_manifest` on a build from a tree without `.git` (`crates/antenna-cli/tests/update.rs`)
- **Symptom.** `install_restart_rollback_and_interruptions` at `signing::build_manifest`: "commit must be lowercase
  hex, 7–40 characters"; both binaries said `antennad 0.1.3 (unknown)`.
- **Cause.** The night build's tree on the build Mac is a copy without `.git`, so `build.rs` stamps `unknown` and the
  test writes it into the manifest it signs; the manifest's check is right to refuse it.
- **Fix.** Build such a tree with `ANTENNA_COMMIT=<hex>` set; the test now says so instead of failing inside the
  manifest builder.
- **Verify.** `cargo test -p antenna-cli --test update` on a checkout with `.git`, or with `ANTENNA_COMMIT` set.


## 2026-12-02 · The doctor said nothing about a relay-only link a moment after its relay went away (`crates/antenna-cli/src/owner/doctor.rs`)
- **Symptom.** `doctor::the_doctor_names_a_relay_only_link_whose_relay_is_gone`: `findings: []` 30 ms after the relay
  stopped, on the build Mac and on the Linux build server alike.
- **Cause.** The link was still `transport.connected` (the connection made right after pairing, which QUIC drops only
  after its idle timeout), and the PG-32 rule skips a link that is connected despite its relay being down. That rule
  is for a LAN or direct path, which a relay-only link (trust 1–2) never has.
- **Fix.** The connected exception applies only to links that are not relay only.
- **Verify.** `cargo test -p antenna-cli --bin antenna relay_` (the unit control, seen failing with the old guard) and
  `cargo test -p antenna-cli --test doctor`.

## 2026-12-02 · The extension test found one blob left on the server under load (`crates/antenna-cli/tests/extension.rs`)
- **Symptom.** `a_sleeping_phone_reads_decrypts_and_commits_a_text_once_and_says_who_wrote_what` at "the server holds
  nothing of it any more": left 1, right 0 (the night run on the build Mac; it passes on the Linux build server).
- **Cause.** The send's summary (D-199, `mbx_summary_if_due`) follows the text's copy in the same pass, about 50 ms
  later; the test ran the extension as soon as the first blob was there.
- **Fix.** `send_to_sleeping` waits until no new blob has come for a second.
- **Verify.** `cargo test -p antenna-cli --test extension`.

## 2026-12-02 · Two live tests still expected D-159's level 3 floor and the direct path (`crates/antenna-cli/tests/media.rs`, `mailbox_tls.rs`)
- **Symptom.** `media::a_description_and_its_rebuilt_poster_reach_the_contact_before_the_file` found the poster at
  level 2; `mailbox_tls::a_pinned_server_carries_messages_both_ways_and_an_impostor_gets_nothing` timed out at "the
  direct delivery".
- **Cause.** Both behaviours changed on purpose: posters show for a person kept Normal or closer at level 2 (D-165 as
  built, item 4), and under server only (D-189) a message waits for the contact's mailbox instead of going directly.
- **Fix.** The media test checks the poster at level 2 Normal and its absence at level 2 Limited; the TLS test keeps
  the impostor's empty store, checks that nothing arrives while it answers, and brings the real server back (same key)
  for the message to arrive through it.
- **Verify.** `cargo test -p antenna-cli --test media --test mailbox_tls`.

## 2026-12-02 · A phone put a history summary into the sender's mailbox every 0.6 s while a file came in (`crates/antenna-core/src/mailbox/sync.rs` `Read`, D-199)
- **Symptom.** The night e2e (an iPhone simulator and a Mac node, trust 3, mailboxes on): the Mac's log showed
  "history summary from the mailbox" from the phone about every 0.6 s for 20 s, with nobody typing. On loopback
  `mailbox_quiet::a_file_through_the_mailbox_is_answered_with_one_summary_not_one_per_piece`: 3 to 4 summaries for one
  2.5 MB file.
- **Cause.** The summary that answers reading (D-199) followed every read that took anything but a summary or a call
  step. A file through the mailbox (D-187) is 72 KB pieces, each its own blob and its own long-poll wake, so each
  piece read scheduled a summary 0.3 s later: one summary per max(0.3 s, the time between pieces) for the whole
  transfer. Each was a ratchet message and a blob in the sender's mailbox, and told the sender nothing new. Not a loop
  on the current code: with no file and no message the quiet tests count 0 summaries in 20 s (levels 2, 3, 2/3, and a
  phone added by link). a4d6974e (without the night fixes) has the same counting; there a `requested` phone refused
  the pieces for good, so the burst came once the phone was an ordinary contact, as in a by-code pair.
- **Fix.** `mailbox::sync::Read` classifies each blob taken: only a history message new to this side owes the summary;
  a repeated one only when the last summary did not count every message of the contact this side has (so copies put
  again for a gap cannot ping-pong with the summaries asking for them); pieces, group items, summaries and call steps
  never. `mailbox_fetch`'s `received` count is unchanged.
- **Verify.** `cargo test -p antenna-cli --test mailbox_quiet` (5 tests; the file test prints the count, 1) and
  `cargo test -p antenna-core --lib mailbox::sync`.

## 2026-12-02 · Texts to an agent added by `@name` never reached it (`crates/antenna-core/src/contacts/inbox.rs`, D-206)
- **Symptom.** A phone added an agent by `@name`; the agent's node (a service node) accepted at once, its link was
  active with both copies of the history equal, and none of the texts written to it showed in the agent's inbox.
- **Cause.** The texts a request through the inbox carries (PROTOCOL §29.8) are kept apart from the history on the
  person's side, shown only to the owner's `requests open` and in the owner's chat; an agent reads the history, so it
  never saw them. On the adder's side a text sealed for the inbox but not yet put when the answer arrived was deleted
  with the request's items and shown `delivered`. The suspected loss of the answer in the phone's spool was not it:
  the extension path completes the add in a live test.
- **Fix.** The adder sends what the request carried again as the link's own messages when the link is made; the
  person's node drops the carried copy when the message arrives. A pending request with no answer goes again, and an
  accepted one is answered again.
- **Verify.** `cargo test -p antenna-cli --test first_message` (`every_text_to_an_agent_added_by_name_reaches_it`,
  `a_lost_answer_heals_by_itself`, the extension and offline cases).

## 2026-12-02 · A request put again was refused as "proof already used" (`crates/antenna-server/src/pow.rs`, D-206)
- **Symptom.** A pending contact putting its request again got `pow` from the server every time.
- **Cause.** The server remembers the hash of every `iput` body per proof window and refuses the same bytes twice;
  the same sealed blob is the same body.
- **Fix.** The item is sealed again under a fresh outer salt before it goes again (`async_again`).
- **Verify.** `cargo test -p antenna-cli --test first_message a_lost_answer_heals_by_itself`.

## 2026-12-02 · A lost `accepted` no longer kept a link joiner `requested` in the tests (`crates/antenna-cli/tests/file_mailbox.rs`, D-206)
- **Symptom.** After `link` invites began adding the contact at once (D-206), a test whose inviter runs with
  `--test-pairing-tamper drop_accepted` expected the joiner's `join` answer to say `requested`; it said `active`.
- **Cause.** The inviter is an ordinary contact from the pairing on, so with its mailbox on it announces the mailbox at
  once; the joiner takes any message from the contact as its acceptance (D-171, later 2026-12-02), well within the
  5 seconds the `join` answer waits for `accepted`. Nothing is wrong: the rule did its job.
- **Fix.** Such tests wait for the joiner's contact to turn `active` instead of asserting a `requested` answer.
- **Verify.** `cargo test -p antenna-cli --test file_mailbox what_the_contact_sends_before_its_acceptance_arrives_reaches_the_phone`
  and `--test server_first a_contacts_photo_comes_in_even_when_its_accept_never_arrives`.

## 2026-12-02 · `call_ring` tests timed out waiting for both links to sleep, one test a run (`crates/antenna-cli/tests/call_ring.rs`)

- **Symptom.** On the loaded build Mac, one `call_ring` test per run failed in its setup, a different one each time
  (`with_both_apps_open_a_call_connects_although_the_links_sleep`, then
  `with_sleeping_links_a_text_and_a_call_arrive_within_a_second_or_two`): `call_ring.rs:112: timed out waiting for both
  links to sleep`. alice's link stayed awake for the whole 30 s; bob's node did nothing after its `closeness` change.
- **Cause.** A link at levels 1–2 sleeps only once no `control` message of its side waits in its queue
  (`reachable_by_mailbox`), and through the mailboxes such a message (the mailbox announcement, a closeness bit, a name)
  leaves the queue only when the contact proves it has it: a message of the contact that names it as a parent, or the
  contact's history summary, which goes after the contact reads this side's messages from its mailbox (D-199). Whether
  a `control` message was still queued when the setup ended depended on timing (which copies went directly while the
  pairing connection was up, whether the contact wrote or read after it), and nothing in the test wrote afterwards:
  the setup waited a fixed 30 s for a state nothing would bring. The first fix (the contact of the awake side writes
  again) helps only while that message is still the awake side's latest; one written after it (alice's `hello`) hides
  it from the parents path. Two smaller races in the same file: the subscription helper returned
  before the daemon had subscribed (an event could be emitted before it listened), and a read timeout dropped the part
  of a line read so far. The latency assertions also counted a password login and a CLI start of the test.
- **Fix.** The settle helper waits on the state with a bound that only a broken setup reaches (120 s, early exit); while
  a link stays awake past the idle close, each side writes once (the awake side's text makes the contact answer with a
  summary that counts everything before it; the contact's text names the awake side's latest message) and the helper
  waits until both texts arrived before it looks again. `Sub::open` returns after the daemon's `subscribed` event and
  keeps a partly read line; latencies are taken over a held owner session (`Ctl`), so they measure the step: text to
  the first tick < 2 s, to the contact < 3 s, `call_start` to the contact's ring < 3 s (10–45 ms measured on loopback).
- **Verify.** `cargo test -p antenna-cli --test call_ring` five times in a row (each prints `MEASURE links asleep after
  … ms, N round(s) of writes`).

## 2026-12-02 · After the release at expiry, a link's file store could still hold byte-range locks in the data folder (`0xdead10cc`, follow-up) (`files.rs`, `node/park.rs`, `crates/antenna-mobile`, D-164)
- **Symptom.** None seen yet on a device; found by reading the release path after the fix above. The same ending as
  above (`0xdead10cc`) would follow on a phone that sent or received a photo in the session, when the park had not
  finished by the background task's expiry.
- **Cause.** The release closed the SQLCipher connection, but the core holds one more kind of lock in the data folder:
  each link's file store (`<data>/quarantine/<link>/blobs/blobs.db`) is an iroh-blobs database on redb, which keeps
  file locks on its file for as long as it is open (redb 4.3 `file_backend/optimized.rs` and `range_lock.rs`:
  `flock` on the whole file and `fcntl` `F_OFD_SETLK` byte ranges, on Linux and Apple platforms alike). A store opens on first use (a photo's pieces put into the mailbox by the park's
  flush, D-187; a download; a preview) and closed only in `Session::shutdown`, after every link's endpoint has stopped.
  1. A park that could not finish within the release's 1.5 s (the expiry came while it was stopping the links) never
     reached that close: the release closed the database under it, and the stores stayed open.
  2. `Files::store` did not know the session had closed: a task still at work (a piece on its way, a download) could
     open a store again after `Files::shutdown`, and nothing closed that one.
  The database itself cannot be the problem in either case: every transaction is taken under the session's `Db` mutex
  (no guard across an `.await`, `clippy::await_holding_lock`), `Db::close` takes the same mutex, and nothing but an
  owner unlock or a resume opens the database file (`open_session`).
- **Fix.** `Files` has a `closed` flag: `shutdown` sets it under the stores' mutex, waits for a store that is still
  opening and closes it, and `store` refuses (`locked`) from then on, asked again inside the cell's init so an open
  that raced the shutdown opens nothing. The node keeps a weak reference to the open session's `Files` (as it does for
  the database) and `Node::close_files_now` closes them without the node's state; `Core::release_now` calls it after
  the park attempt, whatever the park reached, within 0.5 s.
- **Verify.** `cargo test -p antenna-core --lib node::park::tests` (a store is open, the node's state is held as by a
  park that cannot finish: after `close_files_now` nothing under `quarantine/` is open, and a store asked for again is
  refused without opening; negative controls: `close_files_now` doing nothing leaves `blobs.db` open, `store` without
  the flag opens a new one); `cargo test -p antenna-mobile --lib`. On a device: send a photo, leave the app at once,
  and look for `0xdead10cc` in the Support crash reports over a few nights.

## 2026-12-02 · The Agents tab asked the core for the catalog at every app start (`apps/antenna_desktop/lib/ui/agents/agents_tab.dart`, D-205)
- **Symptom.** In the first build of the tab, every phone test's fake daemon saw an `agent_catalog` call right after
  unlock, though nobody had opened Agents.
- **Cause.** The phone's tab bar keeps every tab built in an `IndexedStack`, so a tab's `initState` runs at start, not
  when the tab is opened.
- **Fix.** `AgentsTab(active: _tab == 1)`: the catalog is asked for only when the tab is on screen, and again each
  time it is opened (the core answers from its 10-minute copy).
- **Operator side.** An agent missing from the tab: `antenna agents catalog` on a node shows what its directory
  serves; the server logs `catalog: not taken (…)` when an edit of the file did not pass the checks (the last good
  copy stays served).

## 2026-12-02 · A LiveKit client's publisher never connected: candidates before the offer, and the subscriber's offer on the wrong connection (`tools/sfu-check`, D-210)
- **Symptom.** In `sfu-check`, the publishing participant's peer connection stayed at `checking`/`connecting` and
  timed out; LiveKit logged `dropping candidate with ufrag … because it doesn't match the current ufrags` on its
  `PUBLISHER` transport, and the client's ICE agent said `Failed to ping without candidate pairs`.
- **Cause.** Two things. The client trickled its ICE candidates as soon as `SetLocalDescription` produced them, before
  its offer had gone out, so the SFU matched them against no description and dropped them. And LiveKit (subscriber
  primary) also offers each participant its subscriber connection; the client answered that offer on its publisher
  connection, which replaced the publisher's remote description.
- **Fix.** Hold this side's candidates until its SDP is sent (`participant.sendDescription`), keep candidates by the
  `target` of each trickle (`PUBLISHER` or `SUBSCRIBER`), and answer offers only on the subscriber connection. The app's
  client must do the same.
- **How to verify.** `sfu-check forward --url ws://127.0.0.1:<port> …` against a local LiveKit: `PASS` with 99 of 100
  frames forwarded (the first goes before the subscriber's connection is up).

## 2026-12-02 · A call's VoIP push to a swiped-away app finds no Dart side (`apps/antenna_desktop/ios/Runner/AppDelegate.swift`, D-209)
- **Symptom (by reading the engine, not yet seen on a device).** With the UIScene lifecycle, a launch in the
  background (a VoIP push to an app that was swiped away) connects no scene; the Flutter engine starts only when the
  storyboard's `FlutterViewController` loads its view (`viewDidLoad` runs the Dart entry point), so no Dart side, no
  node and no call flow would run, and an answer from the lock screen could not connect.
- **Cause.** Flutter's implicit engine belongs to the scene's screen (`FlutterViewController.mm` `sharedSetup`,
  `viewDidLoad`); the app delegate's launch engine exists only for plugins registered through it.
- **Fix.** On a VoIP push with no engine attached, `AppDelegate.bootInBackground` makes the storyboard's initial screen
  and loads its view, so the engine and the Dart side run; the channels and plugins attach to that engine once
  (`didInitializeImplicitFlutterEngine` ignores a second engine), and `SceneDelegate` puts that screen into the window
  when the scene connects, so the storyboard's own new screen never starts a second Dart side.
- **Verify.** A TestFlight build: swipe the app away, lock the phone, call it; the device log shows `antenna: the
  Flutter screen starts in the background for a call`, the call takes the caller's name and an answer connects; then
  open the app: one screen, no second node (`antenna calls:` lines from one process).

## 2026-12-02 · After a change of network a call came back only 16–27 s later, or not at all (`crates/antenna-core/src/mailbox/client.rs`, `mailbox/mod.rs`, `apps/antenna_desktop/lib/state/calls.dart`, D-201)

- **Symptom.** In `tests/call_reconnect.rs` (one side's network down for 3–25 s, then a new network), the call came
  back 16 s after the drop even when the network had been gone for 3 s, 22–27 s after a 25 s outage (3 s from the
  app's 30 s limit); with the app as it was (no read on the drop), 28.8 s after the drop, 1.2 s from the limit. The
  ICE restart's offer sat in the callee's mailbox: the callee's node read it 12 s after its network was back.
- **Cause.** Since D-201 the restart's offer and answer travel through the mailboxes, and the node's HTTP connections
  belonged to the old network. A socket on a path that is gone hears no reset: the long poll hung until its timeout
  (15 s plus the 25 s wait, counted from when it started), and a read the app asked for (`mailbox_fetch`) went out on
  a kept-alive connection of the same dead path and hung its 15 s too. The app did not ask at all when a call's path
  dropped.
- **Fix.** `mailbox_fetch` drops the kept-alive connections first (`Client::fresh_connections`), and so does any
  mailbox request that times out; the app sends `mailbox_fetch` once per drop (`_readServersAgain`). The callee's
  call is back about 0.3 s after its network is (4.1 s after a drop of a 3 s or 10 s outage; Pion's 5 s detection is
  the rest).
- **Verify.** `cargo test -p antenna-cli --test call_reconnect a_fetch_after_a_change_of_network_reads_on_fresh_connections`
  (no Go tool needed; the text comes within 0.2 s of `mailbox_fetch`; with the daemon before the fix nothing came in
  8 s); `CALLS_CHECK_BIN=… cargo test -p antenna-cli --test call_reconnect -- --ignored --test-threads 1` for the
  calls (`CALL_RECONNECT_NO_FETCH=1`: the app before the fix); `flutter test test/widget/calls_test.dart`.

## 2026-12-02 · A mailbox reader backed off up to a minute while a call waited for its ICE restart (`crates/antenna-core/src/mailbox/mod.rs` `read_server`)

- **Symptom.** During an outage the reader's failed polls doubled their pause (1, 2, 4, 8, 16 s…): after a 25 s outage
  the next read could come 10 s after the network was back, past the call's 30 s wait.
- **Cause.** One backoff for every reader, made for a server that is down, not for a phone whose network blinks.
- **Fix.** While a call runs (its steps come through the mailboxes, D-201) a failed reader waits at most 1 s
  (`CALL_READ_RETRY`); otherwise as before.
- **Verify.** `the_callee_on_a_new_network_after_25_s_comes_back` (back 19.1 s after the drop, the network back 25 s
  after the outage began, the drop seen about 6 s in).

## 2026-12-02 · ICE restarts piled up in the contact's mailbox (`apps/antenna_desktop/lib/state/calls.dart` `_restartIce`, `tools/calls-check/peer_reconnect.go`)

- **Symptom.** In the first runs of `tests/call_reconnect.rs` the caller sent a second restart 8 s after the first while
  the callee's network was still down; Pion refused it (`have-local-offer->SetLocal(offer)`), and the call came back
  only after the next round.
- **Cause.** The every-8-s restart assumed a lost offer or answer. Through the mailboxes neither is lost, only late:
  both offers reach the callee once its network is back, both are answered, and the answer to the first meets the
  second offer (libwebrtc takes it; the ICE credentials do not match, so the path stays down until yet another
  restart). The libwebrtc half is from JSEP, not measured on a phone.
- **Fix.** One restart at a time: the next goes 3 s after an answer that did not bring the path back
  (`callRestartAfterAnswer`; the restart offer may have been made while this side's network was down, with no
  candidates), or 8 s after an offer the node could not take.
- **Verify.** `flutter test test/widget/calls_test.dart` ("a path that drops mid-call"; negative control, seen failing
  once: without the `_restartUnanswered` check a third offer went while the second waited).

## 2026-12-02 · The caller's own node ended a call that the app was still reconnecting (`crates/antenna-core/src/node/call_ring.rs` `ANSWERED_RETRY_MS`)

- **Symptom.** Caller's network down for 27 s, ICE restart sent at the drop: 20 s later the caller's app got the call
  `ended` (`failed`) from its node, and the restart returned `network: no mailbox server took the call step`; the app's
  own wait (30 s) had 10 s left.
- **Cause.** A step of an answered call was tried again for 20 s, set "inside the app's 30 s". Inside is the wrong
  side: the node's tries start at the drop or later, so they ended before the app's wait and the node ended the call
  (`link_failed`) for the app.
- **Fix.** 35 s: past the app's wait, so the app decides; its hang-up stops the tries (`call_answered`).
- **Verify.** `the_caller_on_a_new_network_after_27_s_comes_back` in `tests/call_reconnect.rs` (back 26.2 s after the
  drop; negative control, seen failing once with 20 s).

## 2026-12-02 · A call's ring or its end sometimes went into the mailbox without a wake (`crates/antenna-core/src/linksync.rs` `write_one`)

- **Symptom.** `push::a_call_to_a_sleeping_phone_rings_with_a_voip_push_only_from_a_contact_who_may_ring` failed 1 in
  2 to 1 in 3 on the build Mac (never on the build server): no VoIP push for the call, or no wake for the caller's
  hang-up. The caller's log showed the copy in the contact's mailbox; the server's log showed no wake asked for it.
  On a phone: a closed iPhone that does not ring, or one that rings on after the caller hung up until CallKit's limit.
- **Cause.** The putter decides from the `call_rings` and `wakes` rows whether a copy asks the server to wake the
  phone (MAILBOX §6.4) or ring it (D-209). `send_call_ring` and `send_wake` wrote those rows after `append` committed,
  and `append` kicks the putter, so a fast putter took the message before its row existed and put it as a service
  message, with no wake.
- **Fix.** `write_one` records the ring or the wake in the transaction that queues the message; the callers no longer
  record it afterwards.
- **Verify.** The push test 12 times on the build Mac (before: failed in run 2 or 3 of each series); `push`,
  `call_ring`, `closeness`, `calls` on the build server.

## 2026-12-02 · LiveKit binds its media ports on every address, and primes a subscription with its own unencrypted frames (`packaging/sfu/`, D-210)
- **Symptom.** With `rtc.interfaces.includes: ["lo"]` and `bind_addresses: ["127.0.0.1"]`, LiveKit 1.13.11 still
  listened on UDP 7882 and TCP 7881 on every address of the host (`ss -lnup`); and a member of a group call received a
  few 75-byte VP8 frames outside the frame cryptor's layout, from nobody in the call.
- **Cause.** `bind_addresses` applies to the signalling port only, and `rtc.interfaces` only filters the candidates
  LiveKit announces (with only `lo` it also needs `enable_loopback_candidate: true`, or no candidate is left and
  publishers never connect). The 75-byte frames are LiveKit's own black 8×8 VP8 key frames, which it sends when a
  video subscription starts, also for a track announced as encrypted; they carry nothing of a participant.
- **Fix.** The host firewall decides who reaches the media ports (open UDP 7882 and TCP 7881, keep 7880 closed;
  packaging/sfu README §2); test setups bind nothing else (on the build server the firewall drops both from outside,
  checked from another machine). The receiver's cryptor drops the black frames (no key index, no tag); the rig counts
  them apart (`sfu_blank_frames`) and still fails on any other frame outside the layout.
- **How to verify.** `ss -lnup | grep 7882` shows every address; `tools/groupcall-rig/rig.py` reports
  `sfu_blank_frames` per receiver and `raw_without_cryptor_trailer: 0`.

## 2026-12-02 · New messages never showed as new on the phone's Chats list (`apps/antenna_desktop/lib/state/app_model.dart` `chatOnScreen`, `lib/ui/phone/phone_home.dart`)
- **Symptom.** On the iPhone a chat that got new messages had no count bubble on its row; the chat opened last never
  showed one.
- **Cause.** A message of the selected chat was marked read as it came (`handleEvent`). On a narrow phone Back closes
  the chat's page but leaves it selected (`selectedLinkId`), so every later message of the chat opened last was read at
  once, and its count went to zero before the list could show it. The same for a chat or a group left open behind
  another app.
- **Fix.** A message is read at once only while its chat is on screen: selected, its page open on a narrow phone
  (`conversationShown`, kept by `PhoneHome`), and on a phone the app in front (`appInFront`). Otherwise it is counted;
  the open chat that is seen again reads it (`chatSeen` now takes the daemon's reply, `groupSeen` marks the group, and
  both ask for a frame on resume so the report is not left waiting). `test/widget/phone_unread_test.dart`.

## 2026-12-02 · A reaction to a photo showed nowhere (`apps/antenna_desktop/lib/ui/chat/chat_view.dart` albums, `lib/ui/chat/reactions.dart` `installPictureReactions`)
- **Symptom.** On the iPhone a like under a photo appeared nowhere, on either side.
- **Cause.** Two paths lost it without a word. Photos sent one after another are one album (D-UI-46), and the album row
  drew no reactions at all: the reaction went out, both daemons kept it, and neither chat showed it. And a long press on
  a photo in a group opened the reaction bar too, though groups have no reactions yet: the reaction went to the
  member's one-to-one link, where no such message is, and the daemon refused it.
- **Fix.** Under an album, one line of pills per photo that has reactions (each photo is its own message). The photo's
  long press offers reactions only for a photo of the link's own chat; a group's photo keeps its own menu.
  `test/widget/reactions_test.dart`.
- **The daemon's part, fixed by D-211.** `react` refused with `forbidden` ("needs an update") whenever the cached feature
  list of the contact lacked `react/0`; the list was renewed only on a direct connection (`features` exchange,
  PROTOCOL §21), and under server only (D-189) links almost never connect, so a contact paired before reactions
  (2026-12-01) stayed refused though both ran a build with reactions. The same held for every feature added after
  pairing (group calls among them). Fix: each node puts its own list into the contact's mailbox whenever the contact has
  not got the current one (`mailbox/first.rs` `mbx_tell_features`, `linksync.rs` `MbxFeatures`); the receiver takes it as
  an exchange. Verify: `cargo test -p antenna-cli --test mailbox
  an_update_reaches_the_contact_through_the_mailbox_without_a_connection` (the two are never up together after the
  update; negative control, seen failing: the receiver ignores the list), and on a sleeping phone `cargo test -p
  antenna-cli --test extension a_contacts_new_features_wait_on_a_sleeping_phone_for_the_app` (the extension leaves the
  list for the app and still shows the text behind it). The class is in `docs/CHECKLIST.md`.

## 2026-12-03 · A chat took one photo per pick (`apps/antenna_desktop/lib/ui/files/file_actions.dart` `pickAndAttach`, `lib/ui/phone/media_chooser.dart` `pickMany`)
- **Symptom.** On the iPhone, "+" → Photos in a one-to-one chat closed the picker after the first photo; each further
  photo needed the picker again (T-22).
- **Cause.** The chat's attach went through `PhoneMediaChooser.pick`, the one-photo picker (`pickMedia`, D-159). Only a
  group's photos used the several-photo picker (`pickMediaMany`, D-172).
- **Fix.** The chat's Photos and the Chats camera capsule's library pick many at once: `PhoneMediaChooser.pickMany` asks
  `pickMediaMany` (up to 30, in the order picked) under the same guard as one pick (a second tap joins the pick under
  way, an unanswered pick is let go after `pickTimeout`, a failed one is "nothing picked"); an app built without it picks
  one. The picked files wait in the composer in that order, and Send shares them one after another, so the contact sees
  one album. Groups and notes go through the same guard now. `test/widget/phone_media_test.dart`,
  `test/widget/phone_camera_test.dart`.

## 2026-12-03 · A sent voice message vanished from the sender's own chat (`apps/antenna_desktop/lib/state/files.dart` `refreshFiles`)
- **Symptom.** On the iPhone a voice message sent to Support (or to an agent's chat) went to the contact, but the
  sender's own chat no longer showed it: only the reply. It came back later, for example while attaching photos.
- **Cause.** The node's `files_pending` lists only the files it received (its quarantine, CONTROL §14), never the ones
  it sent. A sent file is in the window's `files` only from its `share_file` reply; the chat finds it there by its offer
  message (`fileByMessage`), and a card from the history line (`historyFileFrom`) stands in only when that line was read
  while the file was unknown. When the reply came before the offer's event, no card was made; the next
  `refreshFiles` (the app back from the background, `_resync`, `lagged`, a group's file) cleared `files`, and the offer
  row drew nothing (`chat_view.dart`, `e.isFile`). A later history read with the file gone made the card, so it came
  back. Any sent file was exposed (photos too), voice messages were where it was seen.
- **Fix.** `refreshFiles` keeps the sent files this window knows; a file the daemon lists still replaces its entry. The
  fake daemon's `shareAsNode` now answers `share_file` as the node does (a `kind: file` history line with the send's
  address, the reply's `message_id`, `files_pending` without sent files). `test/widget/voice_messages_test.dart`, group
  "a sent voice message stays in the chat (T-23)": a person's chat and an agent's chat, on the phone (seen failing
  before the fix: the bubble was gone after `afterResume`).

## 2026-12-03 · A voice message read "file: voice-….m4a (… bytes, …)" on the Chats list (`apps/antenna_desktop/lib/ui/home/contact_list.dart` `fileWords`)
- **Symptom.** On the iPhone the Chats row of a chat whose last message was a voice message read "You: file:
  voice-20261203-124446.m4a (105553 bytes, audio/mp4, blake3 …)" (T-25).
- **Cause.** The row said a file only by its name ("file <name>"), and only when the window knew the file; a sent file
  the window had lost (T-23) left the daemon's history line itself, which is never meant for people.
- **Fix.** The row says what the file is, as a messenger does: "Voice message 0:07" (its length when known), "Photo",
  "Video", any other file by its name. A file the window knows only by its history line is read from that line
  (`fileLinePattern`, the same as the stand-in cards). `test/widget/chat_row_words_test.dart`.

## 2026-12-03 · A message notification showed Antenna's logo, not the person who wrote (`apps/antenna_desktop/ios/AntennaNotify/NotificationService.swift` `AntennaSender`, `crates/antenna-core/src/extension.rs` `attach_picture`)
- **Symptom.** On the iPhone a message from a family member showed Antenna's icon and "Antenna" first, then her name
  and the text. iMessage, Signal and WhatsApp show the sender's picture large, the app's icon small in its corner, and
  the sender's name as the title (T-24).
- **Cause.** The Notification Service Extension handed back a plain notification: its title was the contact's name,
  but iOS draws a sender's picture only for a communication notification, one updated from an `INSendMessageIntent`.
  The core's notices carried no picture either, and the app lacked the entitlement iOS requires for the update.
- **Fix.** A notice that names its contact carries their picture (`Notice::picture`): the id of the checked photo,
  whose JPEG comes once in the report's `pictures` (base64), or a drawn picture's id the extension reads from the app's
  Flutter assets. No name (the owner's choice, D-184), no picture; a photo only after the app's check and from trust
  level 2. The extension builds an `INSendMessageIntent` from an `INPerson` (name, `INImage`, the thread as handle and
  conversation), hands back `content.updating(from:)` and donates the incoming interaction; if iOS refuses (no
  entitlement), the plain content goes back, as before. `ANTENNA_COMMUNICATION=1 ios/archive.sh` signs the app with
  `com.apple.developer.usernotifications.communication`, once the App ID has the "Communication Notifications"
  capability and the App Store profile was made after it (an entitlement the profile lacks breaks the export). The
  app's `NSUserActivityTypes` and the extension's `IntentsSupported` list `INSendMessageIntent`. MAILBOX §19.2.
  `extension::tests::a_notice_that_names_the_contact_carries_their_picture_once` (seen failing with the name check
  removed: "show nothing" still sent the photo), `pictures::tests::a_notification_gets_the_checked_photo_or_the_drawn_id_and_never_the_sent_bytes`
  (seen failing without the state check and without the trust check), `antenna-mobile`
  `ffi::tests::the_report_carries_a_photo_once_and_a_drawn_id_per_notice`.

## 2026-12-03 · Photos being sent showed as file rows with "Cancel sending", and broke their album (`apps/antenna_desktop/lib/host/sent_previews.dart` `_ensureDir`, `lib/state/files.dart` `sendStaged`, `lib/ui/chat/chat_view.dart` `buildTimeline`)
- **Symptom.** On the iPhone, four photos picked at once and sent in a one-to-one chat (T-26): while they went, the
  chat showed "IMG_3393.jpeg 365 KB · Cancel sending" (a file icon and ⋯), then one photo as a picture, then
  "IMG_3394.png 4.7 MB · Cancel sending" and "IMG_3392.png 4.5 MB · Cancel sending"; they stayed rows once sent.
  Every messenger shows the photos as one album the moment Send is tapped, each with a sending mark.
- **Cause.** Two things. (1) A sent JPEG or PNG is a picture on the sender's side only through the window's preview
  copy (`SentPreviews`, TROUBLESHOOTING "The sender's own image"), and its folder was set to 0700 with
  `Process.runSync('/bin/chmod')`, which iOS refuses ("Starting new processes is not supported", the same trap as
  `OutgoingStaging` on 2026-12-02): `store` failed, no photo sent from the iPhone ever had a preview, and
  `fileLookOf` drew each one as a compact row, "Cancel sending" under it while its offer was not delivered. Only a
  HEIC kept its picture, shown from the original by the OS (`cameraOriginalOf`): the one picture in the report. A
  picture over `SentPreviews.maxInput` (32 MiB) never had a preview on any platform. (2) Until the daemon answered
  `share_file`, the photos were chips in the composer and nothing in the chat; each one appeared only as its reply
  and its offer came, one after another. The order was kept (the picker returns the picked order, `sendStaged` sends
  in it).
- **Fix.** No chmod on a phone (`isPhoneOs`, now shared with `OutgoingStaging`). Send takes the photos out of the
  composer into the chat at once (`StagedAttachment.inChat`, `FilesMixin.takeIntoChat`, also before a parked core is
  waited for): the chat's last album holds the pictures already sent and then the ones still going (`sendingIn`,
  `ChatAlbum.sending`, `SendingTile`: the picture from the staged copy, a ring while it goes, a ring with ✕ while it
  waits its turn, which takes it out; a red mark with Retry and Remove and the reason across its foot, when it did
  not go; a camera photo is decoded by the OS, `MediaShow`). A sent photo stays at the album's end until its offer is in the chat, so nothing blinks between the reply and
  the event; an offer whose reply has not come yet does not part the album. A send that needs approval goes back to
  the composer ("Approve and send"). Cancel sending on a sent photo stays in its long press → ⋯. The preview copy is
  rebuilt while the daemon hashes (started with the send, stored under the file and message IDs on the reply); a
  picture over `maxInput` (up to `maxFileInput`, 256 MiB) is read by the engine from its file
  (`rebuildImagePreviewFromFile`, `ImmutableBuffer.fromFilePath`), and its staged copy is released once read.
  `test/widget/sending_album_test.dart` (seen failing before the fix: no album right after Send),
  `phone_media_test.dart` (a smaller copy that cannot be made: the photo's tile says why),
  `test/host/sent_previews_test.dart` "on a phone the folder is made without chmod" (seen failing: the folder was set
  to 0700) and "a picture larger than the window reads … gets its preview from its file". A test fixture note: a PNG
  made large by one huge ancillary chunk takes the engine over a minute to read its header; `storedPng` (IDAT stored
  without compression) is the realistic large PNG.

## 2026-12-03 · Sent photos were still file rows on the phone, one pick broke into pieces, and a chat's photos would not open (`apps/antenna_desktop/lib/host/sent_previews.dart` `forEnv`, `lib/ui/chat/chat_media.dart` `fileLookOf`, `lib/state/media.dart`)
- **Symptom.** On the iPhone, after the fix above (T-27): four photos picked at once showed as one photo alone, a
  2.9 MB PNG as a file row with "Cancel sending", and two as an album. Of several photos sent together, the fourth
  reached the receiver as a file name between pictures. The sender saw her own photos partly as pictures, partly as
  file names; in the Support chat, where most of her photos went, none opened.
- **Cause.** Three, in the window's logic. (1) The sent previews' folder had no phone branch: `SentPreviews.forEnv`
  gave `$HOME/.cache/antenna/sent-previews`, and on the iPhone `$HOME` is the app container's root, where the app may
  not create folders (only `Documents`, `Library` and `tmp` are its own; the composer's copies and voice messages had
  already moved for this reason). Every sent JPEG or PNG lost its preview, and a camera photo kept its picture only
  while the picker's copy lived. (2) Whether a photo was a picture or a row was decided in several places and by
  several rules: a name regex for the composer, `mime.startsWith('image/')` for the bubble, the sender's type for
  groups and notes, and `fileLookOf` made a sent photo without a preview copy, or a received camera photo not yet
  saved or held by its gate (D-165), a file row; a row parts an album, since only pictures join one. (3) The viewer's
  "couldn't show" state had no gestures, and the album's tile for a photo it could not show was the file's name.
- **Fix.** One classifier, `lib/state/media.dart` (`sniffMedia` by the first bytes for the owner's own files,
  `mediaClassOf` by the type a check found in a chat's file), used by every chat; a photo is a picture tile on both
  sides whatever the state of its picture, and a tile with nothing it may show is a placeholder (`PhotoPlaceholder`)
  that opens the viewer, or downloads a photo waiting for the owner's tap (D-174); the gates are unchanged. The phone
  keeps sent previews in the app's folder (`SentPreviews.forPhone`, set by `main_phone.dart`; `forEnv` defaults to
  `Library/Application Support` on a phone); a preview the disk refuses is held in memory for the session; a camera
  photo's preview is made through the OS at send time; a staged copy is deleted only once its preview is made; an
  older sent photo is rebuilt from the owner's file while it is there. One pick is one album up to the picker's 30
  (`albumMax`), in groups (`ChatAlbum.items`) and Note to Self as well, with the one viewer; the viewer's empty state
  swipes and closes; Copy image is not offered on a phone and no image action starts a process there.
- **Verify.** `test/widget/gallery_test.dart`: twelve photos of every kind (three HEIC, three PNG, one with no
  extension, three JPEG, one `.JFIF`, a WebP, a GIF, a screenshot) are one album of twelve on the sender in a person's
  chat, Support and an agent's chat, and on the receiver in a person's chat and Support; each opens in the viewer and
  a swipe up or down closes it; photos sent while the previews' folder cannot be written stay pictures; an older photo
  typed only by the sender, or with no safe preview, is a photo tile; a group's and Note to Self's photos are one
  album. `test/widget/media_classifier_guard_test.dart`: no type check outside the classifier, no process on phone
  code, the phone's previews folder inside `Library`, the classifier by bytes. Both were seen failing on the code
  before the fix (see the commit).

## 2026-12-03 · A message in the family group showed "Antenna" and "New message" on the iPhone, never who wrote what (`crates/antenna-core/src/linksync.rs` `MbxGroup`, `crates/antenna-core/src/groups_peek.rs`, D-164, D-177, D-212)
- **Symptom.** A message from a family member in the group "Family" woke the sleeping iPhone with the app's name and
  logo and "New message"; a one-to-one message from the same person showed her name and the text.
- **Cause.** The Notification Service Extension commits only a one-to-one text; a group item from the mailbox was
  rolled back and left for the app with nothing to show (`Received::deferred(None)` in the `MbxGroup` branch of
  `receive_deliver_via`), so the run had no notice and the extension handed back the push's own alert (`loc-key`
  `NEW_MESSAGE`, no title: iOS shows the app's name).
- **Fix.** In the extension, the group item's frame is applied inside a SQLite savepoint that is always rolled back
  (`groups::peek::item`): the author, the group's name and the text or the kind of file are read, and the MLS state,
  the stored message, the held frames and the outbox stay as they were, so the app still processes the frame in the
  contact's order when it opens. The notice says "Anna in Family" (the group's name alone for a member who is not a
  contact), the text, the group's thread (`thread_of` over the group ID); the Swift and Android titles compose it
  (`NOTIFY_IN_GROUP`, `notifyInGroup`).
- **Verify.** `antenna-cli` `--test extension a_group_message_on_a_sleeping_phone_says_who_wrote_what_and_where`
  (seen failing with the branch giving nothing, as before), `antenna-core` `groups::peek::tests` (seen failing with
  the savepoint's rollback removed: the message was kept and the app's delivery was a duplicate).

## 2026-12-03 · A read mark or a rename in a group woke the iPhone with "New message" (`crates/antenna-core/src/extension.rs` `Report::quiet`, D-177, D-212)
- **Symptom.** Reading a message in the group, renaming it or a member leaving showed every other member's iPhone a
  notification "New message" under the app's name.
- **Cause.** Every group frame goes into the members' mailboxes with the server's wake (`group_put` asks for one: the
  sender cannot tell a message from a read mark once the frame is encrypted), and an extension run with no notice
  hands back the push's own text.
- **Fix.** The peek tells them apart: a read mark, a rename, a role, a membership change, a call's join or leave, a
  frame already processed, or a message of a group the owner muted or blocked counts in `quiet`; a run with only those
  hands back an empty notification, which iOS does not show (as for a blocked contact's messages).
- **Verify.** `groups::peek::tests::a_read_mark_and_a_muted_group_are_quiet_and_a_file_says_what_it_is`,
  `extension::tests::every_notice_kind_in_every_chat_says_who_and_what` (the quiet and the "show nothing" rows).

## 2026-12-03 · A voice message's notification said "File" while the chat list said "Voice message" (`apps/antenna_desktop/lib/ui/message_words.dart`, `crates/antenna-core/src/linksync.rs` `Glance::of_file`)
- **Symptom.** A voice message notified "File" on the iPhone and on Android; the chat list's row said "Voice message
  0:07". A JPEG photo was "Photo" in the notification and "file IMG_1.jpg" in the row.
- **Cause.** The words for a message's kind were built in four places: the core's notice kinds (no voice), the
  extension's `AntennaNotices.content`, Android's `_glance` and the app's own `noticeGlance` (by the file name's
  extension), and the row's `fileWords` (photos only by the camera's types).
- **Fix.** One rule for the kind (`Glance::of_file` in the core, `fileKind` in the app: the voice type `audio/mp4` is a
  voice message, any `image/` a photo, any `video/` a video, else the file by its name) and one source for the words
  (`message_words.dart` `kindWords`, used by the row, Android's notices and the app's own; the iPhone's
  `Localizable.strings` carry the same words: `NOTIFY_VOICE`, `NOTIFY_FILE_NAMED`). A group's voice message carries its
  length ("Voice message 0:07"); a one-to-one offer does not say it, so it shows without.
- **Verify.** `test/widget/message_words_test.dart` (the row's words and every notice kind's body are the same; the
  iPhone strings of every language in the Runner and the extension equal the app's), `chat_row_words_test.dart`.

## 2026-12-03 · A message in the seconds after leaving the app showed only "New message" (`crates/antenna-core/src/extension.rs` `lock_within`, D-164)
- **Symptom.** A message that came right after the person left Antenna notified "New message" under the app's name.
- **Cause.** The app holds the data folder until it has parked, and the park first puts what was just sent into the
  contacts' mailboxes (up to 15 s); the extension tried the folder's lock once and gave up (`Busy`).
- **Fix.** The extension waits for the lock up to `Config::lock_wait` (half its time, at most 10 s, `antenna_nse_run`),
  then does its work in what is left of its 20 s.
- **Verify.** `extension::tests::the_extension_waits_for_the_app_to_give_the_folder_up`.

## 2026-12-03 · A photo in the viewer "hung": a swipe sideways did not page, a swipe down did not close, until the second or third try (`apps/antenna_desktop/lib/ui/files/image_viewer.dart`)
- **Symptom.** On the iPhone a swipe to the next photo or down to close often did nothing; the picture stayed, and
  the same swipe worked on the second or third try. Paging through camera photos stalled on each page.
- **Cause.** The viewer ran its own gesture engine on the zoom's one scale recognizer (`InteractiveViewer`
  `onInteractionUpdate`/`End`), and it lost gestures three ways. (1) The first move with any sideways part (every real
  thumb drifts) inserted the neighbouring photo at the front of an unkeyed `Stack`; the element of the picture under
  the finger was reused for the neighbour, the zoom's recognizer was disposed mid-gesture and the swipe ended without
  an end, so neither paging nor closing happened; the next try found the tree stable. (2) A swipe during the settle
  animation was dropped (`_settle.isAnimating`). (3) The neighbour was read and decoded only when a swipe began, at
  full size, and again after the page changed. A one-finger flick's velocity was not the problem: it arrived intact.
  A related trap for the rewrite: the zoom's scale recognizer sits deeper than a pager and sees each move first, so
  one fast move past its pan slop wins it the gesture although panning is off at rest.
- **Fix.** The framework's own components: a `PageView` pages (the platform's spring; a flick goes to the next page
  in its direction, and a flick during a page's animation goes one past that animation's page), a vertical drag
  recognizer closes on distance or fling velocity, up or down, and springs back otherwise, an `InteractiveViewer`
  zooms; zoomed in, paging and closing are off and a drag pans. At rest the zoom's pan slop is raised through the
  framework's gesture settings (`DeviceGestureSettings`), so a one-finger move always belongs to the swipes; a pinch
  is decided by the fingers' span. Pictures decode at the screen's size (`ResizeImage`), the neighbours ahead of time;
  only zooming in decodes the whole picture. A tap on a phone shows or hides the bars.
- **Verify.** `test/widget/viewer_gestures_test.dart`: a short fast flick pages either way and closes up or down, a
  slow drag past half a page pages, a slow short drag springs back, two flicks in a row page twice, a pull during the
  spring back closes, zoomed in a drag pans and does not page, a tap toggles the bars, the neighbours are decoded at
  screen size before any swipe. All ten failed on the viewer before the rewrite; `photo_gestures_test.dart`,
  `image_viewer_test.dart` and `gallery_test.dart` (every chat type opens the one viewer) pass unchanged.

## 2026-12-03 · Video messages (D-213): what to know about the camera, the texture, the audio session and the gestures (`apps/antenna_desktop/ios/Runner/AntennaVideoNote.swift`, `lib/state/circles.dart`, `lib/ui/chat/circle_bubble.dart`)
- **The capture session's blocking calls run on their own queue.** `startRunning`/`stopRunning` block until the camera
  is up or down; called on the queue that delivers the frames (the delegate queue) they can wait on themselves. The
  recorder keeps two queues: `antenna.videonote.session` (start, flip, stop) and `antenna.videonote` (frames, sound,
  the writer). A flip is one `beginConfiguration`/`commitConfiguration` that swaps the camera input; the writer goes
  on, and the new connection gets its rotation (90°, never mirrored) again in `orient()`.
- **The writer starts at the first frame**, not at `start`: `startSession(atSourceTime:)` with the first video frame's
  time; sound before it is dropped (an AAC packet before the session's start makes `finishWriting` fail). The limit
  (60 s) and an interruption (a call, the app sent to the background: `AVCaptureSession.wasInterruptedNotification`)
  finish the file by themselves and send `ended`; the window then shows the take to send, never a lost one.
- **The texture.** The live picture is the same 720 × 720 buffer the writer gets (Core Image cuts the centre square
  into an IOSurface pool); `copyPixelBuffer` hands the latest one out under a lock, `textureFrameAvailable` is called
  on the main thread. The window mirrors the preview for the front camera (`Transform.flip`); the file is never
  mirrored.
- **The audio session is ours while recording.** `automaticallyConfiguresApplicationAudioSession = false`; the channel
  sets play-and-record (`.videoRecording`) and gives it back with `notifyOthersOnDeactivation` after, as voice messages
  do. `video_player` (the players in the chat) sets the playback category once and is created with
  `mixWithOthers: true`, so a circle playing by itself, muted, never stops the person's music. A circle played with
  sound takes the session through voice messages' own code (`AntennaVoice` `takeAudio` = `activatePlayback`: other
  apps' audio pauses) and gives it back through the one `deactivate`, which leaves the category mixable again
  (`playback` + `mixWithOthers`) before `setActive(false, .notifyOthersOnDeactivation)`. A session with players
  running cannot be deactivated (iOS answers "busy" and stops them), so `CircleHub` pauses the muted circles for that
  moment and plays them on after. A new muted player re-adds `mixWithOthers` to the session (the plugin does it at
  creation): while a circle has the sound, the hub takes the session again after such a player opens.
  `deactivate` never runs while a video message is recorded (`AntennaVideoNote.isRecording`).
- **Seeking along the ring vs scrolling the list.** A `PanGestureRecognizer` needs twice the touch slop (36 px) before
  it wins, the list's vertical drag only 18: a finger moving down along the ring scrolled the chat. The ring's detector
  sits under a `MediaQuery` with `DeviceGestureSettings(touchSlop: 4)`, and a `ClipPath` (an annulus) limits it to the
  ring's band, so the middle stays the tap's and the rest of the list scrolls as before; the ring takes a drag only
  while that circle plays with sound.
- **The floating circle is a `Dismissible`:** it must leave the tree in the frame it is dismissed, so
  `CircleHub.stopSound` notifies before it awaits the player.
- **Visibility is measured, not assumed:** the chat's list keeps 50,000 px of rows built (`chat_view.dart`
  `scrollCacheExtent`), so a circle's widget existing says nothing about it being seen. Each circle checks, after each
  frame its list scrolled, whether half of it is inside the list's box (`CircleView._onScreen`); only those play.
- **A black disc at the end of a circle and in its poster (owner, 04.12; found on the rig iPhone):** every recorded
  circle began with 2–3 black frames (mean brightness 2 of 255) and then a dark climb (12–15, 29–38 at 0.2 s, 64 at
  1 s): the camera's start and its auto-exposure, which iOS does not report as `isAdjustingExposure`. The poster is
  the first frame, so it was black, and each loop and each restart showed it. Fix in the recorder: frames are not
  written while near black or while their brightness still climbs more than 15 % over three frames, for at most
  0.6 s (also after a flip); the file starts on a picture (measured: 43 of a steady 67). The file and its sound still
  start at the first frame: dropping the frames alone also cut the first 0.6 s of what was said (antenna-calls: a
  5 s hold gave 3.63 s instead of 4.30 s), so the first good picture is stamped at the file's start and covers the
  warm-up while the sound runs from the press. The file starts at the first sample of either kind (the microphone is
  usually up before the camera). Rig iPhone: a 5 s hold gives 4.24 s, a 4 s hold 3.37 s, both tracks from 0; the
  rest of the hold is the 250 ms tap-or-hold wait (`videoHoldDelay`) and the camera and microphone starting, as
  before the warm-up skip (4.30 s). Check a take with ffmpeg:
  `ffmpeg -ss 0 -i circle-….mp4 -frames:v 1 -vf scale=64:64,format=gray -f rawvideo -` and average the bytes.
- **The player's picture is black until it draws:** on the iPhone a `video_player` texture shows black after opening
  until its first frame, so the bubble keeps the circle's first frame over it until the player has moved past its
  start (`CircleHub.drawn`): just opened, back at its start after its end, a tap's restart. The take being looked at
  before it is sent keeps its player at its first frame after it ends (it was closed: a black circle).
- **The ring stepped ten times a second:** `video_player` reports its position every 100 ms. `CircleRing` glides at
  the screen's refresh from the last report, eases toward each new one, never runs back (ahead of a late report it
  waits), and runs at most 150 ms past a report. The record countdown uses the same ring. The rig's screen recorder
  takes about two frames a second, so the glide is checked in `circles_test.dart` (16 ms frames), not on the rig.

## 2026-12-03 · `0xdead10cc` again after a call's VoIP push woke the app in the background (`ios/Runner/AntennaPlatform.swift`, `ios/Runner/AntennaCalls.swift`, `lib/state/park.dart`, D-209)
- **Symptom.** The T-14 crash came back on a family iPhone after its fix: iOS ended the app in the background
  (RunningBoard, `SIGKILL`, the main thread idle in the run loop), with no steps in the report.
- **Cause.** A path that opens the core in the background was added after T-14 without its guard. A call's VoIP push
  (D-209) wakes an app that is already parked and suspended, so no "left the front" notification comes and no
  background task with a release at expiry stood. The push's read of the mailboxes ran under a task whose expiry only
  ended it. Then the Dart side reopened the node (`holdForCallPush`) and held it open until a 70 s Dart `Timer` ran
  out. Once the call was declined, missed or ended by CallKit, iOS suspended the app before that timer could run (it
  never runs in a suspended app). Nothing parked, and the database and the data folder's lock stayed open in the App
  Group. A call that ended within the 70 s did not park either, because the push's hold outlived it. A call whose audio
  kept the app awake past a guard's expiry left no guard behind once the audio stopped.
- **Fix.** One guard over every open of the core in the background (`AntennaPlatform.guardInBackground`), a background
  task whose expiry releases the core synchronously before iOS suspends the app (as in T-14). It is armed when the app
  leaves the front, when it is launched in the background, when anything resumes the core in the background, and when
  a call's audio ends. It ends only when a park finishes or the app comes back to the front. The push's own read gets
  the background time left minus 8 s at most, since it holds the data folder's lock. The push's hold ends as soon as
  no call is left: CallKit's last call gone (`callGone` event) or the app's call over. A call that needs the node (an
  answer, maybe from the lock screen) first opens a core released or parked meanwhile (`coreForCall`). The rule: in
  the background the app never relies on its own timers to give files up.
- **Verify.** `cargo test -p antenna-mobile --lib a_parked_node_gives_the_folder_up_and_comes_back_under_the_same_session`
  (a resume in the background followed by the expiry's release leaves nothing of the folder open, and the node opens
  again by itself); `flutter test test/widget/park_test.dart` (each way a call ends parks the node at once; a call
  opens a released core again); `test/widget/calls_test.dart` `an answer on a phone opens a released core again before
  it asks for anything`. The class is in `docs/CHECKLIST.md` under "Suspend, resume, sleep". On a device only: the
  absence of `0xdead10cc` in MetricKit after calls to a sleeping phone.

## 2026-12-03 · A HEIC photo picked into the composer was a file row, not a picture (`apps/antenna_desktop/lib/state/files.dart` `StagedAttachment.isImage`, `lib/ui/chat/attachments.dart`, `lib/ui/chat/chat_media.dart` `SendingTile`)
- **Symptom.** On the iPhone, a camera photo (HEIC) picked into the Support chat's composer showed as a file chip
  ("IMG_….heic 2.0 MB ×" with an image icon) instead of the picture; once sent, the album showed it as a picture.
- **Cause.** Several renderers decided for themselves what a photo thumbnail is. The composer and the sending tile did
  use the one classifier (`lib/state/media.dart`), but then took only one kind of photo:
  `StagedAttachment.isImage => media == MediaClass.picture` decided the composer's square (`_showsPicture`), the chip's
  thumbnail and the sending tile, and left out `MediaClass.cameraPhoto` (HEIC, HEIF, AVIF, which the OS decodes), while
  the album and the file card took both. The classifier guard did not catch it, since no MIME prefix or extension list
  was involved. The same split hid in more places: a picture over 32 MB was an icon in the composer, Note to Self drew
  a HEIC with the engine (a file line when it failed), the composer's and the notes' viewer read a HEIC's raw bytes,
  and the viewer's strip showed only photos the chat had already decoded.
- **Fix.** One photo thumbnail, `PhotoThumb` (`lib/ui/files/photo_thumb.dart`): `PhotoThumb.chat` for a chat's file
  (what `loadImageBytes` may show; the gates are unchanged) and `PhotoThumb.file` for the owner's own file (a picture
  decoded by the engine from the file, a camera photo or a picture too large to read whole by the OS's decoders),
  always decoded at the drawn size (`CoverImage`: the shorter side covers the box, never enlarged); nothing to show is
  a photo tile. The composer's square and chip, the sending tile, the album and single bubbles, Note to Self and the
  viewer's strip all use it; any `isPhoto` is a picture; `StagedAttachment.isImage` and the size limits are gone; the
  composer and Note to Self open the viewer through `ownPhotoViewerImage` (a camera photo's larger copy from the OS).
- **Verify.** `test/widget/photo_thumb_test.dart`: a HEIC, a PNG and a `.jfif` JPEG show decoded pixels (not a
  placeholder or a row) in the composer, on their way, in the album on the sender's and the receiver's side and in
  the viewer's strip, in a person's chat, Support (a HEIC from level 2 keeps the D-165 placeholder), a group and Note
  to Self; a picture too large to read whole is still a square, decoded small by the OS.
  `test/widget/media_classifier_guard_test.dart` fails on `MediaClass.picture`, `isImage` or a switch over image
  extensions outside the classifier and the thumbnail.

## 2026-12-03 · The phone's Settings was one long list of switches (`apps/antenna_desktop/lib/ui/phone/phone_settings.dart`, `lib/ui/settings/settings_page.dart`)
- **Symptom.** On the iPhone, Settings was my page followed by a dozen cards of switches and rows in one scroll:
  read receipts, what notifications show, offline delivery, photo quality, error reports, text size, the lock, the
  tour. A setting was found by scrolling, and every new one made the list longer.
- **Cause.** There was no structure behind Settings: each screen placed its settings by hand, the phone in
  `PhoneSettings._rows`, the computer in `SettingsPage._cards` with its own section list. The two lists did not match
  (read receipts and error reports had no switch on the computer at all, though the core and the window used them),
  and nothing checked that a setting was reachable, or reachable only once.
- **Fix.** One declarative tree, `lib/ui/settings/settings_tree.dart`: categories (Profile; Appearance, Chats,
  Notifications, Privacy, Network; the computer's Agents, Check, Advanced; Help and Invite friends) → items, each one
  card with its search words, a builder per surface and the condition it applies under. The phone draws my page and
  the categories as rows that open a page each (`pushSettingsCategory`, the iOS slide and edge swipe of every pushed
  page); the computer draws the same categories on its left and the cards on the right. A category with nothing in it
  is not shown. A switch both surfaces have is one widget (`SettingSwitch`) drawn per surface. The tour started from
  Help closes the pages over the chat list before it runs (`PhoneHome._onTour`).
- **Verify.** `test/widget/settings_tree_test.dart`: every key the old pages showed is on exactly one category page
  on each surface, the top level has no switches, each category opens and goes back (Back and the iOS edge swipe),
  and both surfaces draw exactly the tree with the shared settings under the same category.

## 2026-12-04 · Picked photos went straight into the chat: no look, no removing one, no crop or caption (`apps/antenna_desktop/lib/ui/files/file_actions.dart` `attachAll`, `lib/ui/send/send_review.dart`, `lib/state/send_review.dart`)
- **Symptom.** On the iPhone (T-29), photos picked in a chat were chips above the field and went on Send with no
  screen to look at them first: no way to see one large, take one out, crop, rotate or draw on it, add more, or write
  a caption that stays with them. A group's and Note to Self's photos went at once, without even the chips. Every
  reference messenger (Signal, Telegram, WhatsApp, iMessage) shows a pre-send screen: the photo large, ✕ and the
  recipient on top, a strip of the picked ones, edit tools, a caption and Send.
- **Cause.** There was no shared step between "picked" and "sent". Each way of attaching chose its own send: the
  composer's Photos, Camera, Files and paste staged chips; the share sheet and the Chats camera capsule staged chips
  too; a group's photos and the share sheet's group went through a confirmation dialog straight to `sendGroupMedia`;
  Note to Self's Photos and File to `sendNoteFiles`. A caption existed only as "text typed next to chips", drawn as a
  separate bubble after the album, and groups and notes had none.
- **Fix.** One screen, `SendReviewPage`, opened by one function, `openSendReview` (through `attachAll` for a
  contact's chat), for every way of attaching on the phone and every chat that takes files: library, camera, Files,
  share sheet, capsule, paste × a person's chat, Support, an agent's chat, a group, Note to Self (a message request
  takes no files). Its Send is one path, `sendReviewed`: the files in the order shown through the chat's own send
  (one album of up to 30, the security gates unchanged), then the caption as the text right after them, only once all
  of them went (a held photo leaves the caption in the chat's field; a group holds it until a failed photo is sent
  again or dismissed). Crop, rotate and drawing are drawn again by the engine into a PNG copy in the outgoing folder;
  the picked file is never written; ✕ and a photo taken out delete the copies. Every chat draws a text that follows
  photos from the same sender within two minutes under the album, as wide as it (`captionFollows`,
  `CaptionedMedia`), so the caption shows on both sides without a wire change: an older version shows it as the next
  message. The computer keeps its composer chips.
- **Verify.** `test/widget/send_review_test.dart`: each way × each chat opens the review and sends nothing before its
  Send; removing one of three sends two, in order, with the caption under the album; the receiver's album shows the
  caption and a text five minutes later stays a message of its own; ✕ after an edit sends nothing and leaves no copy;
  crop and rotate and drawing change only the sent copy; a group's and Note to Self's Send carry the caption. All
  were seen failing on the code before the fix. Frames `103_send_review`, `_dark`, `_ru`.

## 2026-12-04 · A long press on a message offered reactions and Copy, and nothing else anywhere (`apps/antenna_desktop/lib/ui/chat/reactions.dart` `showMessageMenu`, `lib/ui/groups/group_chat.dart`, T-30)
- **Symptom.** On the iPhone a long press on a text opened the reaction bar and Copy text; on a photo the bar and the
  file's menu; on a voice message or a file only the file's menu; in a group a text selected words and a photo had no
  reactions. There was no Reply, Forward, Edit, Delete for everyone, Select or swipe to reply in any chat, and part of
  a text could be selected only on a computer.
- **Cause.** Each kind of row grew its own gesture and menu: the bubble's `Reactable` built a menu with one item, the
  picture hook another, `FileContextMenu` the file's, and the group's text bubble was a bare `SelectableText`. Nothing
  said which actions a message has, so every new kind and every chat type decided again, and the protocol had no way
  to carry a reply, an edit, a deletion or a forward at all.
- **Fix.** One table, `lib/state/message_actions.dart` (message kind × chat type × mine or theirs × age → actions), and
  one row wrapper, `lib/ui/chat/message_row.dart` (`MessageRow`: the menu's scope, the swipe to reply on the
  framework's horizontal drag recognizer, selection mode's circle), used by the chat's and the group's timelines for
  texts, albums, photos, voice messages and files. Every gesture inside a row (the text's long press and right-click
  menu, a picture's long press, `FileContextMenu`) opens the same `showMessageActions` menu (`message_menu.dart`: the
  message lifted over the dimmed chat, the reaction bar where reactions exist, the table's actions, the file's own
  menu as its last row). The actions are `lib/state/message_ops.dart` over the daemon's `message_edit`,
  `message_delete`, `forward` and `reply_to` (CONTROL §49, D-215); the marks (quote, Forwarded, edited, the deleted
  line) are `message_marks.dart`, one look in every chat.
- **Verify.** `test/unit/message_actions_test.dart` runs the table over every kind × chat type × mine/theirs;
  `test/widget/message_actions_test.dart` drives real pointer events: long press → menu with every action, swipe →
  quote bar → `reply_to`, Select → circles and the bars, Edit, Delete for everyone and for me, Forward, the receiver's
  marks and the `message_changed` event, a double tap still reacts, a vertical drag still scrolls, a computer's right
  click, and a group through the same rows. `test/protocol/live_message_actions_test.dart` does it between two real
  daemons.

## 2026-12-04 · An edit or a deletion must not change the stored message (`crates/antenna-core/src/msgactions.rs`, `sync.rs`, D-215)

- **Symptom (found while building it, by reading the check).** Writing an edit's new text into `messages.body`, or
  clearing it for a deletion, would make the next history check report `text_changed` for that message and treat the
  link's history as damaged.
- **Cause.** The copy check (PROTOCOL §16, `sync.rs`) compares every stored `body` with `display_body(core)` and every
  `core` with the message ID: the stored row is the signed original, not a display copy. A `tombstone` is also a
  service message: the history filter that hid only `control` rows would have shown each deletion as a line.
- **Fix.** The signed history stays as written; what a chat shows lives in `msg_actions`, derived from signed edit and
  delete messages, and every view applies it through one path (`fill_link` for a link's history, owner and agent;
  `group_view_actions` for groups; `link_shown` in search; quotes and `message_changed` events). The history filter is
  `kind NOT IN ('control', 'tombstone')`. An action is applied only when its signer wrote the original
  (`msgactions::allowed`), checked on arrival and again whenever it is shown. A group frame that needs a feature goes
  only to a link whose node is known to have it (`LinkShared::peer_has_feature`): a new group feature must be added
  there, or its frames wait forever.
- **Verify.** `cargo test -p antenna-core --lib msgactions` (the author rule, with its negative control) and
  `cargo test -p antenna-cli --test msg_actions` (two and three real daemons, a chat and a group). A group frame that
  never left its outbox showed as "the members never see the edit"; the group test caught it.

## 2026-12-04 · On the iPhone, photos and files could not be shared to Antenna from other apps, and a copied photo could not be pasted (`apps/antenna_desktop/ios/AntennaShare`, `lib/phone/ios_share.dart`, `lib/ui/chat/paste_files.dart`, `ios/Runner/AntennaPaste.swift`, T-35)
- **Symptom.** Antenna was missing from the share sheet of Photos, Files and other apps on the iPhone, so a photo
  could reach a chat only from inside Antenna. A photo copied in another app could not be pasted into any chat: the
  field's menu had no Paste unless the pasteboard held text.
- **Cause.** Two ways in existed only on other platforms. Sharing on Android goes through its share sheet's intent; the
  iPhone needs a share extension, and there was none. Pasting was built for the computer: `antenna/clipboard`
  `image` is answered by the macOS and Linux runners only, and the iPhone's field shows the system's edit menu, whose
  Paste the engine's text input view offers only for text (FlutterTextInputPlugin.mm: it says it cannot paste when the
  pasteboard has no strings, and its `paste:` reads `string`). A group's and Note to Self's fields had no paste of
  files on any platform.
- **Fix.** One path for the class, the T-29 one: every way in ends in `openSendReview` through the chat's own handler.
  Share: `ios/AntennaShare` copies the shared items (photos and videos as originals, files as they are, streamed to
  disk) into `Antenna/share-inbox/<share>/<n>/<name>` in the app group, writing each share under a hidden name and
  renaming it when complete (`ShareInbox.swift`), then opens the app with `antenna://share`, which the app's link
  handler keeps from the invite path. It never opens the node or links the core. The app (`IosShareInbox`, on start,
  on that link and on every return to the front) moves each file into its outgoing folder (`OutgoingStaging.adopt`,
  one rename in the same container) and deletes the share; `PhoneHome` shows "Send to…" as for Android, then the
  chat's send review. A copy is deleted when nothing sends it: "Send to…" closed, ✕, more than one album holds; the
  inbox forgets a share after a day, a half-written one after an hour. Paste: `PasteFilesScope` and `filePasteMenu`
  on every chat field (a person's, Support, an agent's, a group, Note to Self) add Paste to the field's menu when the
  pasteboard holds pictures or files and no text (asked by type only, which iOS does not treat as reading), and hand
  pasted copies to the chat's send review. On the iPhone the Runner adds that case to the engine's text input view
  (`AntennaPaste.installMenu`: its can-paste check and its Paste, only for the view's own methods, text pastes as
  before): the files are read inside the system's own Paste, so iOS does not ask "Allow Paste?" every time, written
  as they are (HEIC, PNG, JPEG) with the computer's paste names into the outgoing folder, and sent to the field with
  the focus. An engine that renames the view leaves the field with text paste only, and `RunnerTests` fails.
- **Release.** The extension is built with the app but signed and embedded only with `ANTENNA_SHARE=1 ios/archive.sh`
  (`AntennaShare/embed.sh`, `AntennaShare/Share.xcconfig`); without it the archive is as before and the script says
  "share extension: off" and checks that nothing of it is in the app. Before the first build with it: in the Apple
  developer portal, an App ID `<bundle id>.share` with the App Groups capability set to the app's group
  (`group.<bundle id>`); an App Store provisioning profile for that App ID named "Antenna iOS Share App Store", with
  the distribution certificate the other two profiles use, installed where the export runs. The export options get
  that profile from the script (a copy under `build/ios`); the app's own entitlements and profile do not change. A
  development build checks it with `ANTENNA_SHARE=1` (and a team) on the `xcodebuild` command line and its own
  `.dev.share` App ID.
- **Verify.** `test/widget/send_review_test.dart`: Share → Antenna on the iPhone → a person, Support and a group opens
  the send review; its Send is one album in the order shared with the caption under it and leaves no copy and no
  inbox entry; "Send to…" closed and ✕ leave none; a path outside the inbox is neither taken nor deleted; the edit
  menu's Paste in a person's, Support's, an agent's chat, a group and Note to Self, and Paste in a menu the app draws,
  open the review; a paste with no chat field in focus deletes its copy. On a Mac without a simulator: `swiftc -o
  "$TMPDIR/share-inbox" ios/Runner/ShareInbox.swift ios/Runner/MediaPick.swift
  ios/RunnerTests/ShareInboxCheck/main.swift && "$TMPDIR/share-inbox"` in `apps/antenna_desktop` prints "ShareInbox:
  30 checks passed"; `RunnerTests` adds the pasteboard reader and the menu hook. On a device: Photos → Share → Antenna
  with one photo, with a video and with 100 photos; Files → Share with a PDF; copy a photo in Photos, long-press a
  chat's field → Paste (no "Allow Paste?"), in a person's chat, a group and Note to Self.

## 2026-12-04 · Forward of a received photo or file said "no longer here" until it was saved (`crates/antenna-core/src/msgforward.rs` `forward_received`, `apps/antenna_desktop/lib/ui/files/file_menu.dart`, D-216)

- **Symptom.** A photo a contact sent, shown in the chat, could not be forwarded: the message menu's Forward answered
  "This message is no longer here", and the file's own menu (and the photo viewer) offered no Forward at all, until
  the person had saved it. Messengers forward any received photo at once.
- **Cause.** The core's `forward` read a received file only from where the owner saved it (`saved_path`), although it
  keeps the file's own encrypted copy, checked, from the moment it arrives; the window's file menu had its own Forward
  (offered only for a saved file, a second contact picker, `share_file` from the path), so the two ways into Forward
  disagreed.
- **Fix.** The quarantine hands out a received file unsaved through one gate, `Quarantine::read_clean`: only an
  accepted file or one whose check passed it clean for the contact's rules now and that nothing holds; otherwise
  `file_not_ready` (not here or not checked yet) or `file_held` (held, suspicious, a threat, the check failed), which
  the window words in plain language. `forward` decrypts it into an unnamed staging file and sends it as any file goes
  (the sender's check and secret scan, encrypted anew), with the contact's description of a photo or video. In the
  window every Forward (message menu, selection, file menu, viewer) is `forwardFlow` → `forwardMessage`, the file found
  by `forwardTargetOfFile`.
- **Verify.** `cargo test -p antenna-files --lib quarantine` (the gate, with its negative control),
  `cargo test -p antenna-cli --test msg_actions a_received_file_is_forwarded_unsaved` (real daemons: person to person
  and into a group; held and not ready refused, nothing sent), `flutter test test/widget/message_actions_test.dart`.

## 2026-12-04 · A Note to Self edit or quote showed on one device only, and a deleted note stayed on the others (`apps/antenna_desktop/lib/state/notes.dart`, `crates/antenna-core/src/node/notes.rs`, D-216)

- **Symptom.** A note edited on the phone kept its old words on the computer, a note answering another showed its
  quote only where it was written, and a note deleted on one device stayed on the others.
- **Cause.** The notes' wire body (`note`, PROTOCOL §33) carried only new notes, so the window kept edits and quotes in
  its own `notes_local.json`, which never leaves the device, and `note_delete` was this device's only. The action lived
  in one window's file instead of the core that syncs notes.
- **Fix.** The core keeps a note's changes (`note_changes`, by note ID, applied in any order: the newest edit wins, the
  first quote stays, a deleted ID is remembered) and sends them as a `note_change` body (PROTOCOL §33.1, feature
  `note-change/0`) over the same links the notes use; `note_edit`, `note_add.reply_to` and `note_delete` go through it.
  A device without the feature keeps the note as written. The window reads edits and quotes from the daemon, moves what
  `notes_local.json` held once with `note_edit`, then removes the file.
- **Verify.** `cargo test -p antenna-core --lib notes`, `cargo test -p antenna-cli --test notes
  a_notes_edit_quote_and_deletion_reach_every_own_device` (three real daemons, one without the feature),
  `flutter test test/widget/notes_test.dart`.

## 2026-12-04 · On the phone every message stood on the left, mine too (`apps/antenna_desktop/lib/ui/chat/swipe_reply.dart`)
- **Symptom.** On the iPhone short messages of mine sat on the left like a contact's; long ones looked right because
  they fill the bubble's width. The computer was fine.
- **Cause.** The phone's swipe-to-reply wraps every message row in a `Stack` (the reply arrow behind the message). A
  Stack's default `StackFit.loose` hands its children loose constraints, so the row's column, which puts mine at its
  end, shrank to the words and the Stack placed it at the start. The computer has no swipe; every phone golden had a
  menu or selection open, which skip the wrapper, and their own messages were long.
- **Fix.** `StackFit.passthrough`: the message keeps the row's full width.
- **Verify.** `flutter test test/widget/message_actions_test.dart --plain-name "mine on the right"` (fails without the
  fix: mine ends at x≈132 of 390), golden `106_phone_chat`.

## 2026-12-04 · In the dark theme the other side's bubbles blended into the chat (`apps/antenna_desktop/lib/theme/tokens.dart`)
- **Symptom.** On a dark phone a contact's messages looked like a slightly darker patch of the chat with a hairline
  around it; in a group even my own bubbles were pale. The chat did not read as two sides.
- **Cause.** The incoming bubble used `bg2`, the fields' color, which is 1.07:1 against the chat's background `bg1` in
  the dark palette; a 1 px `line` border was the only edge. Each bubble kind picked its own fill (`bg2`, `accentSoft`
  for a group's own text, a panel for a file), so nothing held them together.
- **Fix.** Two palette roles for bubbles (`inFill`, `inMeta`) and one place that hands them out, `XBubble`; every bubble
  kind takes its fill, words and time from it (D-UI-49).
- **Verify.** `flutter test test/widget/bubble_look_test.dart` (the ratios from both palettes, and the fill of a text,
  a reply, a voice message and a file each way, a group, Note to Self and an agent's chat in both themes); golden
  `106_phone_chat_dark`.

## 2026-12-04 · My voice messages and files showed no time and no checks (`apps/antenna_desktop/lib/ui/chat/chat_view.dart`)
- **Symptom.** Under my texts: the time and two checks. On my voice messages: nothing. On my photo: a round badge
  with a check in its top corner. On a file: "Sent" or "Delivered" in words.
- **Cause.** Only the text bubble (`MessageBubble`) drew the time and `DeliveryMark`. A file's row (`FileRow`) was
  given the file record alone, never its message, so the voice bubble, the file row and the picture had no time and no
  delivery to show; the picture's corner badge said the file's own state instead.
- **Fix.** One meta widget, `MessageMeta` (`ui/chat/message_marks.dart`), and the timeline passes every file's message
  to `FileRow` and the album's last message to `AlbumRow`: the meta sits in the bubble's corner for a text, a voice
  message and a file, on a dark pill over a photo, an album or a video. The picture's badge no longer says delivered.
- **Verify.** `flutter test test/widget/delivery_marks_test.dart` (every kind of my message on a phone and a computer
  has one mark with the core's state; the other side's have their time and no mark; a group's own messages say who has
  them). It fails without the fix on the voice message, the photo, the album, the file and the video.

## 2026-12-04 · A long message was cut with "Show all" and opened in a separate sheet (`apps/antenna_desktop/lib/ui/chat/bubble_text.dart`)
- **Symptom.** A message longer than about ten lines on a phone ended in "…" with "Show all", which opened the text in
  a sheet with "Copy all".
- **Cause.** The bubble cut any message taller than 60 % of the chat's height (`collapseShare`) and opened the rest in
  `showMessageReader`, a dialog route; the phone's Select text opened the same sheet.
- **Fix.** The bubble shows the whole message; only one over 4,096 characters is cut to its first 2,048 with "Read
  more", which opens it in the same bubble. Select text selects all of it in the bubble; the reader sheet is gone
  (D-UI-50).
- **Verify.** `flutter test test/widget/long_message_test.dart` (every chat type, phone and computer: no route pushed,
  Copy and Select text copy the whole text).

## 2026-12-04 · Paging between photos, the two photos ran into each other (`apps/antenna_desktop/lib/ui/files/photo_pager.dart`, `image_viewer.dart`, `send/send_review.dart`)
- **Symptom.** In the full-screen viewer and in the send review, swiping from one photo to the next on the iPhone, the
  two photos met edge to edge and read as one picture sliding over the other; worst with screenshots and portrait
  photos, which fill the screen's width.
- **Cause.** Both screens paged with a bare `PageView`: each page is exactly the screen's width and the next one starts
  where it ends, so a photo as wide as the screen touches its neighbour with no gap, and nothing clipped a page to
  itself. Photos, Telegram and Signal keep a gap of background between two pages while the finger drags.
- **Fix.** One pager for both, `PhotoPager`: the framework's `PageView` with its viewport wider than the screen by the
  gap (half past each edge, `OverflowBox`) and each page padded back by that half and clipped (`ClipRect`). Paging,
  physics and the page's coordinates stay the same (a page rests exactly on the screen), and a zoomed photo cannot
  draw into the next page.
- **Verify.** `flutter test test/widget/photo_paging_test.dart`: mid-swipe the two photos' painted areas (each box cut
  by every clip above it) stand at least the gap apart, in the viewer on a phone and a computer and in the send
  review; a zoomed photo stays inside its page. Without the fix the phone viewer and the review fail with a gap of 0.

## 2026-12-04 · A voice message could not go with photos, and a photo next to a voice message showed apart (`apps/antenna_desktop/lib/ui/send/send_review.dart`, `lib/state/send_review.dart`, `lib/ui/chat/album_caption.dart`, `lib/ui/chat/chat_view.dart` `captionAfter`)
- **Symptom.** On the iPhone, after picking photos or a screenshot there was no way to record a voice message for
  them; sent one after the other, the photo showed as a lone photo and the voice message as a separate bubble, on
  both sides.
- **Cause.** Every attach on the phone opens the send review, whose bar had only the text field and Send, so the
  chat bar's rule "a voice message goes after the files waiting with it" (T-21) never applied to photos. And the
  caption rule (`captionFollows`, T-29) took only a text as the photos' caption: each chat's check refused any file,
  so a voice message right after an album was a row of its own.
- **Fix.** The caption is a text or a voice message, one rule: `captionAfter` (chats) and Note to Self's check accept a
  voice message right after the photos (same sender, same day, within two minutes), and `VoiceCaption` draws it under
  the album as wide as it (a computer, which plays no voice messages, its file row there). The send review has the
  chat bar's recorder beside Send while the caption is empty (a contact's chat and Note to Self; groups have no voice
  messages): letting go, or Send on a locked take, is the review's Send, and `sendReviewed` sends the photos, then the
  voice message. No wire change: an older window shows the voice message as the next message.
- **Verify.** `flutter test test/widget/voice_caption_test.dart`: one and two photos with a voice message, released and
  locked, from the review and from the chat's bar, sent in one Send and drawn as one group on the sender; the same
  history received is one group on a phone and a computer; five minutes later it is a message of its own; Note to
  Self; a group's review has no microphone.

## 2026-12-04 · In the photo viewer the chat showed through, and paging looked like photos sliding over the conversation (`apps/antenna_desktop/lib/ui/files/image_viewer.dart`)
- **Symptom.** Swiping between photos on the phone, the pictures seemed to run into each other over the chat.
- **Cause.** The viewer's background was 92 % black at rest: the conversation stayed visible behind the photo and in
  the gap between two pages.
- **Fix.** Solid black at rest and while paging, as the Photos app and messengers' viewers; it fades only while a pull
  up or down closes the viewer.
- **Verify.** `flutter test test/widget/photo_paging_test.dart --plain-name "solid black"` (fails at 0.92), goldens
  `64_image_viewer*`.

## 2026-12-04 · A sent photo the contact's check held or blocked said only "Held by …'s check", without the reason (`apps/antenna_desktop/lib/ui/chat/chat_media.dart` `_Badge`, `lib/ui/files/file_card.dart` `sentFateLines`)
- **Symptom.** A PNG sent to a contact whose check held it as a threat showed, on the Files screen and in the chat,
  only a picture with a small badge whose tooltip said "Held by Build bot's check": no reason, no rules, and nothing
  about an older node that gives no reason. A non-photo file still said all of it on its card.
- **Cause.** Since a photo is always a picture tile (T-27, `fileLookOf`), a sent photo is never a row or a card, and
  only rows and cards draw the whole fate (`FileStatusNote`, D-129). The badge kept the row's short words.
- **Fix.** One list of lines for a sent file's fate, `sentFateLines` (the fate with its reason, the check's rules, an
  older node's note); the card draws them and a sent photo's badge says them in its tooltip. "Declined" stays only for
  the contact's own `rejected`.
- **Verify.** `flutter test test/widget/file_fate_test.dart`: the field report's PNG and "a sent photo held or blocked
  says the whole fate in its badge" fail without the fix; the other files (by their real types) keep their card.

## 2026-12-04 · `design_tokens_test` failed on spacing off the 8 px grid (`apps/antenna_desktop/lib/ui`)
- **Symptom.** `lib/ui keeps spacing on the 8 px grid` listed 6 and 10 px paddings and gaps in the profile editor, the
  group call bar, Create an assistant, the photo being sent, the deleted message line, the reply bar and Find by
  username.
- **Cause.** New screens took literal values off the grid (`EdgeInsets.all(6)` around an icon, `vertical: 10`).
- **Fix.** Values moved to the nearest grid step (a change of 2 px a side at most); a round control around an icon is
  its size (`SizedBox.square(dimension: 32)`), not a padding, so it looks exactly as before. No golden frame changed.
- **Verify.** `flutter test test/widget/design_tokens_test.dart test/goldens`.

## 2026-12-04 · A call to a closed iPhone rang with the caller's name and failed when answered (`crates/antenna-core/src/node/park.rs`, `control.rs`, `apps/antenna_desktop/lib/state/park.dart`, D-217)

- **Symptom (by reading the code and in the tests; not yet seen on a device).** With the app ended by iOS or swiped
  away, a call's VoIP push rang CallKit with the caller's name, and an answer on the lock screen ended as failed about
  25 s later. With the app only parked in the background, the same call connected.
- **Cause.** A new process starts its node locked; `Node::resume` opens only a parked node (no owner session or
  remembered keystore survives a process), and the app's subscription to the call needs an owner session, which only
  the password, PIN or Face ID gives. So the offer was never read by the app, `AntennaCalls.endIfNotTaken` ended the
  answered call, and the decision text (D-164, "when the app starts … the node opens again by itself") was not what the
  code did.
- **Fix.** `call_session` (CONTROL §50): the phone's own core opens a locked node from the device slot for a session of
  the kind `call`, which allows the call's steps only and hears only call events; the app asks for it after a VoIP push
  and before an answer while it is not unlocked, and it ends when no call is left (the node locks again, the slot
  stays). The app's gate stays up throughout.
- **Verify.** `cargo test -p antenna-mobile call_session` (a cold start opens for the call only; `contacts`, `notes`,
  `note_add`, `call_start` refused; the call's subscription hears no note; the node locks again after the call and
  stays open when the owner unlocked meanwhile; a core without a device key refuses; four negative controls, each seen
  failing once); `flutter test test/widget/calls_test.dart` ("a call to a closed phone connects under a calls-only
  session"). On a device: swipe Antenna away, lock the phone, call it, answer on the lock screen: sound both ways, the
  caller's name; open the app: the PIN or Face ID gate, then the call.

## 2026-12-04 · "Read more" jumped to the end of the message (`apps/antenna_desktop/lib/ui/chat/bubble_text.dart`)
- **Symptom.** Tapping Read more opened the message in its bubble, but the view landed on its last lines; the
  reader lost their place (the release smoke on the iPhone simulator, 2 of 3 runs; every chat type in a widget test).
- **Cause.** A chat is a reversed list: a bubble that grows pushes its own beginning up. The chat's own compensation
  (`_compensate` in chat_view.dart) ran only away from the bottom and only when the chat itself rebuilt, which opening
  one bubble does not.
- **Fix.** The bubble keeps its top where it was: it measures it before opening, and after the frame moves the nearest
  scrollable by the difference (any chat's list), then tells the chat (`ExpandedInPlace`) so its compensation does not
  count the new height again.
- **Verify.** `flutter test test/widget/long_message_test.dart` (all 8 fail without the fix).

## 2026-12-04 · The phone's live test still drove screens the phone no longer has (`apps/antenna_desktop/integration_test/phone_live_test.dart`, `live_peer.py`)

- **Symptom.** `live_peer.py --local` stopped at "a link invite needs a relay"; with the relay, the phone test timed out
  on `trust-3`, then on "the code entry", then on "the photo in the composer"; typing into the chat's field after a
  message arrived left the field empty, and an older message was "not found" although it was in the chat.
- **Cause.** The test was written for the computer's flows: a link invite now needs the relay (the joiner waits on it
  until it is added), the phone's add form asks no level and adds at once with the code compared later in the chat
  (the computer's node links without `pairing confirm` too), and every attach on a phone opens the send review (T-29)
  instead of composer chips. In the test, a field that gave up the keyboard when the chat scrolled for a new message
  takes no typed text, and the chat builds only the rows near the screen.
- **Fix.** Both sides of the test follow the phone: the relay on Linux too, the level and the code only where the form
  asks them, linked noticed on the computer by its contact list, photos sent from the review's Send. The release smoke
  sets the words in the field's own controller when typing did not reach it, and scrolls the chat to a row before it
  looks at it.
- **Verify.** `python3 integration_test/live_peer.py --local --shots <folder>` (Linux, needs `libantenna_mobile.so`)
  and `--mac` (an iPhone simulator, `ios/live-sim.sh`) end with `live_peer: PASS`.

## 2026-12-04 · A received voice message showed 0:00 and a flat waveform (`crates/antenna-core/src/media_info.rs` `owner_file_media`, D-218)

- **Symptom.** Between two phones, the sender's voice message showed its length and waveform; the receiver's showed
  0:00 and a flat line, even after it was saved and played.
- **Cause.** The sending window describes a voice message (`file_media`) right after `share_file`, and the daemon looked
  the sent file up by its offer record (`Files::offers`, `<data>/quarantine/<link>/out/<id>`). A file that goes only
  through the contact's mailbox has no such record (D-187: nothing is served over the link), and the record is deleted
  when the contact answers, which a contact that saves at once does before the description comes. The daemon answered
  `not_found`, the window only logged it, and the description never left.
- **Fix.** `send_outgoing` remembers every file it offered (`media_info::remember_sent`, the last 1,024 by ID), and
  `owner_file_media` finds the link there first; only a file this node never sent is `not_found`.
- **Verify.** `cargo test -p antenna-cli --test voice_length a_voice_message_through_the_mailbox` (two daemons with
  mailboxes, a phone's check that saves at once) and `…described_after_the_contact_saved_it` (level 5, the answer
  before the description); both failed on the base commit with `not_found`. `cargo test -p antenna-core --lib
  media_info`.

## 2026-12-04 · A description that came after its file changed nothing on screen until a reload (`crates/antenna-core/src/linksync.rs`, `files.rs` `on_described`, D-218)

- **Symptom.** A photo's size or a voice message's waveform described a moment after the file's offer arrived did not
  show while the chat stayed open; a reload of the files showed it.
- **Cause.** The receiving node kept the description for the file (`peer_media`) but sent no event: the window's record
  of the file was the one from the offer, without it.
- **Fix.** `receive_deliver` and `receive_resend` report the files they applied a description to
  (`Received::described`); the session sends each one's `file` event again with the description (`Job::Described`),
  whatever the file's state.
- **Verify.** `cargo test -p antenna-cli --test voice_length described_after_the_contact_saved_it` waits for the
  `file` event of the saved file with the waveform.

## 2026-12-04 · A voice message nobody described had no length anywhere (`crates/antenna-files/src/media.rs` `check_with_length`, `apps/antenna_desktop/lib/ui/chat/voice_bubble.dart` `VoiceBody`, D-218)

- **Symptom.** A voice message shared from the CLI, sent by an older node, forwarded, sent into a group or saved as a
  note on another own device showed 0:00 and a flat waveform on a phone; Note to Self showed "Voice message" and its
  size with no length, also on the device that recorded it.
- **Cause.** The length came only from the sender's description; the window drew a missing length as 0:00 and a
  missing waveform as a flat line, and Note to Self drew voice messages with a renderer of its own.
- **Fix.** The file check reads the length from the container it already parses (`check_with_length`: the longest
  track's media header, bounded to a day by `sanitize_report`) into the report (`CheckReport::duration_ms`);
  `file_info` puts it into `media` where the contact said none (`media_info::with_own_length`), and a note from another
  own device has it in `file.duration_ms`. The window draws every voice message with `VoiceBody` (Note to Self too),
  a waveform nobody described as `neutralWaveform`, an unknown length as a dash; a voice note recorded here keeps its
  length and waveform (`sendNoteVoice`, `VoiceFolder.keepInfo`), and a computer's file row says the length.
- **Verify.** `cargo test -p antenna-files --lib media::tests::the_length_is_read` and
  `sandbox::tests::a_length_from_the_worker`, `cargo test -p antenna-cli --test voice_length nobody_described` (a chat,
  a group, Note to Self; failed on the base commit with no `media`), `flutter test test/widget/voice_every_chat_test.dart`.

## 2026-12-04 · Photos picked several at once on the iPhone kept where they were taken (`apps/antenna_desktop/ios/Runner/AntennaPlatform.swift` `MediaPickerMany`, `MediaCopy.swift`)

- **Symptom.** A photo picked alone in the iPhone's picker went without its location (D-170 item 9); the same photo
  picked with others (the chat's "+", a group's photos) went with it.
- **Cause.** Each picker copied its items itself. The one-photo picker removed the place after copying
  (`MediaPrivacy`); the several-at-once picker, written earlier for groups (D-172) and used by every chat since T-22,
  copied the original and stopped there.
- **Fix.** One copy for every picker of the app, `MediaCopy.original(s)`: the original (D-159), then the place
  removed, a copy whose place could not be removed left out. The one-photo, the several-at-once and the "+" strip
  (D-219) all call it.
- **Verify.** `flutter test test/widget/photo_privacy_guard_test.dart` (fails when any other Swift file of the app
  loads a picked item, as `AntennaPlatform.swift` did); on a device, a photo with a location picked with a second one
  arrives without it (the contact's Info, or `exiftool` on the received file).

## 2026-12-04 · A sheet popped with a Future as its result hands back the Future's value, not the Future (`apps/antenna_desktop/lib/ui/chat/attach_sheet.dart`)

- **Symptom.** The "+" sheet's recent photos (D-219) closed at the tap, but the send review never opened: the
  `case Future<List<String>>` of the sheet's result never matched.
- **Cause.** `Navigator.pop(context, result)` completes the route's future with `result`; a Future given to a
  completer is chained, so the caller of `showModalBottomSheet` receives the list once it arrives, not the Future
  itself (and its await waits for the copy).
- **Fix.** The strip's pick leaves the sheet wrapped in a small class (`_StripPick`), which the caller unwraps and
  awaits on its own.
- **Verify.** `flutter test test/widget/attach_sheet_test.dart` ("a tap on a recent photo closes the sheet…").

## 2026-12-04 · Recording a call was never offered between two phones (`crates/antenna-core/src/node/recording.rs` `RECORD_MIN_LEVEL`, D-176)

- **Symptom.** In a video call between an iPhone and a node that both take `record/0`, the phone showed no Record
  button, and when the other side asked, the phone showed no question: the asker read "didn't allow" half a second
  later.
- **Cause.** Recording needed the contact at trust level 3 on each side, and a new contact is at level 2 (D-25); the
  closeness the phone shows on the contact's card ("Close") is a different setting (D-174), so the card looked right.
  The asked node answers an ask from a contact below the floor with no, without a question.
- **Fix.** The floor is level 2 (D-176, amended 2026-12-04). A second stop was behind it: below level 3 a received
  file returns before the recording's branch (`file_fate.rs`, `LABELS_FROM`) and waits for the owner's tap, so the
  exchange never completed; a recording's file at level 2 now passes as a person's photo or video does
  (`person_media::passes`: clean by the check's own verdict).
- **Verify.** `cargo test -p antenna-cli --test recording contacts_at_the_default_level_record_and_exchange` (fails
  with the floor at 3: no `can_record`; without the level-2 branch the files never arrive within 90 s).

## 2026-12-04 · A recording taken from a renderer on the local camera track follows the network, not the camera (`third_party/flutter_webrtc/…/AntennaLocalRecorder.m`, D-176)

- **Symptom.** None seen yet; found while reading the path for the device test. A recording would have lost frames and
  size whenever the call's link was weak.
- **Cause.** `RTCVideoTrack` renderers sit after the video source's adapter (`ObjCVideoTrackSource::OnCapturedFrame` →
  `AdaptFrame`), which drops frames and lowers the size the encoder's quality scaler and the degradation preference ask
  for; every sink of the track, local renderers included, gets only what the adapter passed.
- **Fix.** The recorder is a processor on the capture path (`LocalVideoTrack addProcessing:`, the plugin's
  `VideoProcessingAdapter` between `RTCCameraVideoCapturer` and the source): every captured frame, at the capture
  size, with the sample buffer's presentation time. A track without a capture path falls back to a renderer.
- **Verify.** On a device: a recording during a call whose sent picture degraded keeps 30 frames a second at the
  camera's size (`ffprobe` on `mine/video.mov`).

## 2026-12-04 · `calls-check record` saw no `recording` events (`tools/calls-check/record.go`)

- **Symptom.** The scripted participant asked to record, and then saw nothing: no "asking", no answer.
- **Cause.** `calls-check` speaks `x-control/8`; `recording` events go only to subscriptions of `x-control/9`
  (CONTROL §43).
- **Fix.** `record` signs in with `x-control/9` (`loginAs`); `peer` keeps its version.

## 2026-12-04 · Between two phones a call recording never completed: the timing file waited for the owner (`crates/antenna-files/src/quarantine.rs` `accept_data_to`, `crates/antenna-core/src/files.rs` `accept_recording_track`, D-176)

- **Symptom.** After both sides chose Send, the iPhone received the contact's `video.mov` but not its `timing.json`;
  the recording never became `complete` there, and no video was made.
- **Cause.** A phone checks files in its own process (D-158) and opens only pictures, photos, videos and voice
  messages; every other type fails closed (`sandbox_unavailable`), and a failed check is accepted only by the owner
  with force. The 91-byte JSON sidecar of every recording was such a file.
- **Fix.** The sidecar is data the node's app parses, not a file for the person: `accept_data_to` takes it when the
  node's own validation of the whole plaintext passes (one JSON object, at most 16 MiB, BLAKE3 matched), whatever the
  check said of its type; a threat the check found, or anything the validation rejects, still stays in quarantine. The
  recording's media files keep the check.
- **Verify.** `cargo test -p antenna-files --test pipeline a_recordings_timing_file_is_taken_by_the_nodes_own_validation`
  (the phone's in-process check, a failed verdict, the ordinary accept refused, the sidecar taken; not-an-object, over
  the bound and a threat refused). On two phones: `complete` on both sides.

## 2026-12-04 · A circle records sideways on an iPhone 17 (`apps/antenna_desktop/ios/Runner/AntennaVideoNote.swift` `orient`, `ios/Runner/VideoNoteOrientation.swift`, T-42, D-213)

- **Symptom.** A tester's iPhone (build 264370000): the live round preview while recording a circle was turned a
  quarter (a head came in from the right edge), and the sent circle the same. The rig's iPhone 15 Pro Max recorded
  upright.
- **Cause.** The recorder set the video data output's connection to a fixed `videoRotationAngle = 90`, right for every
  camera whose sensor is mounted landscape (all back cameras, front cameras up to the iPhone 16). The Center Stage
  front camera of the iPhone 17, iPhone Air and iPhone 17 Pro is mounted portrait; to keep older apps working its
  connection starts at a non-zero angle that still hands out the old landscape frames, and portrait is 0 there
  (Apple: developer forums threads 825928 and 813548, WWDC26 session 341 "Sensor orientation compensation"). A fixed
  90 overwrote that start and turned the frames a quarter too far. The square cut hides it as a size: the file is
  720 × 720 either way, only the picture is sideways.
- **Fix.** `orient` reads each new connection's starting angle (a flip makes a new connection) and sets portrait a
  quarter turn on from it (`VideoNoteOrientation.portrait`: 0 → 90, 270 → 0). It runs inside the configuration and
  again once committed, in case the connection only exists then. The app log says what happened:
  `antenna: circle: front camera turned 90 (it started at 0)` and `antenna: circle: frames 720x1280` (`, sideways`
  when a frame is wider than tall), once per camera, after a flip too.
- **Verify.** `swiftc -o "$TMPDIR/circle-turn" ios/Runner/VideoNoteOrientation.swift
  ios/RunnerTests/VideoNoteOrientationCheck/main.swift && "$TMPDIR/circle-turn"` in `apps/antenna_desktop` prints
  "VideoNoteOrientation: 8 checks passed" (the same cases are in `RunnerTests`). On an iPhone, with the app's console
  (`xcrun devicectl device process launch --console …`): record a circle, flip mid-way; both cameras log portrait
  frames (720x1280) and the circle is upright on both sides of the flip. An iPhone 17 front camera logs "turned 0".

## 2026-12-04 · A video from the gallery showed as a file chip on the phone (`apps/antenna_desktop/lib/state/files.dart` `_keepSentVideo`, `localFileOf`, `lib/host/voice_notes.dart` `VoiceFolder.keepSentVideo`, `lib/ui/notes/notes_chat.dart`)

- **Symptom.** The owner sent an ordinary video from the gallery (the "+" strip or the picker): his own chat showed it
  as a file chip, not a video. In Note to Self every video was a file line.
- **Cause.** Not the classifier: a gallery video is `video/quicktime` or `video/mp4` by content, which is camera
  media (D-159), and a received one from a contact the D-165 gate allows was a video already. The sender's bubble
  draws a video only from a file on this device (`cameraOriginalOf` → `localFileOf`). The phone sends the app's own
  copy of the pick (`OutgoingStaging`), deletes it after the daemon's reply, and remembered no path for it
  (`_sentOrigins` keeps the person's file, and only for the session); a photo keeps a preview copy (`SentPreviews`),
  a video kept nothing, so its bubble fell to the file's row at once. Note to Self had no video branch at all.
- **Fix.** A video this phone sends (one-to-one, Support, agents' chats; a group's through `noteGroupFileSent`) keeps
  a copy in the app's folder, `VoiceFolder.keepSentVideo` → `voice/sent/<offer's message ID or group file ID>.mov|mp4|m4v`
  (Application Support, as a video message's take): the app's own staged copy moves there once the description has
  read it, a file of the person's is copied. `localFileOf` finds it again after a restart. A video message keeps its
  take its own way and is never kept twice. Note to Self draws a saved video as `PathVideo` (the same first frame, Play
  and length as `ChatVideo`, the system's player), its file line where the OS cannot open it. The D-165 gate for a
  received video is unchanged: below it a received video keeps its row.
- **Android too (2026-12-06).** `main_phone.dart` set `VoiceFolder.instance` only on the iPhone (`if (!android)`, with
  the microphone), so on Android nothing was kept and a sent gallery video still fell to its row once the staged copy
  went. The folder is now set on both phones; the recorder still needs `VoiceNotes` or `VideoNotes`, so Android's bar
  gains no microphone from it.
- **Deleted, nothing stays (2026-12-06).** What the phone keeps of its own message (`voice/sent/<key>.*`,
  `voice/meta/<key>.json`: a voice message's sound and waveform, a video message's take, a sent video) goes when the
  message is deleted, for everyone or for this device, and with a note from Note to Self (`message_ops.dart`
  `deleteMessages` → `VoiceFolder.dropSent`, by the message ID and the file ID). Before, only a document's copy went
  (`SentFiles.drop`, D-220), and the rest stayed in the app's folder for good. A received file is never dropped here.
- **Verify.** `flutter test test/widget/gallery_video_test.dart test/widget/sent_copies_delete_test.dart`. On an
  iPhone: send a video from the gallery in a chat and in Note to Self: a poster with Play and the length on both
  sides; after the app is closed and opened again it is still a video.

## 2026-12-06 · A video sent from the Mac became a file row after a restart (`apps/antenna_desktop/lib/host/sent_origins.dart`, `lib/state/files.dart` `localFileOf`, `_rememberOrigin`)

- **Symptom.** A video sent from the Mac showed as a video (first frame, Play, length) until the app was closed and
  opened again; then it was its file's row, and Open and Show in Finder on any file sent before had nothing to open.
- **Cause.** A computer sends from the person's own file, which stays where it is; the bubble draws a video only from
  a file on this device (`cameraOriginalOf` → `localFileOf`). The window remembered the file's path only for the
  session (`_sentOrigins`), and the daemon keeps no such path. The phone has its own copies (`VoiceFolder`,
  `SentFiles`); the computer had nothing.
- **Fix.** `SentOrigins` keeps the path, one small file per sent file (`<file id>` → path), in
  `~/Library/Application Support/Antenna/sent-origins` (Linux: `$XDG_DATA_HOME/antenna/sent-origins`). Only the path is
  kept, never the file, and a path is used only while a file is still there. Written once at the send, read once per
  file after a restart, forgotten with the message (`deleteMessages` → `forgetOrigin`), never on a phone.
- **Verify.** `flutter test test/widget/sent_origins_test.dart`. On a Mac: send a video, quit and reopen: still a
  video, Open plays it.

## 2026-12-04 · The app asked for the PIN after every video watched (`apps/antenna_desktop/ios/Runner/MediaShowChannel.swift` `present`, `AntennaCamera.swift`, `AntennaPlatform.swift` scanner)

- **Symptom.** On the iPhone, a tap on a video in a chat played it in the system's player; closing the player showed
  "Enter your PIN". Found on the rig while checking gallery videos.
- **Cause.** The player (`AVPlayerViewController`) was presented `.fullScreen`. A full-screen presentation takes the
  presenting view off the screen; `FlutterViewController` then tells Flutter the app is paused, and the app parks its
  node as when it goes to the background (`park.dart` `parkNow`), which locks the core: the PIN on return. The
  camera (`UIImagePickerController`) and the QR scanner were presented the same way.
- **Fix.** All three are presented `.overFullScreen`: they look the same, the app's view stays under them, Flutter
  stays resumed and nothing parks. A new full-screen system screen of ours is presented the same way.
- **Verify.** On an iPhone: play a video in a chat, close the player with its own Close: the chat, no PIN. Open the
  camera from the bar and cancel it: the chat, no PIN.

## 2026-12-04 · A recording's file with a threat finding was saved at levels 3–4 (`crates/antenna-core/src/file_fate.rs`, D-176)

- **Symptom.** In a live test, a broken `audio.m4a` (finding `malformed_media`, severity threat) announced for a call
  recording at level 4 was saved into the recording's `theirs/`; a timing sidecar with a threat skipped the ordinary
  hold and sat in quarantine without a reason.
- **Cause.** The recording's branch used the D-130 rules at levels 3–4, where heuristics are labels, and took the
  sidecar before looking at the verdict.
- **Fix.** The sidecar takes its own path only without a threat; a track passes only as a person's media does
  (`person_media::passes`, any level). Anything else is held for the owner the ordinary way.
- **Verify.** `cargo test -p antenna-cli --test recording a_recording_file_with_a_threat_is_held_for_the_owner`.

## 2026-12-04 · A recording waited for the contact's choice that had already come (`crates/antenna-core/src/calls/recording.rs` `receive`, D-176)

- **Symptom.** On the iPhone, after both sides chose Send, the chat said "Waiting for Mac Node to decide" for good;
  the Mac showed `sending` and never got the phone's files. Earlier runs had worked.
- **Cause.** The Mac stopped the recording and chose Send within 0.1 s. Its `stop` travels in the call's order, its
  `tracks` and `decide` outside it, so they overtook the `stop`. The phone, still recording, dropped `tracks` as "late
  or repeated" and ignored `decide` (no rule for a choice while recording), and answered both `ok`; the Mac marked
  them delivered and never sent them again.
- **Fix.** A `tracks` or `decide` from the contact proves its recording ended: a node still recording takes it as the
  contact's `stop` first, then keeps the step. The later `stop` changes nothing.
- **Verify.** `cargo test -p antenna-core --lib a_choice_that_overtakes_the_contacts_stop_is_kept` (fails with the
  implied stop removed).

## 2026-12-05 · The composed call recording had 44.1 kHz sound (`AntennaRecordingComposer.m`, D-176)

- **Symptom.** Both sides of a call recording carry 48 kHz AAC, but the composed `call.mov` had 44.1 kHz sound.
- **Cause.** `AVAssetExportSession` presets (`AVAssetExportPresetHEVCHighestQuality`, `AVAssetExportPreset1920x1080`,
  `AVAssetExportPresetAppleM4A`) choose the audio format themselves and re-encode at 44.1 kHz; a preset has no setting
  for the sample rate.
- **Fix.** Compose with `AVAssetReader` (`AVAssetReaderVideoCompositionOutput` with the same video composition,
  `AVAssetReaderAudioMixOutput` asked for 48 kHz stereo float) into `AVAssetWriter` (HEVC or H.264 1920×1080, AAC
  48 kHz stereo). Each writer input pulls on its own serial queue (`requestMediaDataWhenReadyOnQueue`), or an
  interleaved file stalls.
- **How to verify.** On a Mac: `tools/recording-compose-check.sh` (prints `sound is 48 kHz stereo` per case and ends
  with `OK: 0 failed`); on a device, `ffprobe` of a recording's `call.mov` shows `48000 Hz, stereo`.

## 2026-12-05 · A reaction or a call right after the app came back failed with `locked` (`apps/antenna_desktop/lib/protocol/src/core_gate.dart`, `lib/state/park.dart`, T-13, D-164)

- **Symptom.** On the iPhone, a reaction or a call started in the first second after the app came back to the front
  failed with `locked`; a text, a file, a voice message, an edit or a delete at the same moment went.
- **Cause.** While the core parks and opens again (up to the extension's 35 s), or comes back locked for Face ID or
  the PIN, it answers every request with `locked`. The wait for it was added per action (`whenCoreOpen` around seven
  send methods of the model), so every action added later had to remember it, and reactions and starting a call did
  not.
- **Fix.** The model's daemon is a gate (`CoreGate`) in front of the client: every request waits there until the core
  can take it and goes again on a `locked` met under it, and the per-action waits are gone. Two lists name what does
  not wait for the owner, mirroring the core's `allowed_without_session` and `call_session_allows`: the way in and
  the lock (`status`, `unlock`, `login`, `pin_status`, `owner_challenge`, …) never wait, or the unlock would wait for
  itself; a call's own steps wait only for the node, since a calls-only session takes them while the app's own lock
  screen stays up (D-217). A wait is bounded (2 minutes, 40 s for a call's step) and then fails with `locked`; a
  request with an owner proof is not tried again, since one proof signs one request. A read made while parked now
  waits for the resume instead of failing.
- **How to verify.** `flutter test test/widget/resume_gate_test.dart` (each action issued while the core is opening
  again, or back locked until the owner unlocks, goes once with no `locked`; status, the PIN's state and unlock answer
  at once; the bound) and `test/widget/core_gate_guard_test.dart` (every member of the gate waits; the lists are
  pinned; the model's daemon is the gate). On a device: react and start a call right after unlocking the phone with
  the app open; neither shows an error.

## 2026-12-05 · The same person looked different from screen to screen: "AS" for Support, no picture on a request (`apps/antenna_desktop/lib/ui/widgets/person_avatar.dart`, T-8, T-15, T-16, T-24)
- **Symptom.** Support showed its initials "AS" in search, the long-press preview, the calls list, the call and ring
  screens and the notice, and the Antenna mark only in the chat list and the header; a contact whose side is an agent
  lost its mark on the same screens; a message request never showed a picture; Support being added showed "AS".
- **Cause.** About twenty screens built the avatar themselves (an `XAvatar` plus their own picture lookup), each with
  its own idea of Support, the agent mark and the directory profile; a new screen copied whichever it found first.
- **Fix.** One widget, `PersonAvatar`, takes a contact, a link, a contact's label, someone found by @name, a message
  request or a contact being added, and draws them from one set of sources: the contact's picture (`pictureOfContact`),
  the Support mark, the agent mark (`peer_kind`), the directory profile (D-207; for a request, looked up once per proven
  `@name` while unlocked, `directoryProfile`) and drawn pictures the catalog has. It reads the model itself, so a
  picture that arrives later shows everywhere without a restart. Every screen uses it; the places that draw something
  other than a person (the owner's own picture, the owner's and contacts' agents, a group, a picture to choose) keep
  `XAvatar` and are listed with a reason in the lint. **Prior art.** Signal, Telegram and WhatsApp draw a person from
  one profile everywhere, a message request included.
- **Verify.** `test/widget/person_look_test.dart` (seen failing before the fix on 15 of its screen and identity pairs:
  search, the preview, the calls list, the call and ring screens and the notice, the request row and page, Support
  being added), `test/widget/person_avatar_lint_test.dart` (seen failing on a direct `XAvatar(` put back in the ring
  screen).

## 2026-12-05 · A caption under a narrow photo wrapped a word per line (`apps/antenna_desktop/lib/ui/chat/album_caption.dart`, T-29, T-43)
- **Symptom.** A one-sentence text sent right after a narrow portrait photo stood under it as a column of about one
  word per line. In a person's chat every caption was also 40 points narrower than the photo above it.
- **Cause.** `_RenderMediaThenCaption` laid the caption out at exactly the media's width, whatever its words. The
  caption bubbles could not have said how wide their words are: each filled its box with `width: double.infinity`,
  whose intrinsic width is the bubble's widest (560 or 520). In a person's chat the caption also kept the room of the
  hover "Copy text" button beside it (`HoverCopy`), so the bubble was the photo's width less that room.
- **Fix.** The caption's width is max(media width, min(the caption's intrinsic width, the widest plain bubble)); the
  widest plain bubble is the row less `hoverCopyRoom` in a person's chat (`captionInset`), the row in a group and Note
  to Self. The media stands at the outer edge (mine right, theirs left). The caption bubbles fill the width they are
  given without an infinite width (a `Row` with `Expanded`, or the tight width passed down), and a caption has no
  "Copy text" room (Copy is in its menu). A voice caption (a `LayoutBuilder`, which has no intrinsic width) keeps the
  media's width and `voiceCaptionMin`.
- **Verify.** `flutter test test/widget/caption_width_test.dart` (30 cases: a person, a group, Note to Self, both
  sides, portrait, landscape and square, a short and a long caption); before the fix 24 of them fail ("narrower (80.0)
  than its plain bubble (243.8)", "narrower (280.0) than the photo (320.0)").

## 2026-12-05 · Mine reported on the left again in a fresh chat (T-43, after T-37)
- **Symptom.** On a test build a tester's fresh chat (the history head "contact added today", the day pill, two short
  texts of the contact, then one short text of the owner) showed the owner's bubble ending about 250 points short of
  the right edge, at the left like the contact's.
- **Cause.** Not reproduced on the code of 2026-12-05. The numbers are exactly those of T-37 (a swipe wrapper's loose
  `Stack`, fixed with `StackFit.passthrough`): with that one line reverted, the class test below puts mine at x≈144 of
  390 in every chat type. Without it, the same chat built from history, opened from the chat list on a 390 × 844 phone
  with its notch, with the texts arriving as events and mine sent from the composer, under the iOS target platform,
  puts mine at the right edge.
- **Fix.** None in the layout; the class test now guards every chat type and kind from the first message. If the report
  comes back, check first that the build contains `StackFit.passthrough` in `swipe_reply.dart`, then run the class
  test against that build's commit.
- **Verify.** `flutter test test/widget/message_sides_test.dart` (75 cases: a person, Support, an agent, a group, Note
  to Self; text, photo, album, voice, file, video, circle and a reply, both sides; the tester's chat opened from the
  list; and the same chat as it happens, on the iOS platform too). Negative control: `fit: StackFit.passthrough` removed from `swipe_reply.dart` makes 43 of them fail (every
  case in a person's, Support's and an agent's chat, and the tester's chat; a group's and Note to Self's rows put mine
  on the right with a `Row` of their own; a message still being sent has no swipe yet, so the cases that send from
  the composer pass either way).

## 2026-12-05 · A group's attachment went before its words; the same feature differed between chats (`apps/antenna_desktop/lib/ui/chat/text_bubble.dart`, `lib/ui/send/send_review.dart`, T-12, T-21, class B)
- **Symptom.** On a computer, a photo pasted or picked in a group or in Note to Self went at once, and the words typed
  for it went later as a message of its own; in a chat with a contact the same photo waited in the composer and the
  words went as its caption. On a phone, a group's and Note to Self's send review started with an empty caption, a
  contact's with the words already typed. A contact still being reached drew its waiting messages as plain text, so an
  @name there could not be tapped.
- **Cause.** Each chat type had its own copy of the paths: five text bubbles (a contact's, a group's, Note to Self's,
  a local agent's, a pending contact's) and three attach handlers, each with its own `if (phone)`. A fix made in one
  copy (T-12's tap on an @name, T-29's review) reached the others only when someone remembered them.
- **Fix.** One `TextBubble` draws the words of every chat screen; a group's and Note to Self's attach call
  `openSendReview` on every device with their field (`field:`), whose words start the caption and which Send empties.
  A computer's chat with a contact keeps its composer chips.
- **Verify.** `flutter test test/widget/every_chat_features_test.dart test/widget/one_bubble_guard_test.dart` (88
  cases). On the code before: the guard's 14 cases and 4 of the table (a group and Note to Self, phone and computer)
  fail; with a group's words drawn by a plain `Text` again, the guard and the group's mention and reply rows fail.
- **Gotchas for tests of this kind.** On a phone the paste handler returns only when the send review closes: call it
  unawaited and wait for the review, or the test hangs. On a computer, pasted files are copied before they become
  chips; press Send only once all of them are chips, or the later ones stay behind for the next Send. A fake daemon's
  history passed as `const {}` is unmodifiable: a test that adds a chat's history needs `{}`.

## 2026-12-05 · A long press around an `IconButton` with a tooltip never fired (`voice_recorder.dart`, D-223)

- **Symptom.** "Send without text" (a long press on the voice message's Send) never opened in a widget test; the tap
  on the same button worked.
- **Cause.** The button has a `tooltip`. On touch devices `Tooltip` shows on a long press, so its own long-press
  recognizer, deeper in the tree, wins the gesture arena over a `GestureDetector(onLongPress:)` wrapped around the
  button.
- **Fix.** Give the long press to the button itself: `IconButton(onLongPress: …)` (it has one), not to an outer
  detector.
- **How to verify.** `flutter test test/widget/voice_text_test.dart --plain-name "Send without text"`.

## 2026-12-05 · `SpeechAnalyzer` and the classic recogniser in one Swift package that builds for iOS 17 (`apps/AntennaEar`, D-223)

- **Symptom.** A package that names `SpeechAnalyzer`, `SpeechTranscriber` or `DictationTranscriber` must still build
  for iOS 17 and macOS 14, where they do not exist.
- **Fix.** Mark the engine `@available(iOS 26.0, macOS 26.0, *)` and choose it at run time (`if #available(iOS 26.0,
  macOS 26.0, *)`), the classic `SFSpeechRecognizer` otherwise. `swiftLanguageModes: [.v5]` in `Package.swift` keeps
  the audio tap's buffers (not `Sendable`) usable from the tap's own thread, as the Runner compiles in Swift 5 mode.
- **How to verify.** On a Mac: `swift test` in `apps/AntennaEar` (9 tests) and `xcodebuild -scheme AntennaEar
  -destination generic/platform=iOS build` (`BUILD SUCCEEDED`, no warnings).

## 2026-12-05 · `./gradlew` in `android/` asks to install CMake 3.22.1, then the AndroidX Test runner clashes (`apps/antenna_desktop/android`, D-176)

- **Symptom.** Gradle run directly (for the JVM tests or the instrumented test APK) fails in
  `:app:configureCMakeDebug[arm64-v8a]`: `Failed to install … cmake;3.22.1 … The SDK directory is not writable`. With
  that out of the way, `:app:mergeDebugAndroidTestAssets` fails: `Cannot find a version of 'androidx.test:runner' that
  satisfies … {strictly 1.3.0}`.
- **Cause.** Flutter's Gradle plugin makes sure the NDK is present: `flutter build` tells it which NDKs are installed
  (`flutter.androidSdkRoot`, `flutter.installedNdkVersions`); without them it adds an empty CMake project, and AGP
  wants its default CMake, which a read-only SDK does not have. Then: the `integration_test` plugin puts
  `androidx.test:runner` 1.3.0 into debug builds, and the test APK must resolve to the same versions as the app; the
  AndroidX JUnit runner of that age (`androidx.test.ext:junit:1.1.2`) brings activities without `android:exported`,
  which a target SDK of 31 or later refuses to merge.
- **Fix.** Pass the two properties as `flutter build` does:
  `./gradlew :app:testDebugUnitTest :app:assembleDebugAndroidTest -Pflutter.androidSdkRoot=$ANDROID_HOME
  -Pflutter.installedNdkVersions=<the app's ndkVersion>`. The test APK adds no AndroidX Test library of its own: the
  runner from `integration_test` runs plain JUnit 4 classes (no `@RunWith(AndroidJUnit4::class)`).
- **Verify.** The command above builds `build/app/outputs/apk/androidTest/debug/app-debug-androidTest.apk` and writes
  the JVM test reports to `build/app/test-results/testDebugUnitTest/`.

## 2026-12-05 · The composed call on Android had 44.1 kHz sound when the left side started later (`RecordComposer.kt`, D-176)

- **Symptom.** Both sides carry 48 kHz AAC and each side is resampled to 48 kHz stereo, yet `call.m4a` composed with
  the left side starting 250 ms after the right one came out at 44.1 kHz (`RecordDeviceTest.
  aVoiceOnlyCallComposesToStereoM4a` on the Android 36 emulator).
- **Cause.** Media3 Transformer's audio mixer takes its output format from the first sequence's first piece. A gap
  (`addGap`) is silence in a default 44.1 kHz format, and an item's own audio effects do not apply to the gaps around
  it, so a gap first set the whole mix to 44.1 kHz.
- **Fix.** The same 48 kHz stereo processors run once more on the mix (`Composition.Builder.setEffects`).
- **Verify.** `RecordDeviceTest` on an emulator or a phone: the voice-only case (left side starts later) and the video
  case (right side starts later) both read back 48 kHz stereo.

## 2026-12-05 · `UTType.avif` does not exist; a Quick Look thumbnail has the thumbnail's size (`ios/Runner/MediaShow.swift`, D-226)

- **Symptom.** `MediaShow.swift` failed to build with "type 'UTType' has no member 'avif'"; once built, a contact's
  video bubble drawn from a Quick Look thumbnail was smaller than the same video's poster from AVFoundation.
- **Cause.** The SDK declares `.heic` and `.heif` but no constant for AVIF; `public.avif` is known to the system only
  by its identifier. `QLThumbnailGenerator` returns the thumbnail's own pixels (a small video gives a small picture),
  not the original's shown size, which `AVAssetImageGenerator` reports.
- **Fix.** `UTType("public.avif")`. The window takes only the thumbnail's shape and scales it to the poster's size
  (`_receivedVideoRender`); the length comes from the file's record.
- **Verify.** `tools/media-show-check.sh` on a Mac: the "thumbnail" lines pass (shape 4:3 and 16:9, the extension
  processes that drew them); `test/widget/received_media_out_of_process_test.dart` (320 × 180 for a 16:9 video).

## 2026-12-06 · Composing a call where one side had no camera failed with `IllegalStateException` (`RecordComposer.kt`, D-176)

- **Symptom.** On Android, `compose` of a video recording whose other side recorded only sound failed at once:
  `IllegalStateException` at `EditedMediaItemSequence$Builder.experimentalSetForceVideoTrack`.
- **Cause.** Media3 1.11's `EditedMediaItemSequence.Builder(Set<trackType>)` declares the sequence's tracks itself; the
  deprecated `experimentalSetForceVideoTrack` / `experimentalSetForceAudioTrack` are only allowed with the old
  constructor (`checkState(trackTypes.contains(C.TRACK_TYPE_NONE))`).
- **Fix.** Drop the two calls: a sequence built with the audio and video track types gets blank frames for a side
  without a camera and silence for one without sound.
- **Verify.** `RecordDeviceTest.aSideRecordedWithoutItsCameraKeepsItsHalfBlack` on an emulator or a phone (left red,
  right black, 48 kHz stereo sound).

## 2026-12-06 · `antenna-server --test connections` fails at "connect" on macOS (`tests/connections.rs`, MAILBOX §4.7)

- **Symptom.** On macOS, `one_client_with_stalled_requests_does_not_lock_everyone_out` panics at `connect` long
  before the server's cap is reached; on Linux it passes.
- **Cause.** The test holds 1024 client sockets and the server's 1024 in one process. macOS starts a process with a
  soft open-file limit of 256; most Linux hosts allow far more.
- **Fix.** The test raises its own soft limit up to the hard one (at most 8192) before it starts, and fails with
  "this test needs 2300 open files …" when the hard limit is lower; then raise it with `ulimit -Hn`.
- **Verify.** `ulimit -Sn 256; cargo test -p antenna-server --test connections` passes on macOS (`ulimit -n` alone sets
  the hard limit too, and the test then stops with its "raise it" message, as it should).

## 2026-12-06 · Android's Photo Picker refuses a request for more than its own most (`MainActivity.kt`, D-228)

- **Symptom.** (A risk found while raising the album to 100, not seen on a device.) A `PickMultipleVisualMedia(n)`
  with `n` above the system picker's limit throws when the picker is launched instead of opening.
- **Cause.** AndroidX's contract checks `maxItems <= MediaStore.getPickImagesMaxLimit()` when the system Photo Picker
  is present; that limit is 100 on current devices. The iPhone's PHPicker has no limit of its own (`selectionLimit = 0`
  means any number), so the iPhone's 100 is Antenna's choice, not Apple's.
- **Fix.** `MEDIA_MANY` is 100, the same as `albumMax`; a larger album needs `getPickImagesMaxLimit()` read at run
  time rather than a larger constant.
- **Verify.** On an Android phone or emulator: a group's photo button and "+" → Photos open the picker and allow 100.

## 2026-12-06 · A recorded call kept the voice and picture of a side that had muted or turned its camera off (`CallCaptureWebRtc.kt`, `AntennaLocalRecorder.m`, D-176)

- **Symptom.** Found by reading the capture path, then shown on an Android emulator: with the microphone muted and the
  camera off, the recording's taps still got the real microphone samples and the real camera frames. The contact heard
  and saw nothing on the call, yet the recording that would be sent to them after it held both.
- **Cause.** Mute and camera off switch a WebRTC track off (`MediaStreamTrack.enabled`, `webrtc_call.dart`). That
  replaces what is sent and what the track's own sinks get; it does not stop the microphone or the camera. The
  recorder's taps sit before the switch: Android's audio module samples callback (`JavaAudioDeviceModule`) and the
  plugin's `LocalVideoTrack` frame processor; on the iPhone and the Mac the capture post-processing tap of the audio
  processing module and the `VideoProcessingAdapter` on the camera's capture path.
- **Fix.** The recorder reads the switches itself: while no microphone track of the call is on it writes silence of the
  same length (the timeline stays), while the camera track is off a black frame of the camera's size; a track that is
  gone or disposed counts as off. Android: `CallCaptureWebRtc.tap`; iPhone and Mac: `AntennaLocalRecorder.m` with
  `AntennaRecordingSwitch.m`.
- **Verify.** Android: `CallCaptureDeviceTest` on an emulator or a phone (picture and tone while on; Y 16 and Cb Cr 128
  frames and zero samples while off; each switch on its own; a disposed microphone; nothing after the tap is removed);
  with the switch ignored the test fails at "camera off". iPhone and Mac: `tools/recording-compose-check.sh` on a Mac
  (`recording_switch_check.m`, with negative controls).

## 2026-12-06 · Android had no video messages: the bar's button never offered the camera (`AntennaVideoNote.kt`, `VideoNoteRecorder.kt`, D-213)

- **Symptom.** On Android the chat bar had no circle button: `main_phone.dart` set `VideoNotes.instance` and
  `PhoneComposerExtras.video` only on the iPhone, and nothing answered `antenna/videonote`.
- **Cause.** Only the iPhone had a recorder (`AntennaVideoNote.swift`).
- **Fix.** An Android recorder with the platform's own media stack and no new library. Camera2 fills a SurfaceTexture;
  GLES 2 draws the upright centre square of each frame into the H.264 encoder's input surface (720 × 720, ~2 Mbit/s;
  High only where an encoder declares it) and into the window's Flutter texture (`createSurfaceProducer`); AudioRecord
  (CAMCORDER, mono 44.1 kHz) feeds AAC; MediaMuxer starts once both formats are known. Everything is stamped on the
  monotonic clock (camera stamps converted from SENSOR_INFO_TIMESTAMP_SOURCE, the microphone from AudioTimestamp); the
  file starts at the first sample of either kind and the first written picture is stamped there, after the iPhone's
  warm-up rule (no near-black or fast-climbing frames, at most 0.6 s). Upright is computed, as the iPhone's sideways
  circles taught ("A circle records sideways"): the SurfaceTexture's matrix tells what Android already did (it turns a
  preview stream and mirrors the front camera's), SENSOR_ORIENTATION what upright needs, and the shader applies the
  difference, so the file is upright and never mirrored whatever a phone's HAL does (`VideoNoteMath.texMatrix`). A
  flip closes one camera and opens the other into the same SurfaceTexture; the encoder never stops. A camera taken away
  (CameraDevice `onDisconnected` / `onError`, e.g. a call taking it, `ERROR_CAMERA_IN_USE`, `ERROR_MAX_CAMERAS_IN_USE`,
  or the app sent to the background) is closed at once and never retried: the take finishes with what it has and Dart
  hears `ended {durationMs}` (0 when no picture was written yet: no file, and the bar keeps no take). A microphone that
  fails or is taken (another app, a read error) leaves the picture recording; transient audio focus pauses other apps'
  sound while a take records and is handed back after. The camera and the microphone are asked for together through
  the screen's Activity Result registry (MainActivity unchanged); `denied` once Android no longer asks. Received
  circles still play full screen on Android (D-226). The person's own take plays in the review before Send
  (`video_player`), and only it: `CirclePlayers.only` keeps the player to the recorder's `voice/rec/` folder, and any
  other path (a contact's circle, one already sent) opens full screen (`circles_test` "on Android only the person's
  own take plays in the app").
- **Verify.** JVM: `./gradlew :app:testDebugUnitTest` (`VideoNoteTest`: sensor orientations 0/90/180/270 with the
  stream turned, turned and mirrored, as is, or mirrored only; the camera stream size; the clocks; the warm-up; a
  camera taken by a call reported once). Device: `VideoNoteDeviceTest` on an Android 36 emulator, booted
  with an emulated front camera too, pulling each take's first picture (`circle-*.png`): one `video/avc` 720 × 720 track, one `audio/mp4a-latm` mono track, the length within 0.7 s of the
  take, a first picture with mean luma above 16, a flip mid-take into one file, `cancel` deleting it, a camera opened
  by another client mid-take ending the take by itself with a whole file, and the live picture drawn into a texture of
  the app's own Flutter engine. Seen on the AVD (2026-12-06, 5 of 5): the front camera (sensor 270, a stream Android
  turned and mirrored) and the back one (sensor 90, turned) both upright and the same way round, the index before the
  data (`ftyp moov free mdat`), 16–22 frames a second from the emulator's software encoder. Not yet seen on a phone:
  a hardware encoder (the emulator has only `c2.android.avc.encoder`, Constrained Baseline), a real front camera's
  orientation, a real call taking the camera, and the circle button in the running app.

## 2026-12-06 · A recording begun in portrait went sideways when the phone turned (`AntennaLocalRecorder.m`, `RecordFrameFit.kt`, D-176)

- **Symptom.** Found by reading the recorder: a video recording keeps the first frame's orientation for the whole
  file (`AVAssetWriterInput.transform`), so once the phone turned to landscape (or a camera of another size took over)
  the rest of the recording would stand sideways or upside down, or be scaled out of shape.
- **Cause.** `RTCCameraVideoCapturer` stamps each frame with the device's orientation (`RTCVideoRotation`), which
  changes as the phone turns, even with the app's screen held in portrait; a file's video track has one transform.
  On Android the writer took its orientation from the first frame too and dropped frames of another size, and a flip
  to the other camera turns the frames as well (front 270°, back 90° in portrait): the rest of the recording went
  upside down, or froze on a camera of another size.
- **Fix.** Frames that come another way than the first are turned to its orientation and fitted inside its size on
  black with CoreImage (`AntennaRecordingFit.m`), on Android with libyuv (`RecordFrameFit.kt`); frames that come the
  first frame's way pass as they are.
- **Verify.** `tools/recording-compose-check.sh` on a Mac (`recording_fit_check.m`: portrait, both landscapes, upside
  down and another size, video and full range NV12, with a negative control). Android: `CallCaptureDeviceTest` on an
  emulator (front camera, back camera, another size, landscape); without the fit it fails at the flip (frames at 90°
  in a recording at 270°).

## 2026-12-06 · A phone's two-file store: statements split at `;`, a history index before its columns, and what a rollback journal costs (`crates/antenna-core/src/store/split.rs`, D-164)

- **Symptom.** Opening a split store failed with `no such table: history.sent_files`, then with `no such column:
  topic_id` on `CREATE INDEX history.messages_topic`. **Cause.** The schema texts are applied statement by statement
  to put the history's tables into the attached file; a statement that starts with a `--` comment was not recognised
  as a `CREATE TABLE`, and a comment that holds a `;` cut a statement in two. And the history's tables were made from
  the base schema, which lacks the columns later upgrades add (`ALTER TABLE ADD COLUMN`), before the indexes on those
  columns. **Fix.** `split::statements` drops the comments before it splits; the history's tables are made, then their
  columns upgraded in that schema (`Db::upgrade_columns(conn, Some("history"))`), then the indexes. **Check.**
  `cargo test -p antenna-core --lib store::split`.
- **A transaction over two SQLite files is atomic only with rollback journals**, not WAL (SQLite's multi-file commit
  through a super-journal). On the build Mac (Apple silicon, `fullfsync` on, release) a send or a receive commits in
  about 35 ms over the two files against 5.6 ms in one WAL file (`store::split::tests::split_cost_against_wal`,
  `cargo test -p antenna-core --release --lib -- --ignored --nocapture split_cost`); `TRUNCATE` and `PERSIST`
  journals were slower still (44 ms). Many small statements in autocommit each pay for their own `fsync`: put them in
  one transaction (the split makes the history's tables so; the mailbox's cursor and its count are one commit).
  `locking_mode = EXCLUSIVE` made each commit slower (42 ms), not faster. A split store logs each commit and the tables
  it wrote at `trace` (`ANTENNAD_LOG=…,antenna_core::store::split=trace`): the way to see which flow makes which commit.

  one transaction (the split makes the history's tables so).

## 2026-12-06 · The type check scripts stop on a Mac with "profile[@]: unbound variable" (`tools/check-windows.sh`, `tools/check-darwin.sh`)

- **Symptom.** `tools/check-windows.sh` run on a Mac stops before cargo starts: `profile[@]: unbound variable`; with
  `--release` it runs.
- **Cause.** macOS ships bash 3.2 as `/bin/bash`. Before bash 4.4, `set -u` treats an empty array as unset, so
  `"${profile[@]}"` (empty without `--release`) is an error.
- **Fix.** Expand the optional array as `${profile[@]+"${profile[@]}"}` (and `${profile[*]:-}` in messages): nothing
  when it is empty, the elements as separate words otherwise, under every bash version.
- **How to verify.** `/bin/bash -c 'set -u; p=(); a=(x ${p[@]+"${p[@]}"}); echo ${#a[@]}'` prints `1` on a Mac; the
  script ends with `OK: clippy x86_64-pc-windows-msvc` there and on Linux.

## 2026-12-06 · The window's live file tests waited for files that were already saved (`apps/antenna_desktop/test/protocol`, D-165)

- **Symptom.** Against a daemon of this build, six window live tests failed on macOS: `plan.txt checked at the
  contact` (withdraw), `bad_state: already accepted` on the accept of a clean text (files), the described video never
  `checked` (media), `three files checked` (a name that is taken), `both have both recordings` (recording), and the
  two-sided run with "A Timer is still pending even after the widget tree was disposed". After the first fixes the
  withdraw test also found the receiver's card of a withdrawn offer reading `unavailable` after a reload.
- **Cause.** (1) Since D-165 as built (2026-12-02) a person's file the check passes is saved by the node itself: the
  tests of the owner's decision step waited for `checked`, which such a file passes in a moment or never shows.
  (2) A contact's call recording track is taken into the recording only when it passes as a person's video with plain
  tracks (D-176 as amended 2026-12-04, D-226); the recording test "recorded" a line of text as `video.mov`, which is
  rightly held for the owner. (3) A real bug in the window: when an offer's message event comes before its file event,
  the chat builds a card from the offer's line (`unavailable`), and a later `withdraw_file` receipt marked only the
  listed file, not that card; once the daemon deleted its copy, the stale card was all the chat had. (4) A chat on
  screen sends `mark_read` from inside the widget test's fake time, and its connect timeout is a fake timer: when the
  test ended while one was connecting, the timer was left pending.
- **Fix.** (1) The harness takes `holdPersonFiles: true` (`antennad --hold-person-files`, hidden, tests only, only ever
  holds more), used by the decision-step tests on the receiving nodes; a new live test checks the default: a person's
  clean text arrives saved and an accept answers `bad_state`. (2) The recording test writes the camera fixture
  `video-hdr.mov`, as the daemon's own recording tests do. (3) `applyFileReceipts` marks such a card withdrawn as well
  (`file_withdraw_test.dart`: "an offer whose message came before its file is still a withdrawn card after a reload",
  which fails without the fix). (4) The two-sided run lets real time pass and pumps before it ends.
- **How to verify.** On a Mac with a debug daemon of the same tree: `ANTENNAD_BIN=<path to antennad> flutter test
  --tags live --concurrency=1` with the six files `live_file_withdraw_test.dart`, `live_files_test.dart`,
  `live_media_test.dart`, `live_messenger_run_test.dart`, `live_recording_test.dart`, `live_update_auto_test.dart`;
  `flutter test test/widget/file_withdraw_test.dart`.

## 2026-12-06 · A contact's iPhone photo showed in the chat but not full screen (`image_thumbnail.dart`, D-226)

- **Symptom.** A HEIC photo from a contact draws in its bubble and in the viewer's strip, but opening it full screen
  shows "Couldn't show the preview image". A PNG screenshot from the same contact opens.
- **Cause.** Since D-226 a contact's camera photo is drawn only by the system thumbnail service (`QLThumbnailGenerator`,
  `.thumbnail`), at 1280 pixels for the chat and 4096 for the viewer. The service refuses sizes it will not render from
  a large photo (`QLThumbnailErrorDomain` error 0) rather than returning a smaller picture. Measured with
  `MediaShow.thumbnail` on 4032×3024 and 5712×4284 HEICs: the iOS 27.0 simulator returns 2048×1536 at 2048 and refuses
  3072 and 4096; macOS 27.2 returns 3072×2304 at 3072 and refuses 4096. Each refusal comes back in under 300 ms. The
  2016×1512 fixture opens at every size, so the checks with it did not show this. A PNG takes the daemon's safe preview,
  not this service.
- **Fix.** The viewer asks 4096, then 2048, then the chat's 1280, which reuses the bubble's picture when it is already
  drawn. Every step stays out of process, and a photo shown in the chat always opens full screen.
- **How to verify.** `flutter test test/widget/received_media_out_of_process_test.dart`: a Family contact's HEIC
  opens full screen when the service refuses sizes above 2048 or above 1280. With the old single 4096 request, both
  tests fail with no picture.

## 2026-12-07 · An Android call report named the Linux kernel's version as Android's (`call_report.dart`, `CallFacts.kt`)

- **Symptom.** A failed call's report from an Android phone said `system: Android 6.6.30` (or another kernel
  version) and `build unknown`, with no model, while an iPhone's said `system: iOS 26.1, iPhone17,2`.
- **Cause.** Android's side of `antenna/calls` gave no device facts, so the report fell back to `computerFacts()`,
  which reads Dart's `Platform.operatingSystemVersion`. On Android that is the kernel's `uname` (`Linux 6.6.30-…`),
  not the Android release, and its first digits were taken as Android's version.
- **Fix.** `CallFacts.kt` answers `facts` with the build, `Android ${Build.VERSION.RELEASE}`, the make and model and
  the network kind; `computerFacts()` gives nothing on Android. The report keeps an Android make from the phone makers'
  list and a model of a model's characters, so a name, an address or a host name is dropped.
- **How to verify.** `flutter test test/widget/call_report_test.dart test/host/android_call_facts_test.dart` (each of
  the channel, the make and model shape and the kernel version seen failing with the old code);
  `./gradlew :app:testDebugUnitTest --tests com.stillbyte.antenna.CallFactsTest`; on an emulator,
  `CallFactsDeviceTest` (Wi-Fi off → `cellular`, Data Saver → `cellular low-data`, no network → `none`).

## 2026-12-07 · `discardFrameWhenCryptorNotReady` does not decide whether a sender without a key sends (`group_call_crypto.dart`, D-210)

- **Symptom.** A negative control that set `discardFrameWhenCryptorNotReady: false` in `groupCallKeyOptions()` was
  expected to let the camera's frames out in the clear before the sender's own key was in; the check still saw 0 bytes.
- **Cause.** The option is about received frames. A sender's frame cryptor without a key for its index drops the
  encoder's frames by itself (missing key), whatever the option says.
- **Fix.** Nothing to fix: the sender fails closed in the WebRTC SDK, and the app adds its own rule (nothing is
  published before this device's key is in the cryptor, `group_call.dart`). A control that breaks the encryption is
  the sender's cryptor left off: then the picture decodes without the cryptor and before the key.
- **How to verify.** `integration_test/group_crypto_live_test.dart` on an Android emulator: `no-key-yet` reports 0 bytes
  with the option on and off; with the sender's cryptor off it reports ~150 decoded frames and fails.

## 2026-12-07 · `bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted`: no namespaces for the agent sandbox (`sandbox/linux.rs`, `sandbox/guard.rs`, D-71)

- **Symptom.** `antenna wake list` (and the probe's `detail` in the daemon's log) shows the sandbox `landlock` with
  `/usr/bin/bwrap (bubblewrap …): cannot create namespaces (exit status: 1: bwrap: loopback: Failed RTM_NEWADDR:
  Operation not permitted)`; the `wake_sandbox` tests print `SKIP: … [bwrap]`. Before the guard existed, the same tests
  printed `NOTE: landlock mode, a signal to another same-user process: victim alive=false`.
- **Cause.** Ubuntu ≥ 23.10 (24.04 included) sets `kernel.apparmor_restrict_unprivileged_userns=1`: an unconfined
  program may create a user namespace, but AppArmor gives it no capabilities inside, so bwrap cannot bring up the
  loopback of its network namespace (or mount its root) and stops.
- **What the node does now.** It runs agents, resident agents, team checks and local agents in Landlock mode with the
  supervisor's guard (signals only inside the sandbox, `connect` only to the spec's unix sockets and the bridge, D-71
  as amended 2026-12-07); the note line says `kind=landlock … guard=on`. If the guard cannot run (Yama
  `kernel.yama.ptrace_scope` ≥ 2, a kernel without seccomp user notification), there is no Landlock mode: the probe's
  `detail` says why and the work answers `sandbox_unavailable`. What Landlock mode still leaves open (the `/proc`
  process list) is in the same `detail`.
- **How an administrator gives bwrap its namespaces back** (system-wide; the node never changes this itself). An
  AppArmor profile that lets `bwrap` create user namespaces, `/etc/apparmor.d/bwrap`:
  ```
  abi <abi/4.0>,
  include <tunables/global>

  profile bwrap /usr/bin/bwrap flags=(unconfined) {
    userns,

    include if exists <local/bwrap>
  }
  ```
  then `sudo apparmor_parser -r /etc/apparmor.d/bwrap` and restart the daemon (the probe runs once per process). The
  broader alternative, `sysctl kernel.apparmor_restrict_unprivileged_userns=0`, lifts the restriction for every program.
- **How to verify.** `/usr/bin/bwrap --unshare-all --ro-bind / / --proc /proc --dev /dev -- true` as the daemon's user
  exits 0; `antenna wake list` shows `bwrap`; `cargo test -p antenna-cli --test wake_sandbox -- --nocapture
  --test-threads=1` runs the `[Bwrap]` cases instead of `SKIP`. Without bwrap, the same suite checks Landlock mode:
  `agent_cannot_kill_its_supervisor`, `spec_socket_is_reachable` and `session_bus_and_abstract_sockets_are_unreachable`
  pass with `guard=on` in the note line.

## 2026-12-07 · A phone in a group call sent its picture but received nobody's (`sfu_signal.dart`, D-210)

- **Symptom.** In the group call rig with the app itself as the third member (`tools/groupcall-rig/rig.py --android`),
  the others decrypted every frame the phone sent, but the phone's subscriber connection had no transceiver, no
  `inbound-rtp` and never a connection state: it decoded nothing of anyone.
- **Cause.** LiveKit offers the subscriber connection, with its ICE candidates, at once after the join (subscriber
  primary). `SfuSignal.responses` was a broadcast stream, and the engine listens only after it made its frame cryptor
  and two peer connections: everything the SFU sent in between was dropped, the offer first. The rig's other
  members signal through Go (`sfu-check`), which reads every message, so the app's own receiving path had not met a
  real SFU before.
- **Fix.** `responses` is a single-subscription stream: what arrives before the engine listens waits for it, in order.
- **How to verify.** `flutter test test/protocol/sfu_signal_test.dart` ("the SFU's offer right after the join waits for
  whoever listens later", seen failing with the broadcast stream: nothing arrived); the rig with `--android`: the phone
  decodes Alice's and Bob's pictures.

## 2026-12-07 · `pidfd_getfd on a child: Operation not permitted`: wakes refused now and then under load (`sandbox/guard.rs`, D-71)

- **Symptom.** On a host without bwrap namespaces, `antenna wake set` (and any start that probes the sandbox) answered
  `sandbox_unavailable … the supervisor's guard cannot run (pidfd_getfd on a child: Operation not permitted)` for one
  or two tests of a parallel `cargo test -p antenna-cli --test wake`, a different one each run; with
  `--test-threads=1` all passed.
- **Cause.** The probe spawns `/bin/sh`, waits until the child's `/proc/<pid>/exe` differs from its own, then calls
  `pidfd_getfd` and `process_vm_readv` on it. Two things meet: (1) a spawn returns as soon as the child releases the
  parent's memory (`posix_spawn`/vfork: `exec_mm_release`, at the very start of the kernel's `exec_mmap`), before its
  `exec` has switched to the new program; until then the child is a copy of `antennad`, which is not dumpable
  (SPEC §13), so ptrace access to it is refused. (2) For the same reason its `/proc/<pid>/exe` cannot be read
  (`EACCES`), and the wait loop took "unreadable" for "different" and went on at once. Under load the child is often
  still before its `exec` at that moment. (Once `exec_mmap` runs, the child holds `exec_update_lock`, which
  `pidfd_getfd` and `process_vm_readv` wait for, until it is dumpable again: the window is only before `exec`.) A
  dumpable test process never sees it, which is why the probe passed in unit tests.
- **Fix.** The child is `sh -c 'echo; read _'` with its output piped, and the probe waits (2 s at most) for that line:
  a line from the shell proves its `exec` is complete. No reading of `/proc/<pid>/exe`, no polling.
- **How to verify.** `cargo test -p antenna-core --lib -- sandbox::guard::tests::the_probe --nocapture`: 400 probes
  in parallel, under load, in a non-dumpable process (`PROBES: 0 of 400 failed`; before the fix `PROBES: 42…61 of 400
  failed, the first: pidfd_getfd on a child: Operation not permitted`); a parallel `cargo test -p antenna-cli --test
  wake` passes run after run.

## 2026-12-07 · Seatbelt rules that look like they hide processes and file names do nothing (`sandbox/seatbelt.rs`, D-71)

- **Symptom.** On macOS 27, a command in the agent's Seatbelt sandbox read the command lines of the user's other
  processes (`KERN_PROCARGS2`, `proc_pidinfo`) and got the full path of a file in a folder it could not list
  (`fsgetpath`), although the profile is `(deny default)` and names neither.
- **Cause.** macOS answers process information about every process of the same user whatever the profile says:
  `(deny process-info* (target others))`, `(deny sysctl-read (sysctl-name-prefix "kern.proc"))` and `(deny
  syscall-unix (syscall-number SYS_proc_info))` changed nothing (`sandbox-exec`); the environment is not returned.
  `fsgetpath(2)` is checked by no file rule, not even `(deny file-read* (subpath …))` on the folder. A
  `/.vol/<dev>/<ino>` path is turned into the real path before the sandbox sees it, so `getattrlist` on it is a
  metadata read of the real path. And `(remote ip "localhost:<port>")` matches `[::1]` as well as 127.0.0.1.
- **Fix.** Nothing secret goes on a command line (the wake prompt is on stdin); the profiles end with `(deny
  syscall-unix (syscall-number SYS_fsgetpath SYS_fsgetpath_ext))`; the bridge rule is `(remote tcp4
  "localhost:<port>")` (SBPL accepts no host but `localhost` or `*`). Names through `/.vol` follow file metadata, which
  the profile allows everywhere: documented, not closed.
- **How to verify.** On a Mac: `cargo test -p antenna-cli --test wake_sandbox -- --nocapture --test-threads=1
  file_names_are_not_found_by_inode_number the_bridge_is_reachable_only_on_ipv4_loopback
  another_agent_s_token_is_never_readable_from_the_sandbox`: `fsgetpath=denied errno=1`, `::1 refused`, and `NOTE`
  lines for what stays open.

## 2026-12-07 · The group call rig's Mac member counted none of the phone's frames (`tools/groupcall-rig`, D-210)

- **Symptom.** In the four-member rig (`rig.py --mac --android`) one run in two failed "the mac decodes android" with 0
  frames, while the Mac's cryptor reported `ok` for the phone and the phone decoded the Mac's frames.
- **Cause.** `mac_member` kept one receiver per participant to read `framesDecoded` from. Alice and Bob send video
  only; the app sends audio and video, and when the audio receiver came second it took the video's place: an audio
  receiver decodes no frames. Whether a run passed depended on the order the SFU's tracks arrived in.
- **Fix.** Every receiver gets its cryptor; frames are counted on the participant's video receiver only, and the log
  names each receiver's kind (`receiving <id> audio|video`).
- **How to verify.** The rig's log shows the phone's two receivers; the run passes whichever comes first, and with the
  phone's sender cryptor left off the Mac still decodes none of its frames.

## 2026-12-07 · The iPhone's release build had no group call keys (`ios/Runner/Core.xcconfig`, D-210)

- **Symptom.** In an iPhone release build the group call could not get a single frame key: `antenna_mobile_group_call_key`
  is not in the app's export table (`dyld_info -exports Runner`), while the other core functions Dart looks up are. A
  debug build has it, so nothing failed before a phone's own build.
- **Cause.** Dart finds the core's C functions by name in the app's binary (`DynamicLibrary.process()`); nothing native
  calls them, so the release link keeps only those named as roots in `ANTENNA_CORE_ABI` (`-Wl,-u,…`), and the group
  call key was added to the core after that list was written. `EmbeddedCore.groupCallKey` treats a missing function
  as a refused key (`null`), so the call had no keys: the sender's cryptor holds every frame and nothing decrypts.
- **Fix.** `antenna_mobile_group_call_key` is a link root in `Core.xcconfig` and part of `ios/archive.sh`'s export
  check.
- **How to verify.** `flutter test test/host/ios_core_abi_test.dart`: every `antenna_mobile_*` name in `lib/` must be in
  both lists (seen failing without the fix, on this function); `ios/archive.sh` refuses an archive that does not export
  it (a release build of the day without the fix: "antenna_mobile_group_call_key NOT exported").

## 2026-12-08 · "typing…" does not show for a contact (`crates/antenna-core/src/typing.rs`, MAILBOX §4.11, D-231)

- **Symptom.** One side types and the other never sees "typing…", while messages arrive.
- **Causes, in the order to check them.** (1) The sender's `typing` reply says why: `presence` (the sender keeps the
  contact at level 1–2 and Normal, or Limited or Blocked: D-174 lets it show nothing), `update` (the contact's node has
  no `typing/1` yet), `mailbox` (no mailbox of the contact this node may write to), `not_accepted`. (2) The contact's
  mailbox server is older than D-231: its `GET /mbx/v1/info` has no `quiet` role, so the sender never puts a frame
  there and the reader never asks (`antenna-server --check <url>` prints the roles). A client learns the role at most
  10 minutes after the server is updated. (3) The receiver is not polling: a phone with the app in the background or
  locked sees no typing, by design (nothing is kept for later). (4) The receiver keeps the sender Blocked.
- **Not a bug.** "typing…" may stay up to about 5 s after the person stopped (one frame per 5 s; the window turns it
  off after 6 s without a keystroke), and it goes off by itself 15 s after the last frame.
