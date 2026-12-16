//! RFed's standard for the iOS app (RFed-spec-next `RFed.md`, version 3):
//! C calls over app-links' `rfed_app`, the same facade the Android binding
//! wraps, and the router's propagation carrier on the app's held link.
//!
//! > See DESIGN_PRINCIPLES.md — must be considered on every reply.
//!
//! Bytes cross as pointer and length, structure as JSON text. A returned
//! string is freed with `rns_free_string`, returned bytes with
//! `rns_free_bytes`. NULL or -1 means an error, which `rns_last_error` names.
//! Callbacks run on a thread of the stack's, never the caller's: hop to the
//! main actor before touching the UI.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::sync::Arc;

use app_links::rfed::{self, Address, UploadInLxmfTerms};
use app_links::{rfed_app, AppLinks};
use lxmf_rust::lxm_router::{CarriedUpload, CarrierDone, PropagationCarrier, UploadDone};
use lxmf_rust::LxmfClient;
use reticulum_rust::ffi as rns;
use reticulum_rust::identity::Identity;

/// A callback with JSON text.
pub type RetichatRfedJsonCallback = extern "C" fn(context: *mut c_void, json: *const c_char);
/// A callback with one flag (0 or 1).
pub type RetichatRfedFlagCallback = extern "C" fn(context: *mut c_void, value: i32);

/// The caller's context, handed back to its callback on a thread of the stack's.
#[derive(Clone, Copy)]
struct Context(*mut c_void);
unsafe impl Send for Context {}
unsafe impl Sync for Context {}

fn bytes(ptr: *const u8, len: u32) -> Vec<u8> {
    if ptr.is_null() || len == 0 {
        return Vec::new();
    }
    unsafe { std::slice::from_raw_parts(ptr, len as usize).to_vec() }
}

fn text(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

fn string_out(value: String) -> *mut c_char {
    CString::new(value).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// `value` as a JSON string.
fn json_text(value: &str) -> String {
    let mut out = String::from("\"");
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push(' '),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn bytes_out(value: Vec<u8>, out_len: *mut u32) -> *mut u8 {
    if !out_len.is_null() {
        unsafe { *out_len = value.len() as u32 };
    }
    if value.is_empty() {
        return std::ptr::null_mut();
    }
    Box::into_raw(value.into_boxed_slice()) as *mut u8
}

fn fail<T>(error: impl Into<String>, nothing: T) -> T {
    rns::set_error(error.into());
    nothing
}

fn identity(handle: u64) -> Option<Identity> {
    rns::get_handle::<Identity>(handle)
}

fn json_callback(callback: RetichatRfedJsonCallback, context: *mut c_void) -> Arc<dyn Fn(String) + Send + Sync> {
    let context = Context(context);
    Arc::new(move |json: String| {
        let context = context;
        if let Ok(json) = CString::new(json) {
            callback(context.0, json.as_ptr());
        }
    })
}

/// Home and backup nodes' link addresses, 16 bytes each, end to end.
fn addresses(ptr: *const u8, len: u32) -> Vec<Address> {
    bytes(ptr, len).chunks_exact(16).map(|c| c.try_into().expect("16 bytes")).collect()
}

// ── The node ────────────────────────────────────────────────────────────────

/// What the app knows of the node whose identity hash is `node_identity`
/// (16 bytes), as JSON: `link`, `propagation`, `heard`, `name`, `cost`,
/// `version`, `backup`, `usable`, `lxmf_asks`, `lxmf_limit`.
#[no_mangle]
pub extern "C" fn retichat_rfed_node(node_identity: *const u8, len: u32) -> *mut c_char {
    let node = bytes(node_identity, len);
    if node.len() != 16 {
        return fail("node identity: 16 bytes wanted", std::ptr::null_mut());
    }
    string_out(rfed_app::node(&node).to_string())
}

// ── Requests, answers, pushes ───────────────────────────────────────────────

/// The data of the request a JSON object describes (`rfed_app::request`).
#[no_mangle]
pub extern "C" fn retichat_rfed_request(object: *const c_char, out_len: *mut u32) -> *mut u8 {
    match text(object).ok_or_else(|| "no request".to_owned()).and_then(|o| rfed_app::request(&o)) {
        Ok((_, data)) => bytes_out(data, out_len),
        Err(e) => fail(e, std::ptr::null_mut()),
    }
}

/// The node's answer to the request on `path`, read into JSON (`rfed_app::read`).
#[no_mangle]
pub extern "C" fn retichat_rfed_read(path: *const c_char, answer: *const u8, len: u32) -> *mut c_char {
    let Some(path) = text(path) else { return fail("no path", std::ptr::null_mut()) };
    string_out(rfed_app::read(&path, &bytes(answer, len)).to_string())
}

/// A push from the node, read into JSON; `null` when not the standard's form.
#[no_mangle]
pub extern "C" fn retichat_rfed_read_push(path: *const c_char, data: *const u8, len: u32) -> *mut c_char {
    let Some(path) = text(path) else { return fail("no path", std::ptr::null_mut()) };
    string_out(rfed_app::read_push(&path, &bytes(data, len)).to_string())
}

/// What the device sends after a hello (`rfed_app::after_hello`).
#[no_mangle]
pub extern "C" fn retichat_rfed_after_hello(own: *const c_char, hello: *const c_char) -> *mut c_char {
    match (text(own), text(hello)) {
        (Some(own), Some(hello)) => match rfed_app::after_hello(&own, &hello) {
            Ok(after) => string_out(after.to_string()),
            Err(e) => fail(e, std::ptr::null_mut()),
        },
        _ => fail("own and hello wanted", std::ptr::null_mut()),
    }
}

// ── The held link's hello ───────────────────────────────────────────────────

/// Say `/hello` (`active`, and `since` when it is 0 or more) on each new held
/// link to `node_link`, after its identify; the link is ACTIVE only once the
/// node accepts it. `callback` gets each outcome as JSON. Call before the link
/// opens. 0, or -1.
#[no_mangle]
pub extern "C" fn retichat_rfed_set_hello(
    node_link: *const u8,
    len: u32,
    active: u8,
    since: i64,
    callback: RetichatRfedJsonCallback,
    context: *mut c_void,
) -> i32 {
    let link = bytes(node_link, len);
    if link.len() != 16 {
        return fail("node link: 16 bytes wanted", -1);
    }
    let since = (since >= 0).then_some(since as u64);
    rfed_app::set_hello(&link, active != 0, since, json_callback(callback, context));
    0
}

/// Call `callback` with the identity hash (hex) of each node whose
/// `lxmf.propagation` announce is heard with LXMF's terms (§8): the event the
/// app hands its router the carrier on. One for the process. 0.
#[no_mangle]
pub extern "C" fn retichat_rfed_on_propagation_heard(callback: RetichatRfedJsonCallback, context: *mut c_void) -> i32 {
    rfed_app::on_propagation_heard(json_callback(callback, context));
    0
}

/// Call `callback` with each node's `rfed.link` announce that arrives, a path
/// response included, as JSON: `{"node", "link", "name", "version", "backup",
/// "usable", "hops"}`, `hops` null when no path is held (`rfed_app::on_node_heard`).
/// Home's, and the path response of the node home named as the backup
/// (`retichat_rfed_backup_named`). One for the process. 0.
#[no_mangle]
pub extern "C" fn retichat_rfed_on_node_heard(callback: RetichatRfedJsonCallback, context: *mut c_void) -> i32 {
    rfed_app::on_node_heard(json_callback(callback, context));
    0
}

/// The node at `link` (16 bytes) that home named as the backup (`/backup`),
/// as `retichat_rfed_on_node_heard` gives a node, when Reticulum holds its
/// announce; else `null`, once its path is asked for: the path response then
/// comes to that callback (`rfed_app::backup_named`).
#[no_mangle]
pub extern "C" fn retichat_rfed_backup_named(link: *const u8, len: u32) -> *mut c_char {
    let link = bytes(link, len);
    if link.len() != 16 {
        return fail("link: 16 bytes wanted", std::ptr::null_mut());
    }
    string_out(rfed_app::backup_named(&link).to_string())
}

/// The hello, then each request of `requests` (a JSON list of objects as
/// `retichat_rfed_request` takes them), in turn on one link to `node_link`
/// identified as the identity of handle `device`: for the notification
/// extension, which holds no link. BLOCKS until the answers come, the link
/// fails, or `ceiling_secs` pass (the extension's own end, which the system
/// sets); the result as JSON: `{"ok": true, "answers": [...]}` or `{"ok":
/// false, "reason"}`.
#[no_mangle]
pub extern "C" fn retichat_rfed_hello_then(
    node_link: *const u8,
    len: u32,
    device: u64,
    requests: *const c_char,
    ceiling_secs: f64,
) -> *mut c_char {
    let Some(device) = identity(device) else { return string_out(r#"{"ok":false,"reason":"invalid device handle"}"#.to_owned()) };
    let requests = text(requests).unwrap_or_else(|| "[]".to_owned());
    let (tx, rx) = std::sync::mpsc::sync_channel::<String>(1);
    let done: Arc<dyn Fn(String) + Send + Sync> = Arc::new(move |reply: String| {
        let _ = tx.try_send(reply);
    });
    if let Err(e) = rfed_app::hello_then(&bytes(node_link, len), &device, &requests, done) {
        return string_out(format!(r#"{{"ok":false,"reason":{}}}"#, json_text(&e)));
    }
    let ceiling = std::time::Duration::from_secs_f64(ceiling_secs.max(0.0));
    let reply = rx.recv_timeout(ceiling).unwrap_or_else(|_| r#"{"ok":false,"reason":"the extension's time ran out"}"#.to_owned());
    string_out(reply)
}

/// No hello on new links to `node_link` from now on.
#[no_mangle]
pub extern "C" fn retichat_rfed_clear_hello(node_link: *const u8, len: u32) -> i32 {
    AppLinks::set_link_opening(&bytes(node_link, len), None);
    0
}

/// The hello again on the active link held to `node_link` (§10). 1 when it
/// went, 0 when no such link is held.
#[no_mangle]
pub extern "C" fn retichat_rfed_hello_again(node_link: *const u8, len: u32) -> i32 {
    AppLinks::repeat_opening(&bytes(node_link, len)) as i32
}

// ── LXMF on the link (§8) ───────────────────────────────────────────────────

/// The router's propagation carrier to the node whose identity hash is
/// `node_identity`: its uploads and its message get as requests on the held
/// link to the node's `rfed.link` (app-links `rfed::carry_upload`,
/// `rfed::carry_get`), in the terms of LXMF-rust's hook.
pub fn rfed_carrier(node_identity: &[u8], stamp_cost: u32) -> PropagationCarrier {
    let node_link = rfed::link_address(node_identity);
    PropagationCarrier {
        node: rfed::propagation_address(node_identity).to_vec(),
        stamp_cost,
        upload: Arc::new(move |pdata: Vec<u8>, done: UploadDone| {
            rfed::carry_upload(
                &node_link,
                pdata,
                Box::new(move |outcome| {
                    done(match outcome.in_lxmf_terms() {
                        UploadInLxmfTerms::Held => CarriedUpload::Held,
                        UploadInLxmfTerms::Refused(code) => CarriedUpload::Refused(code),
                        UploadInLxmfTerms::NotProved => CarriedUpload::NotProved,
                    })
                }),
            )
        }),
        get: Arc::new(move |data: Vec<u8>, done: CarrierDone| rfed::carry_get(&node_link, data, done)),
    }
}

/// Carry the router's LXMF propagation on the held link to the node whose
/// identity hash is `node_identity`, each upload stamped at `stamp_cost`, the
/// cost the node takes an upload at on the link; with no node (NULL or 0
/// bytes) remove the carrier, and the router links to `lxmf.propagation` as
/// LXMF does. 1 when a carrier reaches a node after the call, 0 when none
/// does, -1 on error. Set it again when that cost changes.
#[no_mangle]
pub extern "C" fn retichat_rfed_set_carrier(client: u64, node_identity: *const u8, len: u32, stamp_cost: u32) -> i32 {
    let Some(client) = rns::get_handle::<Arc<std::sync::Mutex<LxmfClient>>>(client) else {
        return fail("invalid client handle", -1);
    };
    let node = bytes(node_identity, len);
    let carrier = match node.len() {
        0 => None,
        16 => Some(rfed_carrier(&node, stamp_cost)),
        _ => return fail("node identity: 16 bytes wanted", -1),
    };
    let set = client.lock().map_err(|e| e.to_string()).and_then(|client| client.set_propagation_carrier(carrier));
    match set {
        Ok(reached) => reached.is_some() as i32,
        Err(e) => fail(e, -1),
    }
}

// ── Stamps ──────────────────────────────────────────────────────────────────

/// The stamp of a post at `cost` (32 bytes); NULL with `out_len` 0 when the
/// cost is 0, NULL with an error when none was made. Off the main thread.
#[no_mangle]
pub extern "C" fn retichat_rfed_post_stamp(
    channel: *const u8,
    post: *const u8,
    post_len: u32,
    cost: u32,
    out_len: *mut u32,
) -> *mut u8 {
    match rfed_app::post_stamp(&bytes(channel, 16), &bytes(post, post_len), cost) {
        Ok(Some(stamp)) => bytes_out(stamp.to_vec(), out_len),
        Ok(None) => bytes_out(Vec::new(), out_len),
        Err(e) => fail(e, std::ptr::null_mut()),
    }
}

// ── Distros ─────────────────────────────────────────────────────────────────

/// The data of `/distro/register` for the device whose public key is
/// `device_public_key`, under the Distro of identity handle `distro`.
#[no_mangle]
pub extern "C" fn retichat_rfed_distro_register(distro: u64, device_public_key: *const u8, len: u32, out_len: *mut u32) -> *mut u8 {
    let Some(distro) = identity(distro) else { return fail("invalid distro handle", std::ptr::null_mut()) };
    match rfed_app::distro_register(&distro, &bytes(device_public_key, len)) {
        Ok(data) => bytes_out(data, out_len),
        Err(e) => fail(e, std::ptr::null_mut()),
    }
}

/// The data of `/distro/announce`: a new announce of the Distro Address with
/// `app_data`, and the ratchet public key when given (32 bytes). Off the main
/// thread: the first one waits for the address's network stamp.
#[no_mangle]
pub extern "C" fn retichat_rfed_distro_announce(
    distro: u64,
    app_data: *const u8,
    app_data_len: u32,
    ratchet: *const u8,
    ratchet_len: u32,
    out_len: *mut u32,
) -> *mut u8 {
    let Some(distro) = identity(distro) else { return fail("invalid distro handle", std::ptr::null_mut()) };
    let app_data = (!app_data.is_null()).then(|| bytes(app_data, app_data_len));
    let ratchet = (!ratchet.is_null() && ratchet_len > 0).then(|| bytes(ratchet, ratchet_len));
    match rfed_app::distro_announce(&distro, app_data.as_deref(), ratchet.as_deref()) {
        Ok(data) => bytes_out(data, out_len),
        Err(e) => fail(e, std::ptr::null_mut()),
    }
}

/// 1 when `retichat_rfed_distro_announce` would wait now, as the Distro Address
/// has no network stamp yet. It is being made from then on. Else 0, or -1.
#[no_mangle]
pub extern "C" fn retichat_rfed_distro_announce_waits(distro: u64) -> i32 {
    let Some(distro) = identity(distro) else { return fail("invalid distro handle", -1) };
    match rfed_app::distro_announce_waits(&distro) {
        Ok(waits) => waits as i32,
        Err(e) => fail(e, -1),
    }
}

/// The app_data of the Distro's announce, which the standard leaves to the
/// clients (§5.2): today's `[announce name | nil, nil, [SF_RFED_DISTRO]]`, the
/// name cleaned with the announce rules; none for an empty `announce_name`.
#[no_mangle]
pub extern "C" fn retichat_rfed_distro_app_data(announce_name: *const u8, len: u32, out_len: *mut u32) -> *mut u8 {
    let name = bytes(announce_name, len);
    bytes_out(lxmf_rust::distro::distro_announce_app_data((!name.is_empty()).then_some(&name[..])), out_len)
}

/// The data of `/distro/sync`: `message`, the LXMF message for the Distro as
/// LXMF would upload it, marked and stamped at `cost` (`lxmf_asks` of the
/// node). Off the main thread.
#[no_mangle]
pub extern "C" fn retichat_rfed_distro_sync(message: *const u8, len: u32, cost: u32, out_len: *mut u32) -> *mut u8 {
    match rfed_app::distro_sync(&bytes(message, len), cost) {
        Ok(data) => bytes_out(data, out_len),
        Err(e) => fail(e, std::ptr::null_mut()),
    }
}

// ── The alias and its wakes ─────────────────────────────────────────────────

/// A new identity, for the alias: its 64-byte private key is written to
/// `out_private` (64 bytes). 64, or -1.
#[no_mangle]
pub extern "C" fn retichat_rfed_new_identity(out_private: *mut u8) -> i32 {
    if out_private.is_null() {
        return fail("no buffer", -1);
    }
    match Identity::new(true).get_private_key() {
        Ok(key) if key.len() == 64 => {
            unsafe { std::ptr::copy_nonoverlapping(key.as_ptr(), out_private, 64) };
            64
        }
        Ok(_) => fail("a private key of another length", -1),
        Err(e) => fail(e, -1),
    }
}

/// The wake address of the alias of identity handle `alias`, as hex.
#[no_mangle]
pub extern "C" fn retichat_rfed_wake_address(alias: u64) -> *mut c_char {
    match identity(alias).and_then(|alias| rfed_app::wake_address(&alias)) {
        Some(address) => string_out(rfed_app::hex(&address)),
        None => fail("invalid alias handle", std::ptr::null_mut()),
    }
}

/// A wake as a bridge's push carries it (`rfed.wake`, base64 decoded), opened
/// with the alias, as JSON; `names_home` against `home` (16 bytes per node).
#[no_mangle]
pub extern "C" fn retichat_rfed_open_wake(
    alias: u64,
    encrypted: *const u8,
    len: u32,
    home: *const u8,
    home_len: u32,
) -> *mut c_char {
    let Some(alias) = identity(alias) else { return fail("invalid alias handle", std::ptr::null_mut()) };
    string_out(rfed_app::open_wake(&alias, &bytes(encrypted, len), &addresses(home, home_len)))
}

/// Host the alias's wake address, proving every packet that reaches it (§6.5);
/// `callback` gets each wake as JSON. 0, or -1.
#[no_mangle]
pub extern "C" fn retichat_rfed_host_wake(
    alias: u64,
    home: *const u8,
    home_len: u32,
    callback: RetichatRfedJsonCallback,
    context: *mut c_void,
) -> i32 {
    let Some(alias) = identity(alias) else { return fail("invalid alias handle", -1) };
    match rfed_app::host_wake(&alias, addresses(home, home_len), json_callback(callback, context)) {
        Ok(_) => 0,
        Err(e) => fail(e, -1),
    }
}

/// Announce the hosted wake address on the interfaces named, one name a line
/// (NULL: every interface that is up). How many it went on, or -1.
#[no_mangle]
pub extern "C" fn retichat_rfed_announce_wake(alias: u64, interfaces: *const c_char) -> i32 {
    let Some(address) = identity(alias).and_then(|alias| rfed_app::wake_address(&alias)) else {
        return fail("invalid alias handle", -1);
    };
    let names: Vec<String> = match text(interfaces) {
        Some(lines) => lines.lines().map(str::to_owned).collect(),
        None => reticulum_rust::transport::Transport::online_interface_names(),
    };
    match AppLinks::announce_held(&address, None, &names) {
        Ok(count) => count as i32,
        Err(e) => fail(e, -1),
    }
}

/// `/register` (with `token`; `environment` "sandbox", "production" or NULL)
/// or `/unregister` (`token` NULL) at the bridge whose `rfed.push` address is
/// `bridge`, on a link identified with the alias. `callback` gets
/// `{"ok": ...}`. 0 when it went, -1 when it could not (its key not known).
#[no_mangle]
pub extern "C" fn retichat_rfed_bridge_token(
    bridge: *const u8,
    len: u32,
    alias: u64,
    token: *const c_char,
    environment: *const c_char,
    callback: RetichatRfedJsonCallback,
    context: *mut c_void,
) -> i32 {
    let Some(alias) = identity(alias) else { return fail("invalid alias handle", -1) };
    let token = text(token);
    let environment = text(environment);
    let token = token.as_deref().map(|t| (t, environment.as_deref()));
    match rfed_app::bridge_token(&bytes(bridge, len), &alias, token, json_callback(callback, context)) {
        Ok(()) => 0,
        Err(e) => fail(e, -1),
    }
}

/// Today's removal of the push token filed under `device` (its Device
/// Address), one packet to the old removal address of the bridge whose
/// `rfed.push` address is `bridge` (`apple` 1: `apns.unregister`), with a proof
/// asked for (§11). `callback` gets 1 when the bridge proved it, 0 when not.
/// 0 when it went, -1 when it could not.
#[no_mangle]
pub extern "C" fn retichat_rfed_old_token_removal(
    bridge: *const u8,
    len: u32,
    apple: u8,
    device: *const u8,
    device_len: u32,
    callback: RetichatRfedFlagCallback,
    context: *mut c_void,
) -> i32 {
    let context = Context(context);
    let proved: Arc<dyn Fn(bool) + Send + Sync> = Arc::new(move |proved: bool| {
        let context = context;
        callback(context.0, proved as i32)
    });
    match rfed_app::old_token_removal(&bytes(bridge, len), apple != 0, &bytes(device, device_len), proved) {
        Ok(()) => 0,
        Err(e) => fail(e, -1),
    }
}
