#![allow(
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation,
    clippy::cast_possible_wrap
)]

use ardia_mobile_sync::keys::SyncKeys;
use ardia_mobile_sync::vault::{Vault, VaultListing};
use ardia_mobile_sync::{CancelToken, FolderEntry, FolderError, Limits, SyncFolder};
use parking_lot::{Condvar, Mutex};
use std::collections::{BTreeMap, HashSet};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;

const NOW: i64 = 1_800_000_000_000;

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: u64) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        (z ^ (z >> 31)) % n
    }

    fn id(&mut self) -> String {
        (0..26)
            .map(|_| char::from(b'a' + self.below(26) as u8))
            .collect()
    }
}

#[derive(Default)]
struct Folder {
    entries: Vec<FolderEntry>,
    contents: BTreeMap<String, Result<Vec<u8>, FolderError>>,
    downloads: Mutex<Vec<String>>,
    reads: AtomicU64,
    bytes: AtomicU64,
    reading: AtomicUsize,
    most_reading: AtomicUsize,
    held: AtomicU64,
    most_held: AtomicU64,
    cancels: Option<(u64, CancelToken)>,
    counting: Mutex<()>,
    together: Option<usize>,
    arrived: Mutex<usize>,
    everyone_arrived: Condvar,
}

impl Folder {
    fn add(&mut self, name: String, size: u64, content: Result<Vec<u8>, FolderError>) {
        self.entries.push(FolderEntry {
            name: name.clone(),
            directory: false,
            size,
            modified_ms: Some(NOW - size as i64),
            downloaded: true,
        });
        self.contents.insert(name, content);
    }

    fn wait_for_the_others(&self, count: usize) {
        let mut arrived = self.arrived.lock();
        *arrived += 1;
        self.everyone_arrived.notify_all();
        while *arrived < count {
            let waited = self
                .everyone_arrived
                .wait_for(&mut arrived, Duration::from_secs(60));
            assert!(!waited.timed_out(), "the reads never overlapped");
        }
    }
}

impl SyncFolder for Folder {
    fn list(&self, _: &str) -> Result<Vec<FolderEntry>, FolderError> {
        Ok(self.entries.clone())
    }
    fn read(&self, path: &str, max_bytes: u64) -> Result<Vec<u8>, FolderError> {
        let reading = self.reading.fetch_add(1, Ordering::SeqCst) + 1;
        self.most_reading.fetch_max(reading, Ordering::SeqCst);
        let content = self.contents[path.rsplit('/').next().unwrap()].clone();
        let size = content.as_ref().map_or(0, |bytes| bytes.len() as u64);
        let taken = size.min(max_bytes + 1);
        let held = self.held.fetch_add(taken, Ordering::SeqCst) + taken;
        self.most_held.fetch_max(held, Ordering::SeqCst);
        if let Some(count) = self.together {
            self.wait_for_the_others(count);
        }
        let counting = self.counting.lock();
        let read = self.reads.fetch_add(1, Ordering::SeqCst);
        if let Some((at, token)) = &self.cancels
            && *at == read
        {
            token.cancel();
        }
        drop(counting);
        let content = content.and_then(|bytes| {
            self.bytes.fetch_add(bytes.len() as u64, Ordering::SeqCst);
            if bytes.len() as u64 > max_bytes {
                Err(FolderError::TooLarge)
            } else {
                Ok(bytes)
            }
        });
        self.held.fetch_sub(taken, Ordering::SeqCst);
        self.reading.fetch_sub(1, Ordering::SeqCst);
        content
    }
    fn write(&self, _: &str, _: &[u8]) -> Result<(), FolderError> {
        Err(FolderError::Missing)
    }
    fn create_directory(&self, _: &str) -> Result<(), FolderError> {
        Err(FolderError::Missing)
    }
    fn remove(&self, _: &str) -> Result<(), FolderError> {
        Err(FolderError::Missing)
    }
    fn start_download(&self, path: &str) {
        self.downloads.lock().push(path.to_owned());
    }
}

struct World {
    folder: Folder,
    keys: SyncKeys,
    known: Vec<String>,
    limits: Limits,
}

impl World {
    fn new(limits: Limits) -> World {
        World {
            folder: Folder::default(),
            keys: SyncKeys::from_entropy(&[7; 32]).unwrap(),
            known: Vec::new(),
            limits,
        }
    }

    fn sealed(&self, id: &str, length: usize) -> Vec<u8> {
        let payload = id.repeat(length / id.len() + 1);
        let tag = self.keys.scope_tag("app");
        self.keys
            .seal(&payload.as_bytes()[..length], &tag, id)
            .unwrap()
    }

    fn random(seed: u64) -> World {
        let mut rng = Rng(seed);
        let mut world = World::new(Limits {
            max_file_bytes: 1500,
            max_read_bytes: [1_000_000, 12_000, 4_000][rng.below(3) as usize],
            reads_at_once: 1,
        });
        let times_out = rng.below(3) == 0;
        for _ in 0..rng.below(60) {
            let id = rng.id();
            let bytes = world.sealed(&id, rng.below(1400) as usize);
            let size = match rng.below(8) {
                0 => rng.below(1600),
                1 => 0,
                _ => bytes.len() as u64,
            };
            let name = format!("{id}.nns");
            let folder = &mut world.folder;
            match rng.below(24) {
                0 => folder.add(name, size, Ok(b"damaged".to_vec())),
                1 => folder.add(name, size, Err(FolderError::Missing)),
                2 => folder.add(name, size, Err(FolderError::Io("broken".into()))),
                3 => folder.add(name, size, Ok(vec![0; 1501])),
                4 if times_out => folder.add(name, size, Err(FolderError::TimedOut)),
                5 => {
                    folder.add(name, size, Ok(bytes));
                    folder.entries.last_mut().unwrap().downloaded = false;
                }
                6 => folder.add(format!(".{id}.nns.icloud"), 0, Err(FolderError::Missing)),
                7 => folder.add("notes.txt".into(), size, Ok(bytes)),
                8 => {
                    folder.add(format!(".{id}.nns.icloud"), 0, Err(FolderError::Missing));
                    folder.add(name, size, Ok(bytes));
                }
                9 => {
                    folder.add(name, size, Ok(bytes));
                    world.known.push(id);
                }
                _ => folder.add(name, size, Ok(bytes)),
            }
        }
        world
    }

    fn holds(&self, (id, plain): &(String, String)) -> bool {
        let sealed = self.folder.contents[&format!("{id}.nns")].as_ref().unwrap();
        let tag = self.keys.scope_tag("app");
        self.keys.open(sealed, &tag, id).unwrap().as_slice() == plain.as_bytes()
    }

    fn read(&self, reads_at_once: usize, cancel: &CancelToken) -> VaultListing {
        let vault = Vault {
            folder: &self.folder,
            keys: &self.keys,
            cancel,
            limits: Limits {
                reads_at_once,
                ..self.limits
            },
            now: NOW,
        };
        let listing = vault.read("app", &self.known).unwrap();
        assert_eq!(self.folder.reading.load(Ordering::SeqCst), 0);
        listing
    }

    fn outcome(&self, reads_at_once: usize) -> (VaultListing, Vec<String>) {
        let read = self.read(reads_at_once, &CancelToken::new());
        let downloads = std::mem::take(&mut *self.folder.downloads.lock());
        (read, downloads)
    }
}

#[test]
fn reading_together_gives_exactly_what_reading_one_by_one_gives() {
    let mut cut_short = 0;
    for seed in 0..1500 {
        let world = World::random(seed);
        let (alone, downloads) = world.outcome(1);
        cut_short += usize::from(alone.timed_out);
        for reads_at_once in [2, 8, 16] {
            let (mut together, same_downloads) = world.outcome(reads_at_once);
            let context = format!("seed {seed}, {reads_at_once} at once");
            if alone.timed_out {
                let more = together.listing.files.split_off(alone.listing.files.len());
                let ids: HashSet<&String> = more.iter().map(|(id, _)| id).collect();
                assert_eq!(ids.len(), more.len(), "{context}");
                assert!(more.iter().all(|file| world.holds(file)), "{context}");
            }
            assert_eq!(format!("{together:?}"), format!("{alone:?}"), "{context}");
            assert_eq!(same_downloads, downloads, "{context}");
        }
    }
    assert!(cut_short > 100);
}

#[test]
fn a_cancelled_read_keeps_what_it_read_and_starts_nothing_more() {
    for seed in 0..300 {
        let mut world = World::random(seed);
        let whole = world.read(1, &CancelToken::new()).listing;
        let all = world.folder.reads.swap(0, Ordering::SeqCst);
        if all == 0 {
            continue;
        }
        let at = Rng(seed).below(all);
        let token = CancelToken::new();
        world.folder.cancels = Some((at, token.clone()));
        let cut = world.read(8, &token);
        assert!(world.folder.reads.load(Ordering::SeqCst) <= at + 8);
        let files = cut.listing.files;
        assert!(files.iter().all(|file| world.holds(file)), "seed {seed}");
        assert!(cut.timed_out || files == whole.files, "seed {seed}");
        assert!(files.len() as u64 <= at + 8);
    }
}

#[test]
fn eight_files_are_read_at_a_time_and_a_few_are_read_one_by_one() {
    for (files, together) in [(3, 1), (8, 8), (40, 8)] {
        let mut world = World::new(Limits::default());
        let mut rng = Rng(files);
        for _ in 0..files {
            let id = rng.id();
            let bytes = world.sealed(&id, 100);
            world
                .folder
                .add(format!("{id}.nns"), bytes.len() as u64, Ok(bytes));
        }
        world.folder.together = Some(together);
        let read = world.read(Limits::default().reads_at_once, &CancelToken::new());
        assert_eq!(read.listing.files.len() as u64, files);
        assert_eq!(world.folder.most_reading.load(Ordering::SeqCst), together);
    }
}

#[test]
fn files_larger_than_the_folder_says_stay_within_the_read_limit() {
    let mut world = World::new(Limits {
        max_read_bytes: 100_000,
        ..Limits::default()
    });
    let mut rng = Rng(1);
    for _ in 0..200 {
        let id = rng.id();
        let bytes = world.sealed(&id, 10_000);
        world.folder.add(format!("{id}.nns"), 1, Ok(bytes));
    }
    let read = |reads_at_once| {
        let listing = world.outcome(reads_at_once).0;
        let bytes = world.folder.bytes.swap(0, Ordering::SeqCst);
        (format!("{listing:?}"), bytes)
    };
    let ((alone_listing, alone), (listing, together)) = (read(1), read(8));
    assert_eq!(listing, alone_listing);
    assert!(together <= alone + 8 * 10_100, "{together} bytes");
}

#[test]
fn large_files_are_never_in_memory_together() {
    for (says_its_size, reads) in [(true, 8), (false, 16)] {
        let mut world = World::new(Limits::default());
        let mut rng = Rng(2);
        for _ in 0..8 {
            let id = rng.id();
            let bytes = world.sealed(&id, 600 * 1024);
            let size = if says_its_size { bytes.len() as u64 } else { 1 };
            world.folder.add(format!("{id}.nns"), size, Ok(bytes));
        }
        let one_by_one = format!("{:?}", world.outcome(1));
        world.folder.reads.store(0, Ordering::SeqCst);
        world.folder.most_held.store(0, Ordering::SeqCst);
        world.folder.together = (!says_its_size).then_some(8);
        let same = format!("{:?}", world.outcome(8)) == one_by_one;
        assert!(same);
        assert_eq!(world.folder.reads.load(Ordering::SeqCst), reads);
        let most_held = world.folder.most_held.load(Ordering::SeqCst);
        let most = if says_its_size {
            700 * 1024
        } else {
            8 * (512 * 1024 + 1)
        };
        assert!(most_held <= most, "{most_held} bytes");
    }
}

#[test]
fn a_folder_that_times_out_is_not_asked_for_the_rest() {
    let mut world = World::new(Limits::default());
    let mut rng = Rng(3);
    for _ in 0..100 {
        let name = format!("{}.nns", rng.id());
        world.folder.add(name, 100, Err(FolderError::TimedOut));
    }
    assert!(world.read(8, &CancelToken::new()).timed_out);
    assert!(world.folder.reads.load(Ordering::SeqCst) <= 8);
}
