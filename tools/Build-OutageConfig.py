"""Project the installed service routes onto one physical uplink with both Aliyun exits down."""
import argparse
import copy
import ipaddress
import json
import secrets
import shutil
import sys
from pathlib import Path
from urllib.parse import urlsplit

import yaml


SERVICE_GROUPS = {
    'CHATGPT', 'YOUTUBE', 'ICLOUD', 'ICLOUD-WEB', 'ICLOUD-ASSETS', 'BILIBILI', 'BILIBILI-ASSETS', 'BILIBILI-MEDIA',
    'LINGODA', 'LINGODA-WEB', 'LINGODA-CLASS',
}
DOMAIN_RULES = {'DOMAIN', 'DOMAIN-SUFFIX', 'DOMAIN-KEYWORD', 'DOMAIN-REGEX'}
WARP = {'name': 'YOUTUBE-WARP', 'type': 'http', 'server': '127.0.0.1', 'port': 38467}


def literal(value):
    try:
        return ipaddress.ip_address(value)
    except ValueError:
        return None


def configured_warp(config):
    return (any(p == WARP for p in config['proxies']) and
            any(g['name'] == 'YOUTUBE' and WARP['name'] in g.get('proxies', [])
                for g in config['proxy-groups']))


def project(config, wan, port, sole_adapter=None):
    nodes = {p['name']: p for p in config['proxies']}
    groups = {g['name']: g for g in config['proxy-groups']}
    def endpoint(node):
        host = str(node.get('server', '')).casefold().rstrip('.')
        return str(literal(host) or host)

    if len({endpoint(nodes[n]) for n in ('aliyun-la', 'aliyun-tokyo')}) != 2:
        raise ValueError('The two deployed regional endpoints could not be distinguished.')
    # A region can advertise different IPv4/IPv6 addresses for its transports.
    # Drop every named member and alias before considering an independent exit.
    pending = ['SERVICE-LA', 'SERVICE-TOKYO', 'aliyun-la', 'aliyun-tokyo',
               'aliyun-native', 'hy2-upstream', 'hy2-tokyo']
    visited, regions = set(), set()
    while pending:
        name = pending.pop()
        if name in visited:
            continue
        visited.add(name)
        if name in groups:
            pending.extend(groups[name].get('proxies', []))
        elif name in nodes and nodes[name].get('server'):
            regions.add(endpoint(nodes[name]))
    known_peers = all(literal(host) for host in regions)
    interface = wan['interface-name']
    allowed = {wan['name']: {'name': wan['name'], 'type': 'direct', 'interface-name': interface}}
    for name, node in nodes.items():
        server = endpoint(node)
        peer = literal(server)
        if (known_peers and peer and peer.is_global and server not in regions
                and node.get('interface-name') == interface and not node.get('dialer-proxy')
                and node['type'] in {'http', 'socks5', 'hysteria2', 'vless', 'trojan', 'ss'}):
            allowed[name] = copy.deepcopy(node)
    if interface == sole_adapter and configured_warp(config):
        allowed[WARP['name']] = WARP.copy()

    projected = {}
    resolved = {}

    def route(name, visiting=()):
        if name == 'DIRECT':
            return wan['name']
        if name in allowed:
            return name
        if name in resolved:
            return resolved[name]
        if name not in groups or name in visiting:
            return 'REJECT'
        source = groups[name]
        members = list(dict.fromkeys(route(n, (*visiting, name)) for n in source.get('proxies', [])))
        members = [n for n in members if n != 'REJECT']
        if members:
            group = {k: copy.deepcopy(source[k]) for k in
                     ('name', 'type', 'url', 'interval', 'timeout', 'expected-status', 'strategy', 'tolerance')
                     if k in source}
            group.update(proxies=members, lazy=True)
            projected[name] = group
        resolved[name] = name if members else 'REJECT'
        return resolved[name]

    def resolver(value):
        url, _, group = value.partition('#')
        host = urlsplit(url).hostname
        if not host or not url.startswith('https://') or urlsplit(url).username:
            raise ValueError('The outage drill requires HTTPS resolvers and independent IP bootstrap.')
        return url + '#' + route(group or 'DIRECT')

    original_dns = config['dns']
    bootstrap = original_dns['default-nameserver']
    if not bootstrap or not all(literal(x) for x in bootstrap):
        raise ValueError('The default resolver list needs literal addresses.')
    dns = dict(enable=True, ipv6=original_dns.get('ipv6', False), **{
        'enhanced-mode': 'redir-host', 'use-hosts': False, 'use-system-hosts': False,
        'default-nameserver': bootstrap,
        'nameserver': [resolver(x) for x in original_dns['nameserver']],
        'proxy-server-nameserver': [resolver(x) for x in original_dns['proxy-server-nameserver']],
        'nameserver-policy': {
            pattern: [resolver(x) for x in (values if isinstance(values, list) else [values])]
            for pattern, values in original_dns.get('nameserver-policy', {}).items()
        },
    })
    # Follow the production ordering for the domain routes used by the HTTP probes.
    # Process- and rule-provider routing in the desktop gateway is outside this drill.
    rules = []
    for rule in config['rules']:
        parts = rule.split(',')
        if len(parts) == 3 and parts[0] in DOMAIN_RULES:
            parts[2] = route(parts[2]) if parts[2] in SERVICE_GROUPS else 'REJECT'
            rules.append(','.join(parts))
    rules.append('MATCH,REJECT')
    return {
        'mixed-port': port, 'bind-address': '127.0.0.1', 'allow-lan': False, 'mode': 'rule',
        'log-level': 'warning', 'interface-name': interface, 'ipv6': config.get('ipv6', False),
        'tun': {'enable': False}, 'geo-auto-update': False, 'profile': {'store-selected': False},
        'dns': dns, 'proxies': list(allowed.values()), 'proxy-groups': list(projected.values()), 'rules': rules,
    }


def build(source, stage, port, controller_port, sole_adapter=None):
    config = yaml.safe_load(source.read_bytes())
    # The caller owns a new private directory. Refuse every pre-existing destination,
    # including the runtime and checkpoint directories.
    stage.mkdir(exist_ok=False)
    cases = []
    for wan in config['proxies']:
        if wan.get('type') != 'direct' or not wan['name'].startswith('WAN-') or not wan.get('interface-name'):
            continue
        data = project(config, wan, port, sole_adapter)
        directory = stage / str(len(cases))
        directory.mkdir()
        if any('geosite:' in k for k in data['dns']['nameserver-policy']):
            shutil.copyfile(source.parent / 'GeoSite.dat', directory / 'GeoSite.dat')
        (directory / 'config.json').write_text(json.dumps(data), encoding='utf-8')
        cases.append({'scope': 'adapter', 'adapter': wan['interface-name'], 'directory': directory.name,
                      'independentRemotePaths': sum(p.get('server') not in (None, '127.0.0.1') for p in data['proxies']),
                      'includesWindowsWarp': WARP in data['proxies']})
    if not cases or len(cases) != len({c['adapter'].casefold() for c in cases}):
        raise ValueError('Expected distinct deployed physical adapter aliases.')
    if configured_warp(config):
        # The Windows client owns the outer socket. Never attribute this case to
        # an adapter on the strength of the SOCKS/HTTP hop to localhost.
        directory = stage / 'warp'
        directory.mkdir()
        group = next(g for g in config['proxy-groups'] if g['name'] == 'YOUTUBE')
        rules = [r for r in config['rules'] if r.split(',')[0] in DOMAIN_RULES and r.endswith(',YOUTUBE')]
        unavailable_regions = [{'name': name, 'type': 'select', 'proxies': ['REJECT']}
                               for name in ('SERVICE-LA', 'SERVICE-TOKYO')]
        remaining = [n for n in group['proxies'] if n in {'SERVICE-LA', 'SERVICE-TOKYO', WARP['name']}]
        data = {'mixed-port': port, 'allow-lan': False, 'bind-address': '127.0.0.1',
                'external-controller': f'127.0.0.1:{controller_port}', 'secret': secrets.token_hex(24),
                'mode': 'rule', 'log-level': 'warning', 'tun': {'enable': False},
                'proxies': [WARP], 'proxy-groups': unavailable_regions + [{
                    'name': 'YOUTUBE', 'type': group['type'], 'proxies': remaining,
                    'url': group['url'], 'expected-status': group['expected-status'],
                    'timeout': group.get('timeout', 5000), 'lazy': False, 'interval': group['interval'],
                    **({'tolerance': group['tolerance']} if 'tolerance' in group else {})}],
                'rules': rules + ['MATCH,REJECT']}
        (directory / 'config.json').write_text(json.dumps(data), encoding='utf-8')
        cases.append({'scope': 'windows-warp', 'adapter': None, 'directory': directory.name,
                      'independentRemotePaths': 0, 'includesWindowsWarp': True})
    (stage / 'cases.json').write_text(json.dumps(cases), encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, required=True)
    parser.add_argument('--stage', type=Path, required=True)
    parser.add_argument('--port', type=int, required=True, choices=range(1, 65536), metavar='PORT')
    parser.add_argument('--sole-adapter')
    parser.add_argument('--controller-port', type=int, required=True, choices=range(1, 65536), metavar='PORT')
    args = parser.parse_args()
    try:
        build(args.input, args.stage, args.port, args.controller_port, args.sole_adapter)
    except (OSError, yaml.YAMLError, KeyError, ValueError) as exc:
        # A YAML parser exception can contain an entire private configuration line.
        sys.exit(f'Could not stage the deployed outage routes ({type(exc).__name__}).')
