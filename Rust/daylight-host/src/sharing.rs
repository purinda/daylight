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
}

impl Sharing {
    pub(super) fn new(grants: Permissions) -> Self {
        Self { grants }
    }

    pub fn permissions(&self) -> Permissions {
        self.grants
    }

    /// A dropped extension or withdrawn consent must leave the desktop alive.
    /// Further sharing requires a new session and fresh grants.
    pub fn disable(&mut self) {
        *self = Self::new(Permissions::default());
    }
}
