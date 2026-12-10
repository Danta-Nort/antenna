// SPDX-License-Identifier: AGPL-3.0-only
//! Chat folders (CONTROL §51, D-230): the owner's way to sort the chat list, kept in this node's encrypted store like a
//! chat's local name (`chat_set`, D-113) and never sent anywhere: not to a contact, a server, the directory or an agent
//! (the commands exist only for an owner session; `AgentRequest` has none of them).
//!
//! Three folders are built in (`all`, `people`, `agents`): they can be moved and hidden, not renamed or deleted, and
//! what they hold is the window's rule, except for the owner's word on a chat (`folders_kind`), which wins. The owner's
//! own folders (at most [`MAX_FOLDERS`]) hold the chats the owner put there; a chat may be in several, and deleting a
//! folder leaves its chats where they are. A chat is `link:<link ID>` or `group:<group ID>`; what is listed is only what
//! still exists here, so a removed contact or a deleted group leaves every folder by itself.

use std::sync::PoisonError;

use antenna_proto::control::{
    BUILTIN_FOLDERS, CHAT_KIND_AGENT, CHAT_KIND_PERSON, ChatKindView, FOLDER_ALL, FolderSet,
    FolderView, FoldersInfo, MAX_FOLDER_CHATS, MAX_FOLDER_NAME, MAX_FOLDERS, code, valid_chat,
    valid_icon,
};
use rusqlite::{Connection, params};

use crate::error::{Error, Result};
use crate::events::NodeEvent;
use crate::node::Session;
use crate::store::Db;

/// The folders, the chats in each (in the order given) and the owner's word on chats. In the receive store, next to
/// `chats` (the owner's other local chat settings).
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS folders(
  id TEXT PRIMARY KEY,
  name TEXT,
  icon TEXT,
  pos INTEGER NOT NULL,
  hidden INTEGER NOT NULL DEFAULT 0,
  created_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS folder_chats(
  folder TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
  chat TEXT NOT NULL,
  PRIMARY KEY(folder, chat)
);
CREATE TABLE IF NOT EXISTS chat_kinds(
  chat TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('person', 'agent'))
);
";

/// `meta`: the folder shown first in All.
const META_MAIN: &str = "folders_main";
/// `meta`: the number of the next folder of the owner's own (`f1`, `f2`, …): an ID is never given twice, so a window
/// that still shows a deleted folder can never change a new one by mistake.
const META_NEXT: &str = "folders_next";

fn builtin(id: &str) -> bool {
    BUILTIN_FOLDERS.contains(&id)
}

/// The built-in folders exist (in their first order on a node that had none).
fn ensure_builtins(conn: &Connection) -> Result<()> {
    for (i, id) in BUILTIN_FOLDERS.iter().enumerate() {
        conn.execute(
            "INSERT INTO folders(id, pos, created_ms) VALUES (?1, ?2, 0) ON CONFLICT(id) DO NOTHING",
            params![id, i as i64],
        )?;
    }
    Ok(())
}

/// Whether the chat still exists on this node: its link or its group.
fn chat_exists(conn: &Connection, chat: &str) -> Result<bool> {
    // A revoked link keeps its row (and maybe its history) but is no chat any more
    let (sql, hex) = if let Some(h) = chat.strip_prefix("link:") {
        (
            "SELECT EXISTS(SELECT 1 FROM links WHERE link_id = ?1 AND state = 'active')",
            h,
        )
    } else if let Some(h) = chat.strip_prefix("group:") {
        ("SELECT EXISTS(SELECT 1 FROM groups WHERE group_id = ?1)", h)
    } else {
        return Ok(false);
    };
    let Ok(id) = data_encoding::HEXLOWER.decode(hex.as_bytes()) else {
        return Ok(false);
    };
    Ok(conn.query_row(sql, params![id], |r| r.get(0))?)
}

fn folder_exists(conn: &Connection, id: &str) -> Result<bool> {
    Ok(conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM folders WHERE id = ?1)",
        params![id],
        |r| r.get(0),
    )?)
}

fn not_found(id: &str) -> Error {
    Error::new(code::NOT_FOUND, format!("no folder {id}"))
}

/// Every folder in the owner's order, with what still exists here.
fn info(db: &Db) -> Result<FoldersInfo> {
    let conn = db.conn();
    ensure_builtins(conn)?;
    let mut st = conn.prepare("SELECT id, name, icon, hidden FROM folders ORDER BY pos, rowid")?;
    let rows = st
        .query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, bool>(3)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut chats_of =
        conn.prepare("SELECT chat FROM folder_chats WHERE folder = ?1 ORDER BY rowid")?;
    let mut folders = Vec::with_capacity(rows.len());
    for (id, name, icon, hidden) in rows {
        let mut chats = Vec::new();
        for chat in chats_of
            .query_map(params![id], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
        {
            if chat_exists(conn, &chat)? {
                chats.push(chat);
            }
        }
        folders.push(FolderView {
            builtin: builtin(&id),
            id,
            name,
            icon,
            hidden,
            chats,
        });
    }
    let main = db
        .meta_get(META_MAIN)?
        .filter(|m| folders.iter().any(|f| &f.id == m));
    let mut kinds = Vec::new();
    let mut st = conn.prepare("SELECT chat, kind FROM chat_kinds ORDER BY chat")?;
    for (chat, kind) in st
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<Vec<_>>>()?
    {
        if chat_exists(conn, &chat)? {
            kinds.push(ChatKindView { chat, kind });
        }
    }
    Ok(FoldersInfo {
        folders,
        main,
        kinds,
    })
}

/// A folder name as the owner typed it: trimmed, 1–24 characters without control characters.
fn clean_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty()
        || name.chars().count() > MAX_FOLDER_NAME
        || name.chars().any(char::is_control)
    {
        return Err(Error::bad_request(
            "folder_set: a name is 1–24 characters without control characters",
        ));
    }
    Ok(name.to_string())
}

/// The chats as given, each once, in order; refused when one is not a chat's name or there are too many.
fn clean_chats(chats: &[String]) -> Result<Vec<String>> {
    if chats.len() > MAX_FOLDER_CHATS {
        return Err(Error::bad_request(format!(
            "folder_set: at most {MAX_FOLDER_CHATS} chats in a folder"
        )));
    }
    let mut out: Vec<String> = Vec::with_capacity(chats.len());
    for c in chats {
        if !valid_chat(c) {
            return Err(Error::bad_request(
                "folder_set: a chat is link:<link ID> or group:<group ID> in lower-case hex",
            ));
        }
        if !out.contains(c) {
            out.push(c.clone());
        }
    }
    Ok(out)
}

/// A new folder of the owner's own, last in the order: its ID.
fn create(conn: &Connection, db: &Db, name: &str) -> Result<String> {
    let own: i64 = conn.query_row(
        "SELECT count(*) FROM folders WHERE id NOT IN (?1, ?2, ?3)",
        params![BUILTIN_FOLDERS[0], BUILTIN_FOLDERS[1], BUILTIN_FOLDERS[2]],
        |r| r.get(0),
    )?;
    if own >= MAX_FOLDERS as i64 {
        return Err(Error::new(
            code::FORBIDDEN,
            format!("{MAX_FOLDERS} folders at most: delete one first"),
        ));
    }
    let n = db
        .meta_get(META_NEXT)?
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(1);
    let id = format!("f{n}");
    let pos: i64 = conn.query_row("SELECT coalesce(max(pos), -1) + 1 FROM folders", [], |r| {
        r.get(0)
    })?;
    conn.execute(
        "INSERT INTO folders(id, name, pos, created_ms) VALUES (?1, ?2, ?3, ?4)",
        params![id, name, pos, crate::now_ms() as i64],
    )?;
    db.meta_set(META_NEXT, &(n + 1).to_string())?;
    Ok(id)
}

impl Session {
    /// Runs one change of the folders under the store's lock, then tells the owner's subscriptions
    /// (`folders_changed`) and answers with every folder.
    fn folders_change(&self, f: impl FnOnce(&Db) -> Result<()>) -> Result<FoldersInfo> {
        let out = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            ensure_builtins(db.conn())?;
            db.conn().execute_batch("SAVEPOINT folders")?;
            match f(&db) {
                Ok(()) => db.conn().execute_batch("RELEASE folders")?,
                Err(e) => {
                    let _ = db
                        .conn()
                        .execute_batch("ROLLBACK TO folders; RELEASE folders");
                    return Err(e);
                }
            }
            info(&db)?
        };
        let _ = self.events.send(NodeEvent::Folders(Box::new(out.clone())));
        Ok(out)
    }

    /// `folders`.
    pub fn folders(&self) -> Result<FoldersInfo> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        info(&db)
    }

    /// `folder_set`: a new folder of the owner's own (no `id`), or a change of one; a built-in folder takes only
    /// `hidden`. Chats that do not exist on this node are left out.
    pub fn folder_set(&self, set: &FolderSet) -> Result<FoldersInfo> {
        let name = set.name.as_deref().map(clean_name).transpose()?;
        let icon = match set.icon.as_deref() {
            None => None,
            Some("") => Some(None),
            Some(i) if valid_icon(i) => Some(Some(i.to_string())),
            Some(_) => {
                return Err(Error::bad_request(
                    "folder_set: an icon is a name of the app's set ([a-z0-9_/-], at most 64)",
                ));
            }
        };
        let chats = set.chats.as_deref().map(clean_chats).transpose()?;
        if let Some(id) = set.id.as_deref()
            && builtin(id)
            && (name.is_some() || icon.is_some() || chats.is_some())
        {
            return Err(Error::bad_request(
                "folder_set: a built-in folder is only moved or hidden; its name and chats are the app's",
            ));
        }
        if set.id.is_none() && name.is_none() {
            return Err(Error::bad_request("folder_set: a new folder needs a name"));
        }
        self.folders_change(|db| {
            let conn = db.conn();
            let id = match set.id.as_deref() {
                Some(id) if folder_exists(conn, id)? => id.to_string(),
                Some(id) => return Err(not_found(id)),
                None => create(conn, db, name.as_deref().unwrap_or_default())?,
            };
            if let Some(name) = &name {
                conn.execute(
                    "UPDATE folders SET name = ?2 WHERE id = ?1",
                    params![id, name],
                )?;
            }
            if let Some(icon) = &icon {
                conn.execute(
                    "UPDATE folders SET icon = ?2 WHERE id = ?1",
                    params![id, icon],
                )?;
            }
            if let Some(hidden) = set.hidden {
                conn.execute(
                    "UPDATE folders SET hidden = ?2 WHERE id = ?1",
                    params![id, hidden],
                )?;
            }
            if let Some(chats) = &chats {
                conn.execute("DELETE FROM folder_chats WHERE folder = ?1", params![id])?;
                for chat in chats {
                    if chat_exists(conn, chat)? {
                        conn.execute(
                            "INSERT INTO folder_chats(folder, chat) VALUES (?1, ?2)",
                            params![id, chat],
                        )?;
                    }
                }
            }
            Ok(())
        })
    }

    /// `folder_order`: the folders named come first in that order, the others keep theirs after them.
    pub fn folder_order(&self, ids: &[String]) -> Result<FoldersInfo> {
        for (i, id) in ids.iter().enumerate() {
            if ids[..i].contains(id) {
                return Err(Error::bad_request("folder_order: a folder is named twice"));
            }
        }
        self.folders_change(|db| {
            let conn = db.conn();
            for id in ids {
                if !folder_exists(conn, id)? {
                    return Err(not_found(id));
                }
            }
            let mut st = conn.prepare("SELECT id FROM folders ORDER BY pos, rowid")?;
            let old = st
                .query_map([], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let order = ids.iter().chain(old.iter().filter(|id| !ids.contains(id)));
            for (pos, id) in order.enumerate() {
                conn.execute(
                    "UPDATE folders SET pos = ?2 WHERE id = ?1",
                    params![id, pos as i64],
                )?;
            }
            Ok(())
        })
    }

    /// `folder_delete`: a folder of the owner's own goes; its chats stay where they are.
    pub fn folder_delete(&self, id: &str) -> Result<FoldersInfo> {
        if builtin(id) {
            return Err(Error::bad_request(
                "folder_delete: a built-in folder is hidden (folder_set hidden), not deleted",
            ));
        }
        self.folders_change(|db| {
            let conn = db.conn();
            if !folder_exists(conn, id)? {
                return Err(not_found(id));
            }
            conn.execute("DELETE FROM folder_chats WHERE folder = ?1", params![id])?;
            conn.execute("DELETE FROM folders WHERE id = ?1", params![id])?;
            if db.meta_get(META_MAIN)?.as_deref() == Some(id) {
                db.meta_delete(META_MAIN)?;
            }
            Ok(())
        })
    }

    /// `folders_main`: the folder whose chats come first in All, or none.
    pub fn folders_main(&self, id: Option<&str>) -> Result<FoldersInfo> {
        if id == Some(FOLDER_ALL) {
            return Err(Error::bad_request(
                "folders_main: All is where the main folder is shown first",
            ));
        }
        self.folders_change(|db| match id {
            None => db.meta_delete(META_MAIN),
            Some(id) if folder_exists(db.conn(), id)? => db.meta_set(META_MAIN, id),
            Some(id) => Err(not_found(id)),
        })
    }

    /// `folders_kind`: the owner's word that a chat is a person or an agent (`None`: forget it). It sorts the chat
    /// list only; nothing else reads it.
    pub fn folders_kind(&self, chat: &str, kind: Option<&str>) -> Result<FoldersInfo> {
        if !valid_chat(chat) {
            return Err(Error::bad_request(
                "folders_kind: a chat is link:<link ID> or group:<group ID> in lower-case hex",
            ));
        }
        if kind.is_some_and(|k| k != CHAT_KIND_PERSON && k != CHAT_KIND_AGENT) {
            return Err(Error::bad_request(
                "folders_kind: kind is person, agent or null",
            ));
        }
        self.folders_change(|db| {
            let conn = db.conn();
            if !chat_exists(conn, chat)? {
                return Err(Error::new(code::NOT_FOUND, "no such chat on this node"));
            }
            match kind {
                None => conn.execute("DELETE FROM chat_kinds WHERE chat = ?1", params![chat])?,
                Some(k) => conn.execute(
                    "INSERT INTO chat_kinds(chat, kind) VALUES (?1, ?2) ON CONFLICT(chat) DO UPDATE SET kind = ?2",
                    params![chat, k],
                )?,
            };
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_trimmed_and_at_most_24_characters() {
        assert_eq!(clean_name("  Family ").unwrap(), "Family");
        assert_eq!(clean_name(&"é".repeat(24)).unwrap().chars().count(), 24);
        assert!(clean_name(&"é".repeat(25)).is_err());
        assert!(clean_name("   ").is_err());
        assert!(clean_name("a\nb").is_err());
    }

    #[test]
    fn chats_are_kept_once_in_order_and_checked() {
        let a = format!("link:{}", "a".repeat(64));
        let g = format!("group:{}", "b".repeat(64));
        assert_eq!(
            clean_chats(&[g.clone(), a.clone(), g.clone()]).unwrap(),
            vec![g, a]
        );
        assert!(clean_chats(&["link:xyz".into()]).is_err());
        let many = vec![format!("link:{}", "c".repeat(64)); MAX_FOLDER_CHATS + 1];
        assert!(clean_chats(&many).is_err());
    }
}
