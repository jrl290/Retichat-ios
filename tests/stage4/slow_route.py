#!/usr/bin/env python3
"""A slow route for the rig: a TCP proxy on 127.0.0.1 that holds each chunk a
while in each direction, so that a device's link to its node has a round trip
over 1 second (RFed-spec-next RFed.md §6.5, a low data rate connection).
Order is kept and nothing is dropped; only the time changes.

    slow_route.py <listen port> <hub port> <seconds each way> <log>

A device's interface row (or, in an Android emulator, `adb reverse`) points
at the listen port instead of the hub's.
"""
import asyncio
import sys
import time

listen, hub, delay, log_path = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
log = open(log_path, "a", buffering=1)


def say(text):
    log.write(f"{time.strftime('%H:%M:%S')} {text}\n")


async def pipe(reader, writer, name):
    held = asyncio.Queue()

    async def deliver():
        while True:
            due, data = await held.get()
            if data is None:
                break
            wait = due - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            try:
                writer.write(data)
                await writer.drain()
            except (ConnectionError, OSError):
                break
        writer.close()

    delivering = asyncio.create_task(deliver())
    total = 0
    try:
        while data := await reader.read(65536):
            total += len(data)
            await held.put((time.monotonic() + delay, data))
    except (ConnectionError, OSError):
        pass
    await held.put((0, None))
    await delivering
    say(f"{name}: closed after {total} bytes")


async def serve(device_reader, device_writer):
    say(f"a connection from {device_writer.get_extra_info('peername')}")
    try:
        hub_reader, hub_writer = await asyncio.open_connection("127.0.0.1", hub)
    except OSError as e:
        say(f"the hub is not reachable: {e}")
        device_writer.close()
        return
    await asyncio.gather(pipe(device_reader, hub_writer, "to the hub"),
                         pipe(hub_reader, device_writer, "from the hub"))


async def main():
    server = await asyncio.start_server(serve, "127.0.0.1", listen)
    say(f"listening on 127.0.0.1:{listen}, to the hub at 127.0.0.1:{hub}, {delay} s each way")
    async with server:
        await server.serve_forever()


asyncio.run(main())
