import asyncio
import importlib.util
import ipaddress
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import yaml


TOOLS = Path(__file__).resolve().parents[2] / 'tools'


def load_tool(name):
    spec = importlib.util.spec_from_file_location(name, TOOLS / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


drill = load_tool('Build-OutageConfig')
bridge = load_tool('YoutubeWarp')


def fixture():
    proxies = [
        {'name': 'WAN-one', 'type': 'direct', 'interface-name': 'one'},
        {'name': 'WAN-two', 'type': 'direct', 'interface-name': 'two'},
        {'name': 'aliyun-la', 'type': 'socks5', 'server': '8.8.8.8'},
        {'name': 'aliyun-tokyo', 'type': 'socks5', 'server': '8.8.4.4'},
        {'name': 'alias', 'type': 'socks5', 'server': '8.8.8.8', 'interface-name': 'one'},
        {'name': 'regional-v6', 'type': 'socks5', 'server': '2001:4860:4860::8888', 'interface-name': 'one'},
        dict(drill.WARP),
    ]
    groups = [{'name': 'SERVICE-LA', 'type': 'select', 'proxies': ['alias', 'aliyun-la', 'regional-v6']},
              {'name': 'SERVICE-TOKYO', 'type': 'select', 'proxies': ['aliyun-tokyo']},
              {'name': 'YOUTUBE', 'type': 'fallback', 'proxies': ['SERVICE-LA', 'SERVICE-TOKYO',
               'YOUTUBE-WARP', 'WAN-two', 'DIRECT'], 'interval': 45, 'url': 'https://www.youtube.com/generate_204',
               'expected-status': '204'}]
    resolver = ['https://1.1.1.1/dns-query']
    return {'proxies': proxies, 'proxy-groups': groups, 'rules': ['DOMAIN-SUFFIX,youtube.com,YOUTUBE', 'MATCH,DIRECT'],
            'dns': {'default-nameserver': ['1.1.1.1'], 'nameserver': resolver, 'proxy-server-nameserver': resolver,
                    'nameserver-policy': {'+.youtube.com': [resolver[0] + '#SERVICE-LA', *resolver]}}}


class OutageTest(unittest.TestCase):
    def test_rebuild_preserves_the_learner_speed_group_and_independent_youtube_exit(self):
        source = yaml.safe_load((TOOLS.parent / 'config/mihomo-config.template.yaml').read_bytes())
        rebuilt = load_tool('Build-MultiWanConfig').transform(source)
        groups = {g['name']: g for g in rebuilt['proxy-groups']}
        self.assertEqual(groups['LINGODA']['proxies'][0], 'LINGODA-UPLINK')
        self.assertEqual(groups['LINGODA-UPLINK']['type'], 'url-test')
        self.assertEqual(groups['LINGODA-UPLINK']['url'], 'https://learn.lingoda.com/en/account/vocabulary')
        self.assertIn('WAN-WLAN', groups['LINGODA-UPLINK']['proxies'])
        self.assertTrue(drill.configured_warp(rebuilt))
        self.assertIn('ICLOUD', groups['ICLOUD-ASSETS']['proxies'])
        self.assertLess(rebuilt['rules'].index('DOMAIN,appleid.cdn-apple.com,ICLOUD-ASSETS'),
                        rebuilt['rules'].index('DOMAIN-SUFFIX,cdn-apple.com,ICLOUD'))
        self.assertEqual(groups['LINGODA-CLASS']['proxies'][0], 'LINGODA-CLASS-UPLINK')
        self.assertEqual(groups['LINGODA-CLASS-UPLINK']['proxies'][0], 'WAN-WLAN')
        self.assertLess(rebuilt['rules'].index('DOMAIN,presentation.lingoda.com,LINGODA-CLASS'),
                        rebuilt['rules'].index('DOMAIN-SUFFIX,lingoda.com,LINGODA'))

    def test_bound_projection_removes_every_alias_of_both_regions(self):
        c = fixture()
        out = drill.project(c, c['proxies'][0], 12345)
        self.assertEqual(out['proxies'], [c['proxies'][0]])
        self.assertEqual(out['proxy-groups'][0]['proxies'], ['WAN-one'])
        self.assertEqual(out['rules'][-1], 'MATCH,REJECT')
        self.assertEqual(out['dns']['nameserver-policy']['+.youtube.com'],
                         ['https://1.1.1.1/dns-query#REJECT', 'https://1.1.1.1/dns-query#WAN-one'])
        self.assertFalse(out['allow-lan'])
        self.assertFalse(out['tun']['enable'])
        self.assertNotIn('external-controller', out)

    def test_icloud_website_falls_back_through_the_original_icloud_group(self):
        config = fixture()
        url = 'https://www.icloud.com/notes/'
        config['proxy-groups'].extend([
            {'name': 'ICLOUD', 'type': 'fallback', 'proxies': ['WAN-one', 'WAN-two'], 'url': url},
            {'name': 'ICLOUD-WEB', 'type': 'fallback', 'proxies': ['aliyun-la', 'ICLOUD'], 'url': url},
        ])
        rule = 'DOMAIN,www.icloud.com,ICLOUD-WEB'
        config['rules'].insert(0, rule)
        for wan in config['proxies'][:2]:
            out = drill.project(config, wan, 12345)
            self.assertEqual(out['rules'][0], rule)
            groups = {g['name']: g for g in out['proxy-groups']}
            self.assertEqual(groups['ICLOUD-WEB']['proxies'], ['ICLOUD'])
            self.assertEqual(groups['ICLOUD']['proxies'], [wan['name']])

    def test_windows_tunnel_requires_single_physical_adapter_for_attribution(self):
        c = fixture()
        out = drill.project(c, c['proxies'][0], 12345, sole_adapter='two')
        self.assertNotIn(drill.WARP, out['proxies'])
        out = drill.project(c, c['proxies'][0], 12345, sole_adapter='one')
        self.assertIn(drill.WARP, out['proxies'])
        c['proxies'][-1]['port'] = 1234
        self.assertFalse(drill.configured_warp(c))

    def test_staging_refuses_existing_directory_and_uses_real_selector_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / 'config.yaml'
            source.write_text(yaml.safe_dump(fixture()))
            original = source.read_bytes()
            with self.assertRaises(FileExistsError):
                drill.build(source, root, 12345, 12346)
            stage = root / 'isolated'
            drill.build(source, stage, 12345, 12346)
            self.assertEqual(source.read_bytes(), original)
            config = json.loads((stage / 'warp/config.json').read_text())
            self.assertEqual(config['proxies'], [drill.WARP])
            groups = {g['name']: g for g in config['proxy-groups']}
            self.assertEqual(groups['SERVICE-LA']['proxies'], ['REJECT'])
            self.assertEqual(groups['SERVICE-TOKYO']['proxies'], ['REJECT'])
            self.assertEqual(groups['YOUTUBE']['proxies'], ['SERVICE-LA', 'SERVICE-TOKYO', 'YOUTUBE-WARP'])
            self.assertEqual(config['external-controller'], '127.0.0.1:12346')
            self.assertTrue(config['secret'])


class WarpTest(unittest.IsolatedAsyncioTestCase):
    def test_rejects_non_youtube_authorities_and_ports(self):
        for authority in ('api.openai.com:443', '127.0.0.1:443', 'evilgooglevideo.com:443',
                          'youtube.com.example:443', 'www.youtube.com:80', 'a/b.youtube.com:443'):
            with self.subTest(authority=authority), self.assertRaises(ValueError):
                bridge.youtube_host(authority)
        self.assertEqual(bridge.youtube_host('R1.GOOGLEVIDEO.COM:443'), 'r1.googlevideo.com')

    async def test_concurrent_requests_share_one_dns_lookup_per_host(self):
        bridge.CACHE.clear()
        bridge.PENDING.clear()
        host = 'i.ytimg.com'
        lookup = AsyncMock(return_value=[ipaddress.ip_address('8.8.8.8')])
        with patch.object(bridge, 'lookup', lookup):
            first, second = await asyncio.gather(bridge.resolve(host), bridge.resolve(host))
        self.assertEqual(first, second)
        lookup.assert_awaited_once_with(host)

    async def test_socks_connect_uses_the_resolved_ip_with_no_hostname_lookup(self):
        async def fake_warp(reader, writer):
            try:
                greeting = await reader.readexactly(3)
                self.assertEqual(greeting, bytes((5, 1, 0)))
                writer.write(bytes((5, 0)))
                request = await reader.readexactly(10)
                self.assertEqual(request, bytes.fromhex('050100010808080801bb'))
                writer.write(bytes.fromhex('050000017f00000101bb'))
                await writer.drain()
            finally:
                writer.close()

        async with await asyncio.start_server(fake_warp, '127.0.0.1', 0) as server:
            port = server.sockets[0].getsockname()[1]
            with patch.object(bridge, 'WARP_PORT', port):
                _, upstream = await asyncio.wait_for(bridge.connect_warp(ipaddress.ip_address('8.8.8.8')), 2)
                upstream.close()
                await upstream.wait_closed()
