//! 监测端常驻会话状态表：只保存有限的可见字段和变化签名。

use core_types::session::{Session, SessionKey};
use foldhash::fast::FixedState;
use foldhash::{HashMap, HashMapExt};
use std::hash::{BuildHasher, Hasher};

pub const MAX_ACTIVE_SESSIONS: usize = 1024;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionDiff {
    pub upserts: Vec<Session>,
    pub removed: Vec<SessionKey>,
    pub baseline_required: bool,
}

#[derive(Debug, Clone)]
struct StoredSession {
    session: Session,
    signature: u64,
}

#[derive(Debug)]
pub struct SessionStore {
    sessions: HashMap<(String, String), StoredSession>,
    has_snapshot: bool,
    hash_state: FixedState,
}

impl Default for SessionStore {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionStore {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::with_capacity(MAX_ACTIVE_SESSIONS),
            has_snapshot: false,
            hash_state: FixedState::default(),
        }
    }

    pub fn len(&self) -> usize {
        self.sessions.len()
    }

    pub fn snapshot(&self) -> Vec<Session> {
        self.sessions
            .values()
            .map(|entry| entry.session.clone())
            .collect()
    }

    pub fn replace(&mut self, sessions: Vec<Session>) -> SessionDiff {
        let mut normalized = sessions;
        for session in &mut normalized {
            session.agent = session.agent.trim().to_ascii_lowercase();
            session.session_id = session.session_id.trim().to_owned();
        }
        normalized.retain(|session| !session.agent.is_empty() && !session.session_id.is_empty());
        if normalized.len() > MAX_ACTIVE_SESSIONS {
            normalized.sort_by(|left, right| {
                right
                    .state
                    .priority()
                    .cmp(&left.state.priority())
                    .then_with(|| right.updated_at_ms.cmp(&left.updated_at_ms))
            });
            normalized.truncate(MAX_ACTIVE_SESSIONS);
        }

        let baseline_required = !self.has_snapshot;
        let mut next = HashMap::with_capacity(normalized.len().min(MAX_ACTIVE_SESSIONS));
        let mut diff = SessionDiff {
            baseline_required,
            ..SessionDiff::default()
        };

        for session in normalized {
            let key = (session.agent.clone(), session.session_id.clone());
            let signature = session_signature(&self.hash_state, &session);
            let changed = self
                .sessions
                .get(&key)
                .is_none_or(|old| old.signature != signature);
            if changed {
                diff.upserts.push(session.clone());
            }
            next.insert(key, StoredSession { session, signature });
        }

        for (agent, session_id) in self.sessions.keys() {
            if !next.contains_key(&(agent.clone(), session_id.clone())) {
                diff.removed.push(SessionKey {
                    agent: agent.clone(),
                    session_id: session_id.clone(),
                });
            }
        }

        self.sessions = next;
        self.has_snapshot = true;
        diff
    }
}

fn session_signature(hash_state: &FixedState, session: &Session) -> u64 {
    let mut hasher = hash_state.build_hasher();
    use std::hash::Hash;
    session.machine_id.hash(&mut hasher);
    session
        .machine_name
        .as_deref()
        .unwrap_or("")
        .hash(&mut hasher);
    session.agent.hash(&mut hasher);
    session.session_id.hash(&mut hasher);
    session.display_name.hash(&mut hasher);
    session.state.hash(&mut hasher);
    session.confidence.hash(&mut hasher);
    session
        .attention_reason
        .as_deref()
        .unwrap_or("")
        .hash(&mut hasher);
    session.message.as_deref().unwrap_or("").hash(&mut hasher);
    session.cwd.as_deref().unwrap_or("").hash(&mut hasher);
    session
        .last_assistant_message
        .as_deref()
        .unwrap_or("")
        .hash(&mut hasher);
    session
        .parent_session_id
        .as_deref()
        .unwrap_or("")
        .hash(&mut hasher);
    session.source.as_deref().unwrap_or("").hash(&mut hasher);
    hasher.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use core_types::session::SessionState;

    fn session(id: &str, state: SessionState, updated_at_ms: i64) -> Session {
        Session {
            machine_id: String::from("machine"),
            machine_name: None,
            agent: String::from("codex"),
            session_id: id.to_owned(),
            display_name: String::from("demo"),
            state,
            confidence: Default::default(),
            attention_reason: None,
            message: None,
            cwd: None,
            last_assistant_message: None,
            parent_session_id: None,
            source: None,
            updated_at_ms,
            started_at_ms: None,
            real_usage: 0,
        }
    }

    #[test]
    fn signature_ignores_updated_at() {
        let mut store = SessionStore::new();
        assert!(
            store
                .replace(vec![session("a", SessionState::Working, 1)])
                .baseline_required
        );
        let diff = store.replace(vec![session("a", SessionState::Working, 2)]);
        assert!(diff.upserts.is_empty());
    }

    #[test]
    fn diff_reports_updates_and_removals() {
        let mut store = SessionStore::new();
        store.replace(vec![session("a", SessionState::Working, 1)]);
        let diff = store.replace(vec![session("b", SessionState::Done, 2)]);
        assert_eq!(diff.upserts.len(), 1);
        assert_eq!(diff.removed.len(), 1);
        assert_eq!(diff.removed[0].session_id, "a");
    }
}
