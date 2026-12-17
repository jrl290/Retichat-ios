//! Stage 3 of app-links `APPS-NEW-PROTOCOL-PLAN.md`: LXMF-rust's router,
//! driven through the RFed carrier of this binding (`rfed::rfed_carrier`) on
//! the held link that says hello, against a node of RFed's standard.
//!
//! > See DESIGN_PRINCIPLES.md — must be considered on every reply.
//!
//!   carrier_check <rns config dir> <state dir> <node identity hash, hex>
//!
//! One LXMF client a process, as the app runs it: `LxmfClient::start`, the
//! node's `rfed.link` held with the hello (app-links `rfed_app::set_hello`),
//! the router's propagation carried on it (`LxmfClient::set_propagation_carrier`),
//! and the `/lxmf/delivery` push handed to the router
//! (`LxmfClient::ingest_propagated_lxmf`). Commands on stdin, one a line;
//! replies are `@@` and one JSON object:
//!
//!   OPEN                 the held link, with the hello       -> hello, status
//!   CLOSE                close it and hold none               -> closed
//!   ANNOUNCE             announce this client's lxmf.delivery -> announced
//!   TERMS                wait until the node's lxmf.propagation announce,
//!                        LXMF's terms there, is held      -> terms
//!   SEND <dest> <text>   a PROPAGATED message: the router uploads it on the
//!                        carrier                              -> state ..., sent
//!   SYNC                 the router's message get on the carrier -> synced
//!   QUIT
//!
//! Unprompted: `ready`, `status`, `hello`, `delivered` (each message the
//! router takes in), `push` (each `/lxmf/delivery`). Its waits are a test's
//! bounds; each send and get is decided by its own events.

use std::io::BufRead;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use app_links::rfed::{self, Address};
use app_links::{rfed_app, AppLinks, OutboundLinkSetup, OutboundRequestHandler, APP_LINK_ACTIVE};
use lxmf_rust::client::{ClientCallbacks, ClientConfig};
use lxmf_rust::ffi as lxmf;
use lxmf_rust::{LXMessage, LxmfClient};
use reticulum_rust::ffi as rns;
use reticulum_rust::identity::Identity;
use reticulum_rust::link::LinkHandle;
use reticulum_rust::transport::Transport;
use serde_json::json;

const TEST_BOUND: Duration = Duration::from_secs(90);

fn say(event: serde_json::Value) {
    println!("@@{event}");
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 4 {
        eprintln!("usage: carrier_check <rns config dir> <state dir> <node identity hash, hex>");
        std::process::exit(2);
    }
    let (config_dir, state_dir) = (PathBuf::from(&args[1]), PathBuf::from(&args[2]));
    let node_identity = rfed_app::unhex(&args[3]).filter(|h| h.len() == 16).expect("node identity hash: 32 hex");
    std::fs::create_dir_all(&state_dir).expect("state dir");

    let callbacks = ClientCallbacks {
        on_delivery: Some(Arc::new(|m: lxmf::ReceivedMessage| {
            say(json!({"event": "delivered", "content": m.content, "source": rfed_app::hex(&m.source_hash)}))
        })),
        on_announce: None,
        on_sync_complete: Some(Arc::new(|count: u32| say(json!({"event": "synced", "count": count})))),
    };
    let client = Arc::new(
        LxmfClient::start(
            ClientConfig {
                config_dir: config_dir.to_string_lossy().into_owned(),
                lxmf_storage_path: state_dir.join("lxmf").to_string_lossy().into_owned(),
                identity_path: state_dir.join("identity").to_string_lossy().into_owned(),
                create_identity: true,
                display_name: String::new(),
                log_level: -1,
                stamp_cost: None,
                ratchets_mirror_dir: None,
                ratchets_frozen: false,
            },
            callbacks,
        )
        .expect("the LXMF client starts"),
    );
    let node_link: Address = rfed::link_address(&node_identity);
    let propagation = rfed::propagation_address(&node_identity);
    let identity: Identity = rns::get_handle(client.rns.identity_handle).expect("the client's identity");

    AppLinks::register_status_callback(Arc::new(move |dest: &[u8], status: u8, _link: Option<LinkHandle>| {
        if dest == &node_link[..] {
            say(json!({"event": "status", "status": status, "active": status == APP_LINK_ACTIVE}));
        }
    }));
    // As the app sets its link up: identify as this device, the hello as the
    // opening, the router's propagation on the link.
    let ingest = client.clone();
    let pushes: OutboundRequestHandler = Arc::new(move |path: &str, data: &[u8]| {
        if path != rfed::path::LXMF_DELIVERY {
            return false;
        }
        let kept = ingest.ingest_propagated_lxmf(data).unwrap_or(false);
        say(json!({"event": "push", "path": path, "kept": kept, "transient_id": rfed_app::hex(&rfed::transient_id(data))}));
        kept
    });
    AppLinks::set_outbound_link_setup(
        &node_link,
        OutboundLinkSetup {
            identify_as: Some(identity),
            request_handlers: vec![(rfed::path::LXMF_DELIVERY.into(), pushes)],
        },
    );
    rfed_app::set_hello(&node_link, true, None, Arc::new(|json: String| println!("@@{{\"event\":\"hello\",\"answer\":{json}}}")));
    // Until the node's terms are heard (TERMS), no stamp: an upload before
    // then is refused stamp_invalid, which the router takes as invalid.
    client.set_propagation_carrier(Some(retichat_ffi::rfed::rfed_carrier(&node_identity, 0))).expect("the carrier");
    client.set_propagation_node(&propagation).expect("the propagation node");
    say(json!({"event": "ready", "delivery": rfed_app::hex(&client.dest_hash), "node_link": rfed_app::hex(&node_link)}));

    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        let words: Vec<&str> = line.split_whitespace().collect();
        match words.as_slice() {
            ["OPEN"] => {
                if !Transport::has_path(&node_link) {
                    Transport::request_path(&node_link, None, None, None, None);
                }
                AppLinks::open_persistent(&node_link, rfed::APP_NAME, &[rfed::LINK_ASPECT]);
            }
            ["CLOSE"] => {
                AppLinks::close(&node_link);
                say(json!({"event": "closed"}));
            }
            ["ANNOUNCE"] => say(json!({"event": "announced", "ok": client.announce().is_ok()})),
            ["TERMS"] => {
                // The router stamps an upload at the cost the node's
                // lxmf.propagation announce gives, and fails a message whose
                // cost it cannot learn in time, as LXMF does: an app waits for
                // that announce before it uploads.
                if !Transport::has_path(&propagation) {
                    Transport::request_path(&propagation, None, None, None, None);
                }
                let deadline = Instant::now() + TEST_BOUND;
                while rfed::heard_propagation(&node_identity).is_none() && Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(100));
                }
                let terms = rfed::heard_propagation(&node_identity);
                // The stamp an upload on the link goes with, as the apps make
                // it: what LXMF takes at the node, and never below what other
                // nodes take it from this one at.
                if let Some(terms) = terms {
                    client
                        .set_propagation_carrier(Some(retichat_ffi::rfed::rfed_carrier(&node_identity, terms.stamps())))
                        .expect("the carrier at the node's cost");
                }
                say(json!({"event": "terms", "ok": terms.is_some(), "asks": terms.map(|t| t.asks()), "stamps": terms.map(|t| t.stamps()), "cost": terms.map(|t| t.cost)}));
            }
            ["SEND", dest, text @ ..] => {
                let Some(dest) = rfed_app::unhex(dest).filter(|d| d.len() == 16) else {
                    say(json!({"event": "sent", "ok": false, "reason": "a destination of 32 hex"}));
                    continue;
                };
                // The router encrypts to the recipient's key, from its announce.
                if Identity::recall(&dest).is_none() {
                    Transport::request_path(&dest, None, None, None, None);
                }
                let deadline = Instant::now() + Duration::from_secs(30);
                while Identity::recall(&dest).is_none() && Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(50));
                }
                let message = match client.create_message(&dest, &text.join(" "), "", LXMessage::PROPAGATED) {
                    Ok(message) => message,
                    Err(e) => {
                        say(json!({"event": "sent", "ok": false, "reason": e}));
                        continue;
                    }
                };
                if let Err(e) = client.send_message(message) {
                    say(json!({"event": "sent", "ok": false, "reason": e}));
                    continue;
                }
                let started = Instant::now();
                let mut last = None;
                let state = loop {
                    let state = lxmf::message_get_state(message).unwrap_or(LXMessage::FAILED);
                    if last != Some(state) {
                        say(json!({"event": "state", "state": state}));
                        last = Some(state);
                    }
                    if matches!(state, LXMessage::SENT | LXMessage::DELIVERED | LXMessage::FAILED | LXMessage::REJECTED)
                        || started.elapsed() > TEST_BOUND
                    {
                        break state;
                    }
                    std::thread::sleep(Duration::from_millis(100));
                };
                say(json!({"event": "sent", "ok": state == LXMessage::SENT, "state": state,
                           "took": started.elapsed().as_secs_f64()}));
            }
            ["SYNC"] => match client.sync_from_propagation_node(&propagation) {
                Ok(()) => say(json!({"event": "syncing"})),
                Err(e) => say(json!({"event": "synced", "ok": false, "reason": e})),
            },
            ["QUIT"] => break,
            _ => say(json!({"event": "error", "line": line})),
        }
    }
    let _ = client.shutdown();
    std::process::exit(0);
}
