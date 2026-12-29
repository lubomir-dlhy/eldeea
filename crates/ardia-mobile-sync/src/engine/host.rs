use super::{FreshMarker, IdSource, NowSource, SyncJournal};
use crate::error::SyncError;
use crate::folder::FolderError;
use crate::host::{ChainStatus, Host};
use crate::keys::{LOCAL_SCOPE_TAG, SyncKeys};
use crate::store::{LocalFile, LocalStore};
use crate::vault::{Limits, Vault, VaultError, VaultListing};
use ardia_sync_merge::scope::as_float;
use ardia_sync_merge::{Listing, RecoveryRead, TransportError};
use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashSet};
use zeroize::Zeroizing;

pub(super) enum SealedRead {
    Missing,
    Opened(Zeroizing<Vec<u8>>),
    Unreadable,
    Failed,
}

pub(super) fn read_sealed(store: &dyn LocalStore, keys: &SyncKeys, file: LocalFile) -> SealedRead {
    match store.read(file) {
        Err(_) => SealedRead::Failed,
        Ok(None) => SealedRead::Missing,
        Ok(Some(bytes)) => keys
            .open(&bytes, LOCAL_SCOPE_TAG, file.seal_id())
            .map_or(SealedRead::Unreadable, SealedRead::Opened),
    }
}

pub(super) fn write_sealed(
    store: &dyn LocalStore,
    keys: &SyncKeys,
    file: LocalFile,
    payload: &[u8],
) -> Result<(), SyncError> {
    let sealed = keys.seal(payload, LOCAL_SCOPE_TAG, file.seal_id())?;
    Ok(store.write(file, &sealed)?)
}

pub(super) fn read_fresh(store: &dyn LocalStore) -> Option<FreshMarker> {
    store
        .read(LocalFile::Fresh)
        .ok()
        .flatten()
        .and_then(|b| serde_json::from_slice(&b).ok())
}

pub(super) type HeldFiles = BTreeMap<String, BTreeMap<String, String>>;

fn bytes_of(files: &BTreeMap<String, String>) -> u64 {
    files.values().map(|payload| payload.len() as u64).sum()
}

pub(super) struct EngineHost<'a> {
    pub(super) vault: Vault<'a>,
    pub(super) store: &'a dyn LocalStore,
    pub(super) keys: &'a SyncKeys,
    pub(super) device: &'a str,
    pub(super) journal: &'a RefCell<SyncJournal>,
    pub(super) held: &'a RefCell<HeldFiles>,
    pub(super) chain_seen: &'a Cell<bool>,
    pub(super) timed_out: Cell<bool>,
    pub(super) file_ids: &'a IdSource,
    pub(super) now: &'a NowSource,
}

impl EngineHost<'_> {
    fn timed_out<T>(&self) -> Result<T, TransportError> {
        self.timed_out.set(true);
        Err(TransportError::Unreadable(
            "the sync folder didn't answer in time".into(),
        ))
    }

    fn hold(&self, scope: &str, files: impl IntoIterator<Item = (String, String)>) {
        let mut held = self.held.borrow_mut();
        held.entry(scope.to_owned()).or_default().extend(files);
        if held.values().map(bytes_of).sum::<u64>() > self.vault.limits.max_read_bytes {
            held.retain(|other, _| other == scope);
        }
    }

    fn read_the_rest(&self, scope: &str, known: &[String]) -> Result<VaultListing, FolderError> {
        let mut held = self.held.borrow_mut().remove(scope).unwrap_or_default();
        let limits = self.vault.limits;
        let vault = Vault {
            limits: Limits {
                max_read_bytes: limits.max_read_bytes.saturating_sub(bytes_of(&held)),
                ..limits
            },
            ..self.vault
        };
        let skipped: Vec<String> = known.iter().chain(held.keys()).cloned().collect();
        let mut read = vault.read(scope, &skipped);
        if let Ok(VaultListing { listing, timed_out }) = &mut read {
            if !*timed_out {
                let present: HashSet<&String> = listing.present.iter().collect();
                held.retain(|id, _| present.contains(id));
            }
            held.extend(std::mem::take(&mut listing.files));
        }
        match &mut read {
            Ok(done) if !done.timed_out => done.listing.files = held.into_iter().collect(),
            _ => self.hold(scope, held),
        }
        read
    }
}

impl Host for EngineHost<'_> {
    fn chain_status(&self) -> ChainStatus {
        let Ok(entries) = self.vault.folder.list("") else {
            self.timed_out.set(true);
            return ChainStatus::Unavailable;
        };
        if entries.iter().any(|e| e.name == self.keys.chain_tag()) {
            self.chain_seen.set(true);
            return ChainStatus::Ok;
        }
        if self.chain_seen.get() || entries.iter().any(|e| e.name != ".DS_Store") {
            ChainStatus::Missing
        } else {
            ChainStatus::Unavailable
        }
    }

    fn read(&self, scope: &str, known: &[String]) -> Result<Listing, TransportError> {
        match self.read_the_rest(scope, known) {
            Ok(listing) if listing.timed_out => self.timed_out(),
            Ok(listing) => Ok(listing.listing),
            Err(FolderError::TimedOut) => self.timed_out(),
            Err(e) => Err(TransportError::Unreadable(e.to_string())),
        }
    }

    fn write(&self, scope: &str, payload: &str) -> Result<String, TransportError> {
        self.write_before(scope, payload, None)?
            .ok_or_else(|| TransportError::Failed("the sync file wasn't written".into()))
    }

    fn write_before(
        &self,
        scope: &str,
        payload: &str,
        not_after: Option<f64>,
    ) -> Result<Option<String>, TransportError> {
        let id = (self.file_ids)().map_err(|e| TransportError::Failed(e.to_string()))?;
        let expired = || not_after.is_some_and(|limit| as_float((self.now)()) >= limit);
        match self
            .vault
            .write_unless(scope, payload.as_bytes(), &id, &expired)
        {
            Ok(true) => Ok(Some(id)),
            Ok(false) => Ok(None),
            Err(VaultError::ChainMissing) => Err(TransportError::ChainMissing),
            Err(VaultError::Cancelled | VaultError::Folder(FolderError::TimedOut)) => {
                self.timed_out()
            }
            Err(e) => Err(TransportError::Failed(e.to_string())),
        }
    }

    fn read_for_recovery(
        &self,
        scope: &str,
        known: &[String],
    ) -> Result<RecoveryRead, TransportError> {
        let mut read = self.read_the_rest(scope, known);
        if let Ok(VaultListing { listing, .. }) = &mut read {
            self.hold(scope, listing.files.iter().cloned());
            listing.files.retain(|(id, _)| !known.contains(id));
        }
        if self.vault.cancel.is_cancelled() {
            return Err(TransportError::Cancelled);
        }
        match read {
            Ok(listing) if listing.timed_out => Ok(RecoveryRead::TimedOut),
            Ok(listing) => Ok(RecoveryRead::Listing(listing.listing)),
            Err(FolderError::TimedOut) => Ok(RecoveryRead::TimedOut),
            Err(e) => Err(TransportError::Unreadable(e.to_string())),
        }
    }

    fn remove(&self, scope: &str, ids: &[String]) -> Result<(), TransportError> {
        self.vault
            .remove(scope, ids)
            .map_err(|e| TransportError::Failed(e.to_string()))
    }

    fn persist_journal(&self, scope: &str, batches: &[String]) -> Result<(), TransportError> {
        let mut next = self.journal.borrow().clone();
        next.add(scope, batches)?;
        let json = serde_json::to_vec(&next)
            .map_err(|_| TransportError::Failed("couldn't save the sync journal".into()))?;
        write_sealed(self.store, self.keys, LocalFile::Journal, &json)
            .map_err(|_| TransportError::Failed("couldn't save the sync journal".into()))?;
        *self.journal.borrow_mut() = next;
        Ok(())
    }

    fn save_state(&self, json: &str, seqs: &BTreeMap<String, u64>) -> bool {
        if write_sealed(self.store, self.keys, LocalFile::State, json.as_bytes()).is_err() {
            return false;
        }
        if read_fresh(self.store).is_some_and(|f| f.device == self.device) {
            self.store.remove(LocalFile::Fresh).ok();
        }
        let mut next = self.journal.borrow().clone();
        next.prune(seqs);
        if next != *self.journal.borrow() {
            if next.entries.is_empty() {
                self.store.remove(LocalFile::Journal).ok();
            } else if let Ok(bytes) = serde_json::to_vec(&next) {
                write_sealed(self.store, self.keys, LocalFile::Journal, &bytes).ok();
            }
            *self.journal.borrow_mut() = next;
        }
        true
    }
}
