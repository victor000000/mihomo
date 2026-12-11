"""YouTube-only HTTP CONNECT listener for the existing Windows WARP SOCKS profile."""
import asyncio
import contextlib
import ipaddress
import json
import os
import re
import socket
import struct
import time
from pathlib import Path


LISTEN_PORT = 38467
WARP_PORT = 40000
SUFFIXES = ('youtube.com', 'youtube-nocookie.com', 'youtu.be', 'ytimg.com', 'googlevideo.com', 'ggpht.com')
RESOLVERS = ('https://cloudflare-dns.com/dns-query', 'https://dns.google/resolve')
CACHE = {}
PENDING = {}


def youtube_host(authority):
    host, sep, port = authority.lower().rpartition(':')
    if sep and port == '443' and (host == 'youtubei.googleapis.com' or
            any(host == suffix or host.endswith('.' + suffix) for suffix in SUFFIXES)):
        if len(host) <= 253 and all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', p)
                                   for p in host.split('.')):
            return host
    raise ValueError('Destination outside the YouTube route')


async def dns_query(host, resolver):
    curl = str(Path(os.environ['SystemRoot']) / 'System32/curl.exe')
    process = await asyncio.create_subprocess_exec(
        curl, '-q', '--proxy', f'socks5h://127.0.0.1:{WARP_PORT}', '--noproxy', 'none.invalid',
        '--silent', '--fail', '--connect-timeout', '3', '--max-time', '6', '--max-filesize', '65536',
        '--header', 'accept: application/dns-json', resolver + '?name=' + host + '&type=A',
        stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, creationflags=0x08000000)
    try:
        payload, _ = await process.communicate()
        if process.returncode:
            return []
        rows = json.loads(payload)
        if rows.get('Status') != 0:
            return []
        answers = []
        for item in rows.get('Answer', []):
            if item['type'] == 1:
                addr = ipaddress.IPv4Address(item['data'])
                if addr.is_global:
                    answers.append((addr, max(0, min(300, int(item['TTL'])))))
        return answers
    except (KeyError, ValueError, TypeError):
        return []
    finally:
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                process.kill()
            await process.wait()


async def lookup(host):
    queries = [asyncio.create_task(dns_query(host, url)) for url in RESOLVERS]
    try:
        for query in asyncio.as_completed(queries):
            answers = await query
            if answers:
                addresses = list(dict.fromkeys(ip for ip, _ in answers))
                if len(CACHE) >= 1024:
                    CACHE.pop(next(iter(CACHE)))
                CACHE[host] = (time.monotonic() + min(ttl for _, ttl in answers), addresses)
                return addresses
    finally:
        for query in queries:
            query.cancel()
        await asyncio.gather(*queries, return_exceptions=True)
    raise OSError('WARP DNS unavailable')


async def resolve(host):
    cached = CACHE.get(host)
    if cached and cached[0] > time.monotonic():
        return cached[1]
    if host not in PENDING:
        task = asyncio.create_task(lookup(host))
        PENDING[host] = task
        task.add_done_callback(lambda finished: PENDING.pop(host, None))
    return await asyncio.shield(PENDING[host])


async def connect_warp(address):
    reader, writer = await asyncio.open_connection('127.0.0.1', WARP_PORT)
    try:
        writer.write(bytes((5, 1, 0)))
        await writer.drain()
        if await reader.readexactly(2) != bytes((5, 0)):
            raise OSError('WARP SOCKS negotiation failed')
        writer.write(bytes((5, 1, 0, 1)) + address.packed + struct.pack('!H', 443))
        await writer.drain()
        version, status, _, kind = await reader.readexactly(4)
        if version != 5 or status != 0 or kind not in (1, 3, 4):
            raise OSError('WARP could not connect to YouTube')
        size = (await reader.readexactly(1))[0] if kind == 3 else (4 if kind == 1 else 16)
        await reader.readexactly(size + 2)
        return reader, writer
    except BaseException:
        writer.close()
        raise


async def pipe(reader, writer):
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()
    if writer.can_write_eof():
        writer.write_eof()


async def handle(reader, client):
    upstream = None
    relays = []
    try:
        header = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5)
        method, authority, version = header.split(b'\r\n', 1)[0].decode('ascii').split()
        if method != 'CONNECT' or version not in ('HTTP/1.0', 'HTTP/1.1'):
            raise ValueError('HTTPS CONNECT required')
        host = youtube_host(authority)
        for address in (await resolve(host))[:4]:
            try:
                remote, upstream = await asyncio.wait_for(connect_warp(address), 3)
                break
            except (OSError, asyncio.IncompleteReadError):
                continue
        if upstream is None:
            CACHE.pop(host, None)
            raise OSError('No working WARP address')
        client.write(b'HTTP/1.1 200 Connection established\r\n\r\n')
        await client.drain()
        relays = [asyncio.create_task(pipe(reader, upstream)), asyncio.create_task(pipe(remote, client))]
        await asyncio.gather(*relays)
    except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
        if upstream is None:
            client.write(b'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
    finally:
        for relay in relays:
            relay.cancel()
        if upstream:
            upstream.close()
        client.close()


async def main():
    # Windows permits certain duplicate binds unless the first socket is exclusive.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        listener.bind(('127.0.0.1', LISTEN_PORT))
        listener.listen()
        listener.setblocking(False)
        async with await asyncio.start_server(handle, sock=listener, limit=8192) as server:
            await server.serve_forever()


if __name__ == '__main__':
    asyncio.run(main())
