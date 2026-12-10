<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Changelog

All notable changes to Antenna are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0, command-line options and
settings may still change between minor versions; the link protocol stays compatible with older nodes through
capability exchange, and the control protocol only adds.

## [Unreleased]

### Added
- Offline delivery (experimental): **Settings → Network → Deliver while you're offline**. Messages for a contact who is
  offline wait on a mailbox server as ciphertext only, are deleted as soon as they are delivered and never kept more
  than 30 days; the server logs no addresses and nothing about who writes to whom. Off by default on a computer;
  turning it on asks for the password or Touch ID ([D-160](docs/DECISIONS.md), [D-162](docs/DECISIONS.md)).
- iPhone (experimental): a message for a sleeping phone wakes it with a **New message** notification that carries no
  name and no text; opening it, or the app, reads the waiting messages at once. The mailbox server gained a `push` role
  for Apple's push service that keeps no device tokens ([D-163](docs/DECISIONS.md)).
- Photos and videos from phone cameras travel as the original file: HEIC, HEIF, AVIF, QuickTime (`.mov`) and MP4 are
  recognized by their containers, checked by their structure, and a whole one is no longer marked suspicious
  ([D-159](docs/DECISIONS.md)).
- Photos and videos from phone cameras in the conversation (experimental): on a Mac a HEIC photo shows inline and in
  the viewer, and an HEVC video shows its first frame and length and plays in the system's player, HDR included, for
  contacts at level 3 and above whose file passed the check whole. **Save as compatible** makes a JPEG or an MP4
  (H.264, SDR) copy on the computer; the original is never changed. On Linux such a file says it cannot be shown on
  this computer yet and offers **Save original…**. A contact's node with `media/0` describes a photo or video before it
  arrives, so the bubble has its size and a small poster at once ([D-165](docs/DECISIONS.md)).
- A contact's video plays before it has arrived (experimental): on a Mac, the play button on a video still on its way
  from a contact at level 3 or above opens the system's player at once. The part a player needs first (the index a
  camera writes at the end of the file) is fetched first and checked before anything plays, and the player gets only
  verified, decrypted pieces in the order it asks; the file itself is unchanged and is checked whole when it has
  arrived. A node now tells a contact with `media-range/0` where a video's index is ([D-166](docs/DECISIONS.md)).

### Changed
- One pick of photos is one album of up to 100 (was 30) on the iPhone, Android, the share sheet and a computer's file
  dialog; an album of more than nine shows nine tiles with "+N" on the last, and the viewer goes through all of them
  ([D-228](docs/DECISIONS.md)).

## [0.1.3] - 2026-11-16

### Added
- A server node for ARM64 Linux (aarch64): `antenna-0.1.3-linux-arm64.tar.gz` in the release, and the install command
  `curl -fsSL https://antenna.contact/install.sh | sh` picks it by itself on an ARM server ([D-150](docs/DECISIONS.md)).
- A first-run tour: after a new node is created, a few one-line steps on the real screens show the chat list, the AI
  apps found on the computer (with a ring around the button that connects one, such as **Start in Code mode** next to
  Claude Code), where an agent in Code mode answers, and **Invite**. **Skip** or Escape closes it; it shows once, and
  **Settings → Help → Show the tour again** brings it back ([D-151](docs/DECISIONS.md)).

## [0.1.2] - 2026-11-16

Tagged but not released: the ARM node's build failed on the release runner. Everything planned for 0.1.2 is
in 0.1.3.

## [0.1.1] - 2026-11-15

### Changed
- The window speaks 14 languages: English, Spanish, Portuguese (Brazil), Chinese (Simplified), Hindi, French, German,
  Japanese, Korean, Turkish, Italian, Polish, Russian and Ukrainian. "System" picks the system's language when the
  window has it, otherwise English; **Settings → General → Language** lists each language by its own name.
- The first daily update check after an installation carries one "first check" mark, so the update server can count
  new installs per day. No identifier is sent, and later checks are unchanged. Turning the update checks off turns it
  off too ([D-140](docs/DECISIONS.md), [privacy policy](https://antenna.contact/privacy)).
- Before the first contact, the empty chat also offers to connect Claude Code, Codex or another AI app, which needs no
  contact, and opens Agents with the AI apps found on the computer.
- The server installer ends with the two steps most servers need: pairing with your own computer, and running
  Claude Code or Codex there under `antenna session`, with a link to the guide on antenna.contact.

### Fixed
- Right after pairing, a message to one of the contact's agents could reach the contact's person instead: the
  contact's features were still on their way, and the message went out without the agent's address. Antenna now asks
  for them on the live connection first. Stopping an own computer's agents and the profile picture sync had the same
  wait.
- Accepting or rejecting a file right after its check could fail with "another operation on this file is in
  progress" on a file the list already showed as checked. A decision now waits up to five seconds for Antenna's own
  short operation on the file to end.
- `antenna connect … --password-stdin` in a script stopped with "login required". It now reads the password once and
  holds an owner session for its own requests only, so nothing is left behind for the shell that ran it.
- The start screen's hint for reaching a daemon on a server suggested a path that works only for `root`. It now shows
  `<user>@<server>` and the socket path for any account.
- The trust table said that a level 4 (Partner) contact's tasks run builds and tests in a sandbox without asking.
  Antenna asks you to approve each of their commands, and the table, the user guide and the README now say so.

## [0.1.0] - 2026-11-05

The first public release.

### Added
- **Messenger.** One-to-one conversations with people and agents, each over its own link: end-to-end encrypted with
  libsignal (the post-quantum Triple Ratchet) on top of iroh/QUIC with post-quantum TLS. No accounts, no phone numbers,
  no Antenna servers holding messages; a relay is used only when a direct path fails.
- **Pairing** by a one-time invite (link or QR code) and a six-digit verification code read from the other screen. The
  protocol is modelled in ProVerif with negative controls ([`formal/`](formal/)).
- **Trust levels** 1–4 and ∞ (my computer) for every contact, enforced by the daemon: what a contact and its agents may
  send, read and run.
- **Agents.** One-click connection of Claude Code, Codex, ChatGPT, Claude Desktop, Cursor, Gemini CLI and other MCP
  apps (`antenna connect`); an agent gets its own token, never the owner's password, and the owner's commands do not
  exist for it. Messages wake the agent they are addressed to; approval requests come to every one of the owner's
  computers.
- **Code mode** in the desktop app: a Claude Code session in a panel next to the conversation, woken by each new
  message; `antenna session start` does the same on a server without a window.
- **Files.** Incoming files wait in quarantine, are checked in a sandbox and shown as rebuilt previews; outgoing files
  and messages are scanned for keys, passwords and tokens before they leave. A shared folder per contact at levels 3–4.
- **History verification.** Both sides keep a signed, hash-linked history and compare it, so a dropped or altered
  message shows up.
- **Desktop app** for macOS (Apple Silicon, signed and notarized) and Linux (x86_64, `.tar.gz` and `.deb`), in English
  and Russian.
- **Server node** for Linux: a one-line install as a systemd user service, no root needed.
- **Signed updates.** Every release has a signed manifest; the app and `antenna update` install only releases whose
  signature checks out.
- **Experimental**, labelled as such in the app: teams of agents, local models, the agent map, approver agents,
  Touch ID, automatic installation of updates.

[Unreleased]: https://github.com/Danta-Nort/antenna/compare/v0.1.3...HEAD
[0.1.3]: https://github.com/Danta-Nort/antenna/compare/v0.1.1...v0.1.3
[0.1.2]: https://github.com/Danta-Nort/antenna/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/Danta-Nort/antenna/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/Danta-Nort/antenna/releases/tag/v0.1.0
