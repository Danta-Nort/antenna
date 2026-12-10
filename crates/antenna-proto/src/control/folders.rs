// SPDX-License-Identifier: Apache-2.0
//! Chat folders (x-control/9 addition, `docs/CONTROL.md` §51, D-230): the owner's commands `folders`, `folder_set`,
//! `folder_order`, `folder_delete`, `folders_main`, `folders_kind`, their one reply `folders` and the
//! `folders_changed` event.
//!
//! Folders are the owner's way to sort the chat list, kept in the node's encrypted store on this device only, like a
//! chat's local name (`chat_set`): never sent to a contact, a server or the directory. They live in [`super::Request`]
//! only: no agent request, MCP tool or agent CLI command reads or changes them.
//!
//! Three folders are built in and always exist: [`FOLDER_ALL`], [`FOLDER_PEOPLE`] and [`FOLDER_AGENTS`]. They can be
//! moved and hidden, not deleted or renamed; what they hold is the window's rule (every chat; the people; the agents),
//! except that the owner's own word on a chat ([`FoldersKind`]) puts it in People or Agents whatever the rule says.
//! The owner's own folders hold the chats the owner put there; a chat may be in several. A chat is named as the
//! window's list names its rows: `link:<link ID>` for a contact (its person chat and its agent chats go together) and
//! `group:<group ID>` for a group conversation, both IDs in lower-case hex.

use serde::{Deserialize, Serialize};

/// The built-in folder with every chat.
pub const FOLDER_ALL: &str = "all";
/// The built-in folder with the people: contacts that are not agents, and group conversations.
pub const FOLDER_PEOPLE: &str = "people";
/// The built-in folder with the agents (how the window tells an agent: `docs/CONTROL.md` §51).
pub const FOLDER_AGENTS: &str = "agents";
/// The built-in folders, in their first order.
pub const BUILTIN_FOLDERS: [&str; 3] = [FOLDER_ALL, FOLDER_PEOPLE, FOLDER_AGENTS];

/// The most folders of the owner's own (the built-in ones are not counted).
pub const MAX_FOLDERS: usize = 20;
/// The longest folder name, in characters.
pub const MAX_FOLDER_NAME: usize = 24;
/// The most chats in one folder.
pub const MAX_FOLDER_CHATS: usize = 2000;
/// The longest icon name (the app's own set: `set1/fox`, `folder`).
pub const MAX_FOLDER_ICON: usize = 64;

/// The owner's word on a chat: it is a person (People).
pub const CHAT_KIND_PERSON: &str = "person";
/// The owner's word on a chat: it is an agent (Agents).
pub const CHAT_KIND_AGENT: &str = "agent";

/// Whether `chat` names a chat as folders do: `link:` or `group:` and 64 lower-case hex digits.
pub fn valid_chat(chat: &str) -> bool {
    let id = chat
        .strip_prefix("link:")
        .or_else(|| chat.strip_prefix("group:"));
    id.is_some_and(|h| {
        h.len() == 64
            && h.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

/// Whether `icon` is a name of the app's icon set: 1–64 characters of `[a-z0-9_/-]`.
pub fn valid_icon(icon: &str) -> bool {
    !icon.is_empty()
        && icon.len() <= MAX_FOLDER_ICON
        && icon.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'/' | b'-')
        })
}

/// `folders`: every folder, in the owner's order.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FoldersReq {}

/// `folder_set`: a new folder of the owner's own (no `id`; `name` required), or a change of one (`id`). A field left
/// out stays as it is. A built-in folder takes only `hidden`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FolderSet {
    /// The folder to change; absent: a new one, put last.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    /// Its name: 1–24 characters without control characters, trimmed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Its icon from the app's set ([`valid_icon`]); `""` removes it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    /// Every chat it holds ([`valid_chat`]), replacing what it held; at most [`MAX_FOLDER_CHATS`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chats: Option<Vec<String>>,
    /// Hidden from the chat list's folder row (it keeps its chats and its place).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden: Option<bool>,
}

/// `folder_order`: the folders in this order; folders not named keep their order after them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FolderOrder {
    /// Folder IDs, each at most once.
    pub ids: Vec<String>,
}

/// `folder_delete`: remove a folder of the owner's own; its chats stay where they are.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FolderRef {
    /// The folder.
    pub id: String,
}

/// `folders_main`: the folder whose chats come first in All ("Show first"), or none.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FoldersMain {
    /// The folder (not `all`); absent or `null`: none.
    #[serde(default)]
    pub id: Option<String>,
}

/// `folders_kind`: the owner's word that a chat is a person or an agent, for the built-in folders; it wins over the
/// window's own rule. It sorts only: it never changes what a contact may do or how its messages are taken.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FoldersKind {
    /// The chat ([`valid_chat`]).
    pub chat: String,
    /// [`CHAT_KIND_PERSON`] or [`CHAT_KIND_AGENT`]; absent or `null`: forget the word, the rule decides again.
    #[serde(default)]
    pub kind: Option<String>,
}

/// One folder.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FolderView {
    /// `all`, `people`, `agents`, or the ID the node gave a folder of the owner's own (never reused).
    pub id: String,
    /// A built-in folder: no name, icon or chats of its own; it cannot be deleted.
    #[serde(default, skip_serializing_if = "super::is_false")]
    pub builtin: bool,
    /// The owner's name for it (a folder of the owner's own).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Its icon from the app's set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    /// Hidden from the folder row.
    #[serde(default, skip_serializing_if = "super::is_false")]
    pub hidden: bool,
    /// The chats it holds that still exist on this node, in the order they were given.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub chats: Vec<String>,
}

/// The owner's word on one chat (`folders_kind`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatKindView {
    /// The chat.
    pub chat: String,
    /// `person` or `agent`.
    pub kind: String,
}

/// Every folder, in the owner's order, with "Show first" and the owner's words on chats: the reply of every folder
/// command and the body of the `folders_changed` event.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FoldersInfo {
    /// The folders, built-in ones included.
    pub folders: Vec<FolderView>,
    /// The folder whose chats come first in All; absent: none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub main: Option<String>,
    /// The owner's words on chats that still exist on this node.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub kinds: Vec<ChatKindView>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chats_are_links_or_groups_by_their_full_hex_id() {
        let id = "ab".repeat(32);
        assert!(valid_chat(&format!("link:{id}")));
        assert!(valid_chat(&format!("group:{id}")));
        assert!(!valid_chat(&format!("note:{id}")));
        assert!(!valid_chat(&format!("link:{}", "AB".repeat(32))));
        assert!(!valid_chat(&format!("link:{}", &id[..62])));
        assert!(!valid_chat("link:"));
    }

    #[test]
    fn icons_are_names_of_the_apps_set() {
        assert!(valid_icon("set1/fox"));
        assert!(valid_icon("folder"));
        assert!(!valid_icon(""));
        assert!(!valid_icon("../x y"));
        assert!(!valid_icon(&"a".repeat(65)));
    }
}
