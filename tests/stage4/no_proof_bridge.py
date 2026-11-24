#!/usr/bin/env python3
"""A test push bridge's stand-in that never proves the old-form token removal.

For the rig's check of RFed-spec-next RFed.md §11 (item 23): a removal the
bridge does not prove is sent once more at the device's next start, and never
again after that or at any other time.

It holds the bridge's identity and its two addresses: the old removal
(`apns.unregister` or `fcm.unregister`), which proves nothing, and `rfed.push`,
which answers nothing. Each packet, link and request that reaches them is
logged with the time. The bridge itself must be stopped first: the two never
run at once.

    no_proof_bridge.py <rns config dir> <bridge identity file> apns|fcm <log>

`kill -USR1` announces both addresses again, the event a device waits for when
it has not heard the bridge; a removal sent then would be a second send in one
run. `kill -TERM` ends it.
"""
import signal
import sys
import time

import RNS

config, identity_path, kind, log_path = sys.argv[1:5]
if kind not in ("apns", "fcm"):
    sys.exit("the kind is apns or fcm")

log = open(log_path, "a", buffering=1)


def say(text):
    log.write(f"{time.strftime('%H:%M:%S')} {text}\n")


RNS.Reticulum(config)
identity = RNS.Identity.from_file(identity_path)
if identity is None:
    sys.exit(f"no identity in {identity_path}")

removal = RNS.Destination(identity, RNS.Destination.IN, RNS.Destination.SINGLE, kind, "unregister")
removal.set_proof_strategy(RNS.Destination.PROVE_NONE)
removal.set_packet_callback(
    lambda data, packet: say(f"a removal reached {kind}.unregister ({len(data)} bytes): not proved"))
removal.set_link_established_callback(lambda link: say(f"a link to {kind}.unregister"))

push = RNS.Destination(identity, RNS.Destination.IN, RNS.Destination.SINGLE, "rfed", "push")
push.set_proof_strategy(RNS.Destination.PROVE_NONE)
push.set_link_established_callback(lambda link: say("a link to rfed.push"))
push.set_packet_callback(lambda data, packet: say(f"a packet to rfed.push ({len(data)} bytes)"))


def refused(path):
    def handler(path_, data, request_id, link_id, remote_identity, requested_at):
        say(f"a request {path} at rfed.push: not answered")
        return None
    return handler


for path in ("/register", "/unregister"):
    push.register_request_handler(path, response_generator=refused(path), allow=RNS.Destination.ALLOW_ALL)


def announce(*_):
    removal.announce()
    push.announce()
    say(f"announced {kind}.unregister {RNS.prettyhexrep(removal.hash)} and rfed.push {RNS.prettyhexrep(push.hash)}")


def end(*_):
    say("ended")
    sys.exit(0)


signal.signal(signal.SIGUSR1, announce)
signal.signal(signal.SIGTERM, end)
say(f"started with the identity {RNS.prettyhexrep(identity.hash)}")
announce()
while True:
    time.sleep(3600)
