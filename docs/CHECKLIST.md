<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Feature checklist

What every new or changed feature is checked against before it ships. Each line came from a class of bugs that testers
found; a report is fixed for its whole class, gets a regression test for the class, and adds or sharpens a line here.
In parentheses: the class and the tickets or decisions it came from.

## Where the person meets it

- Every place the user meets it is checked, not only the screen it was built on: phone and computer, sender and
  receiver, one-to-one, group, Support and agent chats, the chat list row, the long-press preview, search, the photo
  viewer, All media, notifications. (one action, several paths: T-12, T-20, T-22)
- One action has one code path. A second picker, a second send button or a second bubble renderer for groups or albums
  is a bug in waiting; if one must exist, a test runs the same message through both. (T-7, T-21, T-22, T-20)
- **Every place the user meets it: direct chat, group, Support, agent chat, phone and desktop.** A message's words are
  drawn by one widget, `TextBubble` (`apps/antenna_desktop/lib/ui/chat/text_bubble.dart`), in every chat screen (a
  person, Support, an agent, a group, Note to Self, a local agent, a contact still being reached), so a tap on an
  @name, "Read more", selection, the right-click menu, the quote and "Forwarded" are the same everywhere; what differs
  between chats (a group's larger words, a meta line under the bubble, a refused message's fill) is a parameter, never
  a second bubble. A group's and Note to Self's attach and paste go through the one send review on a phone and a
  computer, which starts with the words typed in the chat's field. Tests: `test/widget/every_chat_features_test.dart`
  (a mention tap, a web address, a reaction, edit, delete, reply, pasted photos with typed words, photos with a voice
  message: each chat type on a phone and a computer, where the feature applies) and
  `test/widget/one_bubble_guard_test.dart` (every chat screen draws a message's words inside `TextBubble`; no screen
  makes a `BubbleText` of its own). (one action, several renderers: T-7, T-12, T-20, T-21, T-22)
- Every way into a feature (library, camera, files, share sheet, paste) goes through the same screen and the same send
  path: on the phone the send review (`apps/antenna_desktop/lib/ui/send/send_review.dart`) opens for every attach in
  every chat that takes files, and only its Send sends; a new way in calls `attachAll` or `openSendReview`, never a
  send of its own. `test/widget/send_review_test.dart` runs each way in each chat. The iPhone's ways in are rows of
  the same table: Share → Antenna hands its files to the app (the extension only copies them into the app group's
  inbox; `lib/phone/ios_share.dart` moves them out and opens "Send to…"), and the pasteboard's pictures and files come
  through every chat field's own Paste (`PasteFilesScope` and `filePasteMenu`, `lib/ui/chat/paste_files.dart`): a new
  chat field uses both. A copy made for a way in (shared, pasted) is deleted when nothing sends it: "Send to…" closed,
  ✕, a full album, no field in focus. (T-29, T-35)
- Every message kind supports the same actions in every chat type, on both sides: a text, a photo, an album's photo,
  a voice message, a video and a file offer Reply, Forward, Select and Delete (and Copy, Select text and Edit for a
  text, Delete for everyone and Info for one's own) in a chat with a person, a group, Support, an agent's chat and
  Note to Self (there without what needs a second side: Delete for everyone and Info), and the receiver sees the quote,
  "Forwarded", "edited" and the deleted line. One table decides it
  (`apps/antenna_desktop/lib/state/message_actions.dart`) and draws the phone's long-press menu, the swipe to reply,
  selection mode and the computer's right-click menu; a new kind or chat is a row of its table test
  (`test/unit/message_actions_test.dart`), never a menu of its own. (message actions: T-30, D-215)
- An action on a message works on every own device and for every message state (saved or not, arrived or arriving,
  checked or held), or it is refused with a reason the person reads: what one device does to a message or a note (an
  edit, a quote, a deletion) is the core's and reaches the owner's other devices through it, never a file of one
  window; a received file is forwarded from the core's own copy without being saved first once its check passed it
  clean, and a file not checked yet or held says so. Every way into the action (the message menu, selection, a file's
  own menu, the photo viewer) is the one path (`forwardMessage`, `forwardTargetOfFile`). Tests:
  `crates/antenna-cli/tests/msg_actions.rs` `a_received_file_is_forwarded_unsaved_only_when_its_check_passed_it`,
  `crates/antenna-cli/tests/notes.rs` `a_notes_edit_quote_and_deletion_reach_every_own_device`,
  `test/widget/message_actions_test.dart` "a received file not saved", `test/widget/notes_test.dart`. (forward only
  after saving, note edits on one device: T-35, D-216)
- The same action is compared with a reference messenger (Signal, Telegram, WhatsApp, iMessage) before it ships: what
  they show, where, after which tap. (parity asks: T-1, T-5, T-6, T-28)

## What it is stays what it is

- A sent item stays what it is from the tap through delivery and restart: a photo, an album and a voice message
  look the same at the tap, delivered, after the files are read again and after a restart, with or without the app's
  own copies, and a picture whose preview copy could not be made is still a picture. Every sent item is drawn from the
  core's record of the files it sent (`files_sent`, D-222), never from what the window remembers; `fileLookOf` has one
  branch for a sent item, which reads only the record. Tests: `test/widget/sent_item_record_test.dart` "a photo album
  and a voice message", "a picture whose preview copy could not be made is still a picture",
  `crates/antenna-cli/tests/sent_files.rs`, `crates/antenna-core/src/sent_files.rs`
  `a_sent_file_keeps_its_kind_length_waveform_poster_and_fate`. (sent items: T-9, T-23, T-25, T-26, T-27)
- A sent item stays what it is (picture, album, voice message with its length, file) from the tap through delivery,
  on both sides, and after a restart, a resume, a refresh of the files and the contact's answer. (sent media state:
  T-9, T-23, T-26, T-27)
- Its look comes from a durable record (the core's), never only from what this window happens to remember; a missing
  preview shows a photo placeholder, never a file row. (T-23, T-25, T-26, T-27)
- Photos sent together are one album from the tap on; nothing in between (a row, a stand-in) splits it. (T-26, T-27)
- Delivery state is the truth: nothing delivered still offers "Cancel sending", nothing queued shows as sent. (T-9, T-3)
- A sent file's fate (held or blocked by the contact's check, declined by the contact) says the same whole words in
  every look the file takes: a card, a row, and a photo's tile, whose badge says them (`sentFateLines`); a check is
  never "declined". `test/widget/file_fate_test.dart`. (a sent photo lost its reason as a picture tile: T-27, D-129)

## Media

- One classifier decides what a file is: `apps/antenna_desktop/lib/state/media.dart` (`sniffMedia`, `mediaClassOf`,
  `mediaClassOfPath`), by content: the owner's own file by its first bytes, a chat's file by the type a check found in
  its bytes. No other code checks a MIME prefix or an extension list; `test/widget/media_classifier_guard_test.dart`
  fails when one appears. (T-26, T-27)
- One thumbnail widget for every photo kind (HEIC included), in the composer too: `PhotoThumb`
  (`apps/antenna_desktop/lib/ui/files/photo_thumb.dart`) draws every small photo (the composer's square and chip, a
  Send under way, the bubble and album tile, Note to Self, the viewer's strip), decoded at the size it is drawn (a
  photo too large to read whole included). A place never picks its own subset of photos (`MediaClass.picture`,
  `isImage`): any `isPhoto` is a picture, and a photo with nothing to show is a photo tile, never a file row; the
  guard test fails on such a check. (T-33)
- Both sides: what the sender sees of a photo and what the receiver sees are checked, the sender's own view included,
  before and after the send, after a restart, and when its preview copy could not be written. (T-26, T-27)
- Every chat type: one-to-one, Support, agents' chats, groups and Note to Self draw photos with the same album
  (`ChatAlbum`) and open the same viewer (`ImageViewer`); a message request carries no media. `test/widget/gallery_test.dart`
  runs one pick through each. (T-27)
- A video is a video on both sides in every chat type (a poster, Play, the length; the system's player), never a file
  row because this device lost its copy: the phone keeps the video it sent (`VoiceFolder.keepSentVideo`), as it keeps
  a photo's preview copy; only the D-165 gate keeps a received one a row. `test/widget/gallery_video_test.dart`.
- A caption belongs to its photos: the text sent right after them is drawn under the album, as wide as it, on both
  sides and in every chat (`captionFollows`, `CaptionedMedia`); it goes only once all of them went. It stays a message
  of its own: its long-press menu, swipe to reply, edit ("edited" and the time under the album are its own) and delete
  (deleted for everyone, the album stays without it). (T-29, T-30)
- A voice message is a caption by the same rule, never a second path: wherever photos wait to be sent (the send
  review, the chat's bar) the microphone sits beside Send in every chat that takes voice messages, and one Send sends
  the photos, then the voice message; every chat draws it under the album as wide as it (`VoiceCaption`), on both
  sides, a phone and a computer, one photo or many. `test/widget/voice_caption_test.dart`. (a photo and a voice message
  apart, and no voice message for picked photos: 2026-12-04)
- One multi-select is one album in the order picked, up to the picker's limit (30); a photo that is not ready (being
  sent, being checked, its original not here, held by a gate) is a placeholder tile in the album, never a file row
  and never a name. (T-26, T-27)
- The viewer: a swipe sideways pages through the chat's photos, a swipe up or down closes it with the photo following
  the finger, a pinch zooms, Back closes it; a photo with nothing to show still swipes and closes. (T-27, T-28)
- A hero's two ends have their final rect from the first frame, whatever their pictures' decode state: the
  viewer's picture fills its page box until it is decoded (an Image with nothing decoded has no size, so the flight
  would land on a point and the photo jump to full screen), and the bubble's own decoded picture flies under the
  viewer's copy while that decodes. `test/widget/photo_gestures_test.dart` ("first open"). (a photo's first open
  played backwards: T-40)
- Every full-screen pager of photos (the viewer, the send review) is the one `PhotoPager`
  (`apps/antenna_desktop/lib/ui/files/photo_pager.dart`): each page clipped to itself and a gap between two while
  paging, as Photos and Telegram; mid-swipe no two photos' painted areas meet, and a zoomed photo paints only inside
  its page. `test/widget/photo_paging_test.dart`. (photos ran into each other while paging: 2026-12-04)
- Gestures are the framework's and the platform's components (`PageView`, drag recognizers, `InteractiveViewer`),
  never a gesture engine of our own. Check each with real pointer events: a short fast flick, a slow drag past and
  short of the threshold, a swipe during an animation (never dropped), zoomed in and at rest, and a move that drifts
  sideways; no widget is inserted or swapped under the finger mid-gesture. `test/widget/viewer_gestures_test.dart`.
  (T-31)
- A gate that keeps a received photo from being decoded (D-165, D-174) still shows the photo's tile, with the gate's
  own action on a tap, and never weakens the gate. (T-27)
- A voice message's length and waveform are part of it on both sides, in every chat (a person, a group, Support, an
  agent's chat, Note to Self), a phone and a computer: the receiver never shows 0:00 or a flat line. What describes
  it is never best effort that can silently fail: the sender's description goes for any file it sent, whatever the
  contact did with it; a description that comes later updates the shown record; where nobody described it, the
  receiver's own check reads the length from the file, and the one bubble (`VoiceBody`) draws a neutral waveform and,
  for a length not known yet, a dash. Tests: `crates/antenna-cli/tests/voice_length.rs`,
  `test/widget/voice_every_chat_test.dart`, the live `test/protocol/live_messenger_run_test.dart`. (0:00 on the
  receiver's phone: 2026-12-04, D-218)
- A video message (D-213) is decided by the same classifier (`isVideoNote`: a video by content, named
  `circle-….mp4`, square), goes through the same send as a camera's video (original bytes, server first), is drawn
  by one renderer in every chat type on both sides (`CircleView`), and plays through one "what plays with sound" for
  the app (`SoundFocus`: a circle and a voice message never sound together). A new kind of media is a convention the
  classifier reads, never a second pipeline. `test/widget/circles_every_chat_test.dart`. (D-213)
- A file shows what it holds, not its format: its title (`fileTitle`, `apps/antenna_desktop/lib/state/file_title.dart`:
  the name without the extension) and a content icon (`contentIcon`) in every place that draws or says it (a chat's
  row and card, a group, Note to Self, the Files and Media pages, the send review, a quote, the chat list's row, every
  notification, the iPhone extension with the same pattern); the full name only in the file's menu, Save and Share.
  A new place calls `fileTitle`, never `f.name`. `test/widget/file_quicklook_test.dart`, `test/unit/
  file_title_test.dart`. (`contract.pdf` as a headline: 2026-12-04, D-220)
- One file-open path behind the gate: every tap on a file goes through `openFile` (`apps/antenna_desktop/lib/ui/files/
  file_open.dart`; a note's file `openNoteFile`), and only `quickLookGateOf` decides what Quick Look gets: the
  daemon's saved and passed copy under the photo gate's rule, or the owner's own (kept on the phone by `SentFiles`).
  A file offered, being checked, waiting, held, flagged or from a contact the gate keeps out never reaches it, from
  any place; the test runs each blocked state and was seen failing with the gate removed. (D-165, D-220)
- An edited copy goes back through the send review: a copy marked up or signed in Quick Look (or edited anywhere
  else) becomes a picked file of the same chat's send review (`openSendReview`), never a send of its own; ✕ deletes
  it and the original is never changed. `test/widget/file_markup_test.dart`. (D-220, T-29)
- Every way the iPhone picks from the person's photos (one, several at once, the recent photos in "+") copies the
  picked item with one function, `MediaCopy` (`apps/antenna_desktop/ios/Runner/MediaCopy.swift`): the original, without
  where it was taken. The app never reads the library: only the system's picker, full screen or embedded, and no
  permission beyond adding a saved photo. `test/widget/photo_privacy_guard_test.dart`. (several photos kept their
  location: 2026-12-04, D-170, D-219)

## The same person everywhere

- The same person looks the same everywhere: search, request, contact list, chat header, notification, calls (and Find
  by @name, the long-press preview, the group pickers and members, the call and ring screens). One widget,
  `PersonAvatar` (`apps/antenna_desktop/lib/ui/widgets/person_avatar.dart`), draws every person from one set of
  sources: the contact's picture, the Support mark, the agent mark, the directory profile (D-207) and drawn pictures; a
  message request with a proven `@name` shows its sender's profile. A new screen uses it, never an `XAvatar` of its
  own. `test/widget/person_look_test.dart` (a person with a picture, an agent and Support on every screen, and the
  request row and page), `test/widget/person_avatar_lint_test.dart` (no direct `XAvatar(` outside the widget and its
  exempt list). (identity: T-8, T-10, T-15, T-16, T-24)
- One person is one contact: adding someone already here, or both sides adding each other, leaves no request and no
  second chat. (T-10, D-193)
- A change to a person (accepted, new picture, new name) shows at once on every screen, without reopening the app.
  `test/widget/person_look_test.dart`, group "a picture that arrives later shows on every screen at once" (a drawn
  picture and a photo the daemon checks after it arrived). (T-15)

## The look of a conversation

- **Two sides at a glance, in both themes.** Every bubble takes one of the two fills of `XBubble`
  (`apps/antenna_desktop/lib/theme/tokens.dart`): mine the brand blue with white words, the other side's `inFill`, a
  surface clearly apart from the chat's background (≥ 1.3:1 dark), with no border; a bubble never picks a fill of its
  own. Check a new bubble kind on the dark theme next to the background, not only on white.
  `test/widget/bubble_look_test.dart` computes the ratios from both palettes and checks every kind's fill. (bubbles
  that blend into the background: T-36, D-UI-49)
- **Every message says when it went and whether it arrived, the same way.** Every kind of my own message (a text, a
  voice message, a photo, an album, a file, a video, a forwarded one, a reply) shows its time and the delivery mark
  (sent, delivered, read) from one widget, `MessageMeta` (`apps/antenna_desktop/lib/ui/chat/message_marks.dart`), in
  the bubble's bottom right corner or on a pill over a picture; a new kind passes its message's entry to it, never a
  mark of its own. `test/widget/delivery_marks_test.dart`. (ticks only on some messages: T-36)
- **Nothing on the phone opens a sheet for what a messenger shows in place.** A long message reads whole in its bubble;
  only a very long one has "Read more", which opens it in the same bubble; Copy and Select text come from the message
  menu. No reader sheet, dialog or route for a message's own content. `test/widget/long_message_test.dart` runs every
  chat type on a phone and a computer. (Show all and a separate window: T-36, D-UI-50)
- **One long-press menu for every message.** A long press on a phone, on any kind (a text of any length, a photo, any
  photo of an album, a photo with its caption, a voice message, a file, a video, a circle) in any chat (a person,
  Support, an agent, a group, Note to Self), opens the one menu of its row (`MessageMenuScope`,
  `apps/antenna_desktop/lib/ui/chat/message_menu.dart`): the whole row lifted over the blurred chat, the reaction bar
  above it and the menu under it, none covering another; a message taller than the room is drawn smaller to show
  whole, a long text scrolls in its box. No widget inside a chat opens a menu of its own at the finger. Select selects
  the pressed row at once, the whole album for an album's photo. `test/widget/long_press_menu_test.dart` runs every
  chat type × kind on a phone with its notch. (the bar and Forward over an album's photo, Select needing a second tap:
  T-41)
- **Own messages sit on the right and incoming on the left in every chat type and every kind, from the first message
  of a fresh chat; a caption is never narrower than the same text as a plain bubble.** A person, Support, an agent, a
  group and Note to Self; a text, a photo, an album, a voice message, a file, a video, a circle and a reply with its
  quote; the history head and the day pill above them: mine ends within the list's padding of the right edge, theirs
  starts within it at the left. A caption under a narrow portrait, a wide landscape or a square photo is as wide as
  its words up to the widest plain bubble, never narrower than the photo, and the photo stands at the outer edge in
  line with it. `test/widget/message_sides_test.dart`, `test/widget/caption_width_test.dart`. (T-37, T-29, T-43)

## Words the person reads

- A message is described in the same words wherever it is summarised: chat list row, iOS and Android notifications,
  previews (Photo, Video, Voice message 0:07, a file by its name). (T-2, T-25)
- No internal text reaches the person: no protocol lines (`file: … blake3 …`), exception names, developer hints or
  error codes; every string is in the app's languages. (T-4, T-7, T-8, T-25)
- An error or hint appears where the person is looking (above the field, not over the button they hold). (T-11)
- **Needs a native speaker's check:** `requestsHeld` and `requestNotYourContact` (`apps/antenna_desktop/lib/l10n/`,
  the held requests and "Not your contact", D-190 amended 2026-12-05) in de, es, fr, hi, it, ja, ko, pl, pt, tr and zh;
  en, ru and uk are checked. Remove a language from this line once a native speaker has read both strings in the app.

## The phone is not a computer

- It works on iOS without starting a process (no chmod, no helper tools, no clipboard tools); a guard test covers the
  code the phone runs. (T-26)
- Framework defaults are checked on the phone (deep linking, routes, scene delegates); a link that opens the app goes
  only to our handler. (T-4)
- Every folder the phone writes is inside the app's own folders (Application Support, the App Group), never a desktop
  path such as `~/.cache`. (T-26, T-27)
- Every outcome of a system call is handled: cancel, swipe-dismiss, permission denied, too short, timeout, a second
  tap while the first is open. (T-8, T-11)
- Nothing on screen depends on "selected" meaning "on screen": on a phone Back closes the page but may keep the
  selection; reads, badges and highlights follow what is actually visible and whether the app is in front. (T-18, T-19)
- **What is on screen survives folding.** A choice the person made on one screen (the folder shown, a sheet being
  edited, the order being dragged, the scroll position) lives in the app's model or a storage key, not in the state of
  a widget that one layout builds and the other does not; the wide layout follows the width (`LayoutBuilder`), meets at
  the hinge the system reports, and puts nothing across it; a sheet opened before folding is still open, with its
  draft, after. `test/widget/folders_test.dart` "iPhone Duo inner screen…" and "folding with Change order open…".
  (D-230, docs/IPHONE-DUO checklist §6–§7)

## Suspend, resume, sleep

- Every action the owner takes right after the app comes back (send, react, call, accept) waits for the core and goes;
  the person never sees the park's `locked`. (T-13, D-164)
- Every new action works in the first second after the app comes back: it reaches the core only through the daemon
  client's one gate (`apps/antenna_desktop/lib/protocol/src/core_gate.dart`, `CoreGate`), never through a wait of its
  own. A command that must not wait (the way in, the lock, a call's own steps) is added to the gate's lists on purpose,
  and the guard pins them. Tests: `test/widget/resume_gate_test.dart` (one row per action: send, react, call, file,
  voice, edit, delete; a new action is a row) and `test/widget/core_gate_guard_test.dart`. (T-13, T-14)
- No file lock is held when iOS suspends the app (0xdead10cc); a new store or database joins the park's release.
  (T-14, D-164)
- Every new way the core opens or stays open in the background (a push, a call, a background launch, a task that
  outlives the app's own) runs under the guard (`AntennaPlatform.guardInBackground`: a background task whose expiry
  releases the core), and ends with a park the moment its reason is gone. Nothing in the background relies on a Dart
  timer or on the app's own delays: iOS suspends the app without running them. Whatever needs the node afterwards
  opens it again (`coreForCall`). A test per path: `park_test.dart`, and in `antenna-mobile` an open followed by the
  expiry's release leaves nothing of the folder open. (T-14, T-32, D-209)
- Everything the phone does in the background for the person is checked from a closed app too, not only a parked one:
  a new process starts locked and holds no owner session, so a background path that needs the node either needs
  nothing more than the device slot or gets a session of its own scoped to that one job (a call: `call_session`).
  The person's own gate stays up, and what the job opened locks again when it is over. A test in `antenna-mobile` from
  a cold start, and in the app from a locked model. (D-217, D-164, D-209)
- A feature works with a contact who is asleep and never connects directly: what a node knows of its contact
  (features, mailbox) arrives through the mailbox, not only on a live connection. A feature gated on the contact's
  feature list also works for contacts paired before it existed; never gate on a cache only a connection renews.
  Guards: `tests/mailbox.rs` `an_update_reaches_the_contact_through_the_mailbox_without_a_connection`, and on a
  sleeping phone `tests/extension.rs` `a_contacts_new_features_wait_on_a_sleeping_phone_for_the_app`. (T-3, T-20,
  D-181, D-211)
- A new kind of mailbox frame is decided for the sleeping phone: the notification extension (no session) either shows
  it or leaves it in the spool for the app (rolled back, `Received::deferred`); it never commits it where nothing acts
  on it, and the texts behind it still show. A test in `tests/extension.rs` per kind. (T-20, D-211)
- An older node refuses a frame it cannot parse for good (`bad_request`), so the frame leaves the mailbox and nothing
  behind it is stuck; frames carry `deny_unknown_fields` so one never parses as another kind. (D-201, D-211)

## Notifications

- Every notification kind says who and what: a text, a photo, a video, a voice message, a file, a file request, a
  message request (what, never who: D-184), a call and a missed call, a wake, an SOS and "I'm OK"; in every chat: a
  person, a contact nobody named (their own name), Support, a contact's agent ("Anna · Helper"), a group ("Anna in
  Family", or the group's name for a member who is not a contact). Only the owner's "show nothing" says "New message".
  (D-184, D-212)
- The words are the chat list row's (`message_words.dart`, the iPhone's `Localizable.strings` checked against them).
- Notifications are grouped by chat (a contact's or a group's thread); a tap opens that chat.
- Nothing a person does not read wakes a notification: read marks, renames, membership changes, a muted or blocked
  group, a blocked contact.
- Checked with the app in the background, locked (PIN), right after leaving it, and closed (swiped away); the sender's
  photo instead of the app's icon needs the Communication Notifications capability on the App ID.

## Settings

- Every option is an item of the one settings tree (`apps/antenna_desktop/lib/ui/settings/settings_tree.dart`) under
  exactly one category, with its search words and a builder per surface; the phone's pages and the computer's
  sections are drawn from the tree, never by placing a widget on one screen by hand. A category with nothing in it
  is not shown; the phone's top level holds my page and category rows only, no switches. An option both surfaces
  have sits under the same category on both. `test/widget/settings_tree_test.dart`. (one long list on the phone:
  T-34)
- **Mine on the right, theirs on the left, at any length.** In every chat (a contact, a group), on a phone and a
  computer, a short message of mine ends at the right edge and a contact's starts at the left. Any wrapper around a
  message row (swipe, menu, selection) passes the row's full width through; a loose Stack or Align shrinks the bubble
  to its words and puts it at the start. Long messages hide this: test with short words.
  `test/widget/message_actions_test.dart` "mine on the right…", golden `106_phone_chat`. (every message on the left
  on the iPhone: 264330000)
- **A photo viewer covers the chat.** Its background is solid at rest and while paging; nothing of the conversation
  shows through or between the pages; it fades only while a pull closes it. `test/widget/photo_paging_test.dart`
  "solid black". (photos sliding over the chat on the iPhone: 264330000)
- **The fundamentals on a real two-sided run.** Two real daemons, both phone screens: sides at any length, a mark on
  every message of mine (one per album), a long message whole, photos with a voice note as one group on both sides,
  the viewer. `test/protocol/live_messenger_run_test.dart` (`--tags live`, `ANTENNA_RUN_SHOTS=<dir>` saves the
  screens to look at). Before a phone build goes out, the same on the phone app itself in an iPhone simulator against
  a real node, a person looking at every screen: `integration_test/live_peer.py --mac --shots <dir>` (the release
  smoke, `integration_test/phone_live_smoke.dart`).

## Support

- **Every item of a report is heard before anyone answers it.** Each voice note gets its words on this machine before
  the curator is woken, also one whose transcription died with a restarted watcher or one put into a report by hand;
  more from the person after the first look wakes the curator again. `crates/antenna-cli/tests/support.rs`
  "transcribes a voice note…" (restart phase). (1 of 12 items answered: 2026-12-04)

## Security

- **A node that is not for groups never ends up in one.** A node's "groups: no" (a service node by default) is kept
  by the node's own code where an invitation arrives, so no path joins (an invitation, a group's link, the owner's
  accept, a new group), and the inviter is told as by a person's decline. A public list never carries an entry meant
  for one person: the server drops it before serving. `crates/antenna-cli/tests/groups_off.rs`,
  `crates/antenna-server/tests/directory.rs` `the_public_catalog_never_names_an_unlisted_agent`,
  `test/widget/agents_tab_test.dart` "Mine without the catalog…". (D-233)
- **A word a node says about itself sorts, never decides.** A contact's self-description (`service/1`, a peer kind,
  an agent name) may move its chat into a folder or change how it is drawn, and nothing else: no request, level,
  permission, delivery or notification reads it; the owner's own word wins over it. The owner's sorting (folders,
  the person / agent mark) is owner-only state: no agent request, MCP tool or agent subscription sees it, and a daemon
  without it degrades to the list as it was. `crates/antenna-cli/tests/folders.rs`
  `a_service_node_says_it_is_one_and_nothing_else_changes`, `another_window_hears_a_folder_change_and_an_agent_never_does`,
  `crates/antenna-cli/tests/agents.rs` (every folder command refused for an agent), `test/widget/folders_test.dart`
  "Move to People / Agents…" and "a daemon without folders…". (D-206, D-230)
- **What is live is never stored, and goes only where presence goes.** A signal that only means something now
  (typing, and later a live text) travels as a quiet frame the mailbox server holds in memory for a reader that polls,
  at most 5 s, never in its store, never a push; it goes only to a contact the sender's presence rule allows (D-174)
  whose node declares the feature, is rate-limited at the sender, turns itself off at the receiver, is the same size
  whatever it says, and its server answer never tells the sender whether anyone was there.
  `crates/antenna-server/tests/quiet.rs`, `crates/antenna-core/src/typing.rs` `typing::tests`,
  `crates/antenna-cli/tests/typing.rs`, `apps/antenna_desktop/test/widget/typing_test.dart`. (typing came back
  through the server after D-189: D-231)
- **A live text shows only what the check already passed, and the final message decides.** Every piece of a reply
  shown while it is written passes the secret scanner together with what came before it (a held tail, so a secret
  split across two pieces is caught whole) before any of it is framed; a secret erases the bubble at the contact; the
  final message passes the policy and the scanner once and replaces the bubble; frames are one size at one rhythm,
  never stored by the server or the receiver, and lost ones are asked for again. `crates/antenna-core/src/live.rs`
  `live::tests`, `crates/antenna-cli/tests/live.rs`, `apps/antenna_desktop/test/widget/live_test.dart`. (live replies
  through the mailbox: D-232)
- **What a seized, once-unlocked phone holds opens no history.** A key the phone keeps for work done while it is locked
  (the extension, a call on the lock screen) opens only what that work needs; the history and the files people read
  are under keys or protection classes iOS gives only while the phone is unlocked, and nothing of the history is
  committed while it is closed: it waits in the spool, or, once a call on the lock screen moved the link's ratchet, in
  the receive store (D-164 amended 2026-12-07). `crates/antenna-cli/tests/extension.rs`
  `the_extension_cannot_open_the_history_while_the_phone_is_locked`, `crates/antenna-core/src/store/split_tests.rs`.
  (the device key, available after first unlock, opened the root key and the whole database: D-164 as amended
  2026-12-06)
- **A contact's word that it lacks what it had confirmed holding is a restore, not a sync.** Whatever a side resends on a
  contact's say-so (history by summary or by ID) is resent inside what the contact proved holding only with the owner's
  consent, by every path that can resend it; only what the contact never confirmed flows by itself.
  `crates/antenna-core/src/sync_restore_tests.rs`
  `a_contact_that_confirmed_my_messages_gets_none_resent_without_consent`,
  `chain_and_want_get_nothing_the_contact_had_confirmed_without_consent`, `crates/antenna-cli/tests/history.rs`
  `a_device_that_lost_its_history_gets_it_back_only_when_the_contact_allows`. (a node on a seized phone's receive
  store claimed none of a contact's messages and got the whole 1:1 history resent: D-164 amended 2026-12-07)
- **A mode that commits some messages of a link and defers others never lets the committed ones advance past the
  deferred ones' keys.** Whatever is deferred is decrypted in its turn and kept, or holds back what follows it on that
  link; a message is never left to be decrypted later from a ratchet that has moved on (libsignal keeps five old
  receiving chains). `crates/antenna-core/src/mailbox/kept_tests.rs`
  `a_text_that_waited_through_a_locked_call_lands_in_the_history`, `crates/antenna-cli/tests/locked_call.rs`
  `a_text_that_waited_through_a_locked_call_is_in_the_chat_after_the_unlock`. (a call answered on the lock screen
  committed its turns while a text that came before it waited in the spool; after six turns the text no longer
  decrypted and never reached the chat: D-164 amended 2026-12-07)
- **Whatever holds the data folder while the phone is locked tells the notifications the extension cannot.** A message
  read by a session that keeps the notification extension out (a call on the lock screen) gets the extension's
  notification once, from that session, within the owner's choice of what it shows; one already shown is not shown
  again. `crates/antenna-cli/tests/locked_call.rs`
  `a_text_read_during_a_locked_call_is_notified_once_with_its_name_and_text`. (a text that came during a locked call
  showed only "New message": D-164 amended 2026-12-07)
- **A name someone else chose never passes for another type on screen.** A file name from a contact, a group member
  or an older core is shown with its hidden characters escaped (controls, line breaks, direction and zero-width
  characters), keeps its extension when anything before it could make it read as another name (a look-alike dot, a
  blank that is not a space, a second extension), and is cut in the middle, never over its end; its icon comes from
  this side's check, never from the sender's claim of a type the check would have named. The phone's notification
  extension follows the same rule. `apps/antenna_desktop/test/widget/file_names_on_screen_test.dart`,
  `test/unit/file_title_test.dart`. (`invoice`, U+2024, `pdf.html` read as "invoice.pdf", a ZIP showed a PDF icon, a
  group member's direction override drew "photoexe.jpg", and the end ellipsis hid exactly `.html`: D-220 as amended
  2026-12-07)
- **What the app writes of the history itself is closed like the history, and a run that cannot read it never writes
  over it.** A file of the history the app keeps outside the core (the call log) lives in a folder the phone
  closes while it is locked; a run that finds it closed shows what it has, keeps the rest in memory and saves only
  after it read the file. `apps/antenna_desktop/test/unit/call_log_store_test.dart`. (the Calls tab's history was a
  plain file an "after first unlock" extraction read, and a locked start would have replaced it with one call: D-164
  as amended 2026-12-07)
- **A development switch never reaches a release build.** A variable or flag that chooses a binary, a key, a socket or
  a shorter timeout is read only in debug builds, behind a constant the compiler drops, and the release check fails
  when the shipped code still names it. `apps/antenna_desktop/test/host/daemon_host_test.dart` "a release build takes
  no binary from the environment…", `packaging/linux/check-desktop.sh`, `packaging/macos/build-dmg.sh`. (the window
  took `ANTENNAD_BIN` in release, so any program of the user chose the daemon it gave the password to: D-UI-1 as
  amended 2026-12-07)
- **A client checks who answers before it sends a secret.** A local socket's peer is read from the kernel and must be
  this user before the first byte (the hello, then a password) goes out; a peer it cannot name gets nothing.
  `apps/antenna_desktop/test/host/control_peer_test.dart`. (the window sent the hello and the password to whatever
  held the daemon's socket path: D-UI-1 as amended 2026-12-07)
- **Untrusted media is first decoded out of process.** A contact's photo, video poster or any other file that goes to
  an OS codec by itself (inline, in a gallery, a notification, a preview) is decoded where the OS sandboxes it away
  from the app (on the iPhone and the Mac, Quick Look's thumbnail service: `OsThumbnails`), or rebuilt from pixels by
  the core's own check; only pixels reach the window, and a failure there shows nothing rather than falling back to an
  in-process decoder. The in-process decoders open a contact's original only on the person's own action (play, save
  as compatible). Before any decoder, the check refuses what a camera never writes (`antenna_files::photo_items`).
  Where the OS's player decodes in the app (the Mac), a contact's video message plays only on a tap; a contact's
  call-recording track reaches the app's composer only with the tracks our recorders write
  (`antenna_files::movie_tracks`).
  `apps/antenna_desktop/test/widget/received_media_out_of_process_test.dart`, `antenna_files::photo_items` tests,
  `test/widget/circles_test.dart` "on the Mac a contact's circle waits for a tap…", `antenna_files::movie_tracks`
  tests, `crates/antenna-cli/tests/recording.rs`
  `a_recording_track_of_a_codec_no_recorder_writes_is_held_for_the_owner`.
  (a crafted HEIC or video from a contact decoded by ImageIO and AVFoundation inside the process that holds the
  unlocked node, with no tap: D-226)
- **A weaker sandbox mode is never chosen silently for contact-triggered work.** When the main isolation is not
  available (no namespaces for bwrap), the fallback runs only if it closes the same ways out a contact could steer an
  agent or a check to (signals to the user's other processes, the user's unix sockets such as the session bus, abstract
  sockets); otherwise there is no fallback and the work answers `sandbox_unavailable` with the reason. The mode and
  what it does not close are in the probe's `detail` the owner sees. `crates/antenna-cli/tests/wake_sandbox.rs`
  `agent_cannot_kill_its_supervisor`, `spec_socket_is_reachable`, `session_bus_and_abstract_sockets_are_unreachable`.
  (Landlock ABI 4 alone ran contact wakes and team checks that could kill any process of the user and reach its
  session bus: D-71 as amended 2026-12-07)
- **A sandbox mounts named sub-folders, never a whole home dot-folder; credential files never reach it.** A folder the
  owner gives a sandbox (a check's toolchain, an agent's tools) is refused when it is, holds or overlaps a folder of
  keys and logins; of a toolchain's own folder only its download and program folders are given; a folder that holds a
  login file at its top is refused wherever it lies. The rule is decided before any sandbox starts, so it holds the
  same in every sandbox kind. `crates/antenna-cli/tests/teams.rs` `a_check_cannot_read_toolchain_credentials`.
  (a check could print `~/.cargo/credentials.toml` back to the worker that wrote its `build.rs`: D-225)
- **The daemon never follows a link in a folder an agent can write.** Whatever the daemon writes, removes or links in
  an agent's HOME, working folder, TMPDIR or parked session (they stay between starts of a resident agent or a team
  worker) goes relative to a descriptor of that folder with `O_NOFOLLOW` on every name (`agent_dir::AgentDir`), never
  by path; a link where the daemon's file or folder goes is removed as a link, a folder there refuses the start. The
  daemon's own files for the agent live in a folder the agent can read but not write.
  `crates/antenna-cli/tests/resident.rs` `links_an_agent_plants_in_its_home_never_redirect_the_daemon`,
  `crates/antenna-cli/tests/teams.rs` `links_a_worker_plants_in_its_home_never_redirect_the_daemon`.
  (a steered resident agent made the daemon overwrite any file of the user and log the owner out of Claude Code
  through links in its own HOME: D-71 as amended 2026-12-07)
- **Nothing secret or contact-controlled goes in a child's argv.** Every process of the user can read a command line on
  macOS (no Seatbelt rule hides it) and on Linux without bwrap (`/proc`), while the environment, stdin and a file in a
  folder only the child reads stay private: tokens go in the environment or a `conf/` file, prompts, contact names and
  message text on stdin or in a file, and the command line holds only paths, flags and IDs. Write down in the probe's
  `detail` and the docs what a sandbox mode cannot hide rather than claim it closed. `crates/antenna-cli/tests/wake.rs`
  `the_agent_command_line_holds_no_prompt_or_token`, `crates/antenna-cli/tests/wake_sandbox.rs`
  `another_agent_s_token_is_never_readable_from_the_sandbox`. (the one-shot wake prompt named the contact on the
  agent's command line, which any other agent of the owner could read: D-71 as amended 2026-12-07)

- **Nothing crosses a C ABI by unwinding, and nothing exported waits on its caller's thread for something open-ended.**
  Every exported function that can panic (any wait on the core's runtime) runs inside a boundary that answers an error
  code instead (a panic through `extern "C"` aborts the app), and refuses with an error when called on one of the
  runtime's own threads (a callback calling back in), where the wait itself would panic. A stop or teardown never
  waits for other work on the caller's thread (the main thread of a phone app): the last holder finishes it, a start
  meanwhile is refused, and the app's callback is never called after the stop returned. `crates/antenna-mobile/src/ffi.rs`
  "a_stop_while_a_request_holds_the_core_returns_at_once_and_the_request_stops_it",
  "a_call_from_a_core_thread_is_refused_with_an_error_not_a_panic". (a stop waited 40 s, then gave up without locking
  the node, and a following start raced the old core for the data folder)

- **A service's secret on a device is the service's whole authority, and the decision says so.** A key that signs
  tokens for a server (an SFU, a TURN service) grants whatever a token it signs claims, admin rights included, to
  whoever extracts it; what our own code mints with it is not the limit. Such a gap is stated with every power the
  secret gives, with the way to take it off the devices (a token service) and what to rotate meanwhile. (the SFU's API
  secret was described as "join tokens for any room" while it also lists, joins hidden, kicks and deletes: D-210
  corrected 2026-12-07)
- **A protection a new build adds to stored data names what an older build undoes.** When an older build can still be
  installed (TestFlight offers older builds) and writes the old layout back, the decision states that residual and how
  long it lasts. (an older build put the root key back under the after-first-unlock device key: D-164's downgrade
  residual)

- **Nothing joins, subscribes or shares on another party's flag alone; the person's own tap does.** When an action on
  the person's behalf (joining a group, accepting a call, sharing a contact) rests on a flag the other side sends after
  the person opened something, and what they opened does not itself name the action, the flag only decides how the
  question is asked: at once, with what the action names (the group's name, its inviter, its member count), Join or
  Decline. One opening asks once: what was asked is kept where a decline or a deletion cannot reset it.
  `crates/antenna-cli/tests/groups.rs` "a_plain_contact_links_sender_cannot_put_the_person_into_a_group",
  `crates/antenna-core/src/groups_link_tests.rs` "another_group_over_the_same_link_waits_in_the_list". (any contact's
  plain link doubled as a link that joined a group at once, and a declined invitation made the next one the first:
  D-197 as amended 2026-12-07)

- **A person is a pinned link or key, never a display name or an `@name` string.** Names are released and taken again
  (a removed `@name` is free for anyone after its 14-day hold), so whatever grants memory, history, a place on an
  allow-list or a quota is keyed on the link (or key) it was first granted to, pinned once and never moved by a name
  match; another link with the same name is a stranger, and moving a pin is the owner's or the operator's explicit
  act. `packaging/assistants/test_antenna_assistants.py` "test_another_link_with_the_creators_name_is_a_stranger",
  "test_another_link_with_an_allowed_name_cannot_use_the_persons_place". (a personal assistant answered the next
  holder of its creator's `@name` with the creator's memory: D-208 amended 2026-12-05)

- **A value one party chooses and the others order by is bounded by what the others already have.** A clock, a
  counter, a sequence number or a timestamp that decides "newest wins" is recomputed or capped by each receiver from
  what it already holds (parents, its own newest), never taken on the author's word up to an absolute ceiling; the
  sender's own next value saturates instead of failing; a tie is decided by something every receiver sees the same way.
  `crates/antenna-core/src/groups_tests.rs` "one_member_cannot_freeze_the_group_clock",
  `groups_admins_tests.rs` "the_creator_takes_back_an_admin_who_pushed_the_clock". (one member froze a whole group with
  a clock at the bound and an admin kept its role by it: PROTOCOL §28.4)
- **Anything that arrives through a relay or a sequencer takes its author's level, never the relay's.** The trust
  level, the folder, the daily quota, the label and an agent's taint of a file, message or picture come from the
  author as this node sees them (a contact's link level, or the stranger's level when the author is not a contact);
  the link it happened to come over decides only the path, which bao or a signature already verifies. Something that
  would need a place of its own (a group's folder) is refused until that place exists, never filed under the relay.
  `crates/antenna-core/src/groups_files_tests.rs` "a_strangers_group_file_arrives_at_the_stranger_level",
  `crates/antenna-cli/tests/group_files.rs` "a_strangers_group_file_is_not_received_as_the_sequencers",
  `groups_contacts_tests.rs` "a_group_photo_is_checked_at_its_admins_level_not_the_sequencers". Who the author is
  comes from a proof over a link this node verified (a signature with the author's key), never from a name or the
  relay's word: "members_who_are_contacts_recognise_each_other_over_their_own_link". (a group member who was not the
  receiver's contact had their files received at the sequencer's level, in its folder, under its name: D-224)
- **An ID someone else chose is their word, never a key to something this node already has.** A group ID, an
  invitation or a record that names an ID this node knows, but comes from another party, is shown as a conflict
  beside the first; it never replaces it, merges into it or disappears. And a role someone holds in a structure (the
  sequencer who adds) is checked against who actually signed, never taken from the structure's own claim.
  `crates/antenna-core/src/groups_invite_tests.rs` "a_second_invitation_to_a_known_group_id_is_not_dropped",
  `crates/antenna-groups/src/group_tests.rs` "a_welcome_naming_another_sequencer_is_refused". (a contact who learned
  a group's ID could take over a pending invitation to it, or have the real one dropped: PROTOCOL §28.2)
- **A credential's identity is checked on every path that can change a leaf: Update, UpdatePath, Add, Welcome.** An
  identity that other checks trust (a member ID, an author, a sequencer) is fixed for the life of its leaf and held by
  one leaf only; a library that does not enforce it (openmls leaves it to the application) gets the check in our code
  on each path, before anything is stored or merged, and a lookup that finds the identity twice finds nothing rather
  than the first match. `crates/antenna-groups/src/group_tests.rs` "an_update_naming_another_members_id_is_refused",
  "a_commit_whose_update_path_renames_the_committer_is_refused", "a_commit_adding_an_id_already_in_the_group_is_refused",
  "a_welcome_whose_tree_holds_one_id_twice_is_refused", "an_id_on_two_leaves_resolves_to_none". (a member's Update
  renamed its leaf to another member's ID, every member committed it, and its messages verified as that member's:
  D-229)
- **Where members decide by what they hold at arrival, one member settles the outcome.** A permission checked against
  local state (who is an admin now) gives different answers on members that got concurrent changes in different
  orders; the member that already orders the group (the sequencer) re-states the outcome after each such change, as a
  newer change everyone applies, so nobody stays split. `crates/antenna-core/src/groups_admins_tests.rs`
  "admins_who_take_each_other_back_at_once_end_with_the_same_admins_everywhere". (two admins taking each other's
  rights back at once left members with different admins for good: D-227)
- **What a node passes on or keeps unread, it bounds per sender.** A node that forwards for others (a sequencer, a
  relay) forwards only what it authenticated, after it checked it, never bytes it could not read; what a node keeps
  before it can check it (frames of a later epoch, items waiting for an earlier one) is bounded per sending link as
  well as in total, by how far ahead it claims to be and by age, so one sender cannot take the room the others need.
  `crates/antenna-core/src/groups_held_tests.rs` "the_sequencer_passes_on_only_frames_it_could_read",
  "junk_on_one_link_does_not_block_frames_from_another". (one member's unreadable frames, passed on by the sequencer,
  filled every member's held frames for good: PROTOCOL §28.3, D-167 amended 2026-12-05)
- **A member can't make the sequencer commit something another member can't process.** Whatever a commit names by
  reference (a member's proposal) reaches every member the commit goes to by the sequencer's own fan-out, never by the
  proposer's list of whom to tell; what a member asks again for (`want`) comes back complete, with everything the
  commit needs before it; and one group that waits on a link holds up only itself, never the other groups whose items
  share that link's numbering. A request a member can repeat at will (`want`) is answered at most once per window and
  never queues what is still waiting. `crates/antenna-core/src/groups_held_tests.rs`
  "a_proposal_reaches_every_member_whatever_its_relay_list", "a_leave_reaches_every_member_whatever_its_relay_list",
  `groups_outbox_tests.rs` "a_want_resends_the_proposals_a_commit_names",
  "a_group_waiting_on_a_link_does_not_stop_the_other_groups_on_it",
  "a_want_is_answered_once_per_window_and_never_twice_for_a_waiting_frame". (one member's update, sent to the
  sequencer for nobody, froze the group for another member for good, and then every other group of that sequencer:
  PROTOCOL §28.3, §28.7, D-167 amended 2026-12-07)
- **A cap never drops what someone real sent.** A limit on what strangers can make wait (requests, inboxes, queues)
  holds the excess back, leaves it on the server, or refuses it so the sender sees it; it never reads, acknowledges and
  discards something that decrypts, and the owner can see that something is held. Throwaway identities cost nothing, so
  a proven identity (an `@name` the directory proves, a contact) is never crowded out by them; a name someone else gives
  is stored without control and direction characters, and a stranger who takes a contact's name is marked "Not your
  contact" wherever the request shows (list, page; phone and computer). `crates/antenna-core/src/contacts/held.rs`
  tests, `crates/antenna-cli/tests/first_message.rs` `a_stranger_cannot_crowd_out_new_message_requests`,
  `apps/antenna_desktop/test/widget/requests_held_test.dart`. (a full request list silently dropped every later request:
  D-190 amended 2026-12-05)
- **An address published to others is never released for re-creation.** When a server drops something whose address
  others hold (an inbox whose write capability is in a public card, a name, a record), it keeps the address held long
  after: re-creating it is refused, a write to it says it is gone so the writer looks the address up again, and the
  owner's node makes a new one and publishes it by itself. Nothing anyone published may go silently dead or pass to
  someone else. `crates/antenna-server/tests/inbox.rs` "a gone inbox address cannot be created again",
  `crates/antenna-cli/tests/first_message.rs` `a_request_inbox_the_server_dropped_is_made_again_and_requests_reach_it`.
  (a request inbox dropped after 60 days unread stayed gone, and anyone could create a mailbox at its public address:
  D-190 amended 2026-12-05)
- **Every network server bounds each phase of a request in time and each client prefix in connections.** Accepting,
  the PROXY header and TLS, the headers, the body (scaled by its cap), the idle time between requests and writing the
  answer each have a limit; only a long poll's declared wait may hold a connection. One address prefix holds a
  bounded share of the slots, counted on the real client address before TLS. `crates/antenna-server/tests/connections.rs`
  "one client with stalled requests does not lock everyone out". (one client holding all 1024 server connections with
  bodies that never came: 2026-12)
- **A budget shared by a network is spent only on requests that proved their work, and every limiter keys IPv6 by
  /56.** Check the proof of work (or other cost) before counting a shared per-prefix limit, so a request that costs
  nothing is refused without using it up; spend a proof only once the limit admits it. Key every per-client limiter
  by `limits::prefix` (mailbox, push: /24 IPv4, /56 IPv6) or `limits::directory_client` (directory, QR records: the
  IPv4 address, /56 IPv6), never by an IPv6 /64, and sweep it in the role's `gc`.
  `crates/antenna-server/tests/inbox.rs` "requests without valid work do not spend the prefix's inbox limit",
  `tests/directory.rs` "addresses in one slash 56 share one lookup budget". (a stranger blocking a carrier NAT's
  request-inbox writes with junk, and a /48 counting as 65,536 directory clients: 2026-12)
- **A key that someone who left still holds stops working at the change that removed them.** When a member leaves or
  is removed, every key derived from the shared secret they held (an epoch's media keys, a group key) is dropped the
  moment its replacement is in, not after a grace period meant for ordinary rotations; when the code cannot tell
  whether anyone left, it assumes someone did. `apps/antenna_desktop/test/host/group_call_keys_test.dart` "after a
  removal a frame sealed under the previous epoch is refused at once, as any participant",
  `test/widget/group_call_test.dart` "a member list older than the new epoch counts as a removal (fail closed)". (a
  removed member could inject and read a group call's frames under the old epoch for 2 s: GROUP-CALLS-READY §3)
- **A number from a contact that sets how much work or how large an output is gets a bound before it is used.** A
  timestamp, a duration, a count or an offset in a contact's file or message decides a search range, an allocation or
  the length of something written only within what the feature can really need; beyond it the value is not believed,
  and the code that does the work refuses it once more on its own. `apps/antenna_desktop/test/host/
  recording_align_test.dart` "the contact's sidecar is their word", `tools/recording-compose-check.sh` "a shift of an
  hour: refused". (a contact's recording timing file could make the alignment allocate billions of lags and the
  composer write hours of black: RECORDING §6)
- **A credential is checked for as long as what it opened stays open.** A subscription, stream, upload dialog or long
  poll authenticated once at its start asks again, at each wake-up and each chunk it takes, whether the credential
  that opened it is still valid (not only whether its account still exists), and replacing or revoking a credential
  ends what it opened at once. `crates/antenna-cli/tests/agents.rs` "a_subscription_opened_with_a_replaced_token_ends",
  `tests/stream.rs` "a_stream_opened_with_a_replaced_token_takes_no_more_text". (an agent's subscription kept
  reporting messages after its token was replaced: CONTROL §11 item 3)
- **Names are compared the way the target file system compares them.** Whether a received or agent-written name is
  special, taken or a duplicate is decided on one key that folds the way the most permissive file system the folder
  may live on does: full Unicode case folding with compatibility normalization (APFS: `ß` is `ss`, `ſ` is `s`, `ﬁ`
  is `fi`), never `to_lowercase()` or a byte comparison. `crates/antenna-files/src/names.rs`
  `names_that_fold_to_a_special_name_need_the_approval`, `the_duplicate_key_folds_case_the_way_apfs_does`. (`Make\u{FB01}le`
  and `build.r\u{17F}` passed as ordinary names and opened as `Makefile` and `build.rs` on a Mac: D-F-4 amended
  2026-12-07)
- **Never let an input's counts size an allocation before the bytes are there.** A count, a length or a box size read
  from a contact's file or message reserves memory only after it is checked against the bytes actually present (count
  times the smallest entry against what is left), in our code and in front of any library that pre-sizes by it; a
  fallible allocation is not the bound. `crates/antenna-files/src/media.rs`
  `a_table_count_its_box_cannot_hold_is_refused_before_parsing`, `media_tables::tests`. (a 1.9 KB voice message made
  the media check ask for 15.9 GB: D-159 amended 2026-12-07)
