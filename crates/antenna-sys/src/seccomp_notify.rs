// SPDX-License-Identifier: AGPL-3.0-only
//! Seccomp user notification (`SECCOMP_RET_USER_NOTIF`, Linux ≥ 5.0) and the calls a supervisor needs to answer one
//! (DECISIONS D-71 as amended 2026-12-07).
//!
//! A filtered process that makes a notifying system call stops until the supervisor, which holds the listener
//! descriptor, answers: a value, an error, or "continue" (the kernel then runs the call as it is). "Continue" is safe
//! only when nothing the decision read can change before the kernel runs the call (the call's own registers, the
//! caller itself); anything read from the caller's memory or descriptor table can, so the supervisor makes such calls
//! itself and answers with their result. The kernel's documentation states the same rule (`seccomp_filter.rst`,
//! "userspace notification").
//!
//! The wrappers here are thin and safe: the filter program is plain data, every pointer the kernel gets lives until the
//! end of the call.

use std::{
    io,
    os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd},
};

pub use libc::sock_filter;

/// `SECCOMP_RET_USER_NOTIF`: the filter's return value that hands the call to the listener.
pub const RET_USER_NOTIF: u32 = libc::SECCOMP_RET_USER_NOTIF;

/// One stopped system call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Notification {
    /// The cookie for [`respond`] and [`id_valid`].
    pub id: u64,
    /// The calling thread (its TID in the listener's PID namespace).
    pub pid: i32,
    /// The system call number.
    pub nr: i64,
    /// The calling architecture (`AUDIT_ARCH_*`).
    pub arch: u32,
    /// The system call's arguments as the caller passed them.
    pub args: [u64; 6],
}

/// The answer to a [`Notification`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reply {
    /// Let the kernel run the call as it is.
    Continue,
    /// The call returns this value without running.
    Value(i64),
    /// The call fails with this errno without running.
    Error(i32),
}

fn result(r: libc::c_long) -> io::Result<libc::c_long> {
    if r < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(r)
    }
}

/// Whether the kernel offers user notification (`SECCOMP_GET_ACTION_AVAIL`).
#[allow(unsafe_code, reason = "FFI: the seccomp syscall")]
pub fn supported() -> io::Result<()> {
    let action: u32 = RET_USER_NOTIF;
    // SAFETY: `SECCOMP_GET_ACTION_AVAIL` only reads the `u32` behind the pointer, which lives until the end of the call;
    // it changes nothing in the process.
    let r = unsafe {
        libc::syscall(
            libc::SYS_seccomp,
            libc::SECCOMP_GET_ACTION_AVAIL,
            0 as libc::c_uint,
            &action as *const u32,
        )
    };
    result(r).map(|_| ())
}

/// Installs `filter` on the calling thread (and everything it starts afterwards) and returns the listener. The thread
/// must have `no_new_privs` set (Landlock and the other seccomp layer set it before). The listener is CLOEXEC.
#[allow(unsafe_code, reason = "FFI: the seccomp syscall with a new listener")]
pub fn install(filter: &[sock_filter]) -> io::Result<OwnedFd> {
    let len = u16::try_from(filter.len())
        .ok()
        .filter(|l| *l > 0)
        .ok_or_else(|| io::Error::from_raw_os_error(libc::EINVAL))?;
    let prog = libc::sock_fprog {
        len,
        filter: filter.as_ptr().cast_mut(),
    };
    // SAFETY: the kernel copies the program (`len` instructions behind `filter`, borrowed for the whole call) and does
    // not keep the pointer; it never writes through it.
    let r = unsafe {
        libc::syscall(
            libc::SYS_seccomp,
            libc::SECCOMP_SET_MODE_FILTER,
            libc::SECCOMP_FILTER_FLAG_NEW_LISTENER,
            &prog as *const libc::sock_fprog,
        )
    };
    let fd = result(r)?;
    let fd = i32::try_from(fd).map_err(|_| io::Error::from_raw_os_error(libc::EBADF))?;
    // SAFETY: with `SECCOMP_FILTER_FLAG_NEW_LISTENER` the return value is a new descriptor that nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Waits for the next notification on `listener`.
#[allow(unsafe_code, reason = "FFI: the SECCOMP_IOCTL_NOTIF_RECV ioctl")]
pub fn receive(listener: BorrowedFd<'_>) -> io::Result<Notification> {
    loop {
        // SAFETY: the kernel requires a zeroed buffer; an all-zero `seccomp_notif` is a valid value of plain integers.
        let mut n: libc::seccomp_notif = unsafe { std::mem::zeroed() };
        // SAFETY: the ioctl writes one `seccomp_notif` into `n`, which lives until the end of the call.
        let r = unsafe {
            libc::ioctl(
                listener.as_raw_fd(),
                libc::SECCOMP_IOCTL_NOTIF_RECV,
                &mut n as *mut libc::seccomp_notif,
            )
        };
        if r < 0 {
            let e = io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(e);
        }
        return Ok(Notification {
            id: n.id,
            pid: n.pid as i32,
            nr: i64::from(n.data.nr),
            arch: n.data.arch,
            args: n.data.args,
        });
    }
}

/// Answers the notification `id`. `ENOENT`: the caller is gone (killed, or its call was interrupted by a signal).
#[allow(unsafe_code, reason = "FFI: the SECCOMP_IOCTL_NOTIF_SEND ioctl")]
pub fn respond(listener: BorrowedFd<'_>, id: u64, reply: Reply) -> io::Result<()> {
    let mut r = libc::seccomp_notif_resp {
        id,
        val: 0,
        error: 0,
        flags: 0,
    };
    match reply {
        Reply::Continue => r.flags = libc::SECCOMP_USER_NOTIF_FLAG_CONTINUE as u32,
        Reply::Value(v) => r.val = v,
        Reply::Error(e) => r.error = -e.abs(),
    }
    loop {
        // SAFETY: the ioctl reads one `seccomp_notif_resp` from `r`, which lives until the end of the call.
        let res = unsafe {
            libc::ioctl(
                listener.as_raw_fd(),
                libc::SECCOMP_IOCTL_NOTIF_SEND,
                &mut r as *mut libc::seccomp_notif_resp,
            )
        };
        if res < 0 {
            let e = io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(e);
        }
        return Ok(());
    }
}

/// Whether the notification `id` is still pending: its caller still waits, so a PID read from it still names that
/// caller.
#[allow(unsafe_code, reason = "FFI: the SECCOMP_IOCTL_NOTIF_ID_VALID ioctl")]
pub fn id_valid(listener: BorrowedFd<'_>, id: u64) -> bool {
    let mut v = id;
    // SAFETY: the ioctl reads the `u64` behind the pointer, which lives until the end of the call.
    let r = unsafe {
        libc::ioctl(
            listener.as_raw_fd(),
            libc::SECCOMP_IOCTL_NOTIF_ID_VALID,
            &mut v as *mut u64,
        )
    };
    r == 0
}

/// Reads up to `len` bytes at `addr` in process `pid` (`process_vm_readv`; the same ptrace access check as attaching a
/// debugger). Returns what could be read.
#[allow(unsafe_code, reason = "FFI: process_vm_readv")]
pub fn read_memory(pid: i32, addr: u64, len: usize) -> io::Result<Vec<u8>> {
    let mut buf = vec![0u8; len];
    if len == 0 {
        return Ok(buf);
    }
    let local = libc::iovec {
        iov_base: buf.as_mut_ptr().cast(),
        iov_len: len,
    };
    let remote = libc::iovec {
        iov_base: addr as usize as *mut libc::c_void,
        iov_len: len,
    };
    // SAFETY: the kernel writes at most `len` bytes into `buf` (the local iovec), which lives until the end of the
    // call; the remote address is only read in the other process, through the kernel, never dereferenced here.
    let n = unsafe { libc::process_vm_readv(pid, &local, 1, &remote, 1, 0) };
    if n < 0 {
        return Err(io::Error::last_os_error());
    }
    buf.truncate(n as usize);
    Ok(buf)
}

/// `pidfd_send_signal(pidfd, sig, NULL, 0)` with any signal number (real-time ones included), which rustix's `Signal`
/// does not take without `unsafe`.
#[allow(unsafe_code, reason = "FFI: the pidfd_send_signal syscall")]
pub fn pidfd_send_signal(pidfd: BorrowedFd<'_>, sig: i32) -> io::Result<()> {
    // SAFETY: integers and a null `siginfo`; the kernel touches no memory of this process.
    let r = unsafe {
        libc::syscall(
            libc::SYS_pidfd_send_signal,
            pidfd.as_raw_fd(),
            sig,
            std::ptr::null::<libc::siginfo_t>(),
            0 as libc::c_uint,
        )
    };
    result(r).map(|_| ())
}

#[cfg(test)]
mod tests {
    use std::os::fd::AsFd;

    use super::*;

    const BPF_LD_W_ABS: u16 = 0x20;
    const BPF_JEQ_K: u16 = 0x15;
    const BPF_RET_K: u16 = 0x06;

    fn insn(code: u16, jt: u8, jf: u8, k: u32) -> sock_filter {
        sock_filter { code, jt, jf, k }
    }

    #[allow(unsafe_code, reason = "test: getppid through libc")]
    fn getppid() -> i32 {
        // SAFETY: no arguments, no memory.
        unsafe { libc::getppid() }
    }

    #[allow(unsafe_code, reason = "test: pidfd_open of the test process")]
    fn pidfd_of_self() -> OwnedFd {
        // SAFETY: integer arguments; the result is a new descriptor nothing else owns.
        let r = unsafe { libc::syscall(libc::SYS_pidfd_open, std::process::id() as i32, 0) };
        assert!(r >= 0, "{}", io::Error::last_os_error());
        // SAFETY: as above.
        unsafe { OwnedFd::from_raw_fd(r as i32) }
    }

    #[allow(
        unsafe_code,
        reason = "test: prctl(PR_SET_NO_NEW_PRIVS) on the test thread"
    )]
    fn no_new_privs() {
        // SAFETY: integer arguments; sets a flag on the calling thread only.
        let r = unsafe { libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) };
        assert_eq!(r, 0);
    }

    /// A thread with a filter that notifies on `getppid`: the call waits for the listener, which answers with a value
    /// of its own; "continue" runs the real call; the ID is valid only while the caller waits. The filter dies with the
    /// thread, the test process is untouched.
    #[test]
    fn a_notified_call_gets_the_supervisors_answer() {
        supported().expect("user notification");
        let (tx, rx) = std::sync::mpsc::channel();
        let t = std::thread::spawn(move || {
            no_new_privs();
            let filter = [
                insn(BPF_LD_W_ABS, 0, 0, 0),
                insn(BPF_JEQ_K, 0, 1, libc::SYS_getppid as u32),
                insn(BPF_RET_K, 0, 0, RET_USER_NOTIF),
                insn(BPF_RET_K, 0, 0, libc::SECCOMP_RET_ALLOW),
            ];
            tx.send(install(&filter).unwrap()).unwrap();
            // Answered by the listener: first with its own value, then by the kernel.
            let first = getppid();
            let second = getppid();
            (first, second)
        });
        let listener = rx.recv().unwrap();
        let n = receive(listener.as_fd()).unwrap();
        assert_eq!(n.nr, libc::SYS_getppid);
        assert!(id_valid(listener.as_fd(), n.id));
        respond(listener.as_fd(), n.id, Reply::Value(4242)).unwrap();
        assert!(!id_valid(listener.as_fd(), n.id));
        let n = receive(listener.as_fd()).unwrap();
        respond(listener.as_fd(), n.id, Reply::Continue).unwrap();
        let (first, second) = t.join().unwrap();
        assert_eq!(first, 4242);
        assert_eq!(second, getppid());
    }

    #[test]
    fn memory_and_signals_of_own_process() {
        let me = std::process::id() as i32;
        let data = *b"antenna-guard";
        let got = read_memory(me, data.as_ptr() as u64, data.len()).unwrap();
        assert_eq!(got, data);
        let pidfd = pidfd_of_self();
        pidfd_send_signal(pidfd.as_fd(), 0).unwrap();
    }
}
