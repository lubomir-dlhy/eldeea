use crate::cancel::CancelToken;
use crate::folder::{FolderEntry, FolderError, SyncFolder};
use crate::keys::SyncKeys;
use ardia_sync_core::vault::{Name, classify, file_name};
use ardia_sync_merge::{Listing, Millis};
use parking_lot::Mutex;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub max_file_bytes: u64,
    pub max_read_bytes: u64,
    pub reads_at_once: usize,
    pub slow_read: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Limits {
            max_file_bytes: 64 * 1024 * 1024,
            max_read_bytes: 96 * 1024 * 1024,
            reads_at_once: 8,
            slow_read: Duration::from_millis(20),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum VaultError {
    #[error("this device's data is gone from the sync folder")]
    ChainMissing,
    #[error("sync was cancelled")]
    Cancelled,
    #[error("the sync data couldn't be sealed")]
    Seal,
    #[error(transparent)]
    Folder(#[from] FolderError),
}

const SLOW_READS_BEFORE_WIDENING: usize = 3;
const FIRST_READ_TOGETHER: usize = 4;
const LARGEST_READ_TOGETHER: u64 = 512 * 1024;

struct ReadAhead {
    bytes: u64,
    plain: Result<Option<String>, FolderError>,
}

#[derive(Debug, Default)]
pub struct VaultListing {
    pub listing: Listing,
    pub timed_out: bool,
}

impl VaultListing {
    fn cut_off(mut self, ahead: HashMap<String, ReadAhead>) -> VaultListing {
        self.timed_out = true;
        let read = ahead.into_iter().filter_map(|(id, read)| {
            let plain = read.plain.ok()??;
            Some((id, plain))
        });
        self.listing.files.extend(read);
        self
    }
}

pub struct Vault<'a> {
    pub folder: &'a dyn SyncFolder,
    pub keys: &'a SyncKeys,
    pub cancel: &'a CancelToken,
    pub limits: Limits,
    pub now: Millis,
}

impl Vault<'_> {
    pub fn chain_path(&self) -> String {
        self.keys.chain_tag().to_owned()
    }

    pub fn scope_path(&self, scope: &str) -> String {
        format!("{}/{}", self.keys.chain_tag(), self.keys.scope_tag(scope))
    }

    pub fn chain_exists(&self) -> Result<bool, FolderError> {
        Ok(self
            .folder
            .list("")?
            .iter()
            .any(|e| e.directory && e.name == self.keys.chain_tag()))
    }

    pub fn create_chain(&self) -> Result<(), FolderError> {
        match self.folder.create_directory(&self.chain_path()) {
            Ok(()) | Err(FolderError::Exists) => Ok(()),
            Err(e) => Err(e),
        }
    }

    fn read_file(&self, path: &str, scope_tag: &str, id: &str, most: u64) -> ReadAhead {
        match self.folder.read(path, most) {
            Ok(sealed) => ReadAhead {
                bytes: sealed.len() as u64,
                plain: Ok(self
                    .keys
                    .open(&sealed, scope_tag, id)
                    .ok()
                    .map(|plain| String::from_utf8_lossy(&plain).into_owned())),
            },
            Err(error) => ReadAhead {
                bytes: 0,
                plain: Err(error),
            },
        }
    }

    fn read_ahead(
        &self,
        directory: &str,
        scope_tag: &str,
        entries: &[FolderEntry],
        known: &HashSet<&str>,
        budget: u64,
    ) -> HashMap<String, ReadAhead> {
        let largest = self.limits.max_file_bytes.min(LARGEST_READ_TOGETHER);
        let mut room = budget;
        let mut wanted: Vec<(&str, String)> = Vec::new();
        for entry in entries.iter().filter(|e| !e.directory && e.downloaded) {
            if let Name::File(id) = classify(&entry.name)
                && !known.contains(id.as_str())
                && entry.size <= room.min(self.limits.max_file_bytes)
            {
                room -= entry.size;
                if entry.size <= largest {
                    wanted.push((&entry.name, id));
                }
            }
        }
        let done = Mutex::new(HashMap::new());
        if self.limits.reads_at_once < 2 || wanted.len() < 2 {
            return done.into_inner();
        }
        let bytes = AtomicU64::new(0);
        let stopped = AtomicBool::new(false);
        let read_together = |group: &[(&str, String)], width: usize| {
            let next = AtomicUsize::new(0);
            let reader = || {
                while !stopped.load(Ordering::Relaxed)
                    && bytes.load(Ordering::Relaxed) < budget
                    && !self.cancel.is_cancelled()
                    && let Some((name, id)) = group.get(next.fetch_add(1, Ordering::Relaxed))
                {
                    let path = format!("{directory}/{name}");
                    let read = self.read_file(&path, scope_tag, id, largest);
                    bytes.fetch_add(read.bytes, Ordering::Relaxed);
                    match read.plain {
                        Ok(Some(_)) => {
                            done.lock().insert(id.clone(), read);
                        }
                        Err(FolderError::TimedOut | FolderError::Io(_)) => {
                            stopped.store(true, Ordering::Relaxed);
                        }
                        _ => {}
                    }
                }
            };
            std::thread::scope(|threads| {
                for _ in 1..width.min(group.len()) {
                    let named = std::thread::Builder::new().name("ardia-sync-read".to_owned());
                    if named.spawn_scoped(threads, reader).is_err() {
                        break;
                    }
                }
                reader();
            });
        };
        let (first, rest) = wanted.split_at(wanted.len().min(FIRST_READ_TOGETHER));
        read_together(first, self.limits.reads_at_once.min(FIRST_READ_TOGETHER));
        let all_succeeded = done.lock().len() == first.len();
        if all_succeeded {
            read_together(rest, self.limits.reads_at_once);
        }
        done.into_inner()
    }

    pub fn read(&self, scope: &str, known: &[String]) -> Result<VaultListing, FolderError> {
        let mut out = VaultListing::default();
        let directory = self.scope_path(scope);
        let scope_tag = self.keys.scope_tag(scope);
        let mut entries = match self.folder.list(&directory) {
            Ok(entries) => entries,
            Err(FolderError::Missing) => return Ok(out),
            Err(e) => return Err(e),
        };
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        let known: HashSet<&str> = known.iter().map(String::as_str).collect();
        let mut ahead = None;
        let mut slow_reads = 0;
        let mut present: HashSet<String> = HashSet::new();
        let mut budget = self.limits.max_read_bytes;
        let listing = &mut out.listing;
        for (at, entry) in entries.iter().enumerate().filter(|(_, e)| !e.directory) {
            match classify(&entry.name) {
                Name::Pending(id) => {
                    if !present.insert(id.clone()) {
                        continue;
                    }
                    listing.present.push(id.clone());
                    if !known.contains(id.as_str()) {
                        self.folder
                            .start_download(&format!("{directory}/{}", file_name(&id)));
                        listing.pending.push(id);
                    }
                }
                Name::File(id) => {
                    if present.insert(id.clone()) {
                        listing.present.push(id.clone());
                    }
                    if known.contains(id.as_str()) {
                        continue;
                    }
                    let path = format!("{directory}/{}", entry.name);
                    if !entry.downloaded {
                        self.folder.start_download(&path);
                        listing.pending.push(id);
                        continue;
                    }
                    let age = || entry.modified_ms.map_or(0, |m| (self.now - m).max(0));
                    if entry.size > self.limits.max_file_bytes {
                        listing.damaged.push((id, age()));
                        continue;
                    }
                    if entry.size > budget {
                        listing.pending.push(id);
                        continue;
                    }
                    if ahead.is_none() && slow_reads == SLOW_READS_BEFORE_WIDENING {
                        let rest = entries.get(at..).unwrap_or_default();
                        ahead = Some(self.read_ahead(&directory, &scope_tag, rest, &known, budget));
                    }
                    let read = match ahead.as_mut().and_then(|ahead| ahead.remove(&id)) {
                        Some(read) => read,
                        None if self.cancel.is_cancelled() => {
                            return Ok(out.cut_off(ahead.unwrap_or_default()));
                        }
                        None => {
                            let started = Instant::now();
                            let most = self.limits.max_file_bytes;
                            let read = self.read_file(&path, &scope_tag, &id, most);
                            let slow = started.elapsed() >= self.limits.slow_read;
                            slow_reads = if slow && read.plain.is_ok() {
                                slow_reads + 1
                            } else {
                                0
                            };
                            read
                        }
                    };
                    budget = budget.saturating_sub(read.bytes);
                    match read.plain {
                        Ok(Some(plain)) => listing.files.push((id, plain)),
                        Err(FolderError::TimedOut) => {
                            return Ok(out.cut_off(ahead.unwrap_or_default()));
                        }
                        Err(FolderError::Missing) => {}
                        Ok(None) | Err(_) => listing.damaged.push((id, age())),
                    }
                }
                Name::Other => {}
            }
        }
        Ok(out)
    }

    pub fn write(&self, scope: &str, payload: &[u8], id: &str) -> Result<(), VaultError> {
        self.write_unless(scope, payload, id, &|| false).map(|_| ())
    }

    pub fn write_unless(
        &self,
        scope: &str,
        payload: &[u8],
        id: &str,
        expired: &dyn Fn() -> bool,
    ) -> Result<bool, VaultError> {
        if self.cancel.is_cancelled() {
            return Err(VaultError::Cancelled);
        }
        let sealed = self
            .keys
            .seal(payload, &self.keys.scope_tag(scope), id)
            .map_err(|_| VaultError::Seal)?;
        if !self.chain_exists()? {
            return Err(VaultError::ChainMissing);
        }
        let directory = self.scope_path(scope);
        match self.folder.create_directory(&directory) {
            Ok(()) | Err(FolderError::Exists) => {}
            Err(e) => return Err(self.missing_or(e)),
        }
        if expired() {
            return Ok(false);
        }
        self.folder
            .write(&format!("{directory}/{}", file_name(id)), &sealed)
            .map(|()| true)
            .map_err(|e| self.missing_or(e))
    }

    fn missing_or(&self, error: FolderError) -> VaultError {
        if error != FolderError::TimedOut && !self.chain_exists().unwrap_or(true) {
            VaultError::ChainMissing
        } else {
            VaultError::Folder(error)
        }
    }

    pub fn remove(&self, scope: &str, ids: &[String]) -> Result<(), FolderError> {
        let directory = self.scope_path(scope);
        let mut first = None;
        for id in ids {
            match self
                .folder
                .remove(&format!("{directory}/{}", file_name(id)))
            {
                Ok(()) | Err(FolderError::Missing) => {}
                Err(e) => first = first.or(Some(e)),
            }
            self.folder
                .remove(&format!("{directory}/.{id}.nns.icloud"))
                .ok();
        }
        first.map_or(Ok(()), Err)
    }
}
