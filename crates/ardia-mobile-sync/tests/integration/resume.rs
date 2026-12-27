#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

use crate::common::{START, difference};
use ardia_mobile_sync::engine::SyncJournal;
use ardia_mobile_sync::keys::{LOCAL_SCOPE_TAG, SyncKeys};
use ardia_mobile_sync::{
    CancelToken, ChainStatus, CycleOutcome, EngineOptions, FolderEntry, FolderError, LocalBrowsing,
    LocalFile, LocalStore, LocalTabRecord, LocalVisitRecord, MemoryFolder, MemoryStore, StoreError,
    SyncEngine, SyncFolder,
};
use ardia_sync_merge::scope::{log_payload, snapshot_payload};
use ardia_sync_merge::{IndexMap, LogFile, Op, SnapshotFile, SyncRecord, canonical, format_hlc};
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};

const PROFILES: [&str; 2] = ["personalaaaaaaaaaaaaaaaaaa", "workaaaaaaaaaaaaaaaaaaaaaa"];
const MACS: [&str; 2] = ["macaaaaaaaaaaaaaaaaaaaaaaa", "macbbbbbbbbbbbbbbbbbbbbbbb"];
const DAY: i64 = 86_400_000;
static PHONES: AtomicU64 = AtomicU64::new(0);

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: u64) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        (z ^ (z >> 31)) % n
    }

    fn id(&mut self, prefix: char) -> String {
        let body: String = (0..25)
            .map(|_| char::from(b'a' + self.below(26) as u8))
            .collect();
        format!("{prefix}{body}")
    }
}

#[derive(Default)]
struct Slow {
    inner: MemoryFolder,
    calls: AtomicU64,
    reads: Mutex<Vec<String>>,
    times_out_at: Mutex<Option<u64>>,
    cancels: Mutex<Option<(u64, CancelToken)>>,
}

impl Slow {
    fn call(&self) -> Result<(), FolderError> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst);
        if let Some((at, token)) = self.cancels.lock().as_ref()
            && *at == call
        {
            token.cancel();
        }
        match *self.times_out_at.lock() {
            Some(at) if call >= at => Err(FolderError::TimedOut),
            _ => Ok(()),
        }
    }

    fn answer_only(&self, calls: Option<u64>) {
        self.calls.store(0, Ordering::SeqCst);
        *self.times_out_at.lock() = calls;
    }
}

impl SyncFolder for Slow {
    fn list(&self, path: &str) -> Result<Vec<FolderEntry>, FolderError> {
        self.call()?;
        self.inner.list(path)
    }
    fn read(&self, path: &str, max_bytes: u64) -> Result<Vec<u8>, FolderError> {
        self.call()?;
        self.reads.lock().push(path.to_owned());
        self.inner.read(path, max_bytes)
    }
    fn write(&self, path: &str, bytes: &[u8]) -> Result<(), FolderError> {
        self.call()?;
        self.inner.write(path, bytes)
    }
    fn create_directory(&self, path: &str) -> Result<(), FolderError> {
        self.call()?;
        self.inner.create_directory(path)
    }
    fn remove(&self, _: &str) -> Result<(), FolderError> {
        panic!("the phone never removes a file")
    }
}

struct Disk {
    inner: MemoryStore,
    room: AtomicU64,
    longest_journal: AtomicU64,
}

impl Disk {
    fn new() -> Disk {
        Disk {
            inner: MemoryStore::new(),
            room: AtomicU64::new(u64::MAX),
            longest_journal: AtomicU64::new(u64::MAX),
        }
    }

    fn used(&self) -> u64 {
        let sizes = self.names().into_iter().filter_map(|n| self.raw(&n));
        sizes.map(|b| b.len() as u64).sum()
    }
}

impl std::ops::Deref for Disk {
    type Target = MemoryStore;
    fn deref(&self) -> &MemoryStore {
        &self.inner
    }
}

impl LocalStore for Disk {
    fn read(&self, file: LocalFile) -> Result<Option<Vec<u8>>, StoreError> {
        self.inner.read(file)
    }
    fn write(&self, file: LocalFile, bytes: &[u8]) -> Result<(), StoreError> {
        let size = bytes.len() as u64;
        let long = file == LocalFile::Journal && size > self.longest_journal.load(Ordering::SeqCst);
        if long || size > self.room.load(Ordering::SeqCst).saturating_sub(self.used()) {
            return Err(StoreError::Io("disk full".into()));
        }
        self.inner.write(file, bytes)
    }
    fn remove(&self, file: LocalFile) -> Result<(), StoreError> {
        self.inner.remove(file)
    }
    fn set_aside(&self, file: LocalFile, reason: &str) -> Result<(), StoreError> {
        self.inner.set_aside(file, reason)
    }
}

struct World {
    folder: Arc<Slow>,
    keys: SyncKeys,
    entropy: Vec<u8>,
}

impl World {
    fn empty() -> World {
        let entropy = vec![7; 32];
        World {
            folder: Arc::default(),
            keys: SyncKeys::from_entropy(&entropy).unwrap(),
            entropy,
        }
    }

    fn path(&self, scope: &str, id: &str) -> String {
        format!(
            "{}/{}/{id}.nns",
            self.keys.chain_tag(),
            self.keys.scope_tag(scope)
        )
    }

    fn put(&self, scope: &str, id: &str, payload: &str) {
        let sealed = self
            .keys
            .seal(payload.as_bytes(), &self.keys.scope_tag(scope), id)
            .unwrap();
        self.folder
            .inner
            .put(&self.path(scope, id), &sealed, START, true);
    }

    fn log(&self, scope: &str, id: &str, device: &str, seq: u64, ops: Vec<Op>) {
        let file = LogFile {
            v: 1,
            kind: "log".into(),
            device: device.into(),
            seq,
            at: START - 1000,
            ops,
        };
        self.put(scope, id, &log_payload(&file));
    }

    fn random(seed: u64, phone: &str) -> World {
        let world = World::empty();
        let mut rng = Rng(seed);
        let mut app = vec![
            (
                format!("dev:{}", MACS[0]),
                json!({ "n": "Mac", "k": "mac", "f": ["send"] }),
            ),
            (
                format!("prof:{}", PROFILES[0]),
                json!({ "n": "Personal", "d": true }),
            ),
            (format!("prof:{}", PROFILES[1]), json!({ "n": "Work" })),
        ];
        app.extend((0..3).map(|n| (format!("zz:{n}"), json!(n))));
        for (n, (k, v)) in app.into_iter().enumerate() {
            let h = format_hlc(START - DAY, n as u64, MACS[0]);
            world.log(
                "app",
                &rng.id('m'),
                MACS[0],
                n as u64 + 1,
                vec![Op { k, h, v }],
            );
        }
        for profile in PROFILES {
            world.random_scope(&format!("p:{profile}"), phone, &mut rng);
        }
        world
    }

    fn random_scope(&self, scope: &str, phone: &str, rng: &mut Rng) {
        let mut merged: IndexMap<String, SyncRecord> = IndexMap::new();
        let mut vv = BTreeMap::new();
        let logs = 5 + rng.below(6);
        let snapshot_after = rng.below(logs);
        for n in 0..logs {
            let device = MACS[rng.below(2) as usize];
            let seq = vv.get(device).copied().unwrap_or(0) + 1;
            vv.insert(device.to_owned(), seq);
            let mut ops = Vec::new();
            for counter in 0..=rng.below(4) {
                let wall = START - DAY * (1 + rng.below(110).cast_signed());
                let h = format_hlc(wall, n * 10 + counter, device);
                let (k, v) = random_op(rng, wall, phone);
                ops.push(Op { k, h, v });
            }
            for op in &ops {
                if merged.get(&op.k).is_none_or(|r| r.h < op.h) {
                    let record = SyncRecord {
                        h: op.h.clone(),
                        v: op.v.clone(),
                        o: (device.to_owned(), seq),
                    };
                    merged.insert(op.k.clone(), record);
                }
            }
            self.log(scope, &rng.id('m'), device, seq, ops.clone());
            if rng.below(4) == 0 {
                self.log(scope, &rng.id('m'), device, seq, ops);
            }
            if n == snapshot_after {
                let mut records = merged.clone();
                records.retain(|k, r| {
                    let old = ardia_sync_merge::hlc_wall(&r.h) < START - 45 * DAY;
                    !(old && (r.v.is_null() || k.starts_with("h:")))
                });
                let file = SnapshotFile {
                    v: 1,
                    kind: "snapshot".into(),
                    device: MACS[0].into(),
                    at: START - 1000,
                    vv: vv.clone(),
                    seen: BTreeMap::new(),
                    records,
                };
                self.put(scope, &rng.id('m'), &snapshot_payload(&file));
            }
        }
        if rng.below(3) == 0 {
            let path = self.path(scope, &rng.id('m'));
            self.folder.inner.put(&path, b"damaged", START, true);
        }
        if rng.below(3) == 0 {
            let path = self.path(scope, &rng.id('m'));
            self.folder.inner.put(&path, b"", START, false);
        }
    }

    fn sealed(&self, store: &MemoryStore, file: LocalFile) -> Option<Value> {
        let sealed = store.raw(file.name())?;
        let plain = self
            .keys
            .open(&sealed, LOCAL_SCOPE_TAG, file.seal_id())
            .unwrap();
        Some(serde_json::from_slice(&plain).unwrap())
    }

    fn unmerged(&self, store: &MemoryStore) -> usize {
        self.unmerged_scopes(store).values().sum()
    }

    fn unmerged_scopes(&self, store: &MemoryStore) -> BTreeMap<String, usize> {
        let journal = self.sealed(store, LocalFile::Journal);
        let journal = journal.map_or_else(SyncJournal::default, |journal| {
            serde_json::from_value(journal).unwrap()
        });
        let held = journal.unmerged.into_iter();
        held.map(|(scope, files)| (scope, files.len())).collect()
    }

    fn published(&self, phone: &str) -> Vec<String> {
        let mut out = Vec::new();
        for path in self.folder.inner.files() {
            let mut parts = path.split('/').skip(1);
            let (tag, name) = (parts.next().unwrap(), parts.next().unwrap());
            let bytes = self.folder.inner.file(&path).unwrap();
            let id = name.trim_end_matches(".nns");
            if let Ok(plain) = self.keys.open(&bytes, tag, id) {
                let text = String::from_utf8(plain.to_vec()).unwrap();
                if text.contains(&format!("\"device\":\"{phone}\"")) {
                    out.push(format!("{tag} {text}"));
                }
            }
        }
        out.sort();
        out
    }
}

fn random_op(rng: &mut Rng, wall: i64, phone: &str) -> (String, Value) {
    let n = rng.below(5);
    let gone = rng.below(3) == 0;
    let (key, value) = match rng.below(4) {
        0 | 1 => (
            format!("h:https://site{n}.example/"),
            json!({ "t": format!("Site {n}"), "n": 1, "vt": [wall] }),
        ),
        2 => (
            format!("bm:bookmark{n}"),
            json!({ "k": "u", "p": "other", "t": "B", "u": format!("https://b{n}.example/"), "a": wall, "pos": format!("a{n}") }),
        ),
        _ => (
            format!("send:sent{n}"),
            json!({ "u": format!("https://s{n}.example/"), "t": "S", "to": phone, "from": MACS[0], "at": wall }),
        ),
    };
    (key, if gone { Value::Null } else { value })
}

struct Phone<'a> {
    world: &'a World,
    device: String,
    store: Arc<Disk>,
    engine: Option<SyncEngine>,
    launches: u8,
    now: Arc<AtomicI64>,
}

fn device(n: u64) -> String {
    let letters: String = format!("{n:0>10}")
        .bytes()
        .map(|b| char::from(b - b'0' + b'a'))
        .collect();
    format!("resume{letters}aaaaaaaaaa")
}

impl<'a> Phone<'a> {
    fn new(world: &'a World, device: &str) -> Phone<'a> {
        let store = Arc::new(Disk::new());
        SyncEngine::prepare_fresh(store.as_ref(), device, &[]).unwrap();
        let mut phone = Phone {
            world,
            device: device.to_owned(),
            store,
            engine: None,
            launches: 0,
            now: Arc::new(AtomicI64::new(START)),
        };
        phone.relaunch();
        phone
    }

    fn relaunch(&mut self) {
        self.engine = None;
        self.launches += 1;
        let ids = Mutex::new(Rng(u64::from(self.launches)));
        let now = Arc::clone(&self.now);
        let options = EngineOptions {
            now: Arc::new(move || now.load(Ordering::SeqCst)),
            file_ids: Arc::new(move || Ok(ids.lock().id('p'))),
            ..EngineOptions::default()
        };
        self.engine = Some(
            SyncEngine::new(
                &self.device,
                &self.world.entropy,
                Arc::clone(&self.world.folder) as Arc<dyn SyncFolder>,
                "file:///sync/",
                Arc::clone(&self.store) as Arc<dyn LocalStore>,
                options,
            )
            .unwrap(),
        );
    }

    fn engine(&mut self) -> &mut SyncEngine {
        self.engine.as_mut().unwrap()
    }

    fn cycle(&mut self, calls: Option<u64>) -> CycleOutcome {
        self.world.folder.answer_only(calls);
        let outcome = self.engine().cycle(&browsing(), false, None).unwrap();
        self.world.folder.answer_only(None);
        outcome
    }

    fn settle(&mut self) -> Settled {
        self.engine().forget_view();
        let mut last = self.cycle(None);
        let mut snapshot = last.snapshot.take();
        while last.published > 0 {
            last = self.cycle(None);
            snapshot = last.snapshot.take().or(snapshot);
        }
        assert_eq!(last.status, ChainStatus::Ok);
        assert_eq!(self.world.unmerged(&self.store), 0);
        let mut state = self
            .world
            .sealed(&self.store, LocalFile::State)
            .expect("a finished cycle is saved");
        for scope in state["scopes"].as_object_mut().unwrap().values_mut() {
            let files = scope["files"].as_object_mut().unwrap();
            files.retain(|_, f| f["d"] != self.device.as_str());
        }
        Settled {
            state,
            view: canonical(&serde_json::to_value(snapshot.map(|s| s.view)).unwrap()),
            received: last.received.iter().map(|t| t.key.clone()).collect(),
            removed: format!("{:?}", last.history_removed),
            due: last.visits_due,
            published: self.world.published(&self.device),
        }
    }
}

impl Settled {
    fn same_as(&self, expected: &Settled, context: &str) {
        let differs = difference(&self.state, &expected.state, "state");
        assert_eq!(differs, None, "{context}");
        assert_eq!(self, expected, "{context}");
    }
}

#[derive(Debug, PartialEq)]
struct Settled {
    state: Value,
    view: String,
    received: Vec<String>,
    removed: String,
    due: Vec<String>,
    published: Vec<String>,
}

fn browsing() -> LocalBrowsing {
    LocalBrowsing {
        device_name: "iPhone".into(),
        tabs: Some(vec![LocalTabRecord {
            url: "https://example.com/a".into(),
            title: "A".into(),
            last_active_ms: START - 1000,
            profile_sync_id: None,
        }]),
        visits: Some(
            (0..6)
                .map(|n| LocalVisitRecord {
                    url: format!("https://site{n}.example/"),
                    title: format!("Mine {n}"),
                    visited_at_ms: vec![START - 5000 - n, START - DAY * (n * 9 + 1)],
                    profile_sync_id: Some(PROFILES[usize::from(n % 2 == 1)].into()),
                })
                .collect(),
        ),
        fetched_due: Vec::new(),
    }
}

#[test]
fn a_sync_cut_off_at_any_call_ends_exactly_where_an_uninterrupted_one_does() {
    for seed in 0..24 {
        let name = device(PHONES.fetch_add(1, Ordering::SeqCst));
        let world = World::random(seed, &name);
        let expected = Phone::new(&world, &name).settle();
        let calls = {
            let world = World::random(seed, &name);
            let mut phone = Phone::new(&world, &name);
            world.folder.answer_only(None);
            phone.engine().cycle(&browsing(), false, None).unwrap();
            world.folder.calls.load(Ordering::SeqCst)
        };
        assert!(calls > 20);
        for cut in 0..calls {
            for mode in 0..5 {
                let world = World::random(seed, &name);
                let mut phone = Phone::new(&world, &name);
                match mode {
                    2 => phone.store.fail_writes(&[LocalFile::State]),
                    3 => phone.store.fail_writes(&[LocalFile::Journal]),
                    4 => phone.store.longest_journal.store(4096, Ordering::SeqCst),
                    _ => {}
                }
                world.folder.answer_only(Some(cut));
                let outcome = phone.engine().cycle(&browsing(), false, None);
                if let Ok(outcome) = outcome {
                    assert_eq!(outcome.status, ChainStatus::Unavailable);
                    assert!(outcome.snapshot.is_none());
                }
                phone.store.fail_writes(&[]);
                if mode > 0 {
                    phone.relaunch();
                }
                let mut settled = phone.settle();
                if mode > 1 {
                    settled.published.dedup();
                }
                settled.same_as(&expected, &format!("seed {seed} cut {cut} mode {mode}"));
            }
        }
    }
}

fn many_cuts(journal_refused: bool, check: impl Fn(Settled, Settled, &str)) {
    for seed in 100..160 {
        let name = device(PHONES.fetch_add(1, Ordering::SeqCst));
        let late = |world: &World| {
            let gone = world.path("app", &Rng(seed).id('m'));
            world.folder.inner.remove(&gone).unwrap();
            for (n, scope) in ["app", "p:personalaaaaaaaaaaaaaaaaaa"].iter().enumerate() {
                let op = Op {
                    k: format!("zz:late{n}"),
                    h: format_hlc(START - 500, 0, MACS[1]),
                    v: json!(seed),
                };
                let id = Rng(seed + 1000).id('a');
                world.log(scope, &id, "latemacaaaaaaaaaaaaaaaaaaa", 1, vec![op]);
            }
        };
        let world = World::random(seed, &name);
        late(&world);
        let expected = Phone::new(&world, &name).settle();

        let world = World::random(seed, &name);
        let mut rng = Rng(seed + 2000);
        let mut phone = Phone::new(&world, &name);
        for round in 0..12 {
            let cut = if round < 2 { 6 } else { 4 + rng.below(20) };
            match rng.below(6) {
                _ if !journal_refused => {}
                0 => phone.store.fail_writes(&[LocalFile::Journal]),
                1 => phone.store.longest_journal.store(4096, Ordering::SeqCst),
                _ => {}
            }
            world.folder.answer_only(Some(cut));
            let outcome = phone.engine().cycle(&browsing(), false, None);
            phone.store.fail_writes(&[]);
            phone
                .store
                .longest_journal
                .store(u64::MAX, Ordering::SeqCst);
            if outcome.is_ok_and(|o| o.status == ChainStatus::Ok) {
                break;
            }
            if rng.below(2) == 0 {
                phone.relaunch();
            }
            if round == 1 {
                late(&world);
            }
        }
        check(phone.settle(), expected, &format!("seed {seed}"));
    }
}

#[test]
fn many_cuts_with_files_coming_and_going_still_end_in_the_same_place() {
    many_cuts(false, |settled, expected, seed| {
        settled.same_as(&expected, seed);
    });
}

#[test]
fn many_cuts_with_a_refused_journal_still_end_with_the_same_data() {
    let data = |settled: Settled| {
        let scopes = settled.state["scopes"].as_object().unwrap();
        let values: BTreeMap<_, _> = scopes
            .iter()
            .flat_map(|(scope, s)| {
                let records = s["records"].as_object().unwrap().iter();
                records.map(move |(k, r)| (format!("{scope} {k}"), r["v"].to_string()))
            })
            .collect();
        (
            values,
            settled.view,
            settled.received,
            settled.removed,
            settled.due,
        )
    };
    many_cuts(true, |settled, expected, seed| {
        assert_eq!(data(settled), data(expected), "{seed}");
    });
}

fn backlog(files: usize) -> World {
    let world = World::empty();
    let prof = json!({ "n": "Personal", "d": true });
    let mut rng = Rng(files as u64);
    for (n, (k, v)) in [
        (format!("prof:{}", PROFILES[0]), prof),
        ("zz:0".to_owned(), json!(0)),
    ]
    .into_iter()
    .enumerate()
    {
        let h = format_hlc(START - DAY, n as u64, MACS[0]);
        world.log(
            "app",
            &rng.id('m'),
            MACS[0],
            n as u64 + 1,
            vec![Op { k, h, v }],
        );
    }
    for n in 0..files {
        let op = Op {
            k: format!("h:https://site{n}.example/"),
            h: format_hlc(START - DAY, n as u64, MACS[0]),
            v: json!({ "t": "Site", "n": 1, "vt": [START - DAY] }),
        };
        let scope = format!("p:{}", PROFILES[0]);
        world.log(&scope, &rng.id('m'), MACS[0], n as u64 + 1, vec![op]);
    }
    world
}

#[test]
fn a_slow_backlog_is_read_once_over_many_short_cycles_and_relaunches() {
    let world = backlog(60);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    let mut cycles = 0;
    while phone.cycle(Some(12)).status != ChainStatus::Ok {
        cycles += 1;
        assert!(cycles < 20, "every cycle makes progress");
        if cycles > 1 {
            assert!(world.unmerged(&phone.store) > 0);
        }
        phone
            .engine()
            .acknowledge_removals(&[ardia_mobile_sync::HistoryRemoval {
                profile_sync_id: Some("none".into()),
                urls: Vec::new(),
                includes_unassigned: false,
            }])
            .unwrap();
        phone.relaunch();
    }
    let reads = world.folder.reads.lock().clone();
    let mut unique = reads.clone();
    unique.sort();
    unique.dedup();
    assert_eq!(
        (reads.len(), unique.len()),
        (62, 62),
        "no file is read twice"
    );
    assert_eq!(world.unmerged(&phone.store), 0);
}

#[test]
fn a_cancelled_sync_writes_nothing_more_but_keeps_what_it_read_while_the_app_runs() {
    let world = backlog(30);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    assert_eq!(phone.cycle(Some(3)).status, ChainStatus::Unavailable);
    let before = |phone: &Phone| phone.store.raw(LocalFile::State.name());
    let state = before(&phone);
    let token = phone.engine().cancel_token();
    *world.folder.cancels.lock() = Some((20, token));
    assert_eq!(phone.cycle(None).status, ChainStatus::Unavailable);
    *world.folder.cancels.lock() = None;
    assert_eq!(before(&phone), state);
    assert_eq!(world.unmerged(&phone.store), 0);
    assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
    assert_eq!(world.folder.reads.lock().len(), 32, "no file is read twice");
}

#[test]
fn stopping_on_a_slow_folder_keeps_no_read_files_and_forgetting_removes_them() {
    let world = backlog(30);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    phone.cycle(Some(20));
    let held = world.unmerged(&phone.store);
    assert!(held > 0);
    world.folder.answer_only(Some(15));
    assert!(!phone.engine().stop(&browsing(), None).unwrap());
    assert_eq!(world.unmerged(&phone.store), held);
    world.folder.answer_only(None);
    phone.relaunch();
    phone.engine().forget();
    assert_eq!(phone.store.names(), Vec::<String>::new());
}

#[test]
fn an_unsent_tab_that_expired_does_not_keep_a_long_backlog_from_finishing() {
    let world = backlog(3);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
    phone
        .engine()
        .send(
            "https://old.example/",
            "Old",
            MACS[0],
            PROFILES[0],
            "old",
            Some(START - 7 * DAY + 1),
        )
        .unwrap();
    phone.now.store(START, Ordering::SeqCst);
    assert_eq!(phone.cycle(Some(5)).status, ChainStatus::Unavailable);
    phone.now.store(START + 60 * DAY, Ordering::SeqCst);
    for n in 0..60u64 {
        let op = Op {
            k: format!("bm:late{n}"),
            h: format_hlc(START, n, MACS[0]),
            v: json!({ "k": "u", "p": "other", "t": "B", "u": "https://b.example/" }),
        };
        let scope = format!("p:{}", PROFILES[0]);
        world.log(&scope, &Rng(n).id('z'), MACS[0], 100 + n, vec![op]);
    }
    phone.relaunch();
    let mut cycles = 0;
    loop {
        cycles += 1;
        assert!(cycles < 25, "the backlog finishes");
        world.folder.answer_only(Some(16));
        let outcome = phone.engine().cycle(&browsing(), false, None);
        if outcome.is_ok_and(|o| o.status == ChainStatus::Ok) {
            break;
        }
    }
}

fn renamed() -> LocalBrowsing {
    LocalBrowsing {
        device_name: "Renamed".into(),
        ..browsing()
    }
}

#[test]
fn a_phone_with_no_room_for_the_read_files_still_syncs() {
    for relaunch in [false, true] {
        for fits_at_first in [false, true] {
            let world = backlog(60);
            let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
            let limit = |phone: &Phone| phone.store.longest_journal.store(4096, Ordering::SeqCst);
            if !fits_at_first {
                limit(&phone);
            }
            assert_eq!(phone.cycle(Some(50)).status, ChainStatus::Unavailable);
            assert_eq!(world.unmerged(&phone.store) > 0, fits_at_first);
            limit(&phone);
            if relaunch {
                phone.relaunch();
            }
            let outcome = phone.engine().cycle(&renamed(), false, None).unwrap();
            assert_eq!(outcome.status, ChainStatus::Ok);
            assert_eq!(world.unmerged(&phone.store), 0);
            let reads = world.folder.reads.lock().len();
            assert_eq!(reads == 62, fits_at_first || !relaunch, "{reads} reads");
        }
    }
}

#[test]
fn read_files_give_way_when_the_phone_needs_their_room() {
    let size = |phone: &Phone, file: LocalFile| phone.store.raw(file.name()).unwrap().len() as u64;
    let state = {
        let world = backlog(60);
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        phone.cycle(None);
        size(&phone, LocalFile::State)
    };
    let nothing_to_send = LocalBrowsing {
        device_name: "iPhone".into(),
        ..LocalBrowsing::default()
    };
    for relaunch in [false, true] {
        for local in [&renamed(), &nothing_to_send] {
            let world = backlog(60);
            let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
            phone.cycle(Some(60));
            assert!(world.unmerged(&phone.store) > 40);
            let room = phone.store.used() + state - size(&phone, LocalFile::Journal) / 2;
            phone.store.room.store(room, Ordering::SeqCst);
            if relaunch {
                phone.relaunch();
            }
            let outcome = phone.engine().cycle(local, false, None).unwrap();
            assert_eq!(outcome.status, ChainStatus::Ok);
            assert_eq!(world.unmerged(&phone.store), 0);
            let saved = world.sealed(&phone.store, LocalFile::State).unwrap();
            assert!(saved["scopes"].to_string().contains("site59"));
            assert_eq!(world.folder.reads.lock().len(), 62, "no file is read twice");
        }
    }
}

#[test]
fn a_store_that_refuses_everything_for_a_while_costs_no_second_read() {
    let world = backlog(60);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    phone.cycle(Some(30));
    phone
        .store
        .fail_writes(&[LocalFile::State, LocalFile::Journal, LocalFile::Snapshot]);
    for _ in 0..3 {
        world.folder.answer_only(Some(20));
        let outcome = phone.engine().cycle(&renamed(), false, None);
        assert!(outcome.is_err());
    }
    phone.store.fail_writes(&[]);
    world.folder.answer_only(Some(20));
    let outcome = phone.engine().cycle(&renamed(), false, None).unwrap();
    assert_eq!(outcome.status, ChainStatus::Unavailable);
    assert!(world.unmerged(&phone.store) > 19);
    phone.relaunch();
    assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
    assert_eq!(world.folder.reads.lock().len(), 62, "no file is read twice");
}

#[test]
fn read_files_that_left_the_folder_are_dropped() {
    let world = backlog(5);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    let scope = format!("p:{}", PROFILES[0]);
    for round in 0..20u64 {
        let ids = (0..40).map(|n| Rng(round * 100 + n).id('a'));
        for (n, id) in ids.enumerate() {
            let seq = round * 40 + n as u64 + 1;
            let op = Op {
                k: format!("bm:r{seq}"),
                h: format_hlc(START - DAY, seq, MACS[1]),
                v: json!({ "k": "u" }),
            };
            world.log(&scope, &id, MACS[1], seq, vec![op]);
        }
        assert_eq!(phone.cycle(Some(18)).status, ChainStatus::Unavailable);
        assert!((1..=45).contains(&world.unmerged(&phone.store)));
        for n in 0..40 {
            let path = world.path(&scope, &Rng(round * 100 + n).id('a'));
            world.folder.inner.remove(&path).unwrap();
        }
    }
}

#[test]
fn a_scope_leaves_the_journal_once_its_merge_is_saved_and_not_before() {
    for state_fails in [false, true] {
        let world = backlog(30);
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        phone.cycle(Some(6));
        let scopes = |phone: &Phone| world.unmerged_scopes(&phone.store);
        assert!(scopes(&phone).keys().eq(["app"]));
        if state_fails {
            phone.store.fail_writes(&[LocalFile::State]);
        }
        assert_eq!(phone.cycle(Some(20)).status, ChainStatus::Unavailable);
        assert_eq!(scopes(&phone).contains_key("app"), state_fails);
        assert!(scopes(&phone).contains_key(&format!("p:{}", PROFILES[0])));
        phone.store.fail_writes(&[]);
        phone.relaunch();
        assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
        let reads = world.folder.reads.lock();
        let theirs = reads
            .iter()
            .filter(|p| p.rsplit('/').next().unwrap().starts_with('m'));
        assert_eq!(theirs.count(), 32 + usize::from(state_fails));
    }
}

#[test]
fn read_files_that_a_mac_compacts_away_free_their_room() {
    let quiet = LocalBrowsing {
        device_name: "iPhone".into(),
        ..LocalBrowsing::default()
    };
    let scope = format!("p:{}", PROFILES[0]);
    let mark = |n: u64| Op {
        k: format!("bm:n{n}"),
        h: format_hlc(START - 5000, n, MACS[0]),
        v: json!({ "k": "u", "p": "other", "t": "x".repeat(300), "u": "https://b.example/", "a": 1, "pos": "a" }),
    };
    let run = |cut: bool, room: Option<u64>| {
        let world = backlog(60);
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        phone.engine().cycle(&quiet, false, None).unwrap();
        for n in 0..60 {
            let id = Rng(n).id('a');
            world.log(&scope, &id, MACS[0], 100 + n, vec![mark(n)]);
        }
        if cut {
            world.folder.answer_only(Some(45));
            let outcome = phone.engine().cycle(&quiet, false, None).unwrap();
            assert_eq!(outcome.status, ChainStatus::Unavailable);
            assert!(world.unmerged(&phone.store) > 30);
            world.folder.answer_only(None);
        }
        let mut records = IndexMap::new();
        for n in 0..60 {
            let Op { k, h, v } = mark(n);
            let o = (MACS[0].to_owned(), 100 + n);
            records.insert(k, SyncRecord { h, v, o });
            let path = world.path(&scope, &Rng(n).id('a'));
            world.folder.inner.remove(&path).unwrap();
        }
        let file = SnapshotFile {
            v: 1,
            kind: "snapshot".into(),
            device: MACS[0].into(),
            at: START - 1000,
            vv: BTreeMap::from([(MACS[0].to_owned(), 159)]),
            seen: BTreeMap::new(),
            records,
        };
        world.put(&scope, &Rng(9999).id('m'), &snapshot_payload(&file));
        if let Some(state) = room {
            let journal = phone.store.raw(LocalFile::Journal.name()).unwrap().len() as u64;
            let room = phone.store.used() + state - journal / 2;
            phone.store.room.store(room, Ordering::SeqCst);
            phone.relaunch();
        }
        let outcome = phone.engine().cycle(&quiet, false, None).unwrap();
        assert_eq!(outcome.status, ChainStatus::Ok);
        assert_eq!(world.unmerged(&phone.store), 0);
        let saved = world.sealed(&phone.store, LocalFile::State).unwrap();
        assert!(saved["scopes"].to_string().contains("bm:n59"));
        phone.store.raw(LocalFile::State.name()).unwrap().len() as u64
    };
    let state = run(false, None);
    run(true, None);
    run(true, Some(state));
}
