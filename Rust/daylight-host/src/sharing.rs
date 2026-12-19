use crate::clipboard::Clipboard;
use crate::files::Files;

/// Each endpoint describes directions relative to itself.
#[derive(Debug, Default, Eq, PartialEq, Clone, Copy)]
pub struct Directions {
    pub send: bool,
    pub receive: bool,
}

impl Directions {
    fn negotiate(self, remote: Self) -> Self {
        Self {
            send: self.send && remote.receive,
            receive: self.receive && remote.send,
        }
    }
}

#[derive(Debug, Default, Eq, PartialEq, Clone, Copy)]
pub struct Permissions {
    pub clipboard: Directions,
    pub files: Directions,
}

impl Permissions {
    pub(super) fn negotiate(self, remote: Self) -> Self {
        Self {
            clipboard: self.clipboard.negotiate(remote.clipboard),
            files: self.files.negotiate(remote.files),
        }
    }
}

/// The session exclusively owns all negotiated grants and transfer state.
pub struct Sharing {
    grants: Permissions,
    clipboard: Clipboard,
    files: Files,
}

impl Sharing {
    pub(super) fn new(grants: Permissions) -> Self {
        Self {
            grants,
            clipboard: Clipboard::new(grants.clipboard),
            files: Files::new(grants.files),
        }
    }

    pub fn files(&mut self) -> &mut Files {
        &mut self.files
    }

    pub fn clipboard(&mut self) -> &mut Clipboard {
        &mut self.clipboard
    }

    pub fn permissions(&self) -> Permissions {
        self.grants
    }

    /// Apply a narrower local policy, preserving counters and transfers in
    /// unaffected directions. A late update can never restore revoked access.
    pub fn restrict(&mut self, allowed: Permissions) {
        self.grants.clipboard.send &= allowed.clipboard.send;
        self.grants.clipboard.receive &= allowed.clipboard.receive;
        self.grants.files.send &= allowed.files.send;
        self.grants.files.receive &= allowed.files.receive;
        self.clipboard.restrict(self.grants.clipboard);
        self.files.restrict(self.grants.files);
    }

    /// A dropped extension or withdrawn consent must leave the desktop alive.
    /// Further sharing requires a new session and fresh grants.
    pub fn disable(&mut self) {
        *self = Self::new(Permissions::default());
    }
}
