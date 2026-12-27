#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation
)]

use crate::common::{START, difference};
use ardia_mobile_sync::keys::{LOCAL_SCOPE_TAG, SyncKeys};
use ardia_mobile_sync::{
    CancelToken, ChainStatus, CycleOutcome, EngineOptions, FolderEntry, FolderError, Limits,
    LocalBrowsing, LocalFile, LocalStore, LocalTabRecord, LocalVisitRecord, MemoryFolder,
    MemoryStore, SyncEngine, SyncError, SyncFolder,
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

    fn work_profile(&self, seq: u64, value: Value) {
        let op = Op {
            k: format!("prof:{}", PROFILES[1]),
            h: format_hlc(START - DAY, seq, MACS[0]),
            v: value,
        };
        self.log("app", &Rng(seq).id('w'), MACS[0], seq, vec![op]);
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
                    let mut file: Value = serde_json::from_str(&text).unwrap();
                    for op in file["ops"].as_array_mut().unwrap() {
                        op["h"].take();
                    }
                    out.push(format!("{tag} {file}"));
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
    store: Arc<MemoryStore>,
    engine: Option<SyncEngine>,
    launches: u8,
    limits: Limits,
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
        let store = Arc::new(MemoryStore::new());
        SyncEngine::prepare_fresh(store.as_ref(), device, &[]).unwrap();
        let mut phone = Phone {
            world,
            device: device.to_owned(),
            store,
            engine: None,
            launches: 0,
            limits: Limits::default(),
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
            limits: self.limits,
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
        self.try_cycle(calls, &browsing()).unwrap()
    }

    fn try_cycle(
        &mut self,
        calls: Option<u64>,
        local: &LocalBrowsing,
    ) -> Result<CycleOutcome, SyncError> {
        self.world.folder.answer_only(calls);
        let outcome = self.engine().cycle(local, false, None);
        *self.world.folder.times_out_at.lock() = None;
        outcome
    }

    fn queue_a_tab_that_expires(&mut self) -> ChainStatus {
        let sent = Some(START - 7 * DAY + 1);
        self.engine()
            .send(
                "https://old.example/",
                "Old",
                MACS[0],
                PROFILES[0],
                "old",
                sent,
            )
            .unwrap();
        let outcome = self.cycle(Some(4));
        self.now.fetch_add(60 * DAY, Ordering::SeqCst);
        outcome.status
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
        let mut state = self
            .world
            .sealed(&self.store, LocalFile::State)
            .expect("a finished cycle is saved");
        state["clock"].take();
        for scope in state["scopes"].as_object_mut().unwrap().values_mut() {
            for record in scope["records"].as_object_mut().unwrap().values_mut() {
                if record["o"][0] == self.device.as_str() {
                    record["h"].take();
                }
            }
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
            phone.cycle(None);
            world.folder.calls.load(Ordering::SeqCst)
        };
        assert!(calls > 20);
        for cut in 0..calls {
            let world = World::random(seed, &name);
            let mut phone = Phone::new(&world, &name);
            let outcome = phone.cycle(Some(cut));
            assert_eq!(outcome.status, ChainStatus::Unavailable);
            assert!(outcome.snapshot.is_none());
            let context = format!("seed {seed} cut {cut}");
            phone.settle().same_as(&expected, &context);
        }
    }
}

#[test]
fn many_cuts_with_files_coming_and_going_still_end_in_the_same_place() {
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
            if phone.cycle(Some(cut)).status == ChainStatus::Ok {
                break;
            }
            if round == 1 {
                late(&world);
            }
        }
        phone.settle().same_as(&expected, &format!("seed {seed}"));
    }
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
fn a_slow_backlog_is_read_once_over_many_short_cycles() {
    let world = backlog(60);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    let mut cycles = 1;
    while phone.cycle(Some(12)).status != ChainStatus::Ok {
        cycles += 1;
        assert!(cycles < 20, "every cycle makes progress");
    }
    assert!(cycles > 5);
    let mut reads = world.folder.reads.lock().clone();
    reads.sort();
    reads.dedup();
    assert_eq!(reads.len(), 62);
    assert_eq!(world.folder.reads.lock().len(), 62, "no file is read twice");
}

#[test]
fn a_cancelled_sync_writes_nothing_more_but_keeps_what_it_read() {
    let world = backlog(30);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    assert_eq!(phone.cycle(Some(3)).status, ChainStatus::Unavailable);
    let stored = |phone: &Phone| phone.store.raw(LocalFile::State.name());
    let before = stored(&phone);
    let token = phone.engine().cancel_token();
    *world.folder.cancels.lock() = Some((20, token));
    assert_eq!(phone.cycle(None).status, ChainStatus::Unavailable);
    *world.folder.cancels.lock() = None;
    assert_eq!(stored(&phone), before);
    assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
    assert_eq!(world.folder.reads.lock().len(), 32, "no file is read twice");
}

#[test]
fn files_already_read_count_against_the_read_limit() {
    let world = World::empty();
    for n in 0..20 {
        let op = Op {
            k: format!("zz:{n}"),
            h: format_hlc(START - DAY, n, MACS[0]),
            v: json!("x".repeat(8000)),
        };
        world.log("app", &Rng(n).id('m'), MACS[0], n + 1, vec![op]);
    }
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    phone.limits.max_read_bytes = 100_000;
    phone.engine = None;
    phone.relaunch();
    assert_eq!(phone.cycle(Some(10)).status, ChainStatus::Unavailable);
    let held = world.folder.reads.lock().len();
    assert!((5..10).contains(&held));
    let outcome = phone.cycle(None);
    assert_eq!(outcome.status, ChainStatus::Ok);
    let read = world.folder.reads.lock().len();
    assert!(read > held && read <= 12, "{read} files in one merge");
    assert_eq!(outcome.pending as usize, 20 - read);
    while phone.cycle(None).pending > 0 {}
    assert_eq!(world.folder.reads.lock().len(), 20);
}

#[test]
fn files_waiting_in_memory_never_outgrow_the_read_limit() {
    for (limit, read_again) in [(100_000, true), (1_000_000, false)] {
        let world = backlog(1);
        world.work_profile(9, json!({ "n": "Work" }));
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        phone.limits.max_read_bytes = limit;
        phone.engine = None;
        phone.relaunch();
        assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
        let large = |profile: &str, seqs: std::ops::Range<u64>| {
            for n in seqs {
                let op = Op {
                    k: format!("zz:large{n}"),
                    h: format_hlc(START - DAY, n, MACS[1]),
                    v: json!("x".repeat(8000)),
                };
                let scope = format!("p:{profile}");
                world.log(&scope, &Rng(n).id('l'), MACS[1], n, vec![op]);
            }
        };
        large(PROFILES[1], 1..9);
        assert_eq!(phone.cycle(Some(11)).status, ChainStatus::Unavailable);
        assert_eq!(phone.queue_a_tab_that_expires(), ChainStatus::Unavailable);
        large(PROFILES[0], 101..109);
        world.folder.reads.lock().clear();
        let outcome = phone.cycle(None);
        assert_eq!((outcome.status, outcome.pending), (ChainStatus::Ok, 0));
        let reads = world.folder.reads.lock().len();
        assert_eq!(reads == 16, read_again, "{reads} reads");
    }
}

#[test]
fn another_folder_starts_without_the_files_of_the_last_one() {
    let (old, new) = (backlog(30), backlog(30));
    let name = device(PHONES.fetch_add(1, Ordering::SeqCst));
    let mut phone = Phone::new(&old, &name);
    assert_eq!(phone.cycle(Some(20)).status, ChainStatus::Unavailable);
    let folder = Arc::clone(&new.folder) as Arc<dyn SyncFolder>;
    phone
        .engine()
        .change_folder(folder, "file:///other/")
        .unwrap();
    assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
    assert_eq!(new.folder.reads.lock().len(), 32);
}

#[test]
fn nothing_stays_in_memory_once_it_can_no_longer_be_merged() {
    let holds = |phone: &mut Phone| {
        let state = format!("{:?}", phone.engine());
        assert!(state.contains("held_files: "));
        !state.contains("held_files: 0")
    };
    for end in [
        "profile removed",
        "chain missing",
        "folder changed",
        "retired",
    ] {
        let world = backlog(1);
        world.work_profile(9, json!({ "n": "Work" }));
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
        for n in 1..9 {
            let op = Op {
                k: format!("zz:{n}"),
                h: format_hlc(START - DAY, n, MACS[1]),
                v: json!(n),
            };
            let scope = format!("p:{}", PROFILES[1]);
            world.log(&scope, &Rng(n).id('l'), MACS[1], n, vec![op]);
        }
        assert_eq!(phone.cycle(Some(11)).status, ChainStatus::Unavailable);
        assert!(holds(&mut phone), "{end}");
        match end {
            "profile removed" => {
                world.work_profile(10, Value::Null);
                world.folder.reads.lock().clear();
                assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
                assert_eq!(world.folder.reads.lock().len(), 1);
            }
            "chain missing" => {
                world.folder.inner.remove(world.keys.chain_tag()).unwrap();
                assert_eq!(phone.cycle(None).status, ChainStatus::Missing);
            }
            "folder changed" => {
                let folder = Arc::clone(&world.folder) as Arc<dyn SyncFolder>;
                phone
                    .engine()
                    .change_folder(folder, "file:///other/")
                    .unwrap();
            }
            _ => phone.engine().retire(),
        }
        assert!(!holds(&mut phone), "{end}");
    }
}

#[test]
fn an_unsent_tab_that_expired_does_not_keep_a_long_backlog_from_finishing() {
    for damaged in [false, true] {
        let world = backlog(3);
        let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
        assert_eq!(phone.cycle(None).status, ChainStatus::Ok);
        assert_eq!(phone.queue_a_tab_that_expires(), ChainStatus::Unavailable);
        let scope = format!("p:{}", PROFILES[0]);
        for n in 0..60u64 {
            let op = Op {
                k: format!("bm:late{n}"),
                h: format_hlc(START, n, MACS[0]),
                v: json!({ "k": "u", "p": "other", "t": "B", "u": "https://b.example/" }),
            };
            world.log(&scope, &Rng(n).id('z'), MACS[0], 100 + n, vec![op]);
        }
        if damaged {
            let path = world.path(&scope, &Rng(99).id('a'));
            world.folder.inner.put(&path, b"damaged", START, true);
        }
        phone.relaunch();
        let mut cycles = 1;
        while phone.cycle(Some(16)).status != ChainStatus::Ok {
            cycles += 1;
            assert!(cycles < 25, "the backlog finishes");
        }
        let late = |path: &&String| path.rsplit('/').next().unwrap().starts_with('z');
        let reads = world.folder.reads.lock();
        assert_eq!(reads.iter().filter(late).count(), 60);
    }
}

fn renamed() -> LocalBrowsing {
    LocalBrowsing {
        device_name: "Renamed".into(),
        ..browsing()
    }
}

#[test]
fn a_store_that_refuses_everything_for_a_while_costs_no_second_read() {
    let world = backlog(60);
    let mut phone = Phone::new(&world, &device(PHONES.fetch_add(1, Ordering::SeqCst)));
    assert_eq!(phone.cycle(Some(30)).status, ChainStatus::Unavailable);
    phone.now.fetch_add(1000, Ordering::SeqCst);
    phone
        .store
        .fail_writes(&[LocalFile::State, LocalFile::Journal, LocalFile::Snapshot]);
    for _ in 0..3 {
        assert!(phone.try_cycle(Some(20), &renamed()).is_err());
    }
    phone.store.fail_writes(&[]);
    let outcome = phone.try_cycle(None, &renamed()).unwrap();
    assert_eq!(outcome.status, ChainStatus::Ok);
    assert_eq!(world.folder.reads.lock().len(), 62, "no file is read twice");
}

#[test]
fn read_files_that_a_mac_compacts_away_are_not_merged() {
    let settle = |cut: bool| {
        let world = backlog(60);
        let mut phone = Phone::new(&world, &device(9_000_000));
        if cut {
            assert_eq!(phone.cycle(Some(45)).status, ChainStatus::Unavailable);
        }
        let mut merged = IndexMap::new();
        let scope = format!("p:{}", PROFILES[0]);
        let mut rng = Rng(60);
        let ids: Vec<String> = (0..62).map(|_| rng.id('m')).collect();
        for (n, id) in ids[2..].iter().enumerate() {
            let record = SyncRecord {
                h: format_hlc(START - DAY, n as u64, MACS[0]),
                v: json!({ "t": "Compacted", "n": 1, "vt": [START - DAY] }),
                o: (MACS[0].to_owned(), n as u64 + 1),
            };
            merged.insert(format!("h:https://site{n}.example/"), record);
            world.folder.inner.remove(&world.path(&scope, id)).unwrap();
        }
        let file = SnapshotFile {
            v: 1,
            kind: "snapshot".into(),
            device: MACS[0].into(),
            at: START - 1000,
            vv: BTreeMap::from([(MACS[0].to_owned(), 60)]),
            seen: BTreeMap::new(),
            records: merged,
        };
        world.put(&scope, &Rng(9999).id('m'), &snapshot_payload(&file));
        phone.settle()
    };
    let expected = settle(false);
    assert!(expected.state.to_string().contains("Compacted"));
    settle(true).same_as(&expected, "compacted");
}
