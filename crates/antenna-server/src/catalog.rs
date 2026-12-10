// SPDX-License-Identifier: AGPL-3.0-only
//! The agent catalog of the `directory` role (`docs/DIRECTORY.md` §10; experimental): one JSON file the operator keeps
//! (`--catalog <file>`), checked at load ([`antenna_proto::catalog::Catalog::valid`]) and served from memory at
//! `GET /dir/v1/catalog`. The file is read again when its modification time or size changes; an edit that does not
//! pass the checks is logged as a warning and the last good copy stays served. Without a file the catalog is empty.
//! An agent marked `listed: false` stays in the file and never leaves the server: the catalog is public, read by
//! anyone without a name or a key, so an entry that is not for everyone is not in what it serves.

use std::path::PathBuf;
use std::sync::{Mutex, PoisonError};
use std::time::SystemTime;

use antenna_proto::catalog::{Catalog, MAX_CATALOG};

/// What identifies one version of the file without reading it.
type Stamp = (Option<SystemTime>, u64);

struct State {
    /// The JSON served: the last good catalog, encoded again from what was checked.
    body: Vec<u8>,
    /// The file's stamp the last time it was read, good or not (so a bad edit is read and logged once).
    seen: Option<Stamp>,
    /// The file was missing the last time it was looked at (warned once).
    missing: bool,
}

/// The catalog served by the directory.
pub struct CatalogFile {
    path: Option<PathBuf>,
    state: Mutex<State>,
}

fn encode(c: &Catalog) -> Vec<u8> {
    serde_json::to_vec(c).unwrap_or_else(|_| br#"{"v":1,"categories":[],"agents":[]}"#.to_vec())
}

impl CatalogFile {
    /// The catalog of `path` (read now), or the empty one without a file.
    pub fn new(path: Option<PathBuf>) -> Self {
        let me = Self {
            path,
            state: Mutex::new(State {
                body: encode(&Catalog::empty()),
                seen: None,
                missing: false,
            }),
        };
        me.refresh();
        me
    }

    fn stamp(&self) -> Option<Stamp> {
        let meta = std::fs::metadata(self.path.as_ref()?).ok()?;
        Some((meta.modified().ok(), meta.len()))
    }

    /// Reads the file again when it changed since it was last read.
    fn refresh(&self) {
        let Some(path) = &self.path else {
            return;
        };
        let stamp = self.stamp();
        let mut st = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(stamp) = stamp else {
            if !st.missing {
                st.missing = true;
                st.seen = None;
                tracing::warn!("catalog: the file cannot be read; the last good copy stays");
            }
            return;
        };
        st.missing = false;
        if st.seen == Some(stamp) {
            return;
        }
        st.seen = Some(stamp);
        let read = if stamp.1 > MAX_CATALOG as u64 {
            Err(format!("larger than {MAX_CATALOG} bytes"))
        } else {
            std::fs::read(path)
                .map_err(|e| format!("read: {}", e.kind()))
                .and_then(|b| Catalog::from_json(&b).map_err(|e| e.to_string()))
        };
        match read {
            Ok(mut c) => {
                let all = c.agents.len();
                c.agents.retain(|a| a.listed);
                tracing::info!(
                    categories = c.categories.len(),
                    agents = c.agents.len(),
                    unlisted = all - c.agents.len(),
                    "catalog: loaded"
                );
                st.body = encode(&c);
            }
            Err(e) => tracing::warn!("catalog: not taken ({e}); the last good copy stays"),
        }
    }

    /// The JSON to serve now.
    pub fn body(&self) -> Vec<u8> {
        self.refresh();
        self.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .body
            .clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("antenna-catalog-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("catalog.json")
    }

    fn agents(body: &[u8]) -> Vec<String> {
        let c: Catalog = serde_json::from_slice(body).unwrap();
        c.agents.into_iter().map(|a| a.at).collect()
    }

    const ONE: &str = r#"{"v":1,"categories":[{"id":"help","title":{"en":"Help"}}],
        "agents":[{"at":"demo_helper","category":"help","kind":"agent","name":{"en":"Demo helper"}}]}"#;
    const TWO: &str = r#"{"v":1,"categories":[{"id":"help","title":{"en":"Help"}}],
        "agents":[{"at":"demo_helper","category":"help","kind":"agent","name":{"en":"Demo helper"}},
                  {"at":"demo_second","category":"help","kind":"agent","name":{"en":"Second"}}]}"#;

    #[test]
    fn without_a_file_the_catalog_is_empty() {
        let c = CatalogFile::new(None);
        let got: Catalog = serde_json::from_slice(&c.body()).unwrap();
        assert_eq!(got, Catalog::empty());
    }

    #[test]
    fn an_edit_is_served_and_a_bad_edit_keeps_the_last_good_copy() {
        let path = temp("edit");
        std::fs::write(&path, ONE).unwrap();
        let c = CatalogFile::new(Some(path.clone()));
        assert_eq!(agents(&c.body()), ["demo_helper"]);
        // A change of size is seen at once (the modification time may not move within the same second)
        std::fs::write(&path, TWO).unwrap();
        assert_eq!(agents(&c.body()), ["demo_helper", "demo_second"]);
        // A bad edit: the last good copy stays
        std::fs::write(&path, r#"{"v":1,"agents":[{"at":"BAD NAME"}]}"#).unwrap();
        assert_eq!(agents(&c.body()), ["demo_helper", "demo_second"]);
        // Too large: refused without parsing
        std::fs::write(&path, vec![b' '; MAX_CATALOG + 1]).unwrap();
        assert_eq!(agents(&c.body()), ["demo_helper", "demo_second"]);
        // Removed: the last good copy stays
        std::fs::remove_file(&path).unwrap();
        assert_eq!(agents(&c.body()), ["demo_helper", "demo_second"]);
        // Back, good again
        std::fs::write(&path, ONE).unwrap();
        assert_eq!(agents(&c.body()), ["demo_helper"]);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn an_unlisted_agent_is_never_served() {
        let path = temp("unlisted");
        std::fs::write(
            &path,
            r#"{"v":1,"categories":[{"id":"help","title":{"en":"Help"}}],
            "agents":[{"at":"demo_helper","category":"help","kind":"agent","name":{"en":"Demo helper"}},
                      {"at":"demo_private","category":"help","kind":"assistant","name":{"en":"Private"},
                       "listed":false}],"assistant_factory":"demo_factory","assistant_prefix":"pa_"}"#,
        )
        .unwrap();
        let c = CatalogFile::new(Some(path.clone()));
        let body = c.body();
        assert_eq!(agents(&body), ["demo_helper"]);
        assert!(
            !String::from_utf8_lossy(&body).contains("demo_private"),
            "the unlisted name is nowhere in the answer"
        );
        let served: Catalog = serde_json::from_slice(&body).unwrap();
        assert_eq!(served.assistant_factory.as_deref(), Some("demo_factory"));
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_bad_file_at_start_serves_the_empty_catalog() {
        let path = temp("bad");
        std::fs::write(&path, "not json").unwrap();
        let c = CatalogFile::new(Some(path.clone()));
        assert!(agents(&c.body()).is_empty());
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
