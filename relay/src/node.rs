//! A Veilid node that the relay runs for the people who have an account on
//! it, so that their phones do not have to.
//!
//! A phone that uses a personal relay never joins the Veilid network. It
//! sends each operation it would have done itself (open a record, read or
//! write a value, call a route) to the relay, which does it on this node and
//! sends the answer back. What the network sends to the node (a changed
//! value, a call over a route) goes to the phone over a connection it keeps
//! open, and while the phone is away the node remembers which records
//! changed.
//!
//! The node is handed record keys and writer keys, never identity keys: it
//! can see everything a record holds under Veilid's own encryption, and
//! nothing that Kast sealed before writing it. See SECURITY.md.
//!
//! Several accounts share the one node, and Veilid keeps a record once
//! however many of them opened it: one writer, one encryption key and one
//! watch for all. What keeps the accounts apart is therefore kept here:
//!
//! - a value is written only as a writer the account itself gave when it
//!   opened the record, named with the write, and never as whichever writer
//!   the node's record happens to carry;
//! - a record is held under one key by everybody. An account that comes with
//!   another encryption key for a record somebody holds is refused, since
//!   opening it would change the key under the others;
//! - the writer the node's record carries (it signs the watch) is that of an
//!   account that holds the record, and is replaced only when that account
//!   lets go;
//! - a record is closed when the last account lets go, the watch covers what
//!   all of them asked for, and a call over a route can be answered only by
//!   the account the route belongs to.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::Path;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use data_encoding::BASE64URL_NOPAD;
use serde_json::{json, Value};
use veilid_core::*;

use crate::hold;

/// Messages waiting for a phone that reads slowly, before it is dropped
const QUEUE: usize = 512;
/// How often the records a phone watches are checked against the network,
/// while it is connected or left not long ago
const POLL: Duration = Duration::from_secs(60);
/// The same, for a phone that has been away a while
const POLL_AWAY: Duration = Duration::from_secs(300);
/// How long after leaving a phone still counts as "not long ago"
const RECENT: Duration = Duration::from_secs(3600);
/// What a route call gets for an answer while the phone is away. The app
/// takes it to mean: held for them, not read.
pub const HELD: &[u8] = b"held";
/// How long a phone has to answer a call over its route before the node
/// answers for it. A phone answers at once; one that does not is gone.
const ANSWER: Duration = Duration::from_secs(4);
/// Dead routes of other people remembered for a phone that is away
const MAX_MISSED: usize = 256;
/// Routes of other people an account is remembered to have imported, so
/// that it is told when one of them dies, and only of those
const MAX_IMPORTED: usize = 1024;

/// Something Veilid does, and its result
pub type Doing<'a, T> = Pin<Box<dyn Future<Output = VeilidAPIResult<T>> + Send + 'a>>;

/// What the node asks of Veilid. The rules about which account may do what
/// are `Node`'s; this is the network behind them, which the tests replace.
/// Results that go to the phone as they are come as JSON.
pub trait Veilid: Send + Sync + 'static {
    /// Open a record, or open it again with another writer and encryption
    /// key. Gives its descriptor.
    fn open(&self, key: RecordKey, writer: Option<KeyPair>) -> Doing<'_, Value>;
    fn create(&self, kind: u32, schema: DHTSchema, owner: Option<KeyPair>) -> Doing<'_, Value>;
    fn close(&self, key: RecordKey) -> Doing<'_, ()>;
    fn delete(&self, key: RecordKey) -> Doing<'_, ()>;
    fn get(&self, key: RecordKey, subkey: ValueSubkey, force: bool) -> Doing<'_, Value>;
    /// Write a value as `writer`. There is no writing without one: the
    /// writer a record was last opened with may be another account's.
    fn set(
        &self,
        key: RecordKey,
        subkey: ValueSubkey,
        data: Vec<u8>,
        writer: KeyPair,
    ) -> Doing<'_, Value>;
    fn watch(&self, key: RecordKey, subkeys: Option<ValueSubkeyRangeSet>) -> Doing<'_, bool>;
    /// The record's report, comparing what the node holds with the network
    fn inspect(&self, key: RecordKey, subkeys: Option<ValueSubkeyRangeSet>) -> Doing<'_, Value>;
    fn flush(&self, key: RecordKey, timeout: Option<Duration>) -> Doing<'_, bool>;
    /// A new route to this node: its id, and what the phone is given
    fn route_new(&self) -> Doing<'_, (String, Value)>;
    fn route_release(&self, route: RouteId) -> VeilidAPIResult<()>;
    fn route_import(&self, blob: Vec<u8>) -> VeilidAPIResult<RouteId>;
    fn call(&self, target: Target, message: Vec<u8>) -> Doing<'_, Vec<u8>>;
    fn reply(&self, call: u64, message: Vec<u8>) -> Doing<'_, ()>;
}

/// Veilid itself
struct Live {
    api: VeilidAPI,
    rc: RoutingContext,
}

impl Veilid for Live {
    fn open(&self, key: RecordKey, writer: Option<KeyPair>) -> Doing<'_, Value> {
        Box::pin(async move { out(self.rc.open_dht_record(key, writer, None).await?) })
    }

    fn create(&self, kind: u32, schema: DHTSchema, owner: Option<KeyPair>) -> Doing<'_, Value> {
        Box::pin(async move {
            out(self.rc.create_dht_record(CryptoKind::from(kind), schema, owner).await?)
        })
    }

    fn close(&self, key: RecordKey) -> Doing<'_, ()> {
        Box::pin(self.rc.close_dht_record(key))
    }

    fn delete(&self, key: RecordKey) -> Doing<'_, ()> {
        Box::pin(self.rc.delete_dht_record(key))
    }

    fn get(&self, key: RecordKey, subkey: ValueSubkey, force: bool) -> Doing<'_, Value> {
        Box::pin(async move { out(self.rc.get_dht_value(key, subkey, force).await?) })
    }

    fn set(
        &self,
        key: RecordKey,
        subkey: ValueSubkey,
        data: Vec<u8>,
        writer: KeyPair,
    ) -> Doing<'_, Value> {
        Box::pin(async move {
            let options = SetDHTValueOptions { writer: Some(writer), ..Default::default() };
            out(self.rc.set_dht_value(key, subkey, data, Some(options)).await?)
        })
    }

    fn watch(&self, key: RecordKey, subkeys: Option<ValueSubkeyRangeSet>) -> Doing<'_, bool> {
        Box::pin(self.rc.watch_dht_values(key, subkeys, None, None))
    }

    fn inspect(&self, key: RecordKey, subkeys: Option<ValueSubkeyRangeSet>) -> Doing<'_, Value> {
        Box::pin(async move {
            out(self.rc.inspect_dht_record(key, subkeys, DHTReportScope::SyncGet).await?)
        })
    }

    fn flush(&self, key: RecordKey, timeout: Option<Duration>) -> Doing<'_, bool> {
        Box::pin(self.rc.flush_dht_record(key, timeout))
    }

    fn route_new(&self) -> Doing<'_, (String, Value)> {
        Box::pin(async move {
            let blob = self.api.new_private_route().await?;
            Ok((blob.route_id.to_string(), out(blob)?))
        })
    }

    fn route_release(&self, route: RouteId) -> VeilidAPIResult<()> {
        self.api.release_private_route(route)
    }

    fn route_import(&self, blob: Vec<u8>) -> VeilidAPIResult<RouteId> {
        self.api.import_remote_private_route(blob)
    }

    fn call(&self, target: Target, message: Vec<u8>) -> Doing<'_, Vec<u8>> {
        Box::pin(self.rc.app_call(target, message))
    }

    fn reply(&self, call: u64, message: Vec<u8>) -> Doing<'_, ()> {
        Box::pin(self.api.app_call_reply(OperationId::new(call), message))
    }
}

/// One record a phone opened through the node
struct Record {
    key: RecordKey,
    /// Who the phone writes as. Given with every write, because two accounts
    /// may hold the same record with different writers.
    writer: Option<KeyPair>,
    /// The subkeys the phone watches, as it gave them; `None` when it does
    /// not watch the record
    watch: Option<Option<ValueSubkeyRangeSet>>,
    /// The newest sequence number the phone was told about, per subkey
    told: HashMap<u64, u64>,
}

#[derive(Default)]
struct Account {
    /// The phone's listening connection: which one it is, and its queue
    down: Option<(u64, SyncSender<String>)>,
    /// When the phone was last connected
    seen: Option<Instant>,
    /// Records by key, as text
    records: HashMap<String, Record>,
    /// The routes that lead to this account
    routes: HashSet<String>,
    /// Routes of other people that this account imported, oldest first
    imported: Vec<String>,
    /// Records that changed and that the phone has not read since. Being
    /// told is not enough to leave this list: a connection can be dead for
    /// minutes before either end notices.
    dirty: HashSet<String>,
    /// Routes of other people that died while the phone was away
    dead_remotes: Vec<String>,
}

/// A record as the node holds it: once, for all the accounts that opened it
struct Shared {
    /// Its key as text, encryption key included: the same for all of them
    key: String,
    /// The accounts that hold it, in the order they came
    holders: Vec<String>,
    /// The account whose writer the node's record carries, if any
    writer_of: Option<String>,
}

/// What became of the node's record when an account let go of it
enum Left {
    /// The account did not hold it
    NotHeld,
    /// Nobody holds it any more
    Last,
    /// Others still do. With a writer (or none) if the node's record carried
    /// that of the account that left, and must now carry this one.
    Others(Option<Option<KeyPair>>),
}

pub struct Node {
    /// Taken out when the node is dropped
    rt: Option<tokio::runtime::Runtime>,
    veilid: Box<dyn Veilid>,
    /// Changes when the node restarts: everything a phone had open is gone
    boot: String,
    accounts: Mutex<HashMap<String, Account>>,
    /// The records the accounts hold, by key without its encryption key,
    /// which is how Veilid tells records apart. Locked after `accounts`.
    shared: Mutex<HashMap<String, Shared>>,
    /// One for each record that is being opened, closed or watched, so that
    /// the steps of two accounts on one record do not mix
    gates: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    attached: Mutex<bool>,
    next: AtomicU64,
    /// Calls over a route that were passed to a phone and wait for its
    /// answer, with the account they were passed to. Locked after
    /// `accounts`.
    waiting: Mutex<HashMap<u64, String>>,
}

fn generic(message: impl Into<String>) -> VeilidAPIError {
    VeilidAPIError::Generic { message: message.into() }
}

fn field<T: serde::de::DeserializeOwned>(req: &Value, name: &str) -> VeilidAPIResult<T> {
    serde_json::from_value(req.get(name).cloned().unwrap_or(Value::Null))
        .map_err(|e| generic(format!("bad '{name}': {e}")))
}

fn bytes(req: &Value, name: &str) -> VeilidAPIResult<Vec<u8>> {
    let text: String = field(req, name)?;
    BASE64URL_NOPAD.decode(text.as_bytes()).map_err(|e| generic(format!("bad '{name}': {e}")))
}

fn out<T: serde::Serialize>(value: T) -> VeilidAPIResult<Value> {
    serde_json::to_value(value).map_err(|e| generic(e.to_string()))
}

/// A record's key as text: what an account's records are keyed by
fn name(key: &RecordKey) -> String {
    key.to_string()
}

/// A record's key without its encryption key, as text: what tells one
/// record from another, for Veilid and so for what the accounts share
fn opaque(key: &RecordKey) -> String {
    key.opaque().to_string()
}

impl Node {
    /// Start the node and join the network. Returns once it is attached.
    pub fn start(dir: &Path) -> Result<Arc<Self>, String> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| format!("cannot start the node's runtime: {e}"))?;
        let config = VeilidConfig {
            program_name: "kast-relay".into(),
            protected_store: VeilidConfigProtectedStore {
                // In files only the relay's user can read: a server has no
                // keychain
                always_use_insecure_storage: true,
                directory: dir.join("protected_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            table_store: VeilidConfigTableStore {
                directory: dir.join("table_store").to_string_lossy().to_string(),
                ..Default::default()
            },
            ..Default::default()
        };
        let (tx, mut updates) = tokio::sync::mpsc::unbounded_channel();
        let callback: UpdateCallback = Arc::new(move |update| {
            let _ = tx.send(update);
        });
        let started = Instant::now();
        let (api, state) = rt
            .block_on(async {
                let api = Box::pin(api_startup(callback, config)).await?;
                api.attach().await?;
                let condition = VeilidStateAttachmentCondition {
                    opt_min_state: Some(AttachmentState::AttachedWeak),
                    opt_public_internet_ready: Some(true),
                    ..Default::default()
                };
                let state = api
                    .wait_for_attachment_condition(Some(condition), Some(Duration::from_secs(180)))
                    .await?;
                VeilidAPIResult::Ok((api, state))
            })
            .map_err(|e| format!("the Veilid node did not start: {e}"))?;
        println!(
            "Veilid node attached in {:.1}s ({:?})",
            started.elapsed().as_secs_f32(),
            state.state
        );
        let rc = api.routing_context().map_err(|e| e.to_string())?;
        let node = Self::with(rt, Box::new(Live { api, rc }))?;
        let listener = node.clone();
        node.spawn(async move {
            while let Some(update) = updates.recv().await {
                listener.update(update);
            }
        });
        let poller = node.clone();
        node.spawn(async move {
            let mut round = 0u64;
            loop {
                tokio::time::sleep(POLL).await;
                round += 1;
                poller.poll(round).await;
            }
        });
        Ok(node)
    }

    /// A node on top of something that does what Veilid does
    fn with(rt: tokio::runtime::Runtime, veilid: Box<dyn Veilid>) -> Result<Arc<Self>, String> {
        let mut boot = [0u8; 8];
        getrandom::getrandom(&mut boot).map_err(|e| e.to_string())?;
        Ok(Arc::new(Self {
            rt: Some(rt),
            veilid,
            boot: boot.iter().map(|b| format!("{b:02x}")).collect(),
            accounts: Mutex::default(),
            shared: Mutex::default(),
            gates: Mutex::default(),
            attached: Mutex::new(true),
            next: AtomicU64::new(1),
            waiting: Mutex::default(),
        }))
    }

    /// Run something on the node's runtime
    pub fn spawn(&self, work: impl Future<Output = ()> + Send + 'static) {
        if let Some(rt) = &self.rt {
            rt.spawn(work);
        }
    }

    // ------------------------------------------------------------ to phones

    /// Send a line to an account's phone. False if it is not listening.
    fn send(account: &mut Account, line: String) -> bool {
        match &account.down {
            Some((_, tx)) => {
                if tx.try_send(line).is_err() {
                    // Not reading, or gone: it will catch up when it is back
                    account.down = None;
                    account.seen = Some(Instant::now());
                    false
                } else {
                    true
                }
            }
            None => false,
        }
    }

    fn event(update: &VeilidUpdate) -> Option<String> {
        serde_json::to_value(update).ok().map(|u| json!({ "ev": u }).to_string())
    }

    /// Tell an account that a record changed, or note it for its return
    fn changed(account: &mut Account, key: &RecordKey, subkeys: ValueSubkeyRangeSet) {
        let update = VeilidUpdate::ValueChange(Box::new(VeilidValueChange {
            key: key.clone(),
            subkeys,
            count: u32::MAX,
            value: None,
        }));
        account.dirty.insert(name(key));
        if let Some(line) = Self::event(&update) {
            Self::send(account, line);
        }
    }

    /// What the network told the node
    fn update(self: &Arc<Self>, update: VeilidUpdate) {
        match &update {
            VeilidUpdate::AppCall(call) => {
                if let Some(route) = call.route_id() {
                    self.called(&route.to_string(), call.id().as_u64(), Self::event(&update));
                }
            }
            VeilidUpdate::ValueChange(change) => self.value_changed(change, Self::event(&update)),
            VeilidUpdate::RouteChange(change) => {
                self.routes_died(&change.dead_routes, &change.dead_remote_routes);
            }
            VeilidUpdate::Attachment(state) => {
                let attached = state.state.is_attached() && state.public_internet_ready;
                let mut was = hold(&self.attached);
                if *was != attached {
                    *was = attached;
                    let line = json!({ "attached": attached }).to_string();
                    for account in hold(&self.accounts).values_mut() {
                        Self::send(account, line.clone());
                    }
                }
            }
            _ => {}
        }
    }

    /// A call arrived over a route: pass it to the phone the route leads to
    fn called(self: &Arc<Self>, route: &str, call: u64, line: Option<String>) {
        let sent = {
            let mut accounts = hold(&self.accounts);
            let Some((id, account)) = accounts.iter_mut().find(|(_, a)| a.routes.contains(route))
            else {
                return;
            };
            let sent = line.is_some_and(|line| Self::send(account, line));
            if sent {
                // Only this account may answer it
                hold(&self.waiting).insert(call, id.clone());
            }
            sent
        };
        // The message is also written to the record, where the phone finds
        // it when it is back: the node only says it was not there. At once
        // if nobody listens; after a moment if the phone that seemed to
        // listen does not answer.
        let node = self.clone();
        self.spawn(async move {
            if sent {
                tokio::time::sleep(ANSWER).await;
                if hold(&node.waiting).remove(&call).is_none() {
                    return;
                }
            }
            let _ = node.veilid.reply(call, HELD.to_vec()).await;
        });
    }

    /// A record changed on the network: tell the accounts that hold it
    fn value_changed(&self, change: &VeilidValueChange, line: Option<String>) {
        let text = name(&change.key);
        let held = hold(&self.shared)
            .get(&opaque(&change.key))
            .map(|shared| (shared.key.clone(), shared.holders.clone()));
        let Some((key, holders)) = held else {
            return;
        };
        let mut accounts = hold(&self.accounts);
        for id in holders {
            let Some(account) = accounts.get_mut(&id) else {
                continue;
            };
            let Some(own) = account.records.get(&key).map(|r| r.key.clone()) else {
                continue;
            };
            match &line {
                Some(line) if key == text => {
                    account.dirty.insert(text.clone());
                    Self::send(account, line.clone());
                }
                // The node's record is not under the key the accounts hold
                // it by: they are told in their own terms, and read the
                // value themselves
                _ => Self::changed(account, &own, change.subkeys.clone()),
            }
        }
    }

    /// Routes died. An account hears of its own, and of those of other
    /// people that it imported itself.
    fn routes_died(&self, dead: &[RouteId], remote: &[RouteId]) {
        for account in hold(&self.accounts).values_mut() {
            let own: Vec<RouteId> =
                dead.iter().filter(|r| account.routes.contains(&r.to_string())).cloned().collect();
            let theirs: Vec<RouteId> = remote
                .iter()
                .filter(|r| account.imported.contains(&r.to_string()))
                .cloned()
                .collect();
            if own.is_empty() && theirs.is_empty() {
                continue;
            }
            for route in &own {
                account.routes.remove(&route.to_string());
            }
            let gone: Vec<String> = theirs.iter().map(|r| r.to_string()).collect();
            account.imported.retain(|r| !gone.contains(r));
            let update = VeilidUpdate::RouteChange(Box::new(VeilidRouteChange {
                dead_routes: own,
                dead_remote_routes: theirs,
            }));
            let sent = Self::event(&update).is_some_and(|line| Self::send(account, line));
            if !sent {
                account.dead_remotes.extend(gone);
                let extra = account.dead_remotes.len().saturating_sub(MAX_MISSED);
                account.dead_remotes.drain(..extra);
            }
        }
    }

    /// Compare what the network holds with what the node has fetched, for
    /// every watched record. Watches are best-effort; this is what makes a
    /// change reach the phone within a minute or so regardless.
    async fn poll(self: &Arc<Self>, round: u64) {
        let slow_round = round.is_multiple_of((POLL_AWAY.as_secs() / POLL.as_secs()).max(1));
        let work: Vec<(String, RecordKey, Option<ValueSubkeyRangeSet>)> = {
            let accounts = hold(&self.accounts);
            accounts
                .iter()
                .filter(|(_, a)| {
                    slow_round || a.down.is_some() || a.seen.is_some_and(|t| t.elapsed() < RECENT)
                })
                .flat_map(|(id, a)| {
                    a.records.values().filter_map(move |r| {
                        r.watch.clone().map(|subkeys| (id.clone(), r.key.clone(), subkeys))
                    })
                })
                .collect()
        };
        for (id, key, subkeys) in work {
            let Ok(report) = self.veilid.inspect(key.clone(), subkeys).await else {
                continue;
            };
            let newer = newer_on_network(&report);
            if newer.is_empty() {
                continue;
            }
            let mut accounts = hold(&self.accounts);
            let Some(account) = accounts.get_mut(&id) else {
                continue;
            };
            let Some(record) = account.records.get_mut(&name(&key)) else {
                continue;
            };
            let mut news = ValueSubkeyRangeSet::new();
            for (subkey, seq) in newer {
                if record.told.get(&subkey).is_none_or(|t| *t < seq) {
                    record.told.insert(subkey, seq);
                    news.insert(subkey as ValueSubkey);
                }
            }
            if !news.is_empty() {
                Self::changed(account, &key, news);
            }
        }
    }

    // ----------------------------------------------------------- listening

    /// Serve an account's listening connection: write what the node has for
    /// the phone, and a heartbeat every `beat` when there is nothing, so
    /// that both ends notice a connection that died. Returns when the phone
    /// is gone or opened a newer connection.
    pub fn listen<S: std::io::Write>(
        &self,
        id: &str,
        beat: Duration,
        stream: &mut S,
        write: impl Fn(&mut S, &str) -> std::io::Result<()>,
    ) {
        let (tx, rx) = sync_channel::<String>(QUEUE);
        let mine = self.next.fetch_add(1, Ordering::Relaxed);
        let hello = {
            let mut accounts = hold(&self.accounts);
            let account = accounts.entry(id.to_owned()).or_default();
            account.down = Some((mine, tx));
            account.seen = None;
            let hello = json!({ "hello": {
                "boot": self.boot,
                "attached": *hold(&self.attached),
                "records": account.records.len(),
                "routes": account.routes.iter().collect::<Vec<_>>(),
                "dirty": account.dirty.iter().collect::<Vec<_>>(),
                "dead_remotes": std::mem::take(&mut account.dead_remotes),
            }});
            hello.to_string()
        };
        if write(stream, &hello).is_ok() {
            loop {
                let sent = match rx.recv_timeout(beat) {
                    Ok(line) => write(stream, &line),
                    Err(RecvTimeoutError::Timeout) => write(stream, "{\"hb\":1}"),
                    Err(RecvTimeoutError::Disconnected) => break,
                };
                if sent.is_err() {
                    break;
                }
            }
        }
        let mut accounts = hold(&self.accounts);
        if let Some(account) = accounts.get_mut(id) {
            if account.down.as_ref().is_some_and(|(n, _)| *n == mine) {
                account.down = None;
                account.seen = Some(Instant::now());
            }
        }
    }

    // -------------------------------------------------- what accounts share

    /// The turn of whoever opens, closes or watches a record
    fn gate(&self, record: &str) -> Arc<tokio::sync::Mutex<()>> {
        hold(&self.gates).entry(record.to_owned()).or_default().clone()
    }

    /// Give a record's gate back; it is forgotten once nobody uses or
    /// awaits it and no account holds the record
    fn ungate(&self, record: &str, gate: Arc<tokio::sync::Mutex<()>>) {
        let mut gates = hold(&self.gates);
        // The map's and ours: nobody else is at it
        if Arc::strong_count(&gate) <= 2 && !hold(&self.shared).contains_key(record) {
            gates.remove(record);
        }
    }

    /// Refuse a key that differs, in its encryption key, from the one the
    /// accounts hold the record by. Opening it would replace the encryption
    /// key of the node's record under them: their watch would stop
    /// reporting, without a word.
    fn agreed(&self, key: &RecordKey) -> VeilidAPIResult<()> {
        match hold(&self.shared).get(&opaque(key)) {
            Some(shared) if shared.key != name(key) => {
                Err(generic("this record is open on the relay under another key"))
            }
            _ => Ok(()),
        }
    }

    /// The writer the node's record should carry: that of the first account
    /// holding it that has one
    fn writer_among(
        accounts: &HashMap<String, Account>,
        shared: &Shared,
    ) -> Option<(String, KeyPair)> {
        shared.holders.iter().find_map(|holder| {
            let writer = accounts.get(holder)?.records.get(&shared.key)?.writer.clone()?;
            Some((holder.clone(), writer))
        })
    }

    /// Note that an account holds a record, which the node has just opened
    /// with the writer `given`. If that is not the writer the node's record
    /// should carry, it is opened again with the one that is: an account's
    /// open does not replace another's writer.
    async fn note(&self, id: &str, key: &RecordKey, given: Option<KeyPair>) {
        let text = name(key);
        let restore = {
            let mut accounts = hold(&self.accounts);
            let mut shared = hold(&self.shared);
            let account = accounts.entry(id.to_owned()).or_default();
            let fresh = match account.records.get_mut(&text) {
                Some(record) => {
                    // An open without a writer does not take the right to
                    // write away
                    if given.is_some() {
                        record.writer = given.clone();
                    }
                    false
                }
                None => {
                    let record = Record {
                        key: key.clone(),
                        writer: given.clone(),
                        watch: None,
                        told: HashMap::new(),
                    };
                    account.records.insert(text.clone(), record);
                    true
                }
            };
            let entry = shared.entry(opaque(key)).or_insert_with(|| Shared {
                key: text,
                holders: Vec::new(),
                writer_of: None,
            });
            if fresh {
                entry.holders.push(id.to_owned());
            }
            let wanted = Self::writer_among(&accounts, entry);
            entry.writer_of = wanted.as_ref().map(|(holder, _)| holder.clone());
            let wanted = wanted.map(|(_, writer)| writer);
            (wanted != given).then_some(wanted)
        };
        if let Some(writer) = restore {
            // Nothing is written as this writer unless its own account asks:
            // it only signs the watch. So a failure here costs nothing.
            let _ = self.veilid.open(key.clone(), writer).await;
        }
    }

    /// Let go of a record for an account
    fn release(&self, id: &str, key: &RecordKey) -> Left {
        let text = name(key);
        let mut accounts = hold(&self.accounts);
        let had = accounts.get_mut(id).is_some_and(|a| a.records.remove(&text).is_some());
        if !had {
            return Left::NotHeld;
        }
        let mut shared = hold(&self.shared);
        let record = opaque(key);
        let Some(entry) = shared.get_mut(&record) else {
            return Left::Last;
        };
        entry.holders.retain(|holder| holder != id);
        if entry.holders.is_empty() {
            shared.remove(&record);
            return Left::Last;
        }
        if entry.writer_of.as_deref() != Some(id) {
            return Left::Others(None);
        }
        // The node's record carries the writer of the account that leaves:
        // it gets that of one that stays, or none
        let wanted = Self::writer_among(&accounts, entry);
        entry.writer_of = wanted.as_ref().map(|(holder, _)| holder.clone());
        Left::Others(Some(wanted.map(|(_, writer)| writer)))
    }

    /// The subkeys that the accounts holding a record watch between them.
    /// `None` is all of them. Veilid keeps one watch for a record: a watch
    /// set for one account alone would end what the others asked for.
    fn watched(&self, key: &RecordKey) -> Option<ValueSubkeyRangeSet> {
        let accounts = hold(&self.accounts);
        let shared = hold(&self.shared);
        let entry = shared.get(&opaque(key))?;
        let mut all = ValueSubkeyRangeSet::new();
        for holder in &entry.holders {
            let watch = accounts
                .get(holder)
                .and_then(|a| a.records.get(&entry.key))
                .and_then(|r| r.watch.as_ref());
            match watch {
                None => {}
                // Veilid takes an empty set for the whole record as well
                Some(None) => return None,
                Some(Some(subkeys)) if subkeys.is_empty() => return None,
                Some(Some(subkeys)) => all = all.union(subkeys),
            }
        }
        Some(all)
    }

    // ----------------------------------------------------------- operations

    fn record<T>(
        &self,
        id: &str,
        key: &RecordKey,
        with: impl FnOnce(&mut Record) -> T,
    ) -> VeilidAPIResult<T> {
        let mut accounts = hold(&self.accounts);
        accounts
            .get_mut(id)
            .and_then(|a| a.records.get_mut(&name(key)))
            .map(with)
            .ok_or_else(|| generic("record not open"))
    }

    async fn open(
        &self,
        id: &str,
        key: RecordKey,
        writer: Option<KeyPair>,
    ) -> VeilidAPIResult<Value> {
        let record = opaque(&key);
        let gate = self.gate(&record);
        let opened = async {
            let _turn = gate.lock().await;
            self.agreed(&key)?;
            let descriptor = self.veilid.open(key.clone(), writer.clone()).await?;
            self.note(id, &key, writer).await;
            Ok(descriptor)
        }
        .await;
        self.ungate(&record, gate);
        opened
    }

    async fn create(
        &self,
        id: &str,
        kind: u32,
        schema: DHTSchema,
        owner: Option<KeyPair>,
    ) -> VeilidAPIResult<Value> {
        let descriptor = self.veilid.create(kind, schema, owner).await?;
        let key: RecordKey = field(&descriptor, "key")?;
        let record = opaque(&key);
        let gate = self.gate(&record);
        let created = async {
            let _turn = gate.lock().await;
            if let Err(refused) = self.agreed(&key) {
                // Made with an owner whose record accounts already hold: a
                // record made anew has a new encryption key, which the
                // node's record now carries. Put back what they hold it by.
                let held = {
                    let accounts = hold(&self.accounts);
                    let shared = hold(&self.shared);
                    shared.get(&record).and_then(|entry| {
                        let first = accounts.get(entry.holders.first()?)?;
                        let key = first.records.get(&entry.key)?.key.clone();
                        Some((key, Self::writer_among(&accounts, entry).map(|(_, w)| w)))
                    })
                };
                if let Some((key, writer)) = held {
                    let _ = self.veilid.open(key, writer).await;
                }
                return Err(refused);
            }
            // The phone opens it again with the owner's keys, which is when
            // the writer is noted
            self.note(id, &key, None).await;
            Ok(descriptor)
        }
        .await;
        self.ungate(&record, gate);
        created
    }

    /// Close a record for an account, or delete it: for the node only once
    /// no other account holds it
    async fn leave(&self, id: &str, key: RecordKey, delete: bool) -> VeilidAPIResult<()> {
        let record = opaque(&key);
        let gate = self.gate(&record);
        let left = async {
            let _turn = gate.lock().await;
            match self.release(id, &key) {
                Left::NotHeld | Left::Others(None) => Ok(()),
                Left::Last if delete => self.veilid.delete(key).await,
                Left::Last => self.veilid.close(key).await,
                Left::Others(Some(writer)) => {
                    let _ = self.veilid.open(key, writer).await;
                    Ok(())
                }
            }
        }
        .await;
        self.ungate(&record, gate);
        left
    }

    async fn watch(
        &self,
        id: &str,
        key: RecordKey,
        subkeys: Option<ValueSubkeyRangeSet>,
    ) -> VeilidAPIResult<bool> {
        let record = opaque(&key);
        let gate = self.gate(&record);
        let watching = async {
            let _turn = gate.lock().await;
            self.record(id, &key, |r| r.watch = Some(subkeys))?;
            let all = self.watched(&key);
            self.veilid.watch(key, all).await
        }
        .await;
        self.ungate(&record, gate);
        watching
    }

    /// Do one operation for an account and give its result as the phone's
    /// own Veilid library would have
    pub async fn op(self: &Arc<Self>, id: &str, req: &Value) -> VeilidAPIResult<Value> {
        let op = req.get("op").and_then(Value::as_str).unwrap_or("");
        match op {
            "state" => Ok(json!({ "attached": *hold(&self.attached), "boot": self.boot })),
            "open" => {
                let key: RecordKey = field(req, "key")?;
                let writer: Option<KeyPair> = field(req, "writer")?;
                self.open(id, key, writer).await
            }
            "create" => {
                let kind: u32 = field(req, "kind")?;
                let schema: DHTSchema = field(req, "schema")?;
                let owner: Option<KeyPair> = field(req, "owner")?;
                self.create(id, kind, schema, owner).await
            }
            "close" | "delete" => {
                let key: RecordKey = field(req, "key")?;
                self.leave(id, key, op == "delete").await?;
                Ok(Value::Null)
            }
            "get" => {
                let key: RecordKey = field(req, "key")?;
                self.record(id, &key, |_| ())?;
                let subkey: ValueSubkey = field(req, "subkey")?;
                let force: bool = field(req, "force")?;
                let value = self.veilid.get(key.clone(), subkey, force).await?;
                if force {
                    // The phone is reading the record from the network: it
                    // has heard of the change
                    if let Some(account) = hold(&self.accounts).get_mut(id) {
                        account.dirty.remove(&name(&key));
                    }
                }
                Ok(value)
            }
            "set" => {
                let key: RecordKey = field(req, "key")?;
                // Written as the writer this account gave, or not at all.
                // Without one Veilid would write as whoever opened the
                // record last, which may be another account.
                let writer = self
                    .record(id, &key, |r| r.writer.clone())?
                    .ok_or_else(|| generic("value is not writable"))?;
                let subkey: ValueSubkey = field(req, "subkey")?;
                let data = bytes(req, "data")?;
                let result = self.veilid.set(key.clone(), subkey, data, writer).await?;
                if result.is_null() {
                    // Written. A node is not told of its own writes, so tell
                    // any other account on this relay that holds the record.
                    let held = hold(&self.shared)
                        .get(&opaque(&key))
                        .map(|shared| (shared.key.clone(), shared.holders.clone()));
                    let (text, holders) = held.unwrap_or_default();
                    let mut accounts = hold(&self.accounts);
                    for other in holders.iter().filter(|holder| *holder != id) {
                        let Some(account) = accounts.get_mut(other) else {
                            continue;
                        };
                        let Some(own) = account.records.get(&text).map(|r| r.key.clone()) else {
                            continue;
                        };
                        let mut subkeys = ValueSubkeyRangeSet::new();
                        subkeys.insert(subkey);
                        Self::changed(account, &own, subkeys);
                    }
                }
                Ok(result)
            }
            "watch" => {
                let key: RecordKey = field(req, "key")?;
                let subkeys: Option<ValueSubkeyRangeSet> = field(req, "subkeys")?;
                out(self.watch(id, key, subkeys).await?)
            }
            "flush" => {
                let key: RecordKey = field(req, "key")?;
                self.record(id, &key, |_| ())?;
                let ms: u64 = field(req, "timeout_ms")?;
                let timeout = (ms > 0).then(|| Duration::from_millis(ms));
                out(self.veilid.flush(key, timeout).await?)
            }
            "route_new" => {
                let (route, blob) = self.veilid.route_new().await?;
                hold(&self.accounts).entry(id.to_owned()).or_default().routes.insert(route);
                Ok(blob)
            }
            "route_release" => {
                let route: RouteId = field(req, "route")?;
                let mine = hold(&self.accounts)
                    .get_mut(id)
                    .is_some_and(|a| a.routes.remove(&route.to_string()));
                if mine {
                    self.veilid.route_release(route)?;
                }
                Ok(Value::Null)
            }
            "route_import" => {
                let route = self.veilid.route_import(bytes(req, "blob")?)?;
                let name = route.to_string();
                let mut accounts = hold(&self.accounts);
                let imported = &mut accounts.entry(id.to_owned()).or_default().imported;
                if !imported.contains(&name) {
                    imported.push(name);
                    let extra = imported.len().saturating_sub(MAX_IMPORTED);
                    imported.drain(..extra);
                }
                out(route)
            }
            "call" => {
                let target: Target = field(req, "target")?;
                let answer = self.veilid.call(target, bytes(req, "message")?).await?;
                Ok(Value::String(BASE64URL_NOPAD.encode(&answer)))
            }
            "reply" => {
                let call: String = field(req, "call")?;
                let call: u64 = call.parse().map_err(|_| generic("bad 'call'"))?;
                // Only the account the call was passed to answers it, and
                // only once. Too late if the node has answered in its place.
                let mine = {
                    let mut waiting = hold(&self.waiting);
                    let mine = waiting.get(&call).is_some_and(|account| account == id);
                    if mine {
                        waiting.remove(&call);
                    }
                    mine
                };
                if mine {
                    self.veilid.reply(call, bytes(req, "message")?).await?;
                }
                Ok(Value::Null)
            }
            _ => Err(generic(format!("unknown operation '{op}'"))),
        }
    }

    /// Forget an account: close what it had open and release its routes
    pub async fn forget(self: &Arc<Self>, id: &str) {
        let keys: Vec<RecordKey> = match hold(&self.accounts).get(id) {
            Some(account) => account.records.values().map(|r| r.key.clone()).collect(),
            None => return,
        };
        for key in keys {
            let _ = self.leave(id, key, false).await;
        }
        let Some(account) = hold(&self.accounts).remove(id) else {
            return;
        };
        hold(&self.waiting).retain(|_, account| account != id);
        for route in account.routes {
            if let Ok(route) = serde_json::from_value::<RouteId>(Value::String(route)) {
                let _ = self.veilid.route_release(route);
            }
        }
    }
}

impl Drop for Node {
    fn drop(&mut self) {
        // Not waited for: the last holder may be one of its own tasks
        if let Some(rt) = self.rt.take() {
            rt.shutdown_background();
        }
    }
}

/// From a record report as JSON: the subkeys whose value on the network is
/// newer than the one the node holds, with the network's sequence number
pub fn newer_on_network(report: &Value) -> Vec<(u64, u64)> {
    let list = |name: &str| report.get(name).and_then(Value::as_array).cloned().unwrap_or_default();
    let (local, network) = (list("localSeqs"), list("networkSeqs"));
    let mut subkeys = Vec::new();
    for range in list("subkeys") {
        let ends: Vec<u64> = range
            .as_array()
            .map(|r| r.iter().filter_map(Value::as_u64).collect())
            .unwrap_or_default();
        if let [from, to] = ends[..] {
            subkeys.extend(from..=to);
        }
    }
    let mut newer = Vec::new();
    for (i, subkey) in subkeys.into_iter().enumerate() {
        let Some(on_network) = network.get(i).and_then(Value::as_u64) else {
            continue;
        };
        if local.get(i).and_then(Value::as_u64).is_none_or(|held| held < on_network) {
            newer.push((subkey, on_network));
        }
    }
    newer
}

/// Veilid without a network, for the tests of this module and of the
/// relay's HTTP side
#[cfg(test)]
pub mod fake {
    use super::*;

    /// What Veilid keeps of a record that is open: once, whoever opened it
    #[derive(Clone, Debug, PartialEq)]
    pub struct Open {
        /// The key it was last opened with, encryption key included
        pub key: String,
        /// The writer it was last opened with
        pub writer: Option<String>,
        /// Its one watch
        pub watch: Option<Option<ValueSubkeyRangeSet>>,
    }

    #[derive(Default)]
    pub struct State {
        /// Records that are open, by key without encryption key
        pub open: HashMap<String, Open>,
        /// What was written: record, subkey, data, and the writer named
        pub written: Vec<(String, ValueSubkey, Vec<u8>, String)>,
        /// Answers given to calls
        pub replies: Vec<(u64, Vec<u8>)>,
        /// Everything that was asked, in order
        pub asked: Vec<String>,
        pub routes: u8,
        pub records: u8,
    }

    /// Does what Veilid does to a record's state, and notes what was asked
    #[derive(Clone, Default)]
    pub struct Network(pub Arc<Mutex<State>>);

    pub fn record_key(record: u8, encryption: u8) -> RecordKey {
        let key = BareOpaqueRecordKey::new(&[record; 32]);
        let secret = BareSharedSecret::new(&[encryption; 32]);
        RecordKey::new(CRYPTO_KIND_VLD0, BareRecordKey::new(key, Some(secret)))
    }

    pub fn keypair(n: u8) -> KeyPair {
        let pair = BareKeyPair::new(BarePublicKey::new(&[n; 32]), BareSecretKey::new(&[n; 32]));
        KeyPair::new(CRYPTO_KIND_VLD0, pair)
    }

    pub fn route(n: u8) -> RouteId {
        RouteId::new(CRYPTO_KIND_VLD0, BareRouteId::new(&[n; 32]))
    }

    impl Network {
        pub fn state(&self) -> std::sync::MutexGuard<'_, State> {
            hold(&self.0)
        }

        fn done<T: Send + 'static>(result: VeilidAPIResult<T>) -> Doing<'static, T> {
            Box::pin(async move { result })
        }
    }

    impl Veilid for Network {
        fn open(&self, key: RecordKey, writer: Option<KeyPair>) -> Doing<'_, Value> {
            let mut state = self.state();
            state.asked.push(format!("open {key}"));
            // Opening again replaces the writer and the encryption key in
            // place and keeps the watch: as Veilid does
            let watch = state.open.get(&opaque(&key)).and_then(|open| open.watch.clone());
            let writer = writer.map(|w| w.to_string());
            state.open.insert(opaque(&key), Open { key: name(&key), writer, watch });
            Self::done(Ok(json!({ "key": key })))
        }

        fn create(&self, _: u32, _: DHTSchema, owner: Option<KeyPair>) -> Doing<'_, Value> {
            let mut state = self.state();
            state.records += 1;
            let n = state.records;
            let key = record_key(100 + n, 100 + n);
            let owner = owner.unwrap_or_else(|| keypair(100 + n));
            state.asked.push(format!("create {key}"));
            let open = Open { key: name(&key), writer: Some(owner.to_string()), watch: None };
            state.open.insert(opaque(&key), open);
            Self::done(Ok(
                json!({ "key": key, "owner": owner.key(), "ownerSecret": owner.secret() }),
            ))
        }

        fn close(&self, key: RecordKey) -> Doing<'_, ()> {
            let mut state = self.state();
            state.asked.push(format!("close {key}"));
            state.open.remove(&opaque(&key));
            Self::done(Ok(()))
        }

        fn delete(&self, key: RecordKey) -> Doing<'_, ()> {
            let mut state = self.state();
            state.asked.push(format!("delete {key}"));
            state.open.remove(&opaque(&key));
            Self::done(Ok(()))
        }

        fn get(&self, key: RecordKey, subkey: ValueSubkey, _: bool) -> Doing<'_, Value> {
            let mut state = self.state();
            state.asked.push(format!("get {key} {subkey}"));
            if !state.open.contains_key(&opaque(&key)) {
                return Self::done(Err(generic("record not open")));
            }
            let found = state.written.iter().rev().find(|w| w.0 == opaque(&key) && w.1 == subkey);
            Self::done(Ok(match found {
                Some(w) => json!({ "seq": 1, "data": BASE64URL_NOPAD.encode(&w.2), "writer": w.3 }),
                None => Value::Null,
            }))
        }

        fn set(
            &self,
            key: RecordKey,
            subkey: ValueSubkey,
            data: Vec<u8>,
            writer: KeyPair,
        ) -> Doing<'_, Value> {
            let mut state = self.state();
            state.asked.push(format!("set {key} {subkey}"));
            if !state.open.contains_key(&opaque(&key)) {
                return Self::done(Err(generic("record not open")));
            }
            state.written.push((opaque(&key), subkey, data, writer.to_string()));
            Self::done(Ok(Value::Null))
        }

        fn watch(&self, key: RecordKey, subkeys: Option<ValueSubkeyRangeSet>) -> Doing<'_, bool> {
            let mut state = self.state();
            state.asked.push(format!("watch {key}"));
            Self::done(match state.open.get_mut(&opaque(&key)) {
                Some(open) => {
                    open.watch = Some(subkeys);
                    Ok(true)
                }
                None => Err(generic("record not open")),
            })
        }

        fn inspect(&self, _: RecordKey, _: Option<ValueSubkeyRangeSet>) -> Doing<'_, Value> {
            Self::done(Ok(json!({ "subkeys": [], "localSeqs": [], "networkSeqs": [] })))
        }

        fn flush(&self, _: RecordKey, _: Option<Duration>) -> Doing<'_, bool> {
            Self::done(Ok(true))
        }

        fn route_new(&self) -> Doing<'_, (String, Value)> {
            let mut state = self.state();
            state.routes += 1;
            let id = route(state.routes);
            Self::done(Ok((id.to_string(), json!({ "route_id": id, "blob": "" }))))
        }

        fn route_release(&self, route: RouteId) -> VeilidAPIResult<()> {
            self.state().asked.push(format!("route_release {route}"));
            Ok(())
        }

        /// A blob is its route's number, here
        fn route_import(&self, blob: Vec<u8>) -> VeilidAPIResult<RouteId> {
            Ok(route(blob.first().copied().unwrap_or(0)))
        }

        fn call(&self, _: Target, message: Vec<u8>) -> Doing<'_, Vec<u8>> {
            Self::done(Ok(message))
        }

        fn reply(&self, call: u64, message: Vec<u8>) -> Doing<'_, ()> {
            self.state().replies.push((call, message));
            Self::done(Ok(()))
        }
    }

    impl Node {
        /// A node with no network behind it, and what stands in for one
        pub fn fake() -> (Arc<Self>, Network) {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            let network = Network::default();
            (Self::with(rt, Box::new(network.clone())).unwrap(), network)
        }

        /// Run something of the node's to its end
        pub fn run<T>(&self, work: impl Future<Output = T>) -> T {
            self.rt.as_ref().unwrap().block_on(work)
        }

        /// One operation for an account, as its phone would ask for it
        pub fn ask(self: &Arc<Self>, id: &str, req: Value) -> VeilidAPIResult<Value> {
            self.run(self.op(id, &req))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::*;
    use super::*;
    use std::sync::mpsc::Receiver;

    #[test]
    fn a_report_names_the_subkeys_that_are_newer_on_the_network() {
        let report = json!({
            "subkeys": [[0, 1], [128, 130]],
            "offline_subkeys": [],
            "localSeqs": [3, null, 7, 2, null],
            "networkSeqs": [3, 1, 6, 5, null],
        });
        assert_eq!(newer_on_network(&report), vec![(1, 1), (129, 5)]);
    }

    #[test]
    fn a_report_with_nothing_on_the_network_names_nothing() {
        let report = json!({ "subkeys": [[0, 2]], "localSeqs": [1, 1, 1], "networkSeqs": [] });
        assert!(newer_on_network(&report).is_empty());
    }

    const A: &str = "account-a";
    const B: &str = "account-b";
    const C: &str = "account-c";

    fn open(key: &RecordKey, writer: Option<&KeyPair>) -> Value {
        json!({ "op": "open", "key": key, "writer": writer })
    }

    fn set(key: &RecordKey, data: &[u8]) -> Value {
        json!({ "op": "set", "key": key, "subkey": 0, "data": BASE64URL_NOPAD.encode(data) })
    }

    fn close(key: &RecordKey) -> Value {
        json!({ "op": "close", "key": key })
    }

    /// The node's record as Veilid holds it
    fn held(network: &Network, key: &RecordKey) -> Option<Open> {
        network.state().open.get(&opaque(key)).cloned()
    }

    /// Who the node's record would write as, were a write to name nobody
    fn writer_held(network: &Network, key: &RecordKey) -> Option<String> {
        held(network, key).and_then(|open| open.writer)
    }

    /// Give an account a phone that listens, and what it is sent
    fn listening(node: &Node, id: &str) -> Receiver<String> {
        let (tx, rx) = sync_channel(QUEUE);
        let mut accounts = hold(&node.accounts);
        accounts.entry(id.to_owned()).or_default().down = Some((0, tx));
        rx
    }

    fn message(of: &VeilidAPIResult<Value>) -> String {
        of.as_ref().map_err(|e| e.to_string()).err().unwrap_or_default()
    }

    #[test]
    fn a_value_is_written_as_the_account_itself_or_not_at_all() {
        let (key, a, b) = (record_key(1, 1), keypair(1), keypair(2));
        // Whichever of the two opens first: the one that gave no writer
        // cannot write, the other writes as itself
        for writer_first in [true, false] {
            let (node, network) = Node::fake();
            if writer_first {
                node.ask(A, open(&key, Some(&a))).unwrap();
                node.ask(B, open(&key, None)).unwrap();
            } else {
                node.ask(B, open(&key, None)).unwrap();
                node.ask(A, open(&key, Some(&a))).unwrap();
            }
            // The node's record does carry a writer, the one Veilid would
            // have fallen back on: account A's
            assert_eq!(writer_held(&network, &key), Some(a.to_string()));
            let refused = node.ask(B, set(&key, b"as somebody else"));
            assert!(message(&refused).contains("not writable"), "{refused:?}");
            assert!(network.state().written.is_empty());
            node.ask(A, set(&key, b"mine")).unwrap();
            let written = network.state().written.clone();
            assert_eq!(written, vec![(opaque(&key), 0, b"mine".to_vec(), a.to_string())]);
        }
        // Each with a writer of its own: each writes as itself, whoever
        // opened last
        let (node, network) = Node::fake();
        node.ask(A, open(&key, Some(&a))).unwrap();
        node.ask(B, open(&key, Some(&b))).unwrap();
        node.ask(A, set(&key, b"from a")).unwrap();
        node.ask(B, set(&key, b"from b")).unwrap();
        node.ask(A, set(&key, b"from a again")).unwrap();
        let writers: Vec<String> = network.state().written.iter().map(|w| w.3.clone()).collect();
        assert_eq!(writers, [a.to_string(), b.to_string(), a.to_string()]);
        // A record that was not opened by the account is not written at all
        let refused = node.ask(C, set(&key, b"uninvited"));
        assert!(message(&refused).contains("not open"), "{refused:?}");
        assert_eq!(network.state().written.len(), 3);
    }

    #[test]
    fn a_record_that_was_created_is_written_once_its_owner_opened_it() {
        // What the app does: create, then open again as the owner
        let (node, network) = Node::fake();
        let descriptor = node.ask(A, json!({ "op": "create", "kind": 0, "schema": { "kind": "DFLT", "oCnt": 1 }, "owner": null })).unwrap();
        let key: RecordKey = field(&descriptor, "key").unwrap();
        let owner = keypair(101);
        // Not before: the node was not told who the account writes as
        assert!(message(&node.ask(A, set(&key, b"early"))).contains("not writable"));
        node.ask(A, open(&key, Some(&owner))).unwrap();
        node.ask(A, set(&key, b"mine")).unwrap();
        assert_eq!(network.state().written[0].3, owner.to_string());
        // Another account that knows the key reads it, and does not write it
        node.ask(B, open(&key, None)).unwrap();
        assert!(node
            .ask(B, json!({ "op": "get", "key": key, "subkey": 0, "force": false }))
            .is_ok());
        assert!(node.ask(B, set(&key, b"theirs")).is_err());
        assert_eq!(network.state().written.len(), 1);
    }

    #[test]
    fn opening_a_record_does_not_replace_the_writer_under_another_account() {
        let (key, a, b) = (record_key(1, 1), keypair(1), keypair(2));
        let (node, network) = Node::fake();
        node.ask(A, open(&key, Some(&a))).unwrap();
        // Without a writer, and with another: the node's record keeps A's
        node.ask(B, open(&key, None)).unwrap();
        assert_eq!(writer_held(&network, &key), Some(a.to_string()));
        node.ask(B, open(&key, Some(&b))).unwrap();
        assert_eq!(writer_held(&network, &key), Some(a.to_string()));
        // An open without a writer does not take away the right to write
        node.ask(A, open(&key, None)).unwrap();
        assert_eq!(writer_held(&network, &key), Some(a.to_string()));
        node.ask(A, set(&key, b"still mine")).unwrap();
        // When A lets go, its writer goes with it: the record carries B's
        node.ask(A, close(&key)).unwrap();
        assert_eq!(writer_held(&network, &key), Some(b.to_string()));
        assert!(node.ask(A, set(&key, b"gone")).is_err());
        node.ask(B, close(&key)).unwrap();
        assert_eq!(held(&network, &key), None);

        // An account that reads only does not keep a writer from the node's
        // record; when the writer leaves, nothing of it stays
        node.ask(A, open(&key, None)).unwrap();
        assert_eq!(writer_held(&network, &key), None);
        node.ask(B, open(&key, Some(&b))).unwrap();
        assert_eq!(writer_held(&network, &key), Some(b.to_string()));
        node.ask(B, close(&key)).unwrap();
        assert_eq!(held(&network, &key).map(|open| open.writer), Some(None));
    }

    #[test]
    fn a_record_is_held_under_one_key_by_everybody() {
        let (key, other, a) = (record_key(1, 1), record_key(1, 2), keypair(1));
        assert_eq!(opaque(&key), opaque(&other));
        let (node, network) = Node::fake();
        node.ask(A, open(&key, Some(&a))).unwrap();
        node.ask(A, json!({ "op": "watch", "key": key, "subkeys": null })).unwrap();
        let before = held(&network, &key);
        // The same record with another encryption key: opening it would
        // change the key of the node's record under A
        let asked = network.state().asked.len();
        let refused = node.ask(B, open(&other, None));
        assert!(message(&refused).contains("another key"), "{refused:?}");
        assert_eq!(network.state().asked.len(), asked, "Veilid was not asked at all");
        assert_eq!(held(&network, &key), before);
        // Nor does the account that holds it get to
        assert!(node.ask(A, open(&other, Some(&a))).is_err());
        // B holds nothing: it reads and closes nothing of A's
        assert!(node
            .ask(B, json!({ "op": "get", "key": other, "subkey": 0, "force": false }))
            .is_err());
        node.ask(B, close(&other)).unwrap();
        node.ask(B, json!({ "op": "delete", "key": other })).unwrap();
        assert_eq!(held(&network, &key), before);
        // Once nobody holds it, the other key is as good as the first
        node.ask(A, close(&key)).unwrap();
        node.ask(B, open(&other, None)).unwrap();
        assert_eq!(held(&network, &key).map(|open| open.key), Some(name(&other)));
    }

    #[test]
    fn a_record_is_closed_when_the_last_account_lets_go() {
        let (key, a) = (record_key(1, 1), keypair(1));
        let get = json!({ "op": "get", "key": key, "subkey": 0, "force": false });
        for last in ["close", "delete"] {
            let (node, network) = Node::fake();
            node.ask(A, open(&key, Some(&a))).unwrap();
            node.ask(B, open(&key, None)).unwrap();
            // Closing or deleting it for one leaves it to the other
            node.ask(B, json!({ "op": "delete", "key": key })).unwrap();
            assert!(held(&network, &key).is_some());
            assert!(node.ask(B, get.clone()).is_err());
            assert!(node.ask(A, get.clone()).is_ok());
            // Twice is once
            node.ask(B, close(&key)).unwrap();
            assert!(held(&network, &key).is_some());
            node.ask(A, json!({ "op": last, "key": key })).unwrap();
            assert_eq!(held(&network, &key), None);
            assert_eq!(network.state().asked.last().unwrap(), &format!("{last} {key}"));
            // Nothing is left behind
            assert!(hold(&node.shared).is_empty());
            assert!(hold(&node.gates).is_empty());
        }
    }

    #[test]
    fn the_watch_covers_what_every_account_asked_for() {
        let key = record_key(1, 1);
        let watch = |subkeys: Value| json!({ "op": "watch", "key": key, "subkeys": subkeys });
        let watched = |network: &Network| held(network, &key).unwrap().watch.unwrap();
        let set_of = |subkeys: &[ValueSubkey]| {
            let mut set = ValueSubkeyRangeSet::new();
            for subkey in subkeys {
                set.insert(*subkey);
            }
            Some(set)
        };
        let (node, network) = Node::fake();
        node.ask(A, open(&key, None)).unwrap();
        node.ask(B, open(&key, None)).unwrap();
        node.ask(A, watch(json!([[0, 1]]))).unwrap();
        assert_eq!(watched(&network), set_of(&[0, 1]));
        // B's watch does not end A's
        node.ask(B, watch(json!([[5, 5]]))).unwrap();
        assert_eq!(watched(&network), set_of(&[0, 1, 5]));
        // One that watches everything makes it everything, whatever the
        // other then asks for
        node.ask(B, watch(Value::Null)).unwrap();
        assert_eq!(watched(&network), None);
        node.ask(A, watch(json!([[0, 0]]))).unwrap();
        assert_eq!(watched(&network), None);
        // An account that does not hold the record watches nothing
        assert!(node.ask(C, watch(Value::Null)).is_err());
    }

    #[test]
    fn a_change_is_told_to_the_accounts_that_hold_the_record() {
        let (key, a) = (record_key(1, 1), keypair(1));
        let (node, _network) = Node::fake();
        let (to_a, to_b, to_c) = (listening(&node, A), listening(&node, B), listening(&node, C));
        node.ask(A, open(&key, Some(&a))).unwrap();
        node.ask(B, open(&key, None)).unwrap();
        // From the network
        let change = VeilidValueChange {
            key: key.clone(),
            subkeys: ValueSubkeyRangeSet::single(3),
            count: 1,
            value: None,
        };
        let line = Node::event(&VeilidUpdate::ValueChange(Box::new(change.clone())));
        node.value_changed(&change, line.clone());
        assert_eq!(to_a.try_recv().ok(), line);
        assert_eq!(to_b.try_recv().ok(), line);
        assert!(to_c.try_recv().is_err());
        // From an account on this relay: the others that hold it are told
        node.ask(A, set(&key, b"news")).unwrap();
        assert!(to_a.try_recv().is_err());
        assert!(to_b.try_recv().unwrap().contains(&name(&key)));
        assert!(to_c.try_recv().is_err());
        let dirty = |id: &str| hold(&node.accounts)[id].dirty.contains(&name(&key));
        assert!(dirty(A) && dirty(B) && !dirty(C));
        // Should Veilid name the record by another key than the accounts
        // hold it by, they are still told, in their own terms
        let odd = VeilidValueChange { key: record_key(1, 9), ..change };
        node.value_changed(&odd, Node::event(&VeilidUpdate::ValueChange(Box::new(odd.clone()))));
        let told = to_b.try_recv().unwrap();
        assert!(told.contains(&name(&key)) && !told.contains(&name(&odd.key)), "{told}");
    }

    #[test]
    fn a_call_is_answered_only_by_the_account_it_was_passed_to() {
        let (node, network) = Node::fake();
        let (to_a, _to_b) = (listening(&node, A), listening(&node, B));
        node.ask(A, json!({ "op": "route_new" })).unwrap();
        node.ask(B, json!({ "op": "route_new" })).unwrap();
        let reply = |call: u64, text: &[u8]| json!({ "op": "reply", "call": call.to_string(), "message": BASE64URL_NOPAD.encode(text) });
        // A call over A's route goes to A's phone
        node.called(&route(1).to_string(), 7, Some("the call".into()));
        assert_eq!(to_a.try_recv().unwrap(), "the call");
        // B knows or guesses its number: the answer is not B's to give
        node.ask(B, reply(7, b"not there")).unwrap();
        assert!(network.state().replies.is_empty());
        node.ask(A, reply(7, b"ok")).unwrap();
        assert_eq!(network.state().replies, vec![(7, b"ok".to_vec())]);
        // And only once
        node.ask(A, reply(7, b"again")).unwrap();
        node.ask(A, reply(8, b"never asked")).unwrap();
        assert_eq!(network.state().replies.len(), 1);
        // A call over a route nobody has is nobody's
        node.called(&route(9).to_string(), 9, Some("lost".into()));
        assert!(hold(&node.waiting).is_empty());
    }

    #[test]
    fn an_account_hears_of_its_own_routes_only() {
        let (node, _network) = Node::fake();
        let (to_a, to_b) = (listening(&node, A), listening(&node, B));
        node.ask(A, json!({ "op": "route_new" })).unwrap();
        node.ask(B, json!({ "op": "route_new" })).unwrap();
        let import = |n: u8| json!({ "op": "route_import", "blob": BASE64URL_NOPAD.encode(&[n]) });
        // A imported the routes of two contacts, B of one of them
        node.ask(A, import(50)).unwrap();
        node.ask(A, import(51)).unwrap();
        node.ask(B, import(51)).unwrap();
        let dead = |line: &str, list: &str| -> Vec<String> {
            let event: Value = serde_json::from_str(line).unwrap();
            let routes = event["ev"][list].as_array().unwrap().clone();
            routes.into_iter().map(|r| r.as_str().unwrap().to_owned()).collect()
        };
        // Both accounts' routes die, and those of three other people
        node.routes_died(&[route(1), route(2)], &[route(50), route(51), route(52)]);
        let told = to_a.try_recv().unwrap();
        assert_eq!(dead(&told, "deadRoutes"), [route(1).to_string()]);
        assert_eq!(dead(&told, "deadRemoteRoutes"), [route(50).to_string(), route(51).to_string()]);
        let told = to_b.try_recv().unwrap();
        assert_eq!(dead(&told, "deadRoutes"), [route(2).to_string()]);
        assert_eq!(dead(&told, "deadRemoteRoutes"), [route(51).to_string()]);
        // Nothing of theirs: nothing said
        node.routes_died(&[route(3)], &[route(50), route(52)]);
        assert!(to_a.try_recv().is_err() && to_b.try_recv().is_err());
        // A phone that is away finds its own on its return
        hold(&node.accounts).get_mut(B).unwrap().down = None;
        node.ask(B, import(53)).unwrap();
        node.ask(A, import(54)).unwrap();
        node.routes_died(&[], &[route(53), route(54)]);
        assert_eq!(hold(&node.accounts)[B].dead_remotes, [route(53).to_string()]);
    }

    #[test]
    fn forgetting_an_account_leaves_the_others_what_they_hold() {
        let (shared, own, a, b) = (record_key(1, 1), record_key(2, 2), keypair(1), keypair(2));
        let (node, network) = Node::fake();
        let _to_a = listening(&node, A);
        node.ask(A, open(&shared, Some(&a))).unwrap();
        node.ask(A, open(&own, Some(&a))).unwrap();
        node.ask(B, open(&shared, Some(&b))).unwrap();
        node.ask(A, json!({ "op": "route_new" })).unwrap();
        node.called(&route(1).to_string(), 7, Some("the call".into()));
        node.run(node.forget(A));
        // What only A held is closed; what B holds too is B's now
        assert_eq!(held(&network, &own), None);
        assert_eq!(writer_held(&network, &shared), Some(b.to_string()));
        node.ask(B, set(&shared, b"still here")).unwrap();
        assert!(network.state().asked.contains(&format!("route_release {}", route(1))));
        assert!(hold(&node.waiting).is_empty());
        assert!(!hold(&node.accounts).contains_key(A));
    }

    #[test]
    fn a_broken_lock_does_not_stop_the_node() {
        let (node, _network) = Node::fake();
        let breaking = node.clone();
        let broke = std::thread::spawn(move || {
            let _held = hold(&breaking.accounts);
            panic!("while holding the accounts");
        });
        assert!(broke.join().is_err());
        assert!(node.ask(A, json!({ "op": "state" })).is_ok());
        assert!(node.ask(A, open(&record_key(1, 1), None)).is_ok());
    }
}
