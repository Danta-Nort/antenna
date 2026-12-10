// SPDX-License-Identifier: AGPL-3.0-only
// What a person can do with a message (T-30, D-215): ONE table, (message kind × chat type × mine or theirs × age) →
// the actions, as Signal, WhatsApp, Telegram and iMessage offer them. The phone's long-press menu, the swipe to reply,
// selection mode and the computer's right-click menu are all drawn from it, in direct chats, groups, Support and
// agents' chats alike, so a kind or a chat can never quietly miss an action (the tester's report: a long press on a
// message offered reactions and Copy, and nothing else anywhere). Pure Dart: no Flutter, no text (the screen words
// each action), unit-tested over the whole table (`test/widget/message_actions_test.dart`).
//
// The limits are the daemon's (D-215, Signal's): an own text is edited within 24 hours of sending it, and an own
// message is deleted for everyone within 24 hours; after that, Delete is for this device only. The daemon checks the
// same itself; this only keeps the menu from offering what it would refuse.

/// What a message is, as the person sees it.
enum MsgKind {
  text,
  photo,

  /// A photo of an album (photos sent together): each photo is its own message.
  album,
  voice,
  video,
  file,

  /// Deleted for everyone: "This message was deleted".
  deleted,
}

/// The chat a message is in. Support and an agent's chat are chats with a contact. Note to Self is a chat with oneself:
/// every note is the owner's own and stays on the owner's devices, so it has nobody to delete it for and no delivery to
/// show; its edits, quotes and deletions reach every own device (CONTROL §46, D-216).
enum ChatKind { direct, group, support, agent, notes }

/// Everything one can do with a message, in the menu's order.
enum MsgAction { reply, copy, forward, select, selectText, edit, deleteForMe, deleteForEveryone, info }

/// How long after sending an own text can be edited, and an own message deleted for everyone (D-215).
const editWindow = Duration(hours: 24);
const deleteForEveryoneWindow = Duration(hours: 24);

/// The facts about one message that decide its actions.
final class MessageFacts {
  const MessageFacts({
    required this.kind,
    required this.chat,
    required this.mine,
    required this.sentAt,
    required this.now,
    this.onDaemon = true,
    this.byMyAgent = false,
    this.canReact = true,
  });

  final MsgKind kind;
  final ChatKind chat;

  /// Sent from this side (by the owner or one of the owner's agents).
  final bool mine;

  /// Written by one of the owner's agents, not the owner: the owner may delete it but not put words in its mouth.
  final bool byMyAgent;

  /// When it was sent (the author's clock for an own message, as the daemon keeps it).
  final DateTime sentAt;
  final DateTime now;

  /// The daemon has it (it has an ID in the history): a message still being sent has no actions but Copy.
  final bool onDaemon;

  /// The chat takes reactions (CONTROL §47): a chat with a contact; groups have none yet.
  final bool canReact;
}

/// The actions [f] offers, in the menu's order.
List<MsgAction> messageActions(MessageFacts f) {
  final text = f.kind == MsgKind.text;
  if (f.kind == MsgKind.deleted) return const [MsgAction.select, MsgAction.deleteForMe];
  if (!f.onDaemon) return [if (text) MsgAction.copy];
  // Note to Self: the same actions, less what needs a second side (for everyone, Info); a note's words are edited at
  // any time, on every own device
  if (f.chat == ChatKind.notes) {
    return [
      MsgAction.reply,
      if (text) MsgAction.copy,
      MsgAction.forward,
      MsgAction.select,
      if (text) MsgAction.selectText,
      if (text) MsgAction.edit,
      MsgAction.deleteForMe,
    ];
  }
  final age = f.now.difference(f.sentAt);
  return [
    MsgAction.reply,
    if (text) MsgAction.copy,
    MsgAction.forward,
    MsgAction.select,
    if (text) MsgAction.selectText,
    if (text && f.mine && !f.byMyAgent && age <= editWindow) MsgAction.edit,
    MsgAction.deleteForMe,
    if (f.mine && age <= deleteForEveryoneWindow) MsgAction.deleteForEveryone,
    if (f.mine) MsgAction.info,
  ];
}

/// Whether [f] takes a reaction (the bar above the menu, the double tap): a message of a chat with a contact.
bool reactable(MessageFacts f) => f.canReact && f.onDaemon && f.kind != MsgKind.deleted;

/// Whether a swipe to the right on [f] starts a reply.
bool swipeReplies(MessageFacts f) => messageActions(f).contains(MsgAction.reply);

/// The actions of selection mode's bottom bar for the selected messages [all]: Forward and Copy only when every one
/// allows it, Delete always (for me; for everyone only when every one allows it, asked in the dialog).
({bool forward, bool copy, bool delete, bool deleteForEveryone}) selectionActions(Iterable<MessageFacts> all) {
  final list = [for (final f in all) messageActions(f)];
  if (list.isEmpty) return (forward: false, copy: false, delete: false, deleteForEveryone: false);
  bool every(MsgAction a) => list.every((x) => x.contains(a));
  return (
    forward: every(MsgAction.forward),
    copy: every(MsgAction.copy),
    delete: every(MsgAction.deleteForMe),
    deleteForEveryone: every(MsgAction.deleteForEveryone),
  );
}

/// The chat [kind] of a contact: Support, an agent, or a person.
ChatKind chatKindOf({required bool support, required bool agent}) =>
    support ? ChatKind.support : (agent ? ChatKind.agent : ChatKind.direct);

/// The longest quote shown under a reply, in characters (the daemon sends at most a short start).
const quoteMaxChars = 120;

/// A short one-line start of [text] for a quote.
String quoteSnippet(String text) {
  final one = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (one.runes.length <= quoteMaxChars) return one;
  return '${String.fromCharCodes(one.runes.take(quoteMaxChars))}…';
}
