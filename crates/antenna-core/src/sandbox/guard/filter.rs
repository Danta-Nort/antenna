// SPDX-License-Identifier: AGPL-3.0-only
//! The guard's notifying seccomp filter (D-71 as amended 2026-12-07).

use antenna_sys::seccomp_notify::{self as sn, sock_filter};

const BPF_LD_W_ABS: u16 = 0x20;
const BPF_JEQ_K: u16 = 0x15;
const BPF_RET_K: u16 = 0x06;
const RET_ALLOW: u32 = 0x7fff_0000;
const RET_KILL_PROCESS: u32 = 0x8000_0000;
/// `seccomp_data`: `nr` at 0, `arch` at 4, the low half of argument `i` at `16 + 8 i` (little-endian targets).
const OFF_NR: u32 = 0;
const OFF_ARCH: u32 = 4;
const fn off_arg(i: u32) -> u32 {
    16 + 8 * i
}

fn audit_arch() -> Result<u32, String> {
    if cfg!(target_arch = "x86_64") {
        Ok(0xC000_003E)
    } else if cfg!(target_arch = "aarch64") {
        Ok(0xC000_00B7)
    } else {
        Err("guard: unsupported architecture".into())
    }
}

/// When a call goes to the supervisor.
#[derive(Debug, Clone, Copy)]
enum When {
    /// Every call.
    Always,
    /// Unless argument `i` is 0: signal 0 delivers nothing; a target of 0 is the caller itself.
    Unless0(u32),
    /// Unless argument 0 is the given "which" and argument 1 is 0: `setpriority(PRIO_PROCESS, 0, …)`,
    /// `ioprio_set(IOPRIO_WHO_PROCESS, 0, …)`, the caller itself.
    UnlessSelf(u32),
}

/// The calls the guard decides (D-71 as amended 2026-12-07).
const CALLS: &[(i64, When)] = &[
    (libc::SYS_kill, When::Unless0(1)),
    (libc::SYS_pidfd_send_signal, When::Unless0(1)),
    (libc::SYS_tgkill, When::Unless0(2)),
    (libc::SYS_rt_sigqueueinfo, When::Always),
    (libc::SYS_rt_tgsigqueueinfo, When::Always),
    (libc::SYS_connect, When::Always),
    (libc::SYS_listen, When::Always),
    // PRIO_PROCESS = 0, IOPRIO_WHO_PROCESS = 1.
    (libc::SYS_setpriority, When::UnlessSelf(0)),
    (libc::SYS_ioprio_set, When::UnlessSelf(1)),
    (libc::SYS_sched_setaffinity, When::Unless0(0)),
    (libc::SYS_sched_setscheduler, When::Unless0(0)),
    (libc::SYS_sched_setparam, When::Unless0(0)),
    (libc::SYS_sched_setattr, When::Unless0(0)),
];

/// A jump target before it is resolved to an offset.
#[derive(Debug, Clone, Copy)]
enum To {
    Next,
    Block(usize),
    Allow,
    Notify,
    Kill,
}

/// The notifying filter: the [`CALLS`] go to the supervisor unless their arguments name nothing but the caller (or
/// signal 0); another architecture's call kills the process (the static filter's x32 guard covers x32 numbers).
pub(super) fn filter() -> Result<Vec<sock_filter>, String> {
    let arch = audit_arch()?;
    // (code, k, jt, jf)
    let mut prog: Vec<(u16, u32, To, To)> = vec![
        (BPF_LD_W_ABS, OFF_ARCH, To::Next, To::Next),
        (BPF_JEQ_K, arch, To::Next, To::Kill),
        (BPF_LD_W_ABS, OFF_NR, To::Next, To::Next),
    ];
    for (i, (nr, when)) in CALLS.iter().enumerate() {
        let to = match when {
            When::Always => To::Notify,
            _ => To::Block(i),
        };
        prog.push((BPF_JEQ_K, *nr as u32, to, To::Next));
    }
    prog.push((BPF_RET_K, RET_ALLOW, To::Next, To::Next));
    let mut blocks = vec![None; CALLS.len()];
    for (i, (_, when)) in CALLS.iter().enumerate() {
        match when {
            When::Always => {}
            When::Unless0(a) => {
                blocks[i] = Some(prog.len());
                prog.push((BPF_LD_W_ABS, off_arg(*a), To::Next, To::Next));
                prog.push((BPF_JEQ_K, 0, To::Allow, To::Notify));
            }
            When::UnlessSelf(which) => {
                blocks[i] = Some(prog.len());
                prog.push((BPF_LD_W_ABS, off_arg(0), To::Next, To::Next));
                prog.push((BPF_JEQ_K, *which, To::Next, To::Notify));
                prog.push((BPF_LD_W_ABS, off_arg(1), To::Next, To::Next));
                prog.push((BPF_JEQ_K, 0, To::Allow, To::Notify));
            }
        }
    }
    let allow = prog.len();
    let (notify, kill) = (allow + 1, allow + 2);
    prog.push((BPF_RET_K, RET_ALLOW, To::Next, To::Next));
    prog.push((BPF_RET_K, sn::RET_USER_NOTIF, To::Next, To::Next));
    prog.push((BPF_RET_K, RET_KILL_PROCESS, To::Next, To::Next));
    let resolve = |pc: usize, to: To| -> Result<u8, String> {
        let target = match to {
            To::Next => pc + 1,
            To::Block(i) => blocks[i].ok_or("guard: filter: no block")?,
            To::Allow => allow,
            To::Notify => notify,
            To::Kill => kill,
        };
        target
            .checked_sub(pc + 1)
            .and_then(|o| u8::try_from(o).ok())
            .ok_or_else(|| "guard: filter: jump out of range".to_string())
    };
    prog.iter()
        .enumerate()
        .map(|(pc, (code, k, jt, jf))| {
            let (jt, jf) = if *code == BPF_JEQ_K {
                (resolve(pc, *jt)?, resolve(pc, *jf)?)
            } else {
                (0, 0)
            };
            Ok(sock_filter {
                code: *code,
                jt,
                jf,
                k: *k,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A classic-BPF interpreter for the three instructions the filter uses.
    fn run(prog: &[sock_filter], data: &[u8]) -> u32 {
        let mut acc = 0u32;
        let mut pc = 0usize;
        loop {
            let i = prog[pc];
            match i.code {
                BPF_LD_W_ABS => {
                    let k = i.k as usize;
                    acc = u32::from_ne_bytes(data[k..k + 4].try_into().unwrap());
                    pc += 1;
                }
                BPF_JEQ_K => {
                    pc += 1 + usize::from(if acc == i.k { i.jt } else { i.jf });
                }
                BPF_RET_K => return i.k,
                c => panic!("unexpected opcode {c:#x}"),
            }
        }
    }

    fn data(arch: u32, nr: i64, args: [u64; 6]) -> Vec<u8> {
        let mut d = Vec::new();
        d.extend_from_slice(&(nr as i32).to_ne_bytes());
        d.extend_from_slice(&arch.to_ne_bytes());
        d.extend_from_slice(&0u64.to_ne_bytes());
        for a in args {
            d.extend_from_slice(&a.to_ne_bytes());
        }
        d
    }

    #[test]
    fn the_filter_notifies_only_the_calls_the_guard_decides() {
        let f = filter().unwrap();
        let arch = audit_arch().unwrap();
        let notif = sn::RET_USER_NOTIF;
        let cases: &[(i64, [u64; 6], u32)] = &[
            (libc::SYS_kill, [1234, 9, 0, 0, 0, 0], notif),
            (libc::SYS_kill, [1234, 0, 0, 0, 0, 0], RET_ALLOW),
            (libc::SYS_pidfd_send_signal, [5, 15, 0, 0, 0, 0], notif),
            (libc::SYS_pidfd_send_signal, [5, 0, 0, 0, 0, 0], RET_ALLOW),
            (libc::SYS_tgkill, [1234, 1235, 23, 0, 0, 0], notif),
            (libc::SYS_tgkill, [1234, 1235, 0, 0, 0, 0], RET_ALLOW),
            (libc::SYS_rt_sigqueueinfo, [1234, 0, 0, 0, 0, 0], notif),
            (libc::SYS_rt_tgsigqueueinfo, [1234, 1, 0, 0, 0, 0], notif),
            (libc::SYS_connect, [3, 0, 16, 0, 0, 0], notif),
            (libc::SYS_listen, [3, 4, 0, 0, 0, 0], notif),
            // setpriority(PRIO_PROCESS, 0) is the caller; another process, a group or the user are decided.
            (libc::SYS_setpriority, [0, 0, 19, 0, 0, 0], RET_ALLOW),
            (libc::SYS_setpriority, [0, 4321, 19, 0, 0, 0], notif),
            (libc::SYS_setpriority, [2, 0, 19, 0, 0, 0], notif),
            (libc::SYS_ioprio_set, [1, 0, 3 << 13, 0, 0, 0], RET_ALLOW),
            (libc::SYS_ioprio_set, [1, 4321, 3 << 13, 0, 0, 0], notif),
            (libc::SYS_ioprio_set, [3, 1000, 3 << 13, 0, 0, 0], notif),
            (libc::SYS_sched_setaffinity, [0, 8, 0, 0, 0, 0], RET_ALLOW),
            (libc::SYS_sched_setaffinity, [4321, 8, 0, 0, 0, 0], notif),
            (libc::SYS_sched_setattr, [4321, 0, 0, 0, 0, 0], notif),
            (libc::SYS_read, [0, 0, 0, 0, 0, 0], RET_ALLOW),
            (libc::SYS_socket, [1, 1, 0, 0, 0, 0], RET_ALLOW),
        ];
        for (nr, args, want) in cases {
            assert_eq!(run(&f, &data(arch, *nr, *args)), *want, "nr {nr} {args:?}");
        }
        assert_eq!(
            run(&f, &data(0x4000_0003, libc::SYS_kill, [1, 9, 0, 0, 0, 0])),
            RET_KILL_PROCESS
        );
    }
}
