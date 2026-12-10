// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations for the owner (CONTROL §40, PROTOCOL §28; experimental): `antenna group …`. An owner session is
//! enough; the agent CLI has none of these (group messages reach no agent yet, §28.6).

use antenna_proto::control::{
    GroupAdminReq, GroupCallKeysReq, GroupCallRef, GroupCallSfuReq, GroupCallStartReq, GroupCreate,
    GroupInviteReq, GroupMessageStatusReq, GroupMessagesReq, GroupPhoto, GroupReadReq, GroupRef,
    GroupRemove, GroupRename, GroupSend, GroupSendFile, GroupSetReq, NoArgs, Reply, Request,
};
use clap::Subcommand;

use super::Owner;
use crate::client::CliResult;

/// `antenna group …` (owner).
#[derive(Debug, Subcommand)]
pub(crate) enum GroupCommand {
    /// Create a group with you as its only member; invite contacts with `antenna group invite`.
    Create {
        /// The group's name.
        name: String,
    },
    /// Invite a contact (you must have created the group). The contact's owner accepts or declines.
    Invite {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// Contact.
        contact: String,
    },
    /// Accept an invitation: you join once the inviter's node answers.
    Accept {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Decline an invitation.
    Decline {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Send a text to a group.
    Send {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// Text.
        text: String,
    },
    /// Send a file, photo or video to a group: encrypted once, the same bytes to every member, the original by
    /// default.
    SendFile {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The file.
        path: std::path::PathBuf,
        /// The name the members see (default: the file's own name).
        #[arg(long)]
        name: Option<String>,
        /// The file is a smaller copy you made, not the original (the members see it is not the original).
        #[arg(long)]
        smaller: bool,
    },
    /// Remove a member (you must have created the group). They keep what they read and get nothing new.
    Remove {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// A contact in the group, or a member ID (or its first 8+ characters).
        member: String,
    },
    /// Leave a group: the conversation stays as read-only history.
    Leave {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Give a group a new name (you must have created the group). Members see who renamed it.
    Rename {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The new name.
        name: String,
    },
    /// Set a group's photo from an image file, or remove it with --remove (you must have created the group).
    Photo {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The image (PNG, JPEG, WebP, GIF or BMP): checked, and only a picture rebuilt from its pixels is sent.
        #[arg(required_unless_present = "remove")]
        path: Option<std::path::PathBuf>,
        /// Remove the photo.
        #[arg(long, conflicts_with = "path")]
        remove: bool,
    },
    /// Your groups and invitations.
    List,
    /// A group's latest messages.
    Messages {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// How many (default 50).
        #[arg(long)]
        limit: Option<u32>,
    },
    /// Who has one of your messages: each member, read, delivered or on its way (default: your latest message).
    Status {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The message's ID (or its first 8+ characters), as `antenna group send` printed it.
        id: Option<String>,
    },
    /// Make a member an admin, or take it back with `--revoke` (admins only).
    Admin {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// A contact in the group, or a member ID (or its first 8+ characters).
        member: String,
        /// Take the admin rights back.
        #[arg(long)]
        revoke: bool,
    },
    /// No notifications from the group.
    Mute {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Notifications from the group again.
    Unmute {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Leave the group (or decline its invitation) and refuse its invitations from now on.
    Block {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Lift the block.
    Unblock {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// Tell the members you read their messages up to this one.
    Read {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The newest message read (its full ID).
        id: String,
    },
    /// The group's call keys for the current epoch: the epoch, each member's SFrame KID and a short check value to
    /// compare with another member's. Never the key itself.
    CallKeys {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The SFrame cipher suite (RFC 9605 code point; default 4, AES_128_GCM_SHA256_128).
        #[arg(long)]
        suite: Option<u16>,
    },
    /// Start a call of the group on this device's server for group calls; the members' devices ring. Prints what a
    /// media client needs to connect (the server, the room, this join's identity and token). Experimental.
    CallStart {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// A video call.
        #[arg(long)]
        video: bool,
    },
    /// Join a running call of the group. Experimental.
    CallJoin {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The call's ID (from `antenna group calls`).
        call: String,
    },
    /// Leave a call of the group. Experimental.
    CallLeave {
        /// Group ID (or its first 8+ characters).
        group: String,
        /// The call's ID.
        call: String,
    },
    /// The group's calls of the last 3 hours and who is in them. Experimental.
    Calls {
        /// Group ID (or its first 8+ characters).
        group: String,
    },
    /// This device's server for group calls: show it, set it (`--url`, `--key` and the secret from `--secret-file`,
    /// `-` for standard input; never on the command line) or `--remove` it. Experimental.
    CallServer {
        /// The server's wss:// URL.
        #[arg(long, requires_all = ["key", "secret_file"])]
        url: Option<String>,
        /// Its API key.
        #[arg(long, requires = "url")]
        key: Option<String>,
        /// A file with its API secret, or `-` for standard input.
        #[arg(long, requires = "url")]
        secret_file: Option<String>,
        /// Remove it.
        #[arg(long, conflicts_with_all = ["url", "key", "secret_file"])]
        remove: bool,
    },
}

impl GroupCommand {
    /// The command's name in messages (`group send`).
    pub(crate) fn name(&self) -> &'static str {
        match self {
            GroupCommand::Create { .. } => "group create",
            GroupCommand::Invite { .. } => "group invite",
            GroupCommand::Accept { .. } => "group accept",
            GroupCommand::Decline { .. } => "group decline",
            GroupCommand::Send { .. } => "group send",
            GroupCommand::SendFile { .. } => "group send-file",
            GroupCommand::Remove { .. } => "group remove",
            GroupCommand::Leave { .. } => "group leave",
            GroupCommand::Rename { .. } => "group rename",
            GroupCommand::Photo { .. } => "group photo",
            GroupCommand::List => "group list",
            GroupCommand::Messages { .. } => "group messages",
            GroupCommand::Status { .. } => "group status",
            GroupCommand::Admin { .. } => "group admin",
            GroupCommand::Mute { .. } => "group mute",
            GroupCommand::Unmute { .. } => "group unmute",
            GroupCommand::Block { .. } => "group block",
            GroupCommand::Unblock { .. } => "group unblock",
            GroupCommand::Read { .. } => "group read",
            GroupCommand::CallKeys { .. } => "group call-keys",
            GroupCommand::CallStart { .. } => "group call-start",
            GroupCommand::CallJoin { .. } => "group call-join",
            GroupCommand::CallLeave { .. } => "group call-leave",
            GroupCommand::Calls { .. } => "group calls",
            GroupCommand::CallServer { .. } => "group call-server",
        }
    }
}

fn set(group: &str, muted: Option<bool>, blocked: Option<bool>) -> Request {
    Request::GroupSet(GroupSetReq {
        group: group.to_owned(),
        muted,
        blocked,
    })
}

/// Runs `antenna group …`.
pub(super) async fn group(o: &Owner, c: &GroupCommand) -> CliResult<Reply> {
    let r = |g: &String| GroupRef { group: g.clone() };
    o.call(match c {
        GroupCommand::Create { name } => Request::GroupCreate(GroupCreate { name: name.clone() }),
        GroupCommand::Invite { group, contact } => Request::GroupInvite(GroupInviteReq {
            group: group.clone(),
            contact: contact.clone(),
        }),
        GroupCommand::Accept { group } => Request::GroupAccept(r(group)),
        GroupCommand::Decline { group } => Request::GroupDecline(r(group)),
        GroupCommand::Send { group, text } => Request::GroupSend(GroupSend {
            group: group.clone(),
            text: text.clone(),
            reply_to: None,
        }),
        GroupCommand::SendFile {
            group,
            path,
            name,
            smaller,
        } => Request::GroupSendFile(GroupSendFile {
            group: group.clone(),
            path: crate::absolute_path(path)?,
            name: name.clone(),
            original: Some(!smaller),
            width: None,
            height: None,
            duration_ms: None,
            poster_base64: None,
            forwarded: false,
        }),
        GroupCommand::Remove { group, member } => Request::GroupRemove(GroupRemove {
            group: group.clone(),
            member: member.clone(),
        }),
        GroupCommand::Leave { group } => Request::GroupLeave(r(group)),
        GroupCommand::Rename { group, name } => Request::GroupRename(GroupRename {
            group: group.clone(),
            name: name.clone(),
        }),
        GroupCommand::Photo {
            group,
            path,
            remove,
        } => Request::GroupPhoto(GroupPhoto {
            group: group.clone(),
            path: path.as_deref().map(crate::absolute_path).transpose()?,
            remove: *remove,
        }),
        GroupCommand::List => Request::GroupList(NoArgs {}),
        GroupCommand::Messages { group, limit } => Request::GroupMessages(GroupMessagesReq {
            group: group.clone(),
            limit: *limit,
        }),
        GroupCommand::Status { group, id } => Request::GroupMessageStatus(GroupMessageStatusReq {
            group: group.clone(),
            id: id.clone(),
        }),
        GroupCommand::Admin {
            group,
            member,
            revoke,
        } => Request::GroupAdmin(GroupAdminReq {
            group: group.clone(),
            member: member.clone(),
            admin: !revoke,
        }),
        GroupCommand::Mute { group } => set(group, Some(true), None),
        GroupCommand::Unmute { group } => set(group, Some(false), None),
        GroupCommand::Block { group } => set(group, None, Some(true)),
        GroupCommand::Unblock { group } => set(group, None, Some(false)),
        GroupCommand::Read { group, id } => Request::GroupRead(GroupReadReq {
            group: group.clone(),
            id: id.clone(),
        }),
        GroupCommand::CallKeys { group, suite } => Request::GroupCallKeys(GroupCallKeysReq {
            group: group.clone(),
            suite: *suite,
        }),
        GroupCommand::CallStart { group, video } => Request::GroupCallStart(GroupCallStartReq {
            group: group.clone(),
            video: *video,
        }),
        GroupCommand::CallJoin { group, call } => Request::GroupCallJoin(GroupCallRef {
            group: group.clone(),
            call: call.clone(),
        }),
        GroupCommand::CallLeave { group, call } => Request::GroupCallLeave(GroupCallRef {
            group: group.clone(),
            call: call.clone(),
        }),
        GroupCommand::Calls { group } => Request::GroupCalls(r(group)),
        GroupCommand::CallServer {
            url,
            key,
            secret_file,
            remove,
        } => Request::GroupCallSfu(GroupCallSfuReq {
            url: url.clone(),
            key: key.clone(),
            secret: secret_file
                .as_deref()
                .map(super::relay::read_secret)
                .transpose()?
                .map(|s| s.to_string()),
            remove: *remove,
        }),
    })
    .await
}
