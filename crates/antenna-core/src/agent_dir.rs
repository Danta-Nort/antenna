// SPDX-License-Identifier: AGPL-3.0-only
//! Folders an agent can write (its HOME, working folder and TMPDIR, a resident session's parked files), changed by
//! the daemon without following any link the agent may have put there (D-71 as amended 2026-12-07).
//!
//! The daemon runs outside every sandbox, with all of the user's rights. A folder the agent can write is the agent's:
//! between two starts of a resident agent or a team worker (and through parking, which keeps links as links) it may
//! hold a symbolic link where the daemon expects its own file or folder, pointing at any file of the user. A call by
//! path (`std::fs::write`, `create_dir_all`, `remove_file` under a linked folder) follows it and changes that file.
//!
//! So the daemon opens the folder once (`O_DIRECTORY | O_NOFOLLOW`) and does everything else relative to that
//! descriptor, one name at a time:
//! - every folder on the way is opened with `O_DIRECTORY | O_NOFOLLOW`; a link, file or anything else that stands
//!   where a folder belongs is removed with `unlinkat` (the link itself, never what it points to) and a real folder
//!   (`0700`) is made in its place;
//! - a file is created with `O_CREAT | O_EXCL | O_NOFOLLOW` after whatever stood at its name was removed the same way,
//!   so an existing name, a link or a dangling link, makes the create fail instead of being followed;
//! - a link the daemon places (a read-only file of the owner's HOME, D-71) is made with `symlinkat` the same way;
//! - a name is one normal component (never `.`, `..` or with a `/`), so nothing leaves the folder.
//!
//! A folder found where the daemon's file or link goes is not removed: the start is refused (`sandbox_unavailable`,
//! fail closed) and the owner is told why. An agent's process that outlived its run and swaps a folder for a link
//! between two calls changes nothing: the daemon holds the descriptor of the folder it opened, not its name.
//!
//! One name per call makes Linux's `openat2(RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS)` unnecessary: with no `/` and no
//! `..` in a name, `O_NOFOLLOW` already refuses the only link the call could meet, and the same code runs on macOS,
//! which has no `openat2`.

use std::path::{Component, Path};

use antenna_proto::control::code;

use crate::error::{Error, Result};

/// A start of the agent refused because one of its folders could not be prepared safely.
#[cfg_attr(
    windows,
    allow(
        dead_code,
        reason = "agent folders are prepared only where the agent sandbox exists (unix)"
    )
)]
fn refused(path: &Path, why: impl std::fmt::Display) -> Error {
    Error::new(
        code::SANDBOX_UNAVAILABLE,
        format!(
            "the agent was not started: {} cannot be prepared safely ({why}); a reset of the agent's session gives it \
             clean folders",
            path.display()
        ),
    )
}

/// The names of `rel`: at least one, each a normal component.
fn names(rel: &Path) -> Result<Vec<&std::ffi::OsStr>> {
    let mut v = Vec::new();
    for c in rel.components() {
        match c {
            Component::Normal(n) => v.push(n),
            _ => {
                return Err(Error::bad_request(format!(
                    "a path in the agent's folder must be relative, without `.` or `..`: {}",
                    rel.display()
                )));
            }
        }
    }
    if v.is_empty() {
        return Err(Error::bad_request("an empty path in the agent's folder"));
    }
    Ok(v)
}

#[cfg(unix)]
pub(crate) use unix::AgentDir;

#[cfg(unix)]
mod unix {
    use std::{
        ffi::OsStr,
        io::Write,
        os::fd::OwnedFd,
        path::{Path, PathBuf},
    };

    use rustix::{
        fs::{AtFlags, FileType, Mode, OFlags},
        io::Errno,
    };

    use super::{names, refused};
    use crate::error::Result;

    /// How many times a name is cleared and made again before the daemon gives up: only a process racing the daemon
    /// makes a second try necessary.
    const TRIES: usize = 3;

    /// Opening a folder: never through a link.
    fn dir_flags() -> OFlags {
        OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY | OFlags::CLOEXEC
    }

    /// A mode from its permission bits (`mode_t` is a `u32` on Linux and a `u16` on macOS).
    #[allow(
        clippy::unnecessary_fallible_conversions,
        reason = "the conversion is fallible only where `mode_t` is narrower (macOS)"
    )]
    fn raw_mode(bits: u32) -> Mode {
        Mode::from_raw_mode(rustix::fs::RawMode::try_from(bits & 0o7777).unwrap_or(0o700))
    }

    fn private() -> Mode {
        Mode::from_raw_mode(0o700)
    }

    /// An open folder the agent can write. Everything the daemon does in it goes through the descriptor.
    pub(crate) struct AgentDir {
        fd: OwnedFd,
        path: PathBuf,
    }

    impl AgentDir {
        /// Open the folder `path`, making it (`0700`) if it is missing. Its parent is the daemon's own run folder,
        /// which the agent cannot write, so only the folder's own name is checked: a link there is refused.
        pub(crate) fn open(path: &Path) -> Result<Self> {
            if std::fs::symlink_metadata(path).is_err() {
                use crate::owner_only::OwnerOnly;
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .owner_only()
                    .create(path)?;
            }
            let fd = rustix::fs::open(path, dir_flags(), Mode::empty())
                .map_err(|e| refused(path, format!("not a plain folder: {e}")))?;
            Ok(Self {
                fd,
                path: path.to_path_buf(),
            })
        }

        /// The folder `rel` inside this one, made real where it is not: a missing folder is made (`0700`), and a link,
        /// file or anything else standing at one of its names is removed (the link itself) and a folder made instead.
        pub(crate) fn dir(&self, rel: &Path) -> Result<AgentDir> {
            let mut fd = self.fd.try_clone()?;
            let mut path = self.path.clone();
            for name in names(rel)? {
                path.push(name);
                fd = child_dir(&fd, name, &path)?;
            }
            Ok(AgentDir { fd, path })
        }

        /// Set the folder's own mode (through its descriptor).
        pub(crate) fn set_mode(&self, mode: u32) -> Result<()> {
            rustix::fs::fchmod(&self.fd, raw_mode(mode)).map_err(|e| refused(&self.path, e))
        }

        /// A new file `rel` holding `data` with `mode`, in place of whatever stood there. Returns its path.
        pub(crate) fn write(&self, rel: &Path, data: &[u8], mode: u32) -> Result<PathBuf> {
            let (dir, name) = self.parent(rel)?;
            let dir = dir.as_ref().unwrap_or(self);
            let path = dir.path.join(name);
            let flags =
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC;
            for _ in 0..TRIES {
                clear(&dir.fd, name, &path)?;
                match rustix::fs::openat(&dir.fd, name, flags, raw_mode(mode)) {
                    Ok(fd) => {
                        // The umask may have taken bits away; the daemon's mode is the one asked for.
                        rustix::fs::fchmod(&fd, raw_mode(mode)).map_err(|e| refused(&path, e))?;
                        std::fs::File::from(fd).write_all(data)?;
                        return Ok(path);
                    }
                    // Something was put there again since `clear`: try once more.
                    Err(Errno::EXIST) => continue,
                    Err(e) => return Err(refused(&path, e)),
                }
            }
            Err(refused(&path, "it keeps changing"))
        }

        /// A symbolic link `rel` → `target`, in place of whatever stood there (a folder is refused).
        pub(crate) fn symlink(&self, rel: &Path, target: &Path) -> Result<()> {
            let (dir, name) = self.parent(rel)?;
            let dir = dir.as_ref().unwrap_or(self);
            let path = dir.path.join(name);
            for _ in 0..TRIES {
                clear(&dir.fd, name, &path)?;
                match rustix::fs::symlinkat(target, &dir.fd, name) {
                    Ok(()) => return Ok(()),
                    Err(Errno::EXIST) => continue,
                    Err(e) => return Err(refused(&path, e)),
                }
            }
            Err(refused(&path, "it keeps changing"))
        }

        /// Make `rel` free for something the daemon puts there by other means (a bubblewrap mount): its folders are
        /// made real and whatever stands at its own name is removed (a folder is refused).
        #[cfg_attr(
            not(target_os = "linux"),
            allow(dead_code, reason = "bubblewrap exists only on Linux")
        )]
        pub(crate) fn clear(&self, rel: &Path) -> Result<()> {
            let (dir, name) = self.parent(rel)?;
            let dir = dir.as_ref().unwrap_or(self);
            clear(&dir.fd, name, &dir.path.join(name))
        }

        /// The folder that holds `rel` (`None`: this one) and the last name.
        fn parent<'a>(&self, rel: &'a Path) -> Result<(Option<AgentDir>, &'a OsStr)> {
            let mut all = names(rel)?;
            let last = all.pop().unwrap_or_default();
            if all.is_empty() {
                return Ok((None, last));
            }
            let up: PathBuf = all.iter().collect();
            Ok((Some(self.dir(&up)?), last))
        }
    }

    /// The folder `name` in `parent`, made real where it is not.
    fn child_dir(parent: &OwnedFd, name: &OsStr, path: &Path) -> Result<OwnedFd> {
        for _ in 0..TRIES {
            match rustix::fs::openat(parent, name, dir_flags(), Mode::empty()) {
                Ok(fd) => return Ok(fd),
                Err(Errno::NOENT) => {}
                // A link (`ELOOP`, or `ENOTDIR` on some systems), a file, or a folder the daemon cannot open.
                Err(e) => match kind_at(parent, name) {
                    Some(FileType::Directory) => return Err(refused(path, e)),
                    Some(_) => unlink(parent, name, path)?,
                    None => {}
                },
            }
            match rustix::fs::mkdirat(parent, name, private()) {
                Ok(()) | Err(Errno::EXIST) => {}
                Err(e) => return Err(refused(path, e)),
            }
        }
        Err(refused(path, "it keeps changing"))
    }

    /// What stands at `name` in `parent`, the link itself for a link; `None` when nothing does.
    fn kind_at(parent: &OwnedFd, name: &OsStr) -> Option<FileType> {
        rustix::fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW)
            .ok()
            .map(|st| FileType::from_raw_mode(st.st_mode))
    }

    /// Remove what stands at `name` unless it is a folder (refused): a link goes as a link.
    fn clear(parent: &OwnedFd, name: &OsStr, path: &Path) -> Result<()> {
        match kind_at(parent, name) {
            None => Ok(()),
            Some(FileType::Directory) => Err(refused(
                path,
                "a folder stands where the daemon puts a file or a link",
            )),
            Some(_) => unlink(parent, name, path),
        }
    }

    /// `unlinkat` without `AT_REMOVEDIR`: a link, file, socket or pipe goes; a folder that took its place meanwhile
    /// makes it fail (`EISDIR`/`EPERM`), and it is never followed.
    fn unlink(parent: &OwnedFd, name: &OsStr, path: &Path) -> Result<()> {
        match rustix::fs::unlinkat(parent, name, AtFlags::empty()) {
            Ok(()) | Err(Errno::NOENT) => Ok(()),
            Err(e) => Err(refused(path, e)),
        }
    }

    #[cfg(test)]
    mod tests {
        use std::os::unix::fs::{PermissionsExt, symlink};

        use antenna_proto::control::code;

        use super::*;

        struct T {
            _t: tempfile::TempDir,
            home: PathBuf,
            outside: PathBuf,
        }

        /// A HOME and, next to it, a folder outside it with a file and a folder the agent would like the daemon to
        /// change.
        fn setup() -> T {
            let t = tempfile::tempdir().unwrap();
            let base = t.path().canonicalize().unwrap();
            let home = base.join("home");
            let outside = base.join("outside");
            std::fs::create_dir_all(&home).unwrap();
            std::fs::create_dir_all(outside.join("dir")).unwrap();
            std::fs::write(outside.join("victim"), "UNTOUCHED").unwrap();
            std::fs::write(outside.join("dir/.credentials.json"), "LOGIN").unwrap();
            T {
                _t: t,
                home,
                outside,
            }
        }

        fn untouched(t: &T) {
            assert_eq!(
                std::fs::read_to_string(t.outside.join("victim")).unwrap(),
                "UNTOUCHED"
            );
            let creds = t.outside.join("dir/.credentials.json");
            assert!(
                !std::fs::symlink_metadata(&creds)
                    .unwrap()
                    .file_type()
                    .is_symlink(),
                "the owner's file was replaced by a link"
            );
            assert_eq!(std::fs::read_to_string(&creds).unwrap(), "LOGIN");
            let names: Vec<_> = std::fs::read_dir(t.outside.join("dir"))
                .unwrap()
                .map(|e| e.unwrap().file_name())
                .collect();
            assert_eq!(names, [".credentials.json"], "nothing new outside");
        }

        fn is_link(p: &Path) -> bool {
            std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink())
        }

        #[test]
        fn a_link_where_a_file_goes_is_replaced_not_followed() {
            let t = setup();
            symlink(t.outside.join("victim"), t.home.join(".antenna-mcp.json")).unwrap();
            let home = AgentDir::open(&t.home).unwrap();
            let p = home
                .write(Path::new(".antenna-mcp.json"), b"{}", 0o600)
                .unwrap();
            assert_eq!(p, t.home.join(".antenna-mcp.json"));
            assert!(!is_link(&p));
            assert_eq!(std::fs::read_to_string(&p).unwrap(), "{}");
            assert_eq!(
                std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o600
            );
            untouched(&t);
        }

        #[test]
        fn a_dangling_link_never_creates_its_target() {
            let t = setup();
            let target = t.outside.join("dir/new-file");
            symlink(&target, t.home.join("conf.json")).unwrap();
            let home = AgentDir::open(&t.home).unwrap();
            home.write(Path::new("conf.json"), b"x", 0o600).unwrap();
            assert!(!target.exists(), "the daemon created the link's target");
            assert!(!is_link(&t.home.join("conf.json")));
            untouched(&t);
        }

        #[test]
        fn a_link_where_a_folder_goes_is_replaced_by_a_real_folder() {
            let t = setup();
            symlink(t.outside.join("dir"), t.home.join(".claude")).unwrap();
            let src = t.outside.join("victim");
            let home = AgentDir::open(&t.home).unwrap();
            home.symlink(Path::new(".claude/.credentials.json"), &src)
                .unwrap();
            let dot = t.home.join(".claude");
            assert!(std::fs::symlink_metadata(&dot).unwrap().is_dir());
            let dst = dot.join(".credentials.json");
            assert_eq!(std::fs::read_link(&dst).unwrap(), src);
            untouched(&t);
        }

        #[test]
        fn a_link_in_a_middle_folder_is_replaced_by_a_real_folder() {
            let t = setup();
            std::fs::create_dir_all(t.home.join("a")).unwrap();
            symlink(t.outside.join("dir"), t.home.join("a/b")).unwrap();
            let home = AgentDir::open(&t.home).unwrap();
            home.write(Path::new("a/b/c/.credentials.json"), b"new", 0o600)
                .unwrap();
            assert!(
                std::fs::symlink_metadata(t.home.join("a/b"))
                    .unwrap()
                    .is_dir()
            );
            assert_eq!(
                std::fs::read_to_string(t.home.join("a/b/c/.credentials.json")).unwrap(),
                "new"
            );
            untouched(&t);
            // A file where a folder goes is replaced too.
            std::fs::write(t.home.join("f"), "agent's").unwrap();
            home.write(Path::new("f/x"), b"y", 0o600).unwrap();
            assert!(
                std::fs::symlink_metadata(t.home.join("f"))
                    .unwrap()
                    .is_dir()
            );
        }

        #[test]
        fn a_link_to_outside_as_the_daemon_link_is_replaced() {
            let t = setup();
            std::fs::create_dir_all(t.home.join(".claude")).unwrap();
            let dst = t.home.join(".claude/.credentials.json");
            symlink(t.outside.join("dir/.credentials.json"), &dst).unwrap();
            let home = AgentDir::open(&t.home).unwrap();
            let src = t.outside.join("victim");
            home.symlink(Path::new(".claude/.credentials.json"), &src)
                .unwrap();
            assert_eq!(std::fs::read_link(&dst).unwrap(), src);
            untouched(&t);
        }

        #[test]
        fn a_folder_where_a_file_goes_is_refused_and_kept() {
            let t = setup();
            std::fs::create_dir_all(t.home.join("conf.json/inside")).unwrap();
            let home = AgentDir::open(&t.home).unwrap();
            let e = home.write(Path::new("conf.json"), b"x", 0o600).unwrap_err();
            assert_eq!(e.code, code::SANDBOX_UNAVAILABLE, "{e}");
            assert!(t.home.join("conf.json/inside").is_dir());
            let e = home
                .symlink(Path::new("conf.json"), &t.outside.join("victim"))
                .unwrap_err();
            assert_eq!(e.code, code::SANDBOX_UNAVAILABLE, "{e}");
        }

        #[test]
        fn a_linked_folder_itself_is_refused() {
            let t = setup();
            let linked = t.home.with_file_name("linked-home");
            symlink(t.outside.join("dir"), &linked).unwrap();
            let e = AgentDir::open(&linked).err().unwrap();
            assert_eq!(e.code, code::SANDBOX_UNAVAILABLE, "{e}");
            untouched(&t);
        }

        #[test]
        fn names_never_leave_the_folder() {
            let t = setup();
            let home = AgentDir::open(&t.home).unwrap();
            for bad in ["../outside/victim", "/etc/passwd", "a/../../x", "./x", ""] {
                assert!(home.write(Path::new(bad), b"x", 0o600).is_err(), "{bad}");
            }
            untouched(&t);
        }

        /// The race: the daemon has checked and opened `.claude`, then a leftover process of the agent moves the real
        /// folder away and puts a link to the owner's folder in its place. The daemon's next write goes into the
        /// folder it opened (now under the other name), never through the new link.
        #[test]
        fn a_folder_swapped_for_a_link_after_the_check_changes_nothing() {
            let t = setup();
            let home = AgentDir::open(&t.home).unwrap();
            let claude = home.dir(Path::new(".claude")).unwrap();
            std::fs::rename(t.home.join(".claude"), t.home.join("moved")).unwrap();
            symlink(t.outside.join("dir"), t.home.join(".claude")).unwrap();
            claude
                .symlink(Path::new(".credentials.json"), &t.outside.join("victim"))
                .unwrap();
            claude.write(Path::new("mcp.json"), b"{}", 0o600).unwrap();
            untouched(&t);
            assert!(is_link(&t.home.join("moved/.credentials.json")));
            assert!(t.home.join("moved/mcp.json").is_file());
            // A call by path made after the same check goes through the new link: what the descriptor prevents.
            std::fs::write(t.home.join(".claude/by-path"), "x").unwrap();
            assert!(t.outside.join("dir/by-path").exists());
        }
    }
}

/// Windows: no agent sandbox there yet (D-134, WP-20), so no agent folder is ever prepared; refused.
#[cfg(windows)]
pub(crate) struct AgentDir {
    _none: (),
}

#[cfg(windows)]
#[allow(
    dead_code,
    reason = "the sandbox that calls these does not exist on Windows yet (WP-20); same API as on unix"
)]
impl AgentDir {
    fn no() -> Error {
        Error::new(
            code::SANDBOX_UNAVAILABLE,
            "agent folders are not prepared on Windows yet",
        )
    }

    pub(crate) fn open(_path: &Path) -> Result<Self> {
        Err(Self::no())
    }

    pub(crate) fn dir(&self, rel: &Path) -> Result<AgentDir> {
        names(rel)?;
        Err(Self::no())
    }

    pub(crate) fn set_mode(&self, _mode: u32) -> Result<()> {
        Err(Self::no())
    }

    pub(crate) fn write(&self, rel: &Path, _data: &[u8], _mode: u32) -> Result<std::path::PathBuf> {
        names(rel)?;
        Err(Self::no())
    }

    pub(crate) fn symlink(&self, rel: &Path, _target: &Path) -> Result<()> {
        names(rel)?;
        Err(Self::no())
    }

    pub(crate) fn clear(&self, rel: &Path) -> Result<()> {
        names(rel)?;
        Err(Self::no())
    }
}
