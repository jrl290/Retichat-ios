#!/bin/zsh
# Stage 4 of app-links APPS-NEW-PROTOCOL-PLAN.md: the moved iOS app on a private
# test network, beside today's node and today's app.
#
# > See DESIGN_PRINCIPLES.md — must be considered on every reply.
#
#   rig.sh start <run folder> <new node's identity file> <today's node's identity file>
#   rig.sh stop <run folder>
#
# One stock Reticulum transport node (the hub, rnsd) joins everything, on
# 127.0.0.1:$PORT (47305 by default): the new node (RFed-python, RFed-spec-next
# RFed.md version 3), today's node (an RFed-rust build), the push bridge
# (push-new-form's apns_bridge, every push written to a file and sent to no
# one), and the apps in the simulators. Every config is in the run folder, no
# AutoInterface, no transport but the hub's. The new node lists today's node
# for the transition (§11.2), as RFed-python's side-by-side rig does; LXMF's
# flexibility at the new node is RFed-python's 8 (§8).
#
# The nodes keep the identities given, so the app's default node (one constant,
# UserPreferences.defaultRfedNodeIdentityHash) holds across runs.
#
# Programs, from the environment (defaults: the M5's):
#   PY       the venv's python, with RNS and LXMF
#   RNSD     the venv's rnsd
#   RFED_PY  an RFed-python checkout
#   RFED_OLD today's node: an RFed-rust build of rfed
#   BRIDGE   push-new-form's apns_bridge
#   BRIDGE_DIR  a folder with the bridge's bridge.conf, identity and key.p8
#   FCM_BRIDGE  push-new-form's fcm_bridge, started too when FCM_BRIDGE_DIR (its
#               bridge.conf, identity and account.json) is there
setopt nonomatch
PORT=${PORT:-47305}
PY=${PY:-$HOME/Offline/Reticulum/.venv/bin/python}
RNSD=${RNSD:-$HOME/Offline/Reticulum/.venv/bin/rnsd}
RFED_PY=${RFED_PY:-$HOME/Offline/Reticulum/RFed-python}
RFED_OLD=${RFED_OLD:-$HOME/Offline/side-by-side-ws/node/RFed-rust/target/release/rfed}
BRIDGE=${BRIDGE:-$HOME/Offline/Reticulum/push-build/RFed-rust/target/release/apns_bridge}
BRIDGE_DIR=${BRIDGE_DIR:-$HOME/Offline/apps-new-protocol/s4w/bridge}
FCM_BRIDGE=${FCM_BRIDGE:-$HOME/Offline/Reticulum/push-build/RFed-rust/target/release/fcm_bridge}
FCM_BRIDGE_DIR=${FCM_BRIDGE_DIR:-$HOME/Offline/apps-new-protocol/s4w/fcm-bridge}

client() {  # a Reticulum config with one interface to the hub, transport off
  mkdir -p $1
  cat > $1/config <<CFG
[reticulum]
  enable_transport = No
  share_instance = No
  panic_on_interface_error = No
  discover_interfaces = No
  respond_to_probes = No
[logging]
  loglevel = ${2:-4}
[interfaces]
  [[hub]]
    type = TCPClientInterface
    enabled = Yes
    target_host = 127.0.0.1
    target_port = $PORT
CFG
}

case $1 in
start)
  RUN=$2; NEW_ID=$3; OLD_ID=$4
  [ -n "$RUN" ] && [ -f "$NEW_ID" ] && [ -f "$OLD_ID" ] || { sed -n '6,8p' $0; exit 2; }
  [ -e "$RUN" ] && { echo "the run folder exists: $RUN"; exit 1; }
  lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 && { echo "port $PORT on 127.0.0.1 is taken"; exit 1; }
  mkdir -p $RUN/hub $RUN/new-node $RUN/old-node
  # The hub: the one transport node.
  cat > $RUN/hub/config <<CFG
[reticulum]
  enable_transport = Yes
  share_instance = No
  panic_on_interface_error = Yes
  discover_interfaces = No
  respond_to_probes = No
[logging]
  loglevel = 4
[interfaces]
  [[apps]]
    type = TCPServerInterface
    enabled = Yes
    listen_ip = 127.0.0.1
    listen_port = $PORT
CFG
  (nohup $RNSD --config $RUN/hub > $RUN/hub.log 2>&1 < /dev/null & echo $! > $RUN/hub.pid)
  for i in {1..50}; do lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.2; done
  OLD_NODE_HASH=$($PY -c "import RNS,sys; i=RNS.Identity.from_file(sys.argv[1]); print(RNS.Destination.hash(i,'rfed','node').hex())" $OLD_ID)
  # Today's node: the settings of RFed-python's rig (production's template), one interface to the hub.
  cp $OLD_ID $RUN/old-node/identity
  cat > $RUN/old-node/config <<CFG
[reticulum]
  share_instance = No
  enable_transport = No
  panic_on_interface_error = No
[interfaces]
  [[hub]]
    type = TCPClientInterface
    enabled = Yes
    target_host = 127.0.0.1
    target_port = $PORT
[node]
  name = old-node
  announce_interval_minutes = 360
  announce_at_start = yes
  lxmf_propagation = yes
  lxmf_propagation_autopeer = yes
[storage]
  limit_mb = 2000
  channel_transfer_limit_mb = 100
  channel_sync_limit_mb = 1000
[peering]
  from_static_only = no
  peering_cost = 18
  owner_offline_secs = 90
[policy.default]
  stamp_cost = 8
  stamp_flexibility = 3
  deferred_queue_limit = 256
  allow_notify_registration = yes
  allow_subscription = yes
  trusted_backup_only = no
[policy.vip]
  stamp_cost = 4
  stamp_flexibility = 2
  deferred_queue_limit = 2048
CFG
  (cd $RUN/old-node && nohup $RFED_OLD --config $RUN/old-node --announce-interval 2 > $RUN/old-node.log 2>&1 < /dev/null & echo $! > $RUN/old-node.pid)
  # The new node: its name, and today's node listed for the transition.
  cp $NEW_ID $RUN/new-node/identity
  client $RUN/new-node/rns 6
  printf '[node]\nname = new-node\n\n[peering]\nstatic_peers = %s\nfrom_static_only = no\n' $OLD_NODE_HASH > $RUN/new-node/config
  (cd $RFED_PY && nohup $PY -u -m rfed --config $RUN/new-node --rnsconfig $RUN/new-node/rns > $RUN/new-node.log 2>&1 < /dev/null & echo $! > $RUN/new-node.pid)
  # The bridge, which reaches the hub on the same port.
  (cd $BRIDGE_DIR && HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 NO_PROXY= \
     nohup $BRIDGE --config $BRIDGE_DIR/bridge.conf --debug > $RUN/bridge.log 2>&1 < /dev/null & echo $! > $RUN/bridge.pid)
  if [ -f $FCM_BRIDGE_DIR/bridge.conf ]; then
    (cd $FCM_BRIDGE_DIR && HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 NO_PROXY= \
       nohup $FCM_BRIDGE --config $FCM_BRIDGE_DIR/bridge.conf --debug > $RUN/fcm-bridge.log 2>&1 < /dev/null & echo $! > $RUN/fcm-bridge.pid)
  fi
  sleep 3
  for p in hub old-node new-node bridge fcm-bridge; do [ -f $RUN/$p.pid ] && printf '%-10s pid %s %s\n' $p $(cat $RUN/$p.pid) "$(kill -0 $(cat $RUN/$p.pid) 2>/dev/null && echo runs || echo GONE)"; done
  ;;
stop)
  RUN=$2
  for p in fcm-bridge bridge new-node old-node hub; do [ -f $RUN/$p.pid ] && kill $(cat $RUN/$p.pid) 2>/dev/null && echo "stopped $p"; done
  ;;
*)
  sed -n '6,8p' $0
  ;;
esac
