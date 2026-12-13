"""Byte relay between a Unix socket and the Rex server socket, for reconnect tests.

Usage: relay.py LISTEN_PATH UPSTREAM_PATH
  SIGUSR1       drop every open connection (a server restart seen from the client)
  LISTEN_PATH.down exists -> new connections are refused (server down)
Only bytes are forwarded; nothing is logged or stored.
"""
import asyncio, os, signal, sys

listen_path, upstream = sys.argv[1], sys.argv[2]
pairs = set()

async def pump(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        writer.close()

async def handle(client_r, client_w):
    if os.path.exists(listen_path + ".down"):
        client_w.close()
        return
    try:
        up_r, up_w = await asyncio.open_unix_connection(upstream)
    except Exception:
        client_w.close()
        return
    pair = (client_w, up_w)
    pairs.add(pair)
    await asyncio.gather(pump(client_r, up_w), pump(up_r, client_w))
    pairs.discard(pair)

def drop():
    for a, b in list(pairs):
        a.close(); b.close()

async def main():
    try: os.unlink(listen_path)
    except FileNotFoundError: pass
    server = await asyncio.start_unix_server(handle, path=listen_path)
    asyncio.get_running_loop().add_signal_handler(signal.SIGUSR1, drop)
    async with server:
        await server.serve_forever()

asyncio.run(main())
