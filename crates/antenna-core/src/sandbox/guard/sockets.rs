// SPDX-License-Identifier: AGPL-3.0-only
//! The guard's `connect` and `listen` (D-71 as amended 2026-12-07): the supervisor reads the address, decides on its
//! own copy and acts on the caller's socket itself.
//!
//! The supervisor acts with its own credentials and outside every Landlock domain: an inner domain a program in the
//! sandbox makes for itself (a tool that sandboxes its own children) is not consulted for a `connect` the guard runs,
//! only the guard's rule (the spec's sockets, the bridge).

use std::os::fd::{AsFd, BorrowedFd, OwnedFd};

use antenna_sys::seccomp_notify::{self as sn, Notification, Reply};
use rustix::{
    fs::{FileType, Mode, OFlags},
    net::{AddressFamily, SocketAddrUnix},
    process::{PidfdGetfdFlags, pidfd_getfd},
};

use super::{Policy, caller, errno};

/// A socket of [`crate::sandbox::SandboxSpec::sockets`], pinned when the supervisor starts: the socket file found at
/// the path then, never a link (a program that may write the socket's folder cannot point the path elsewhere later).
#[derive(Debug)]
pub(in crate::sandbox) struct SpecSocket {
    /// The path as the agent names it.
    pub path: Vec<u8>,
    /// `O_PATH` of the socket file; `None`: there was no socket file at the path (missing, a link, another file).
    pub pinned: Option<OwnedFd>,
}

impl SpecSocket {
    /// Pin the socket file at `path` now.
    pub(in crate::sandbox) fn pin(path: &std::path::Path) -> Self {
        use std::os::unix::ffi::OsStrExt;
        let pinned = rustix::fs::open(
            path,
            OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .ok()
        .filter(|fd| {
            rustix::fs::fstat(fd)
                .is_ok_and(|st| FileType::from_raw_mode(st.st_mode) == FileType::Socket)
        });
        Self {
            path: path.as_os_str().as_bytes().to_vec(),
            pinned,
        }
    }
}

/// Where a `connect` may go.
#[derive(Debug, PartialEq, Eq)]
enum Target {
    /// The spec's socket with this index.
    Unix(usize),
    V4(std::net::SocketAddrV4),
}

/// Decide on the address bytes the supervisor read (`Err` is the errno).
fn target(raw: &[u8], p: &Policy) -> Result<Target, i32> {
    let fam = raw
        .get(..2)
        .map(|b| u16::from_ne_bytes([b[0], b[1]]))
        .ok_or(libc::EINVAL)?;
    match i32::from(fam) {
        libc::AF_UNIX => {
            let path = &raw[2..];
            let path = &path[..path.iter().position(|b| *b == 0).unwrap_or(path.len())];
            // Empty: an abstract name (it starts with NUL) or an unnamed socket. Relative: it would resolve against
            // the supervisor's folder, not the caller's.
            if path.first() != Some(&b'/') {
                return Err(libc::EACCES);
            }
            p.sockets
                .iter()
                .position(|s| s.path == path)
                .map(Target::Unix)
                .ok_or(libc::EACCES)
        }
        libc::AF_INET => {
            let port = raw
                .get(2..4)
                .map(|b| u16::from_be_bytes([b[0], b[1]]))
                .ok_or(libc::EINVAL)?;
            let ip = raw.get(4..8).ok_or(libc::EINVAL)?;
            let ip = std::net::Ipv4Addr::new(ip[0], ip[1], ip[2], ip[3]);
            // The bridge listens on 127.0.0.1 only (`common::start_bridge`): nothing else on loopback, no IPv6.
            if Some(port) != p.tcp_port || ip != std::net::Ipv4Addr::LOCALHOST {
                return Err(libc::EACCES);
            }
            Ok(Target::V4(std::net::SocketAddrV4::new(ip, port)))
        }
        _ => Err(libc::EACCES),
    }
}

/// `connect(fd, addr, len)`: read the address, decide, connect the caller's own socket from here.
pub(super) fn on_connect(l: BorrowedFd<'_>, p: &Policy, n: &Notification) -> Reply {
    let Some(c) = caller(l, n) else {
        return Reply::Error(libc::ESRCH);
    };
    let len = usize::try_from(n.args[2]).unwrap_or(0).min(128);
    let raw = match sn::read_memory(n.pid, n.args[1], len) {
        Ok(r) => r,
        // Not dumpable (it cannot make itself so in the sandbox, but an `exec` of an unreadable file does): refused.
        Err(e) if e.raw_os_error() == Some(libc::EPERM) => return Reply::Error(libc::EPERM),
        Err(_) => return Reply::Error(libc::EFAULT),
    };
    if !sn::id_valid(l, n.id) {
        return Reply::Error(libc::ESRCH);
    }
    let t = match target(&raw, p) {
        Ok(t) => t,
        Err(e) => return Reply::Error(e),
    };
    let sock = match pidfd_getfd(&c.pidfd, n.args[0] as i32, PidfdGetfdFlags::empty()) {
        Ok(f) => f,
        Err(e) => return errno(e),
    };
    let r = match t {
        Target::Unix(i) => {
            let Some(pinned) = p.sockets.get(i).and_then(|s| s.pinned.as_ref()) else {
                return Reply::Error(libc::EACCES);
            };
            // Through the pinned file: the socket that was at the path when the supervisor started.
            use std::os::fd::AsRawFd;
            match SocketAddrUnix::new(format!("/proc/self/fd/{}", pinned.as_raw_fd())) {
                Ok(a) => rustix::net::connect(&sock, &a),
                Err(e) => Err(e),
            }
        }
        Target::V4(a) => rustix::net::connect(&sock, &a),
    };
    match r {
        Ok(()) => Reply::Value(0),
        Err(e) => errno(e),
    }
}

/// `listen(fd, backlog)`: a socket that listens is reachable by others, so only a unix socket bound to a file path
/// may: never a TCP socket (`listen` on one never bound binds `0.0.0.0:<free port>` by itself, which Landlock does not
/// see) and never an abstract name (any process of the host could connect to it). The supervisor listens on the
/// caller's own socket itself.
pub(super) fn on_listen(l: BorrowedFd<'_>, n: &Notification) -> Reply {
    let Some(c) = caller(l, n) else {
        return Reply::Error(libc::ESRCH);
    };
    let sock = match pidfd_getfd(&c.pidfd, n.args[0] as i32, PidfdGetfdFlags::empty()) {
        Ok(f) => f,
        Err(e) => return errno(e),
    };
    match listen_decision(sock.as_fd()) {
        Ok(()) => match rustix::net::listen(&sock, n.args[1] as i32) {
            Ok(()) => Reply::Value(0),
            Err(e) => errno(e),
        },
        Err(e) => Reply::Error(e),
    }
}

/// Whether the socket may listen (`Err` is the errno).
fn listen_decision(sock: BorrowedFd<'_>) -> Result<(), i32> {
    match rustix::net::sockopt::socket_domain(sock) {
        Ok(AddressFamily::UNIX) => {}
        Ok(_) => return Err(libc::EACCES),
        Err(e) => return Err(e.raw_os_error()),
    }
    let addr = rustix::net::getsockname(sock).map_err(|e| e.raw_os_error())?;
    let unix = SocketAddrUnix::try_from(addr).map_err(|_| libc::EACCES)?;
    if unix.path().is_some() {
        Ok(())
    } else if unix.abstract_name().is_some() {
        Err(libc::EACCES)
    } else {
        // Never bound: the kernel refuses it too.
        Err(libc::EINVAL)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn policy() -> Policy {
        Policy {
            supervisor: 1,
            sockets: vec![SpecSocket {
                path: b"/run/antenna/antennad.sock".to_vec(),
                pinned: None,
            }],
            tcp_port: Some(3128),
        }
    }

    fn unix(path: &[u8]) -> Vec<u8> {
        let mut v = (libc::AF_UNIX as u16).to_ne_bytes().to_vec();
        v.extend_from_slice(path);
        v.push(0);
        v
    }

    fn v4(ip: [u8; 4], port: u16) -> Vec<u8> {
        let mut v = (libc::AF_INET as u16).to_ne_bytes().to_vec();
        v.extend_from_slice(&port.to_be_bytes());
        v.extend_from_slice(&ip);
        v.extend_from_slice(&[0; 8]);
        v
    }

    fn v6(ip: std::net::Ipv6Addr, port: u16) -> Vec<u8> {
        let mut v = (libc::AF_INET6 as u16).to_ne_bytes().to_vec();
        v.extend_from_slice(&port.to_be_bytes());
        v.extend_from_slice(&[0; 4]);
        v.extend_from_slice(&ip.octets());
        v.extend_from_slice(&[0; 4]);
        v
    }

    #[test]
    fn connect_reaches_only_the_spec_sockets_and_the_bridge() {
        let p = policy();
        assert_eq!(
            target(&unix(b"/run/antenna/antennad.sock"), &p),
            Ok(Target::Unix(0))
        );
        for denied in [
            unix(b"/run/user/1000/bus"),
            unix(b"/run/antenna/antennad.sock2"),
            unix(b"antennad.sock"),
            // An abstract name: a NUL first.
            unix(b"\0/run/antenna/antennad.sock"),
            unix(b""),
        ] {
            assert_eq!(target(&denied, &p), Err(libc::EACCES), "{denied:?}");
        }
        assert!(matches!(
            target(&v4([127, 0, 0, 1], 3128), &p),
            Ok(Target::V4(_))
        ));
        // The bridge listens on 127.0.0.1 only: no other loopback address, no IPv6.
        assert_eq!(target(&v4([127, 1, 2, 3], 3128), &p), Err(libc::EACCES));
        assert_eq!(target(&v4([127, 0, 0, 1], 22), &p), Err(libc::EACCES));
        assert_eq!(target(&v4([203, 0, 113, 5], 3128), &p), Err(libc::EACCES));
        assert_eq!(
            target(&v6(std::net::Ipv6Addr::LOCALHOST, 3128), &p),
            Err(libc::EACCES)
        );
        assert_eq!(
            target(
                &v6(std::net::Ipv4Addr::LOCALHOST.to_ipv6_mapped(), 3128),
                &p
            ),
            Err(libc::EACCES)
        );
        assert_eq!(
            target(&v6("2001:db8::1".parse().unwrap(), 3128), &p),
            Err(libc::EACCES)
        );
        let no_bridge = Policy {
            tcp_port: None,
            ..policy()
        };
        assert_eq!(
            target(&v4([127, 0, 0, 1], 3128), &no_bridge),
            Err(libc::EACCES)
        );
        // Netlink, packet and anything else: refused; a short address: invalid.
        assert_eq!(
            target(&(libc::AF_NETLINK as u16).to_ne_bytes(), &p),
            Err(libc::EACCES)
        );
        assert_eq!(target(&[1], &p), Err(libc::EINVAL));
    }

    /// Only a unix socket bound to a file path may listen: not TCP (bound or not), not an abstract name.
    #[test]
    fn only_a_unix_socket_on_a_path_may_listen() {
        use std::os::linux::net::SocketAddrExt;
        let dir = tempfile::tempdir().unwrap();
        let on_path = std::os::unix::net::UnixListener::bind(dir.path().join("s.sock")).unwrap();
        assert_eq!(listen_decision(on_path.as_fd()), Ok(()));
        let name = format!("antenna-guard-test-{}", std::process::id());
        let a = std::os::unix::net::SocketAddr::from_abstract_name(name.as_bytes()).unwrap();
        let abs = std::os::unix::net::UnixListener::bind_addr(&a).unwrap();
        assert_eq!(listen_decision(abs.as_fd()), Err(libc::EACCES));
        let tcp = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        assert_eq!(listen_decision(tcp.as_fd()), Err(libc::EACCES));
        let unbound =
            rustix::net::socket(AddressFamily::INET, rustix::net::SocketType::STREAM, None)
                .unwrap();
        assert_eq!(listen_decision(unbound.as_fd()), Err(libc::EACCES));
    }

    /// A spec socket is pinned as the socket file it is at the start; a link or another file pins nothing.
    #[test]
    fn a_spec_socket_pins_the_socket_file_never_a_link() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real.sock");
        let _l = std::os::unix::net::UnixListener::bind(&real).unwrap();
        let link = dir.path().join("link.sock");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let file = dir.path().join("file");
        std::fs::write(&file, "x").unwrap();
        assert!(SpecSocket::pin(&real).pinned.is_some());
        assert!(SpecSocket::pin(&link).pinned.is_none());
        assert!(SpecSocket::pin(&file).pinned.is_none());
        assert!(
            SpecSocket::pin(&dir.path().join("missing"))
                .pinned
                .is_none()
        );
    }
}
