// SPDX-License-Identifier: AGPL-3.0-only
//! The guard's decisions on signals (D-71 as amended 2026-12-07): only the caller itself, or a process of the sandbox
//! pinned by a pidfd.

use std::os::fd::{AsFd, BorrowedFd, OwnedFd};

use antenna_sys::seccomp_notify::{self as sn, Notification, Reply};
use rustix::process::{Pid, PidfdFlags, PidfdGetfdFlags, pidfd_getfd, pidfd_open};

use super::{Policy, caller, errno};
use crate::sandbox::linux::{read_stat, tree};

pub(super) fn decide_signal(l: BorrowedFd<'_>, p: &Policy, n: &Notification) -> Reply {
    let a = |i: usize| n.args[i] as i32;
    let Some(c) = caller(l, n) else {
        return Reply::Error(libc::ESRCH);
    };
    match n.nr {
        libc::SYS_kill => match a(0) {
            -1 => Reply::Error(libc::EPERM),
            0 => signal_group(p, c.pgrp, a(1)),
            g if g < 0 => signal_group(p, g.checked_neg().unwrap_or(0), a(1)),
            pid if pid == c.tgid => Reply::Continue,
            pid => signal_one(p, pid, a(1)),
        },
        libc::SYS_tgkill => match (a(0), a(1)) {
            (tgid, tid) if tgid <= 0 || tid <= 0 => Reply::Error(libc::EINVAL),
            (tgid, _) if tgid == c.tgid => Reply::Continue,
            // To a thread of another process of the sandbox: the process gets it (any of its threads may take it).
            (tgid, _) => signal_one(p, tgid, a(2)),
        },
        libc::SYS_rt_sigqueueinfo | libc::SYS_rt_tgsigqueueinfo if a(0) == c.tgid => {
            Reply::Continue
        }
        libc::SYS_rt_sigqueueinfo | libc::SYS_rt_tgsigqueueinfo => Reply::Error(libc::EPERM),
        libc::SYS_pidfd_send_signal => {
            if n.args[3] != 0 {
                return Reply::Error(libc::EINVAL);
            }
            if n.args[2] != 0 {
                // A caller-made `siginfo` is not passed on.
                return Reply::Error(libc::EPERM);
            }
            let copy = match pidfd_getfd(&c.pidfd, a(0), PidfdGetfdFlags::empty()) {
                Ok(f) => f,
                Err(e) => return errno(e),
            };
            let Some(target) = pidfd_target(copy.as_fd()) else {
                // Not a pidfd (a `/proc/<pid>` directory, say): refused.
                return Reply::Error(libc::EPERM);
            };
            if target <= 0 {
                return Reply::Error(libc::ESRCH);
            }
            if !inside(p.supervisor, target) {
                return Reply::Error(libc::EPERM);
            }
            // The copy pins the process; alive after the check means the check read this process.
            if sn::pidfd_send_signal(copy.as_fd(), 0).is_err() {
                return Reply::Error(libc::ESRCH);
            }
            send(copy.as_fd(), a(1))
        }
        _ => Reply::Error(libc::ENOSYS),
    }
}

/// `setpriority`, `ioprio_set` and `sched_set*` aimed at another thread or process (the filter passes the caller's own
/// calls): allowed for a thread of the caller or a process of the sandbox, never for a process group or every process
/// of a user (`PRIO_PGRP`, `PRIO_USER`, `IOPRIO_WHO_PGRP`, `IOPRIO_WHO_USER` reach the daemon too). The call then runs
/// as it is ("continue"): a thread of the target that exits in that instant, and whose ID another process of the user
/// takes, could get the priority instead; priority and CPUs, never a signal or a connection.
pub(super) fn decide_priority(l: BorrowedFd<'_>, p: &Policy, n: &Notification) -> Reply {
    let a = |i: usize| n.args[i] as i32;
    let target = match n.nr {
        // PRIO_PROCESS = 0, IOPRIO_WHO_PROCESS = 1.
        libc::SYS_setpriority if a(0) == 0 => a(1),
        libc::SYS_ioprio_set if a(0) == 1 => a(1),
        libc::SYS_setpriority | libc::SYS_ioprio_set => return Reply::Error(libc::EPERM),
        _ => a(0),
    };
    if target == 0 {
        return Reply::Continue;
    }
    if target < 0 {
        return Reply::Error(libc::ESRCH);
    }
    let Some(c) = caller(l, n) else {
        return Reply::Error(libc::ESRCH);
    };
    let Some(tgid) = std::fs::read_to_string(format!("/proc/{target}/status"))
        .ok()
        .and_then(|s| {
            s.lines()
                .find_map(|l| l.strip_prefix("Tgid:"))?
                .trim()
                .parse::<i32>()
                .ok()
        })
    else {
        return Reply::Error(libc::ESRCH);
    };
    if tgid == c.tgid || inside(p.supervisor, tgid) {
        Reply::Continue
    } else {
        Reply::Error(libc::EPERM)
    }
}

fn send(pidfd: BorrowedFd<'_>, sig: i32) -> Reply {
    match sn::pidfd_send_signal(pidfd, sig) {
        Ok(()) => Reply::Value(0),
        Err(e) => Reply::Error(e.raw_os_error().unwrap_or(libc::EPERM)),
    }
}

/// The process a pidfd refers to (`Pid:` in its fdinfo; `None` for any other descriptor).
fn pidfd_target(fd: BorrowedFd<'_>) -> Option<i32> {
    use std::os::fd::AsRawFd;
    let info = std::fs::read_to_string(format!("/proc/self/fdinfo/{}", fd.as_raw_fd())).ok()?;
    info.lines()
        .find_map(|l| l.strip_prefix("Pid:"))?
        .trim()
        .parse()
        .ok()
}

/// Whether `pid` is a strict descendant of the supervisor. A parent always started before its child: a PID on the way
/// up that started later was reused, and the answer is "no".
pub(super) fn inside(supervisor: i32, pid: i32) -> bool {
    let Some(mut cur) = read_stat(pid) else {
        return false;
    };
    for _ in 0..4096 {
        if cur.ppid == supervisor {
            return true;
        }
        if cur.ppid <= 1 {
            return false;
        }
        let Some(parent) = read_stat(cur.ppid) else {
            return false;
        };
        if parent.start > cur.start {
            return false;
        }
        cur = parent;
    }
    false
}

/// A pidfd for `pid` if it is a process of this sandbox: the pidfd pins the process before the check, and the process
/// is still alive after it, so the check read this process and not one that took its PID. `Err` is the errno.
fn pin_inside(p: &Policy, pid: i32) -> Result<OwnedFd, i32> {
    let id = Pid::from_raw(pid).ok_or(libc::ESRCH)?;
    let fd = pidfd_open(id, PidfdFlags::empty()).map_err(|e| match e {
        // A thread ID that is not a process.
        rustix::io::Errno::INVAL => libc::EPERM,
        e => e.raw_os_error(),
    })?;
    if !inside(p.supervisor, pid) {
        return Err(libc::EPERM);
    }
    sn::pidfd_send_signal(fd.as_fd(), 0).map_err(|_| libc::ESRCH)?;
    Ok(fd)
}

fn signal_one(p: &Policy, pid: i32, sig: i32) -> Reply {
    match pin_inside(p, pid) {
        Ok(fd) => send(fd.as_fd(), sig),
        Err(e) => Reply::Error(e),
    }
}

/// A signal to process group `g`: to each of its members in the sandbox, through its pidfd; a member outside the
/// sandbox (a sandbox process may join a group of the daemon's session) is never reached. Only the sandbox's own
/// tree is listed (the kernel's `children` lists), never every process of the host, so a loop of group signals costs
/// the supervisor about what it costs the caller. Members forked while it is sent are looked for twice more.
fn signal_group(p: &Policy, g: i32, sig: i32) -> Reply {
    if g <= 0 {
        return Reply::Error(libc::ESRCH);
    }
    let mut sent: Vec<(i32, u64)> = Vec::new();
    for _ in 0..3 {
        let members: Vec<_> = tree(p.supervisor)
            .into_iter()
            .filter(|s| s.pgrp == g && !sent.contains(&(s.pid, s.start)))
            .collect();
        if members.is_empty() {
            break;
        }
        let mut pinned = Vec::new();
        for m in members {
            match pin_inside(p, m.pid) {
                Ok(fd) => pinned.push((m, fd)),
                // Gone since the listing.
                Err(libc::ESRCH) => {}
                Err(e) => {
                    return if sent.is_empty() {
                        Reply::Error(e)
                    } else {
                        Reply::Value(0)
                    };
                }
            }
        }
        for (m, fd) in pinned {
            if sn::pidfd_send_signal(fd.as_fd(), sig).is_ok() {
                sent.push((m.pid, m.start));
            }
        }
    }
    if sent.is_empty() {
        Reply::Error(libc::ESRCH)
    } else {
        Reply::Value(0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inside_means_a_descendant_of_the_supervisor() {
        let me = std::process::id() as i32;
        let mut c = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let child = c.id() as i32;
        let parent = rustix::process::getppid().unwrap().as_raw_nonzero().get();
        let r = (
            inside(me, child),
            inside(me, me),
            inside(me, parent),
            inside(child, me),
        );
        c.kill().unwrap();
        c.wait().unwrap();
        assert_eq!(r, (true, false, false, false));
        assert!(
            super::super::available().is_ok(),
            "{:?}",
            super::super::available()
        );
    }
}
