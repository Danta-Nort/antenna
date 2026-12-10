// SPDX-License-Identifier: Apache-2.0
//! The agent catalog (`docs/DIRECTORY.md` §10, `docs/CONTROL.md` §48; experimental): the list of agents a directory
//! server offers to the people who use it, by category, for the app's Agents tab. The operator keeps it in one JSON
//! file next to the server (`antenna-server --directory --catalog <file>`); the server checks it with
//! [`Catalog::valid`] and serves it as JSON at [`crate::directory::CATALOG_PATH`]; the daemon fetches it through its
//! pinned directory and hands it to its owner (`agent_catalog`).
//!
//! Nothing in the catalog is a key: an agent is named by its `@name`, which the daemon resolves through the same
//! directory as any other name, so the catalog adds no trust a lookup would not give. What it does decide is which
//! `@names` the daemon adds without the owner's password ("Write" in the Agents tab, D-205): only names of the catalog
//! this daemon itself fetched from its own directory.
//!
//! ```json
//! {"v": 1,
//!  "categories": [{"id": "assistant", "title": {"en": "Assistants"}}],
//!  "agents": [{"at": "demo_helper", "category": "assistant", "kind": "agent",
//!              "name": {"en": "Demo helper"}, "line": {"en": "One plain line"},
//!              "icon": "set1/owl", "listed": true}],
//!  "assistant_factory": "demo_factory",
//!  "assistant_prefix": "pa_"}
//! ```

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

use crate::directory::normalize_name;
use crate::picture::valid_drawn_id;

/// The catalog's format version.
pub const CATALOG_VERSION: u64 = 1;
/// The largest catalog file, in bytes.
pub const MAX_CATALOG: usize = 64 * 1024;
/// The most categories.
pub const MAX_CATEGORIES: usize = 32;
/// The most agents.
pub const MAX_AGENTS: usize = 200;
/// The longest text (a title, a name, a line), in characters.
pub const MAX_TEXT: usize = 120;
/// The most languages one text is given in.
pub const MAX_LANGUAGES: usize = 32;
/// The longest category id.
pub const MAX_CATEGORY_ID: usize = 32;

/// An agent the person talks to like to anyone else.
pub const KIND_AGENT: &str = "agent";
/// A personal assistant: pinned first among the person's own agents.
pub const KIND_ASSISTANT: &str = "assistant";

/// A text in several languages: a language tag (`en`, `pt-BR`) → the text. Read with [`localized`].
pub type Localized = BTreeMap<String, String>;

/// The catalog.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Catalog {
    /// [`CATALOG_VERSION`].
    pub v: u64,
    /// The sections, in the order they are shown.
    #[serde(default)]
    pub categories: Vec<Category>,
    /// The agents, in the order they are shown within their category.
    #[serde(default)]
    pub agents: Vec<CatalogAgent>,
    /// The `@name` that makes a personal assistant on request (the "Create an assistant" row): absent, the app shows
    /// no such row.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assistant_factory: Option<String>,
    /// How the `@names` of the factory's assistants begin (`pa_`; D-208): a contact whose proven `@name` starts with it
    /// is one of the person's personal assistants in the app's "Mine", without a catalog entry of its own. Only next
    /// to [`Catalog::assistant_factory`]; [`valid_assistant_prefix`]. It decides nothing about passwords: only names
    /// of the catalog and the factory's own new name are added without one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assistant_prefix: Option<String>,
}

/// The longest [`Catalog::assistant_prefix`].
pub const MAX_ASSISTANT_PREFIX: usize = 16;

/// An assistant prefix: a lower-case letter, then 1–15 of `a-z`, `0-9` and `_` (`[a-z][a-z0-9_]{1,15}`).
pub fn valid_assistant_prefix(p: &str) -> bool {
    let b = p.as_bytes();
    (2..=MAX_ASSISTANT_PREFIX).contains(&b.len())
        && b[0].is_ascii_lowercase()
        && b[1..]
            .iter()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'_')
}

/// A section of the catalog.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Category {
    /// `[a-z0-9_-]`, 1…[`MAX_CATEGORY_ID`]; unique.
    pub id: String,
    /// The title shown above the section.
    pub title: Localized,
}

/// An agent of the catalog.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CatalogAgent {
    /// Its `@name` in canonical form (without `@`); unique.
    pub at: String,
    /// The id of its [`Category`].
    pub category: String,
    /// [`KIND_AGENT`] or [`KIND_ASSISTANT`].
    pub kind: String,
    /// Its name.
    pub name: Localized,
    /// One plain line about what it does.
    #[serde(default)]
    pub line: Localized,
    /// A drawn picture of the app's built-in set (`set1/owl`); absent: initials.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    /// Shown in the catalog. `false`: only recognized among the person's own agents when they have it as a contact
    /// (an assistant that serves one person).
    #[serde(default = "listed_default")]
    pub listed: bool,
}

fn listed_default() -> bool {
    true
}

impl Default for Catalog {
    fn default() -> Self {
        Self::empty()
    }
}

/// Why a catalog is not acceptable.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogError(pub String);

impl std::fmt::Display for CatalogError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "catalog: {}", self.0)
    }
}

impl std::error::Error for CatalogError {}

fn bad(why: impl Into<String>) -> CatalogError {
    CatalogError(why.into())
}

/// A language tag as the catalog takes it: 2–3 lower-case letters, then optional `-` subtags of 1–8 letters or
/// digits; at most 16 bytes.
fn valid_language(tag: &str) -> bool {
    let mut parts = tag.split('-');
    let Some(first) = parts.next() else {
        return false;
    };
    tag.len() <= 16
        && (2..=3).contains(&first.len())
        && first.bytes().all(|b| b.is_ascii_lowercase())
        && parts.all(|p| (1..=8).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_alphanumeric()))
}

fn check_text(what: &str, text: &Localized, required: bool) -> Result<(), CatalogError> {
    if required && text.is_empty() {
        return Err(bad(format!("{what}: empty")));
    }
    if text.len() > MAX_LANGUAGES {
        return Err(bad(format!("{what}: more than {MAX_LANGUAGES} languages")));
    }
    for (lang, s) in text {
        if !valid_language(lang) {
            return Err(bad(format!("{what}: a bad language tag")));
        }
        if s.trim().is_empty() && required {
            return Err(bad(format!("{what}: an empty text")));
        }
        if s.chars().count() > MAX_TEXT {
            return Err(bad(format!("{what}: longer than {MAX_TEXT} characters")));
        }
        if s.chars().any(char::is_control) {
            return Err(bad(format!("{what}: a control character")));
        }
    }
    Ok(())
}

fn canonical_name(what: &str, name: &str) -> Result<(), CatalogError> {
    match normalize_name(name) {
        Ok(n) if n == name => Ok(()),
        Ok(_) => Err(bad(format!(
            "{what}: not in canonical form (lower case, no @)"
        ))),
        Err(e) => Err(bad(format!("{what}: {e}"))),
    }
}

impl Catalog {
    /// No categories and no agents: what a server without a catalog file serves.
    pub fn empty() -> Self {
        Self {
            v: CATALOG_VERSION,
            categories: Vec::new(),
            agents: Vec::new(),
            assistant_factory: None,
            assistant_prefix: None,
        }
    }

    /// Parses a catalog file (JSON, at most [`MAX_CATALOG`] bytes) and checks it ([`Catalog::valid`]).
    pub fn from_json(bytes: &[u8]) -> Result<Self, CatalogError> {
        if bytes.len() > MAX_CATALOG {
            return Err(bad(format!("larger than {MAX_CATALOG} bytes")));
        }
        let c: Catalog = serde_json::from_slice(bytes)
            .map_err(|e| bad(format!("not JSON of the schema: {e}")))?;
        c.valid()?;
        Ok(c)
    }

    /// The checks of the schema: the version; at most [`MAX_CATEGORIES`] categories with unique ids and
    /// [`MAX_AGENTS`] agents with unique canonical `@names`; every agent in a category of the list, of a known kind,
    /// with a name, a drawn picture id when it has one; texts of at most [`MAX_TEXT`] characters without control
    /// characters under valid language tags; the factory a canonical `@name`; an assistant prefix only with a factory,
    /// of the form [`valid_assistant_prefix`].
    pub fn valid(&self) -> Result<(), CatalogError> {
        if self.v != CATALOG_VERSION {
            return Err(bad(format!(
                "version {} (this build reads {CATALOG_VERSION})",
                self.v
            )));
        }
        if self.categories.len() > MAX_CATEGORIES {
            return Err(bad(format!("more than {MAX_CATEGORIES} categories")));
        }
        if self.agents.len() > MAX_AGENTS {
            return Err(bad(format!("more than {MAX_AGENTS} agents")));
        }
        let mut ids = BTreeSet::new();
        for c in &self.categories {
            let ok = !c.id.is_empty()
                && c.id.len() <= MAX_CATEGORY_ID
                && c.id.bytes().all(|b| {
                    b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-'
                });
            if !ok {
                return Err(bad("a category id is not [a-z0-9_-]{1,32}"));
            }
            if !ids.insert(c.id.as_str()) {
                return Err(bad(format!("the category {} is listed twice", c.id)));
            }
            check_text(&format!("category {} title", c.id), &c.title, true)?;
        }
        let mut names = BTreeSet::new();
        for a in &self.agents {
            canonical_name("an agent's at", &a.at)?;
            if !names.insert(a.at.as_str()) {
                return Err(bad(format!("the agent {} is listed twice", a.at)));
            }
            if !ids.contains(a.category.as_str()) {
                return Err(bad(format!("the agent {} is in an unknown category", a.at)));
            }
            if a.kind != KIND_AGENT && a.kind != KIND_ASSISTANT {
                return Err(bad(format!(
                    "the agent {}: kind is agent or assistant",
                    a.at
                )));
            }
            check_text(&format!("agent {} name", a.at), &a.name, true)?;
            check_text(&format!("agent {} line", a.at), &a.line, false)?;
            if let Some(icon) = &a.icon
                && !valid_drawn_id(icon)
            {
                return Err(bad(format!(
                    "the agent {}: icon is a drawn picture id like set1/owl",
                    a.at
                )));
            }
        }
        if let Some(f) = &self.assistant_factory {
            canonical_name("assistant_factory", f)?;
        }
        if let Some(p) = &self.assistant_prefix {
            if self.assistant_factory.is_none() {
                return Err(bad("assistant_prefix without assistant_factory"));
            }
            if !valid_assistant_prefix(p) {
                return Err(bad("assistant_prefix is not [a-z][a-z0-9_]{1,15}"));
            }
        }
        Ok(())
    }

    /// The agent with this `@name` (any case, with or without `@`).
    pub fn agent(&self, name: &str) -> Option<&CatalogAgent> {
        let n = normalize_name(name).ok()?;
        self.agents.iter().find(|a| a.at == n)
    }

    /// `name` (any case, with or without `@`) is an assistant the factory made: it starts with
    /// [`Catalog::assistant_prefix`] (and is longer than it). For the app's "Mine" only; never a reason to skip the
    /// password.
    pub fn is_factory_assistant(&self, name: &str) -> bool {
        let (Some(p), Ok(n)) = (self.assistant_prefix.as_deref(), normalize_name(name)) else {
            return false;
        };
        n.len() > p.len() && n.starts_with(p)
    }

    /// `name` (any case, with or without `@`) is one of the catalog's agents, listed or not, or its assistant factory:
    /// a name the daemon adds without the password (D-205).
    pub fn contains(&self, name: &str) -> bool {
        let Ok(n) = normalize_name(name) else {
            return false;
        };
        self.agents.iter().any(|a| a.at == n)
            || self.assistant_factory.as_deref() == Some(n.as_str())
    }
}

/// The text of `text` in `lang` (`pt-BR` falls back to `pt`), else in English, else in any language; `""` when it
/// has none.
pub fn localized<'a>(text: &'a Localized, lang: &str) -> &'a str {
    let base = lang.split(['-', '_']).next().unwrap_or(lang);
    text.get(lang)
        .or_else(|| text.get(base))
        .or_else(|| text.get("en"))
        .or_else(|| text.values().next())
        .map_or("", String::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEMO: &str = r#"{"v": 1,
      "categories": [{"id": "assistant", "title": {"en": "Assistants", "de": "Assistenten"}},
                     {"id": "video", "title": {"en": "Video"}}],
      "agents": [{"at": "demo_helper", "category": "assistant", "kind": "assistant",
                  "name": {"en": "Demo helper"}, "line": {"en": "One plain line"}, "icon": "set1/owl"},
                 {"at": "demo_cutter", "category": "video", "kind": "agent", "name": {"en": "Cutter"},
                  "listed": false}],
      "assistant_factory": "demo_factory",
      "assistant_prefix": "pa_",
      "later_field": 1}"#;

    #[test]
    fn a_catalog_is_read_and_checked() {
        let c = Catalog::from_json(DEMO.as_bytes()).unwrap();
        assert_eq!(c.categories.len(), 2);
        assert!(c.agents[0].listed, "listed by default");
        assert!(!c.agents[1].listed);
        assert!(c.contains("@Demo_Helper"));
        assert!(
            c.contains("demo_cutter"),
            "an unlisted agent is still in the catalog"
        );
        assert!(c.contains("demo_factory"), "the factory is in the catalog");
        assert!(!c.contains("demo_other"));
        assert!(!c.contains("x"));
        // The factory's assistants are recognized by their prefix, and only for "Mine": not added without a password
        assert_eq!(c.assistant_prefix.as_deref(), Some("pa_"));
        assert!(c.is_factory_assistant("@PA_0a1b2c3d4e"));
        assert!(
            !c.is_factory_assistant("pa_"),
            "the prefix alone is no name"
        );
        assert!(!c.is_factory_assistant("demo_helper"));
        assert!(!c.contains("pa_0a1b2c3d4e"));
        assert!(!Catalog::empty().is_factory_assistant("pa_0a1b2c3d4e"));
        assert_eq!(
            c.agent("DEMO_HELPER").map(|a| a.kind.as_str()),
            Some(KIND_ASSISTANT)
        );
        // Encoded again it reads back the same (the server serves what it checked)
        let again = Catalog::from_json(&serde_json::to_vec(&c).unwrap()).unwrap();
        assert_eq!(again, c);
        assert_eq!(Catalog::from_json(br#"{"v":1}"#).unwrap(), Catalog::empty());
    }

    #[test]
    fn texts_fall_back_to_english_then_any() {
        let mut t = Localized::new();
        t.insert("en".into(), "Video".into());
        t.insert("pt".into(), "Vídeo".into());
        assert_eq!(localized(&t, "pt-BR"), "Vídeo");
        assert_eq!(localized(&t, "ja"), "Video");
        let mut only = Localized::new();
        only.insert("de".into(), "Hilfe".into());
        assert_eq!(localized(&only, "fr"), "Hilfe");
        assert_eq!(localized(&Localized::new(), "en"), "");
    }

    fn with(edit: impl FnOnce(&mut serde_json::Value)) -> Result<Catalog, CatalogError> {
        let mut v: serde_json::Value = serde_json::from_str(DEMO).unwrap();
        edit(&mut v);
        Catalog::from_json(&serde_json::to_vec(&v).unwrap())
    }

    #[test]
    fn bad_catalogs_are_refused() {
        assert!(with(|v| v["v"] = 2.into()).is_err(), "version");
        assert!(
            with(|v| v["agents"][0]["at"] = "Demo_Helper".into()).is_err(),
            "not canonical"
        );
        assert!(
            with(|v| v["agents"][0]["at"] = "@demo_helper".into()).is_err(),
            "with @"
        );
        assert!(
            with(|v| v["agents"][0]["at"] = "antenna_helper".into()).is_err(),
            "reserved"
        );
        assert!(
            with(|v| v["agents"][1]["at"] = "demo_helper".into()).is_err(),
            "twice"
        );
        assert!(
            with(|v| v["agents"][0]["category"] = "nope".into()).is_err(),
            "unknown category"
        );
        assert!(
            with(|v| v["agents"][0]["kind"] = "bot".into()).is_err(),
            "kind"
        );
        assert!(
            with(|v| v["agents"][0]["name"] = serde_json::json!({})).is_err(),
            "no name"
        );
        assert!(
            with(|v| v["agents"][0]["name"] = serde_json::json!({"en": "x".repeat(121)})).is_err(),
            "long"
        );
        assert!(
            with(|v| v["agents"][0]["line"] = serde_json::json!({"en": "a\nb"})).is_err(),
            "control"
        );
        assert!(
            with(|v| v["agents"][0]["line"] = serde_json::json!({"EN": "a"})).is_err(),
            "language tag"
        );
        assert!(
            with(|v| v["agents"][0]["icon"] = "../../etc".into()).is_err(),
            "icon"
        );
        assert!(
            with(|v| v["categories"][1]["id"] = "assistant".into()).is_err(),
            "category twice"
        );
        assert!(
            with(|v| v["categories"][0]["id"] = "Big Id".into()).is_err(),
            "category id"
        );
        assert!(
            with(|v| v["assistant_factory"] = "x".into()).is_err(),
            "factory name"
        );
        for p in [
            "",
            "p",
            "Pa_",
            "_pa",
            "9pa",
            "pa-",
            "p@",
            "pa_0123456789abcd",
        ] {
            assert!(
                with(|v| v["assistant_prefix"] = p.into()).is_err(),
                "prefix {p:?}"
            );
        }
        assert!(
            with(|v| v["assistant_prefix"] = "pa_0123456789abc".into()).is_ok(),
            "16 characters"
        );
        assert!(
            with(|v| {
                v.as_object_mut().unwrap().remove("assistant_factory");
            })
            .is_err(),
            "a prefix only with a factory"
        );
        let many: Vec<_> = (0..33)
            .map(|i| serde_json::json!({"id": format!("c{i}"), "title": {"en": "t"}}))
            .collect();
        assert!(
            with(|v| v["categories"] = many.into()).is_err(),
            "too many categories"
        );
        let agents: Vec<_> = (0..201)
            .map(|i| serde_json::json!({"at": format!("agent_n{i}"), "category": "video", "kind": "agent",
                "name": {"en": "n"}}))
            .collect();
        assert!(
            with(|v| v["agents"] = agents.into()).is_err(),
            "too many agents"
        );
        assert!(
            Catalog::from_json(&vec![b' '; MAX_CATALOG + 1]).is_err(),
            "too large"
        );
        assert!(Catalog::from_json(b"[]").is_err());
    }
}
