// SPDX-License-Identifier: AGPL-3.0-only
//! Relays for calls (CONTROL §35, PROTOCOL §26.5; experimental): the owner's own TURN relays and sharing them with
//! contacts. A relay's secret is read from a file or standard input, never taken from the command line (`ps` would
//! show it), and no reply prints it.

use std::io::Read;

use antenna_proto::{
    call::GrantScope,
    control::{RelayGrantAdd, RelayGrantShare, Reply, Request},
};
use zeroize::Zeroizing;

use super::Owner;
use crate::CallRelayCommand;
use crate::client::{CliResult, EXIT_USAGE, Fail};

pub(super) fn read_secret(path: &str) -> CliResult<Zeroizing<String>> {
    let mut s = Zeroizing::new(String::new());
    let r = if path == "-" {
        std::io::stdin().read_to_string(&mut s)
    } else {
        std::fs::File::open(path).and_then(|mut f| f.read_to_string(&mut s))
    };
    r.map_err(|e| Fail::new(EXIT_USAGE, "bad_request", format!("the secret file: {e}")))?;
    Ok(Zeroizing::new(s.trim().to_string()))
}

/// `antenna call-relay …`.
pub(super) async fn run(o: &Owner, cmd: &Option<CallRelayCommand>) -> CliResult<Reply> {
    match cmd {
        None | Some(CallRelayCommand::List) => {
            o.call(Request::RelayGrants(Default::default())).await
        }
        Some(CallRelayCommand::Add {
            id,
            urls,
            secret_file,
        }) => {
            let secret = read_secret(secret_file)?;
            o.call(Request::RelayGrantAdd(RelayGrantAdd {
                id: id.clone(),
                urls: urls.clone(),
                secret: secret.to_string(),
            }))
            .await
        }
        Some(CallRelayCommand::Remove { id }) => {
            o.call(Request::RelayGrantRemove { id: id.clone() }).await
        }
        Some(CallRelayCommand::Share { id, contact, any }) => {
            o.call(Request::RelayGrantShare(RelayGrantShare {
                id: id.clone(),
                contact: contact.clone(),
                scope: if *any {
                    GrantScope::Any
                } else {
                    GrantScope::Link
                },
            }))
            .await
        }
        Some(CallRelayCommand::Unshare { id, contact }) => {
            o.call(Request::RelayGrantUnshare {
                id: id.clone(),
                contact: contact.clone(),
            })
            .await
        }
    }
}
