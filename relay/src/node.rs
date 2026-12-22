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

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use data_encoding::BASE64URL_NOPAD;
use serde_json::{json, Value};
use veilid_core::*;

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

/// One record a phone opened through the node
struct Record {
    key: RecordKey,
    /// Who the phone writes as. Given on every write, because two accounts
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
    /// Records that changed and that the phone has not read since. Being
    /// told is not enough to leave this list: a connection can be dead for
    /// minutes before either end notices.
    dirty: HashSet<String>,
    /// Routes of other people that died while the phone was away
    dead_remotes: Vec<String>,
}

pub struct Node {
    rt: tokio::runtime::Runtime,
    api: VeilidAPI,
    rc: RoutingContext,
    /// Changes when the node restarts: everything a phone had open is gone
    boot: String,
    accounts: Mutex<HashMap<String, Account>>,
    /// How many accounts hold each record
    holders: Mutex<HashMap<String, usize>>,
    attached: Mutex<bool>,
    next: AtomicU64,
    /// Calls over a route that were passed to a phone and wait for its answer
    waiting: Mutex<HashSet<u64>>,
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

/// A record's key as text: what the maps are keyed by
fn name(key: &RecordKey) -> String {
    key.to_string()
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
        let mut boot = [0u8; 8];
        getrandom::getrandom(&mut boot).map_err(|e| e.to_string())?;
        let rc = api.routing_context().map_err(|e| e.to_string())?;
        let node = Arc::new(Self {
            rt,
            api,
            rc,
            boot: boot.iter().map(|b| format!("{b:02x}")).collect(),
            accounts: Mutex::default(),
            holders: Mutex::default(),
            attached: Mutex::new(true),
            next: AtomicU64::new(1),
            waiting: Mutex::default(),
        });
        let listener = node.clone();
        node.rt.spawn(async move {
            while let Some(update) = updates.recv().await {
                listener.update(update);
            }
        });
        let poller = node.clone();
        node.rt.spawn(async move {
            let mut round = 0u64;
            loop {
                tokio::time::sleep(POLL).await;
                round += 1;
                poller.poll(round).await;
            }
        });
        Ok(node)
    }

    /// Run something on the node's runtime
    pub fn spawn(&self, work: impl std::future::Future<Output = ()> + Send + 'static) {
        self.rt.spawn(work);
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
                let Some(route) = call.route_id().map(|r| r.to_string()) else {
                    return;
                };
                let mut accounts = self.accounts.lock().unwrap();
                let Some(account) = accounts.values_mut().find(|a| a.routes.contains(&route))
                else {
                    return;
                };
                let sent = Self::event(&update).is_some_and(|line| Self::send(account, line));
                // The message is also written to the record, where the phone
                // finds it when it is back: the node only says it was not
                // there. At once if nobody listens; after a moment if the
                // phone that seemed to listen does not answer.
                let (node, id) = (self.clone(), call.id());
                if sent {
                    self.waiting.lock().unwrap().insert(id.as_u64());
                }
                self.rt.spawn(async move {
                    if sent {
                        tokio::time::sleep(ANSWER).await;
                        if !node.waiting.lock().unwrap().remove(&id.as_u64()) {
                            return;
                        }
                    }
                    let _ = node.api.app_call_reply(id, HELD.to_vec()).await;
                });
            }
            VeilidUpdate::ValueChange(change) => {
                let key = name(&change.key);
                for account in self.accounts.lock().unwrap().values_mut() {
                    if account.records.contains_key(&key) {
                        account.dirty.insert(key.clone());
                        if let Some(line) = Self::event(&update) {
                            Self::send(account, line);
                        }
                    }
                }
            }
            VeilidUpdate::RouteChange(change) => {
                let dead: Vec<String> = change.dead_routes.iter().map(|r| r.to_string()).collect();
                let remote: Vec<String> =
                    change.dead_remote_routes.iter().map(|r| r.to_string()).collect();
                for account in self.accounts.lock().unwrap().values_mut() {
                    let mine = dead.iter().any(|r| account.routes.contains(r));
                    if !mine && remote.is_empty() {
                        continue;
                    }
                    let sent = Self::event(&update).is_some_and(|line| Self::send(account, line));
                    for r in &dead {
                        account.routes.remove(r);
                    }
                    if !sent {
                        account.dead_remotes.extend(remote.iter().cloned());
                        let extra = account.dead_remotes.len().saturating_sub(MAX_MISSED);
                        account.dead_remotes.drain(..extra);
                    }
                }
            }
            VeilidUpdate::Attachment(state) => {
                let attached = state.state.is_attached() && state.public_internet_ready;
                let mut was = self.attached.lock().unwrap();
                if *was != attached {
                    *was = attached;
                    let line = json!({ "attached": attached }).to_string();
                    for account in self.accounts.lock().unwrap().values_mut() {
                        Self::send(account, line.clone());
                    }
                }
            }
            _ => {}
        }
    }

    /// Compare what the network holds with what the node has fetched, for
    /// every watched record. Watches are best-effort; this is what makes a
    /// change reach the phone within a minute or so regardless.
    async fn poll(self: &Arc<Self>, round: u64) {
        let slow_round = round.is_multiple_of((POLL_AWAY.as_secs() / POLL.as_secs()).max(1));
        let work: Vec<(String, RecordKey, Option<ValueSubkeyRangeSet>)> = {
            let accounts = self.accounts.lock().unwrap();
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
            let Ok(report) =
                self.rc.inspect_dht_record(key.clone(), subkeys, DHTReportScope::SyncGet).await
            else {
                continue;
            };
            let Ok(report) = serde_json::to_value(&report) else {
                continue;
            };
            let newer = newer_on_network(&report);
            if newer.is_empty() {
                continue;
            }
            let mut accounts = self.accounts.lock().unwrap();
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
            let mut accounts = self.accounts.lock().unwrap();
            let account = accounts.entry(id.to_owned()).or_default();
            account.down = Some((mine, tx));
            account.seen = None;
            let hello = json!({ "hello": {
                "boot": self.boot,
                "attached": *self.attached.lock().unwrap(),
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
        let mut accounts = self.accounts.lock().unwrap();
        if let Some(account) = accounts.get_mut(id) {
            if account.down.as_ref().is_some_and(|(n, _)| *n == mine) {
                account.down = None;
                account.seen = Some(Instant::now());
            }
        }
    }

    // ----------------------------------------------------------- operations

    fn record<T>(
        &self,
        id: &str,
        key: &RecordKey,
        with: impl FnOnce(&mut Record) -> T,
    ) -> VeilidAPIResult<T> {
        let mut accounts = self.accounts.lock().unwrap();
        accounts
            .get_mut(id)
            .and_then(|a| a.records.get_mut(&name(key)))
            .map(with)
            .ok_or_else(|| generic("record not open"))
    }

    /// Let go of a record for an account; true if no account holds it now
    fn release(&self, id: &str, key: &RecordKey) -> bool {
        let key = name(key);
        let had = self
            .accounts
            .lock()
            .unwrap()
            .get_mut(id)
            .is_some_and(|a| a.records.remove(&key).is_some());
        if !had {
            return false;
        }
        let mut holders = self.holders.lock().unwrap();
        match holders.get_mut(&key) {
            Some(n) if *n > 1 => {
                *n -= 1;
                false
            }
            _ => {
                holders.remove(&key);
                true
            }
        }
    }

    /// Do one operation for an account and give its result as the phone's
    /// own Veilid library would have
    pub async fn op(self: &Arc<Self>, id: &str, req: &Value) -> VeilidAPIResult<Value> {
        let op = req.get("op").and_then(Value::as_str).unwrap_or("");
        match op {
            "state" => Ok(json!({ "attached": *self.attached.lock().unwrap(), "boot": self.boot })),
            "open" | "create" => {
                let (descriptor, writer) = if op == "open" {
                    let key: RecordKey = field(req, "key")?;
                    let writer: Option<KeyPair> = field(req, "writer")?;
                    (self.rc.open_dht_record(key, writer.clone(), None).await?, writer)
                } else {
                    let kind: u32 = field(req, "kind")?;
                    let schema: DHTSchema = field(req, "schema")?;
                    let owner: Option<KeyPair> = field(req, "owner")?;
                    // The phone opens it again with the owner's keys, which
                    // is when the writer is noted
                    (self.rc.create_dht_record(CryptoKind::from(kind), schema, owner).await?, None)
                };
                let key = descriptor.key().clone();
                let fresh = {
                    let mut accounts = self.accounts.lock().unwrap();
                    let account = accounts.entry(id.to_owned()).or_default();
                    match account.records.get_mut(&name(&key)) {
                        Some(record) => {
                            if writer.is_some() {
                                record.writer = writer;
                            }
                            false
                        }
                        None => {
                            account.records.insert(
                                name(&key),
                                Record {
                                    key: key.clone(),
                                    writer,
                                    watch: None,
                                    told: HashMap::new(),
                                },
                            );
                            true
                        }
                    }
                };
                if fresh {
                    *self.holders.lock().unwrap().entry(name(&key)).or_insert(0) += 1;
                }
                out(descriptor)
            }
            "close" | "delete" => {
                let key: RecordKey = field(req, "key")?;
                if self.release(id, &key) {
                    if op == "close" {
                        self.rc.close_dht_record(key).await?;
                    } else {
                        self.rc.delete_dht_record(key).await?;
                    }
                }
                Ok(Value::Null)
            }
            "get" => {
                let key: RecordKey = field(req, "key")?;
                self.record(id, &key, |_| ())?;
                let subkey: ValueSubkey = field(req, "subkey")?;
                let force: bool = field(req, "force")?;
                let value = self.rc.get_dht_value(key.clone(), subkey, force).await?;
                if force {
                    // The phone is reading the record from the network: it
                    // has heard of the change
                    if let Some(account) = self.accounts.lock().unwrap().get_mut(id) {
                        account.dirty.remove(&name(&key));
                    }
                }
                out(value)
            }
            "set" => {
                let key: RecordKey = field(req, "key")?;
                let writer = self.record(id, &key, |r| r.writer.clone())?;
                let subkey: ValueSubkey = field(req, "subkey")?;
                let data = bytes(req, "data")?;
                let options = SetDHTValueOptions { writer, ..Default::default() };
                let result =
                    self.rc.set_dht_value(key.clone(), subkey, data, Some(options)).await?;
                if result.is_none() {
                    // Written. A node is not told of its own writes, so tell
                    // any other account on this relay that holds the record.
                    let mut accounts = self.accounts.lock().unwrap();
                    for (other, account) in accounts.iter_mut() {
                        if other != id && account.records.contains_key(&name(&key)) {
                            let mut subkeys = ValueSubkeyRangeSet::new();
                            subkeys.insert(subkey);
                            Self::changed(account, &key, subkeys);
                        }
                    }
                }
                out(result)
            }
            "watch" => {
                let key: RecordKey = field(req, "key")?;
                let subkeys: Option<ValueSubkeyRangeSet> = field(req, "subkeys")?;
                self.record(id, &key, |r| r.watch = Some(subkeys.clone()))?;
                out(self.rc.watch_dht_values(key, subkeys, None, None).await?)
            }
            "flush" => {
                let key: RecordKey = field(req, "key")?;
                self.record(id, &key, |_| ())?;
                let ms: u64 = field(req, "timeout_ms")?;
                let timeout = (ms > 0).then(|| Duration::from_millis(ms));
                out(self.rc.flush_dht_record(key, timeout).await?)
            }
            "route_new" => {
                let blob = self.api.new_private_route().await?;
                let mut accounts = self.accounts.lock().unwrap();
                accounts.entry(id.to_owned()).or_default().routes.insert(blob.route_id.to_string());
                out(blob)
            }
            "route_release" => {
                let route: RouteId = field(req, "route")?;
                let mine = self
                    .accounts
                    .lock()
                    .unwrap()
                    .get_mut(id)
                    .is_some_and(|a| a.routes.remove(&route.to_string()));
                if mine {
                    self.api.release_private_route(route)?;
                }
                Ok(Value::Null)
            }
            "route_import" => out(self.api.import_remote_private_route(bytes(req, "blob")?)?),
            "call" => {
                let target: Target = field(req, "target")?;
                let answer = self.rc.app_call(target, bytes(req, "message")?).await?;
                Ok(Value::String(BASE64URL_NOPAD.encode(&answer)))
            }
            "reply" => {
                let call: String = field(req, "call")?;
                let call: u64 = call.parse().map_err(|_| generic("bad 'call'"))?;
                // Too late if the node has answered in the phone's place
                if self.waiting.lock().unwrap().remove(&call) {
                    self.api.app_call_reply(OperationId::new(call), bytes(req, "message")?).await?;
                }
                Ok(Value::Null)
            }
            _ => Err(generic(format!("unknown operation '{op}'"))),
        }
    }

    /// Forget an account: close what it had open and release its routes
    pub async fn forget(self: &Arc<Self>, id: &str) {
        let Some(account) = self.accounts.lock().unwrap().remove(id) else {
            return;
        };
        for route in account.routes {
            if let Ok(route) = serde_json::from_value::<RouteId>(Value::String(route)) {
                let _ = self.api.release_private_route(route);
            }
        }
        for (key, record) in account.records {
            let last = {
                let mut holders = self.holders.lock().unwrap();
                match holders.get_mut(&key) {
                    Some(n) if *n > 1 => {
                        *n -= 1;
                        false
                    }
                    _ => {
                        holders.remove(&key);
                        true
                    }
                }
            };
            if last {
                let _ = self.rc.close_dht_record(record.key).await;
            }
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
