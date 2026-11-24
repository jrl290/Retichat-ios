#!/usr/bin/env python3
"""A stock LXMF client on the stage-4 network (rig.sh): the other end of the
moved app's chats. Stock RNS and LXMF from the venv, nothing of RFed's.

    lxmf_peer.py <folder> <hub port> <node identity hash>

It keeps its identity in <folder>, announces its lxmf.delivery, takes the
node's lxmf.propagation for its propagation node, and reads commands, one a
line, from the pipe <folder>/commands; each outcome is a line on stdout:

    SEND <address> <text>        a message, delivered directly when it can be, else propagated
    PROPAGATE <address> <text>   a message sent PROPAGATED (stamped as stock LXMF does)
    SYNC                         get what the propagation node holds for it
    ANNOUNCE                     announce its lxmf.delivery
    QUIT

Every message it is delivered is printed with its content and its source.
"""
import os
import sys
import threading
import time

import RNS
import LXMF

folder, port, node = sys.argv[1], int(sys.argv[2]), sys.argv[3]
os.makedirs(os.path.join(folder, "rns"), exist_ok=True)
with open(os.path.join(folder, "rns", "config"), "w") as f:
    f.write(f"""[reticulum]
  enable_transport = No
  share_instance = No
  panic_on_interface_error = No
  discover_interfaces = No
  respond_to_probes = No
[logging]
  loglevel = 3
[interfaces]
  [[hub]]
    type = TCPClientInterface
    enabled = Yes
    target_host = 127.0.0.1
    target_port = {port}
""")


def say(*words):
    print(time.strftime("%H:%M:%S"), *words, flush=True)


RNS.Reticulum(os.path.join(folder, "rns"))
id_path = os.path.join(folder, "identity")
identity = RNS.Identity.from_file(id_path) if os.path.exists(id_path) else RNS.Identity()
identity.to_file(id_path)
router = LXMF.LXMRouter(identity=identity, storagepath=os.path.join(folder, "lxmf"))
me = router.register_delivery_identity(identity, display_name="stage4 peer")
node_identity = bytes.fromhex(node)
propagation = RNS.Destination.hash_from_name_and_identity("lxmf.propagation", node_identity)
router.set_outbound_propagation_node(propagation)


def delivered(message):
    say("DELIVERED", RNS.hexrep(message.source_hash, delimit=False), repr(message.content_as_string()),
        "method", message.method)


router.register_delivery_callback(delivered)
me.announce()
say("READY", "address", RNS.hexrep(me.hash, delimit=False), "public key", identity.get_public_key().hex())


def recipient(address):
    dest = bytes.fromhex(address)
    if not RNS.Transport.has_path(dest):
        RNS.Transport.request_path(dest)
    end = time.time() + 30
    while RNS.Identity.recall(dest) is None and time.time() < end:
        time.sleep(0.1)
    found = RNS.Identity.recall(dest)
    return found and RNS.Destination(found, RNS.Destination.OUT, RNS.Destination.SINGLE, "lxmf", "delivery")


def send(address, text, method):
    dest = recipient(address)
    if not dest:
        say("SENT", address, "no key known")
        return
    message = LXMF.LXMessage(dest, me, text, desired_method=method)
    if method == LXMF.LXMessage.DIRECT:
        message.try_propagation_on_fail = True

    def outcome(m):
        say("SENT", address, repr(text), "state", m.state, "method", m.method)

    message.register_delivery_callback(outcome)
    message.register_failed_callback(outcome)
    router.handle_outbound(message)
    say("QUEUED", address, repr(text), "method", method)


pipe = os.path.join(folder, "commands")
if not os.path.exists(pipe):
    os.mkfifo(pipe)
while True:
    with open(pipe) as commands:
        for line in commands:
            words = line.split()
            if not words:
                continue
            if words[0] == "SEND" and len(words) >= 3:
                threading.Thread(target=send, args=(words[1], " ".join(words[2:]), LXMF.LXMessage.DIRECT), daemon=True).start()
            elif words[0] == "PROPAGATE" and len(words) >= 3:
                threading.Thread(target=send, args=(words[1], " ".join(words[2:]), LXMF.LXMessage.PROPAGATED), daemon=True).start()
            elif words[0] == "SYNC":
                router.request_messages_from_propagation_node(identity)
                say("SYNCING")
            elif words[0] == "ANNOUNCE":
                me.announce()
                say("ANNOUNCED")
            elif words[0] == "QUIT":
                say("QUIT")
                os._exit(0)
            else:
                say("UNKNOWN", line.strip())
