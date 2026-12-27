use super::{FreshMarker, IdSource, JournalEntry, NowSource, SyncJournal};
use crate::companion::Companion;
use crate::error::SyncError;
use crate::folder::FolderError;
use crate::host::{ChainStatus, Host};
use crate::keys::{LOCAL_SCOPE_TAG, SyncKeys};
use crate::store::{LocalFile, LocalStore};
use crate::vault::{Vault, VaultError, VaultListing};
use ardia_sync_merge::scope::as_float;
use ardia_sync_merge::{Listing, RecoveryRead, TransportError};
use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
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

pub(super) struct EngineHost<'a> {
    pub(super) vault: Vault<'a>,
    pub(super) store: &'a dyn LocalStore,
    pub(super) keys: &'a SyncKeys,
    pub(super) device: &'a str,
    pub(super) journal: &'a RefCell<SyncJournal>,
    pub(super) unmerged_on_disk: &'a Cell<bool>,
    pub(super) chain_seen: &'a Cell<bool>,
    pub(super) timed_out: Cell<bool>,
    pub(super) read_more: Cell<bool>,
    pub(super) merged: RefCell<BTreeSet<String>>,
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

    fn resume(&self, scope: &str, known: &[String]) -> Result<VaultListing, FolderError> {
        let mut journal = self.journal.borrow_mut();
        let mut held = journal.unmerged.remove(scope).unwrap_or_default();
        let mut read = self.vault.resume(scope, known, &mut held);
        if let Ok(listing) = &mut read
            && listing.timed_out
        {
            let before = held.len();
            held.extend(std::mem::take(&mut listing.listing.files));
            if held.len() > before {
                self.read_more.set(true);
            }
        }
        if !held.is_empty() {
            journal.unmerged.insert(scope.to_owned(), held);
        }
        read
    }

    pub(super) fn keep_progress(&self, companion: &mut Companion) {
        if self.vault.cancel.is_requested() || !(self.timed_out.get() || self.read_more.get()) {
            return;
        }
        companion.save(false, self);
        if self.read_more.get() {
            self.store_journal();
        }
    }

    pub(super) fn forget_unmerged(&self) {
        if self.unmerged_on_disk.get() || !self.journal.borrow().unmerged.is_empty() {
            self.journal.borrow_mut().unmerged.clear();
            self.store_journal();
        }
    }

    fn store_journal(&self) {
        if self.write_journal(&self.journal.borrow()).is_ok() {
            self.read_more.set(false);
        }
    }

    fn write_journal(&self, journal: &SyncJournal) -> Result<(), SyncError> {
        if *journal == SyncJournal::default() {
            self.store.remove(LocalFile::Journal)?;
        } else {
            let json = serde_json::to_vec(journal).map_err(|e| SyncError::Sync(e.to_string()))?;
            write_sealed(self.store, self.keys, LocalFile::Journal, &json)?;
        }
        self.unmerged_on_disk.set(!journal.unmerged.is_empty());
        Ok(())
    }

    fn write_without_unmerged(&self, entries: &[JournalEntry]) -> Result<(), SyncError> {
        if self.journal.borrow().entries.is_empty() {
            self.store.remove(LocalFile::Journal).ok();
        }
        self.write_journal(&SyncJournal {
            entries: entries.to_vec(),
            ..SyncJournal::default()
        })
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
        match self.resume(scope, known) {
            Ok(listing) if listing.timed_out => self.timed_out(),
            Ok(listing) => {
                self.merged.borrow_mut().insert(scope.to_owned());
                Ok(listing.listing)
            }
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
        let read = self.resume(scope, known);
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
        self.write_journal(&next)
            .or_else(|_| self.write_without_unmerged(&next.entries))
            .map_err(|_| TransportError::Failed("couldn't save the sync journal".into()))?;
        *self.journal.borrow_mut() = next;
        Ok(())
    }

    fn save_state(&self, json: &str, seqs: &BTreeMap<String, u64>) -> bool {
        let write =
            || write_sealed(self.store, self.keys, LocalFile::State, json.as_bytes()).is_ok();
        let mut saved = write();
        let make_room = !saved && self.unmerged_on_disk.get();
        if make_room {
            let entries = self.journal.borrow().entries.clone();
            self.write_without_unmerged(&entries).ok();
            saved = write();
        }
        if !saved {
            if make_room {
                self.store_journal();
            }
            return false;
        }
        if read_fresh(self.store).is_some_and(|f| f.device == self.device) {
            self.store.remove(LocalFile::Fresh).ok();
        }
        let size = |journal: &SyncJournal| (journal.entries.len(), journal.unmerged.len());
        let before = size(&self.journal.borrow());
        {
            let mut journal = self.journal.borrow_mut();
            journal.prune(seqs);
            let merged = self.merged.borrow();
            journal.unmerged.retain(|scope, _| !merged.contains(scope));
        }
        let stale = self.unmerged_on_disk.get() && self.journal.borrow().unmerged.is_empty();
        if make_room || stale || size(&self.journal.borrow()) != before {
            self.store_journal();
        }
        true
    }
}
