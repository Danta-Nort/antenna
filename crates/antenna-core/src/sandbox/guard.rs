// SPDX-License-Identifier: AGPL-3.0-only
//! The supervisor's guard: what Landlock mode (no bubblewrap) needs beyond Landlock and the static seccomp filter
//! (D-71 as amended 2026-12-07). **Experimental** (AGENTS.md principle 1): a mechanism of our own on top of the
//! kernel's seccomp user notification.
//!
//! Without namespaces the agent shares the host's processes and unix sockets with everything else of the same user, and
//! Landlock before ABI 6 does not hold signals, abstract unix sockets or `connect` to a unix socket file; with them the
//! agent could kill any process of the user, or ask the user's session bus to start a command outside the sandbox. A
//! static filter cannot tell the agent's own processes from others' or one socket path from another (the path is in
//! memory). So stage 2 installs a second filter that hands these calls to the supervisor, which is outside the sandbox
//! and decides:
//!
//! - **Signals** (`kill`, `tgkill`, `rt_sigqueueinfo`, `rt_tgsigqueueinfo`, `pidfd_send_signal`; signal 0 passes in the
//!   filter, it delivers nothing): to the caller itself the kernel runs the call ("continue": the caller waits in the
//!   call, so its PID cannot be reused); to another process only if it is a descendant of the supervisor, which as the
//!   subreaper is the root of every process of the sandbox. The supervisor then sends the signal itself through a
//!   pidfd that pins the process it checked. A process group gets it only if every member is in the sandbox, member by
//!   member. A pidfd the caller passes is copied with `pidfd_getfd`, so the process checked is the one signalled.
//! - **`connect`**: the supervisor reads the address from the caller's memory, decides on its own copy, copies the
//!   caller's socket with `pidfd_getfd` (the same open socket) and connects it itself: a unix socket only to a path of
//!   [`super::SandboxSpec::sockets`] (never an abstract name), TCP only to the bridge port on loopback. Nothing the caller
//!   changes after the read is used. The daemon then sees the supervisor as the peer of a unix socket, which is the root
//!   of the sandbox the agent is bound to (D-28). The spec's sockets are pinned when the supervisor starts (never a
//!   link), and the bridge is exactly `127.0.0.1:<port>`.
//! - **`listen`**: only a unix socket bound to a file path; never TCP (an unbound socket would bind `0.0.0.0` by itself)
//!   and never an abstract name. The supervisor listens on the caller's socket itself.
//! - **Priority and CPUs** (`setpriority`, `ioprio_set`, `sched_set*` aimed at another thread): a process of the
//!   sandbox only, never a process group or every process of a user.
//!
//! The supervisor acts with its own credentials and outside every Landlock domain, so an inner domain a program in the
//! sandbox makes for itself is not consulted for what the guard runs; only the guard's rule holds there.
//!
//! The kernel lets the supervisor read a caller's memory and copy its descriptors only while the caller is dumpable,
//! so in this mode the static filter refuses `prctl(PR_SET_DUMPABLE, 0)` (and denies `ptrace`/`process_vm_*` inside).
//!
//! "Continue" is used only where nothing the decision read can change before the kernel runs the call.

use std::{
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

use antenna_sys::seccomp_notify::{self as sn, Notification, Reply};
use rustix::process::{Pid, PidfdFlags, PidfdGetfdFlags, pidfd_getfd, pidfd_open};

use super::linux::read_stat;

mod filter;
mod signals;
mod sockets;

pub(super) use sockets::SpecSocket;

/// The descriptor number of stage 2's channel to the supervisor (stage 2 takes it before anything else and closes it
/// before the agent's `exec`).
pub(super) const CHANNEL_FD: i32 = 3;

/// The message stage 2 sends with the listener, and the supervisor's answer once it serves it.
const HELLO: &[u8] = b"guard";
const READY: &[u8] = b"ok";

/// `connect` calls the supervisor runs at once (each may wait for a busy socket); more get `EAGAIN`.
const MAX_CONNECTS: usize = 64;

/// What the agent may reach.
#[derive(Debug)]
pub(super) struct Policy {
    /// The supervisor's PID: the root of the sandbox's processes.
    pub supervisor: i32,
    /// The spec's unix sockets, pinned when the supervisor starts.
    pub sockets: Vec<SpecSocket>,
    /// The bridge port on loopback, the only TCP destination.
    pub tcp_port: Option<u16>,
}

/// Whether this system lets the supervisor run the guard: user notification, and `pidfd_getfd` and reading the memory
/// of a child process (both need ptrace access to the agent: Yama's `ptrace_scope` 0 or 1, and no AppArmor or SELinux
/// rule against it), tried on a real child, so a denial here is `sandbox_unavailable` and not an `EPERM` on every
/// `connect` later.
pub(super) fn available() -> Result<(), String> {
    sn::supported().map_err(|e| format!("seccomp user notification: {e}"))?;
    if let Ok(s) = std::fs::read_to_string("/proc/sys/kernel/yama/ptrace_scope")
        && s.trim().parse::<u8>().is_ok_and(|v| v >= 2)
    {
        return Err(format!(
            "kernel.yama.ptrace_scope = {}: the supervisor may not read its agent's sockets",
            s.trim()
        ));
    }
    let mut child = std::process::Command::new("/bin/sh")
        .args(["-c", "echo; read _"])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .map_err(|e| format!("a child for the check: {e}"))?;
    let r = started(&mut child).and_then(|()| check_child(child.id() as i32));
    drop(child.stdin.take());
    let _ = child.kill();
    let _ = child.wait();
    r
}

/// Wait (2 s at most) for the line the check's child prints once its shell runs. Only then is its `exec` complete and
/// the child dumpable: until then it is a copy of this process, which `antennad` makes non-dumpable (SPEC §13), so the
/// kernel refuses ptrace access to it (`EPERM`), and even its `/proc/<pid>/exe` cannot be read. A spawn returns as soon
/// as the child lets go of this process's memory, before its `exec` is done, so a child just spawned may still be in
/// that state.
fn started(child: &mut std::process::Child) -> Result<(), String> {
    use std::io::Read;
    let mut out = child
        .stdout
        .take()
        .ok_or("the check's child has no output")?;
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("guard-probe".into())
        .spawn(move || {
            let mut b = [0u8; 1];
            let _ = tx.send(out.read(&mut b).ok() == Some(1) && b[0] == b'\n');
        })
        .map_err(|e| format!("a thread for the check: {e}"))?;
    // A child that never prints is killed by the caller, which ends the reading thread too.
    match rx.recv_timeout(std::time::Duration::from_secs(2)) {
        Ok(true) => Ok(()),
        _ => Err("the check's child did not start".into()),
    }
}

/// The guard's two ptrace-checked calls against `pid`, a child that runs its own program ([`started`]).
fn check_child(pid: i32) -> Result<(), String> {
    let pfd = pidfd_open(
        Pid::from_raw(pid).ok_or("no child PID")?,
        PidfdFlags::empty(),
    )
    .map_err(|e| format!("pidfd_open: {e}"))?;
    pidfd_getfd(&pfd, 0, PidfdGetfdFlags::empty())
        .map_err(|e| format!("pidfd_getfd on a child: {e}"))?;
    let maps = std::fs::read_to_string(format!("/proc/{pid}/maps"))
        .map_err(|e| format!("the child's maps: {e}"))?;
    let start = maps
        .lines()
        .find(|l| {
            l.split_whitespace()
                .nth(1)
                .is_some_and(|p| p.starts_with('r'))
        })
        .and_then(|l| l.split('-').next())
        .and_then(|a| u64::from_str_radix(a, 16).ok())
        .ok_or("the child has no readable mapping")?;
    sn::read_memory(pid, start, 8).map_err(|e| format!("process_vm_readv on a child: {e}"))?;
    Ok(())
}

// Stage 2.

/// Stage 2 (after Landlock and the static filter, before the agent's `exec`): install the notifying filter, hand the
/// listener to the supervisor over `chan` and wait until it serves it. Any failure refuses the start.
pub(super) fn install_and_hand_over(chan: OwnedFd) -> Result<(), String> {
    use std::io::Read;
    let listener =
        sn::install(&filter::filter()?).map_err(|e| format!("guard: seccomp listener: {e}"))?;
    send_fd(chan.as_fd(), listener.as_fd())?;
    drop(listener);
    let mut s = std::os::unix::net::UnixStream::from(chan);
    let mut got = [0u8; 2];
    s.read_exact(&mut got)
        .map_err(|e| format!("guard: the supervisor did not take the listener: {e}"))?;
    if got != READY {
        return Err("guard: the supervisor did not take the listener".into());
    }
    Ok(())
}

fn send_fd(chan: BorrowedFd<'_>, fd: BorrowedFd<'_>) -> Result<(), String> {
    use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
    let fds = [fd];
    let mut space = [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
    let mut cmsg = SendAncillaryBuffer::new(&mut space);
    if !cmsg.push(SendAncillaryMessage::ScmRights(&fds)) {
        return Err("guard: ancillary buffer".into());
    }
    sendmsg(
        chan,
        &[std::io::IoSlice::new(HELLO)],
        &mut cmsg,
        SendFlags::empty(),
    )
    .map_err(|e| format!("guard: hand over the listener: {e}"))?;
    Ok(())
}

// Supervisor.

/// The supervisor: take the listener stage 2 sends (EOF: stage 2 failed before, and reports why itself).
pub(super) fn receive_listener(chan: BorrowedFd<'_>) -> Result<OwnedFd, String> {
    use rustix::net::{RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, recvmsg};
    let mut space = [std::mem::MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
    let mut cmsg = RecvAncillaryBuffer::new(&mut space);
    let mut data = [0u8; 8];
    let got = loop {
        match recvmsg(
            chan,
            &mut [std::io::IoSliceMut::new(&mut data)],
            &mut cmsg,
            RecvFlags::CMSG_CLOEXEC,
        ) {
            Ok(r) => break r,
            Err(rustix::io::Errno::INTR) => continue,
            Err(e) => return Err(format!("guard: {e}")),
        }
    };
    let mut fd = None;
    for m in cmsg.drain() {
        if let RecvAncillaryMessage::ScmRights(fds) = m {
            for f in fds {
                fd.get_or_insert(f);
            }
        }
    }
    match fd {
        Some(f) if data.get(..got.bytes) == Some(HELLO) => Ok(f),
        _ => Err("guard: stage 2 did not hand over a listener".into()),
    }
}

/// The supervisor: tell stage 2 the listener is served.
pub(super) fn ready(chan: BorrowedFd<'_>) -> Result<(), String> {
    rustix::io::write(chan, READY).map_err(|e| format!("guard: {e}"))?;
    Ok(())
}

/// The supervisor: answer the sandbox's calls until the process ends (a thread of its own).
pub(super) fn serve(listener: OwnedFd, policy: Policy) {
    let listener = Arc::new(listener);
    let policy = Arc::new(policy);
    let busy = Arc::new(AtomicUsize::new(0));
    loop {
        let n = match sn::receive(listener.as_fd()) {
            Ok(n) => n,
            // The caller went away between the filter and the receive.
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => continue,
            Err(e) => {
                eprintln!("{} error: guard: {e}", super::NOTE_PREFIX);
                return;
            }
        };
        if n.nr == libc::SYS_connect {
            if busy.fetch_add(1, Ordering::SeqCst) >= MAX_CONNECTS {
                busy.fetch_sub(1, Ordering::SeqCst);
                let _ = sn::respond(listener.as_fd(), n.id, Reply::Error(libc::EAGAIN));
                continue;
            }
            let (l, p, b) = (listener.clone(), policy.clone(), busy.clone());
            let spawned = std::thread::Builder::new()
                .name("guard-connect".into())
                .spawn(move || {
                    let r = sockets::on_connect(l.as_fd(), &p, &n);
                    let _ = sn::respond(l.as_fd(), n.id, r);
                    b.fetch_sub(1, Ordering::SeqCst);
                });
            if spawned.is_err() {
                busy.fetch_sub(1, Ordering::SeqCst);
                let _ = sn::respond(listener.as_fd(), n.id, Reply::Error(libc::EAGAIN));
            }
            continue;
        }
        let r = match n.nr {
            libc::SYS_listen => sockets::on_listen(listener.as_fd(), &n),
            libc::SYS_setpriority
            | libc::SYS_ioprio_set
            | libc::SYS_sched_setaffinity
            | libc::SYS_sched_setscheduler
            | libc::SYS_sched_setparam
            | libc::SYS_sched_setattr => signals::decide_priority(listener.as_fd(), &policy, &n),
            _ => signals::decide_signal(listener.as_fd(), &policy, &n),
        };
        let _ = sn::respond(listener.as_fd(), n.id, r);
    }
}

/// The calling process, read while its call waits.
struct Caller {
    tgid: i32,
    pgrp: i32,
    /// Pins the caller's process.
    pidfd: OwnedFd,
}

fn caller(l: BorrowedFd<'_>, n: &Notification) -> Option<Caller> {
    let status = std::fs::read_to_string(format!("/proc/{}/status", n.pid)).ok()?;
    let tgid: i32 = status
        .lines()
        .find_map(|l| l.strip_prefix("Tgid:"))?
        .trim()
        .parse()
        .ok()?;
    let pgrp = read_stat(n.pid)?.pgrp;
    let pidfd = pidfd_open(Pid::from_raw(tgid)?, PidfdFlags::empty()).ok()?;
    // Still waiting: what was read, and the pidfd, are the caller's (its PID cannot have been reused).
    sn::id_valid(l, n.id).then_some(Caller { tgid, pgrp, pidfd })
}

fn errno(e: rustix::io::Errno) -> Reply {
    Reply::Error(e.raw_os_error())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Set in the process [`the_probe_holds_in_a_non_dumpable_process_under_load`] starts.
    const STRESS: &str = "ANTENNA_GUARD_PROBE_STRESS";

    /// The probe runs in `antennad`, which is not dumpable (SPEC §13), so its child is not dumpable either until its
    /// `exec` is complete, and a spawn returns before that. Run 400 probes in parallel, under load, in such a process
    /// (a process of its own: this test binary must stay dumpable for the other tests); where one probe passes, every
    /// one must.
    #[test]
    fn the_probe_holds_in_a_non_dumpable_process_under_load() {
        if let Err(e) = available() {
            println!("SKIP: the guard cannot run on this system: {e}");
            return;
        }
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "sandbox::guard::tests::probes_in_parallel_in_this_process",
                "--ignored",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(STRESS, "1")
            .output()
            .unwrap();
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        println!("{text}");
        assert!(
            out.status.success() && text.contains("1 passed"),
            "the probe failed in a non-dumpable process: {text}"
        );
    }

    #[test]
    #[ignore = "started by the_probe_holds_in_a_non_dumpable_process_under_load in a process of its own"]
    fn probes_in_parallel_in_this_process() {
        if std::env::var_os(STRESS).is_none() {
            return;
        }
        rustix::process::set_dumpable_behavior(rustix::process::DumpableBehavior::NotDumpable)
            .unwrap();
        // Load, as under parallel live tests: busy threads on every CPU, so that a child is often preempted between
        // the spawn's return and the end of its `exec`.
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
        let busy: Vec<_> = (0..cpus * 2)
            .map(|_| {
                let stop = stop.clone();
                std::thread::spawn(move || {
                    while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                        std::hint::spin_loop();
                    }
                })
            })
            .collect();
        let threads: Vec<_> = (0..16)
            .map(|_| {
                std::thread::spawn(|| {
                    (0..25)
                        .filter_map(|_| available().err())
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        let failed: Vec<String> = threads
            .into_iter()
            .flat_map(|t| t.join().unwrap())
            .collect();
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        for b in busy {
            b.join().unwrap();
        }
        println!(
            "PROBES: {} of 400 failed{}",
            failed.len(),
            failed
                .first()
                .map(|e| format!(", the first: {e}"))
                .unwrap_or_default()
        );
        assert!(failed.is_empty());
    }
}
