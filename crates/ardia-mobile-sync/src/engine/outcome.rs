use super::Snapshot;
use crate::host::ChainStatus;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceivedTab {
    pub key: String,
    pub url: String,
    pub title: String,
    pub from_device: String,
    pub from_device_id: String,
    pub sent_at_ms: i64,
    pub profile_sync_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HistoryRemoval {
    pub profile_sync_id: Option<String>,
    pub urls: Vec<String>,
    pub includes_unassigned: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CycleOutcome {
    pub status: ChainStatus,
    pub snapshot: Option<Snapshot>,
    pub received: Vec<ReceivedTab>,
    pub history_removed: Vec<HistoryRemoval>,
    pub visits_due: Vec<String>,
    pub pending: u64,
    pub published: u64,
    pub changed: u64,
    pub chain_seen: bool,
}

impl CycleOutcome {
    pub(super) fn offline(chain_seen: bool) -> CycleOutcome {
        CycleOutcome {
            status: ChainStatus::Unavailable,
            snapshot: None,
            received: Vec::new(),
            history_removed: Vec::new(),
            visits_due: Vec::new(),
            pending: 0,
            published: 0,
            changed: 0,
            chain_seen,
        }
    }
}
